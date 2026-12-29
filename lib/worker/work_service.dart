import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../core/work/work_policy.dart';
import '../core/work/work_ports.dart';
import '../core/work/work_types.dart';

final class LocalWorkService implements WorkService {
  LocalWorkService(this._store, this._clock);
  final WorkStore _store;
  final DateTime Function() _clock;

  static String fingerprint(Actor actor, WorkCommand command) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            actor.id,
            actor.role.name,
            command.baseVersion,
            command.rev,
            command.sourceRef,
            command.change.fields,
          ]),
        ),
      )
      .toString();

  @override
  Future<Mutation> apply(Actor actor, WorkCommand command) async {
    if (!accepts(actor, command)) {
      return const Mutation(MutationStatus.denied, 0, reason: 'scope');
    }
    return _store.transact(
      command.key,
      command.id,
      fingerprint(actor, command),
      (state) => reduce(state, command, (actor: actor, now: _clock())),
      followUps,
    );
  }

  @override
  Future<List<DueAction>> due(DateTime now, int limit) =>
      _store.due(now.toUtc(), limit);

  @override
  Future<List<DueAction>> unconfirmed(DateTime claimedThrough, int limit) =>
      _store.unconfirmed(claimedThrough.toUtc(), limit);
}

/// For deterministic replay. No async boundary is crossed during a mutation.
final class MemoryWorkStore implements WorkStore {
  final _rows = <WorkKey, WorkState>{};
  final _receipts = <(WorkKey, String), (String, Mutation)>{};
  final _claimed = <String, DateTime>{};
  final _actions = <WorkKey, List<DueAction>>{};
  WorkState? read(WorkKey key) => _rows[key];

  @override
  Future<List<DueAction>> unconfirmed(
    DateTime claimedThrough,
    int limit,
  ) async {
    if (limit <= 0) return const [];
    final pending =
        _actions.values.expand((e) => e).where((action) {
          final claimed = _claimed[action.id];
          return claimed != null && !claimed.isAfter(claimedThrough);
        }).toList()..sort((x, y) {
          final time = _claimed[x.id]!.compareTo(_claimed[y.id]!);
          return time == 0 ? x.id.compareTo(y.id) : time;
        });
    return List.unmodifiable(pending.take(limit));
  }

  @override
  Future<Mutation> transact(
    WorkKey key,
    String commandId,
    String fingerprint,
    ChangeSet Function(WorkState? previous) update,
    List<DueAction> Function(WorkState next) followUps,
  ) async {
    final id = (key, commandId);
    final prior = _receipts[id];
    if (prior != null) {
      if (prior.$1 != fingerprint) {
        return const Mutation(
          MutationStatus.conflict,
          0,
          reason: 'command-reused',
        );
      }
      if (prior.$2.status != MutationStatus.applied) return prior.$2;
      return Mutation(
        MutationStatus.duplicate,
        prior.$2.currentVersion,
        changedIds: prior.$2.changedIds,
        reason: prior.$2.reason,
      );
    }
    final change = update(_rows[key]);
    final next = change.next;
    if (next != null) {
      final fresh = followUps(next);
      final priorActions = {
        for (final a in _actions[key] ?? const <DueAction>[]) a.id: a,
      };
      final due = next.progress.frozen
          ? priorActions.values
                .where((a) => _claimed.containsKey(a.id))
                .toList()
          : [
              for (final a in fresh)
                if (_claimed.containsKey(a.id)) priorActions[a.id] ?? a else a,
            ];
      _rows[key] = next;
      if (due.isEmpty) {
        _actions.remove(key);
      } else {
        _actions[key] = due;
      }
    }
    _receipts[id] = (fingerprint, change.result);
    return change.result;
  }

  @override
  Future<List<DueAction>> due(DateTime now, int limit) async {
    if (limit <= 0) return const [];
    final actions =
        _actions.values
            .expand((entries) => entries)
            .where((a) => !a.at.isAfter(now) && !_claimed.containsKey(a.id))
            .toList()
          ..sort((a, b) {
            final date = a.at.compareTo(b.at);
            return date == 0 ? a.id.compareTo(b.id) : date;
          });
    final batch = List<DueAction>.unmodifiable(actions.take(limit));
    for (final action in batch) {
      _claimed[action.id] = now;
    }
    return batch;
  }
}
