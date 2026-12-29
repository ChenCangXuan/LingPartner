import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/work/work_ports.dart';
import '../../core/work/work_types.dart';
import 'databases.dart';
import 'work_ownership_store.dart';
import 'work_tables.dart' show WorkFollowUps;

DateTime _utc(int micros) =>
    DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);

List<Object> _material(MaterialVersion m) => [
  m.id,
  m.version,
  m.producer,
  m.evidenceRef,
];
List<Object> _check(Verification c) => [
  c.materialId,
  c.version,
  c.checkedBy,
  c.evidenceRef,
  c.passed,
];

MaterialVersion _readMaterial(List<dynamic> m) => (
  id: m[0] as String,
  version: m[1] as int,
  producer: m[2] as String,
  evidenceRef: m[3] as String,
);
Verification _readCheck(List<dynamic> c) => (
  materialId: c[0] as String,
  version: c[1] as int,
  checkedBy: c[2] as String,
  evidenceRef: c[3] as String,
  passed: c[4] as bool,
);

WorkRevision decodeWorkRevision(WorkRevisionRow row) {
  final parts = jsonDecode(row.partsJson) as List<dynamic>;
  final materials = jsonDecode(row.materialsJson) as Map<String, dynamic>;
  final checks = jsonDecode(row.checksJson) as Map<String, dynamic>;
  final retired = jsonDecode(row.retiredJson) as List<dynamic>;
  return WorkRevision(
    row.revision,
    row.sourceRef,
    {
      for (final p in parts)
        p[0] as String: Part(
          p[0] as String,
          p[1] as String,
          dependsOn: (p[2] as List<dynamic>).cast<String>(),
        ),
    },
    materials: materials.map(
      (id, m) => MapEntry(id, _readMaterial(m as List<dynamic>)),
    ),
    checks: checks.map((id, c) => MapEntry(id, _readCheck(c as List<dynamic>))),
    superseded: [
      for (final r in retired)
        (
          partId: r[0] as String,
          material: _readMaterial(r[1] as List<dynamic>),
          check: r[2] == null ? null : _readCheck(r[2] as List<dynamic>),
        ),
    ],
  );
}

WorkRevisionRow _encode(WorkState state) {
  final rev = state.current;
  return WorkRevisionRow(
    accountKey: state.key.scope.account,
    personaKey: state.key.scope.persona,
    workId: state.key.workId,
    revision: rev.rev,
    sourceRef: rev.sourceRef,
    partsJson: jsonEncode([
      for (final p in rev.parts.values) [p.id, p.textRef, p.dependsOn],
    ]),
    materialsJson: jsonEncode(
      rev.materials.map((k, v) => MapEntry(k, _material(v))),
    ),
    checksJson: jsonEncode(rev.checks.map((k, v) => MapEntry(k, _check(v)))),
    retiredJson: jsonEncode([
      for (final r in rev.superseded)
        [
          r.partId,
          _material(r.material),
          r.check == null ? null : _check(r.check!),
        ],
    ]),
  );
}

/// All mutations and claims use the partner database's writer transaction.
/// The caller binds its verified scope and stable device identity once.
final class PartnerWorkStore implements WorkStore {
  PartnerWorkStore(this._db, this._scope, this._device) {
    if (_scope.account.trim().isEmpty ||
        _scope.persona.trim().isEmpty ||
        _device.trim().isEmpty) {
      throw ArgumentError('Missing work storage identity');
    }
  }
  final PartnerDatabase _db;
  final WorkScope _scope;
  final String _device;

  Future<WorkState?> read(WorkKey key) => _db.transaction(() => _read(key));

  Future<WorkState?> _read(WorkKey key) async {
    if (key.scope != _scope) return null;
    final root =
        await (_db.select(_db.workRoots)..where(
              (r) =>
                  r.accountKey.equals(_scope.account) &
                  r.personaKey.equals(_scope.persona) &
                  r.workId.equals(key.workId),
            ))
            .getSingleOrNull();
    if (root == null) return null;
    final revisions =
        await (_db.select(_db.workRevisions)
              ..where(
                (r) =>
                    r.accountKey.equals(_scope.account) &
                    r.personaKey.equals(_scope.persona) &
                    r.workId.equals(key.workId),
              )
              ..orderBy([(r) => OrderingTerm.asc(r.revision)]))
            .get();
    if (revisions.isEmpty ||
        revisions.length != root.revision ||
        revisions.indexed.any((entry) => entry.$2.revision != entry.$1 + 1)) {
      throw StateError('Incomplete work revision history');
    }
    return PartnerWorkOwnershipStore.hydrate(
      _db,
      currentWorkState(
        root,
        revisions.last,
        history: revisions.take(revisions.length - 1).map(decodeWorkRevision),
      ),
    );
  }

  /// Check the durable receipt before invoking an external reader again.
  /// A missing fingerprint can never validate an already used command ID.
  Future<Mutation?> replay(
    WorkKey key,
    String commandId,
    String? fingerprint,
  ) async {
    if (key.scope != _scope) {
      return const Mutation(MutationStatus.denied, 0, reason: 'scope');
    }
    final prior =
        await (_db.select(_db.workReceipts)..where(
              (r) =>
                  r.accountKey.equals(_scope.account) &
                  r.personaKey.equals(_scope.persona) &
                  r.workId.equals(key.workId) &
                  r.commandId.equals(commandId),
            ))
            .getSingleOrNull();
    if (prior == null) return null;
    if (prior.fingerprint != fingerprint) {
      return const Mutation(
        MutationStatus.conflict,
        0,
        reason: 'command-reused',
      );
    }
    final status = MutationStatus.values.byName(prior.outcome);
    return Mutation(
      status == MutationStatus.applied ? MutationStatus.duplicate : status,
      prior.recordVersion,
      reason: prior.reason,
      changedIds: List<String>.unmodifiable(
        jsonDecode(prior.changedIdsJson) as List<dynamic>,
      ),
    );
  }

  @override
  Future<Mutation> transact(
    WorkKey key,
    String commandId,
    String fingerprint,
    ChangeSet Function(WorkState? previous) update,
    List<DueAction> Function(WorkState next) followUps,
  ) {
    if (key.scope != _scope) {
      return Future.value(
        const Mutation(MutationStatus.denied, 0, reason: 'scope'),
      );
    }
    return _db.transaction(() async {
      final prior = await replay(key, commandId, fingerprint);
      if (prior != null) return prior;
      final previous = await _read(key);
      final change = update(previous);
      final state = change.next;
      if (state != null) {
        if (state.key != key || state.version != (previous?.version ?? 0) + 1) {
          throw StateError('Unexpected work identity or version');
        }
        await _db
            .into(_db.workRoots)
            .insertOnConflictUpdate(
              WorkRootsCompanion.insert(
                accountKey: _scope.account,
                personaKey: _scope.persona,
                workId: key.workId,
                ownerId: state.ownerId,
                progressJson: jsonEncode(state.progress.toJson()),
                recordVersion: state.version,
                revision: state.current.rev,
                changedMicros: state.changedAt.microsecondsSinceEpoch,
                // Reopening explicitly clears the prior delivery. Nullable data
                // fields in a regular upsert would otherwise be treated as absent.
                noticeId: Value(state.notice?.id),
                receivedMicros: Value(
                  state.notice?.receivedAt?.microsecondsSinceEpoch,
                ),
              ),
            );
        await _db
            .into(_db.workRevisions)
            .insertOnConflictUpdate(_encode(state));
        await _replaceDue(
          key,
          followUps(state),
          frozen: state.progress.frozen,
          pendingNotices: [
            for (final previous in state.progress.pastNotices.values)
              if (previous.receivedAt == null) previous.id,
          ],
        );
        await PartnerWorkOwnershipStore.syncWorkState(_db, state);
      }
      final result = change.result;
      await _db
          .into(_db.workReceipts)
          .insert(
            WorkReceiptRow(
              accountKey: _scope.account,
              personaKey: _scope.persona,
              workId: key.workId,
              commandId: commandId,
              fingerprint: fingerprint,
              recordVersion: result.currentVersion,
              outcome: result.status.name,
              reason: result.reason,
              changedIdsJson: jsonEncode(result.changedIds),
            ),
          );
      return result;
    });
  }

  Future<void> _replaceDue(
    WorkKey key,
    List<DueAction> actions, {
    required bool frozen,
    required List<String> pendingNotices,
  }) async {
    final ids = actions.map((a) => a.id).toList();
    final delete = _db.delete(_db.workFollowUps)
      ..where(
        (r) =>
            r.accountKey.equals(_scope.account) &
            r.personaKey.equals(_scope.persona) &
            r.workId.equals(key.workId),
      );
    // A receipt may arrive after reopening. Retain only notifications
    // already claimed, never an unsent notification for an old revision.
    if (pendingNotices.isNotEmpty) {
      delete.where(
        (r) => r.claimant.isNull() | r.actionId.isNotIn(pendingNotices),
      );
    }
    if (frozen) delete.where((r) => r.claimant.isNull());
    if (ids.isNotEmpty) {
      delete.where(
        (r) =>
            r.actionId.isNotIn(ids) |
            (r.claimant.isNull() & r.revision.equals(actions.first.rev).not()),
      );
    }
    await delete.go();
    for (final action in actions) {
      if (action.key != key) throw StateError('Cross-scope action');
      await _db
          .into(_db.workFollowUps)
          .insert(
            WorkFollowUpRow(
              accountKey: _scope.account,
              personaKey: _scope.persona,
              workId: key.workId,
              actionId: action.id,
              revision: action.rev,
              kind: action.kind.name,
              partId: action.partId,
              dueMicros: action.at.microsecondsSinceEpoch,
            ),
            mode: InsertMode.insertOrIgnore,
          );
    }
  }

  DueAction _action(WorkFollowUpRow row) => (
    key: (scope: _scope, workId: row.workId),
    rev: row.revision,
    id: row.actionId,
    kind: FollowUpKind.values.byName(row.kind),
    partId: row.partId,
    at: _utc(row.dueMicros),
  );

  @override
  Future<List<DueAction>> unconfirmed(
    DateTime claimedThrough,
    int limit, {
    String? workId,
  }) async {
    if (limit <= 0) return const [];
    final rows =
        await (_db.select(_db.workFollowUps)
              ..where(
                (r) =>
                    r.accountKey.equals(_scope.account) &
                    r.personaKey.equals(_scope.persona) &
                    (workId == null
                        ? const Constant(true)
                        : r.workId.equals(workId)) &
                    r.claimant.isNotNull() &
                    r.claimedMicros.isSmallerOrEqualValue(
                      claimedThrough.microsecondsSinceEpoch,
                    ),
              )
              ..orderBy([
                (r) => OrderingTerm.asc(r.claimedMicros),
                (r) => OrderingTerm.asc(r.actionId),
              ])
              ..limit(limit))
            .get();
    return List.unmodifiable(rows.map(_action));
  }

  /// Move one unresolved claim to the back of this work's review queue.
  /// The claim stays bound to its original device, ID, revision and due time.
  /// A logical microsecond breaks ties even with a paused or repeated clock.
  Future<DueAction?> nextReview(
    WorkKey key,
    DateTime now,
    Set<String> visited,
  ) async {
    if (key.scope != _scope) return null;
    return _db.transaction(() async {
      Expression<bool> forWork(WorkFollowUps r) =>
          r.accountKey.equals(_scope.account) &
          r.personaKey.equals(_scope.persona) &
          r.workId.equals(key.workId) &
          r.claimant.isNotNull();
      final available = _db.select(_db.workFollowUps)
        ..where(forWork)
        ..where(
          (r) => r.dueMicros.isSmallerOrEqualValue(now.microsecondsSinceEpoch),
        )
        ..orderBy([
          (r) => OrderingTerm.asc(r.claimedMicros),
          (r) => OrderingTerm.asc(r.actionId),
        ])
        ..limit(1);
      if (visited.isNotEmpty) {
        available.where((r) => r.actionId.isNotIn(visited));
      }
      final row = await available.getSingleOrNull();
      if (row == null) return null;
      final last =
          await (_db.select(_db.workFollowUps)
                ..where(forWork)
                ..orderBy([(r) => OrderingTerm.desc(r.claimedMicros)])
                ..limit(1))
              .getSingle();
      final tick = now.microsecondsSinceEpoch;
      final tail = last.claimedMicros ?? tick;
      await (_db.update(_db.workFollowUps)
            ..where(forWork)
            ..where((r) => r.actionId.equals(row.actionId)))
          .write(
            WorkFollowUpsCompanion(
              claimedMicros: Value(tail >= tick ? tail + 1 : tick),
            ),
          );
      return _action(row);
    });
  }

  /// A missing delivery receipt never authorizes another delivery. The
  /// consumer must reconcile the first attempt by its stable action ID.
  @override
  Future<List<DueAction>> due(DateTime now, int limit, {String? workId}) async {
    if (limit <= 0) return const [];
    return _db.transaction(() async {
      final rows =
          await (_db.select(_db.workFollowUps)
                ..where(
                  (r) =>
                      r.accountKey.equals(_scope.account) &
                      r.personaKey.equals(_scope.persona) &
                      (workId == null
                          ? const Constant(true)
                          : r.workId.equals(workId)) &
                      r.claimant.isNull() &
                      r.dueMicros.isSmallerOrEqualValue(
                        now.microsecondsSinceEpoch,
                      ),
                )
                ..orderBy([
                  (r) => OrderingTerm.asc(r.dueMicros),
                  (r) => OrderingTerm.asc(r.actionId),
                ])
                ..limit(limit))
              .get();
      final result = <DueAction>[];
      for (final row in rows) {
        final count =
            await (_db.update(_db.workFollowUps)..where(
                  (r) =>
                      r.accountKey.equals(_scope.account) &
                      r.personaKey.equals(_scope.persona) &
                      r.workId.equals(row.workId) &
                      r.actionId.equals(row.actionId) &
                      r.claimant.isNull(),
                ))
                .write(
                  WorkFollowUpsCompanion(
                    claimant: Value(_device),
                    claimedMicros: Value(now.microsecondsSinceEpoch),
                  ),
                );
        if (count != 1) continue;
        result.add(_action(row));
      }
      return List.unmodifiable(result);
    });
  }
}

WorkState currentWorkState(
  WorkRootRow root,
  WorkRevisionRow revision, {
  Iterable<WorkRevision> history = const [],
}) {
  if (root.accountKey != revision.accountKey ||
      root.personaKey != revision.personaKey ||
      root.workId != revision.workId ||
      root.revision != revision.revision) {
    throw StateError('Incorrect work revision');
  }
  final key = (
    scope: (account: root.accountKey, persona: root.personaKey),
    workId: root.workId,
  );
  final noticeId = root.noticeId;
  final received = root.receivedMicros;
  return WorkState(
    key,
    root.ownerId,
    root.recordVersion,
    decodeWorkRevision(revision),
    _utc(root.changedMicros),
    progress: WorkProgress.fromJson(
      jsonDecode(root.progressJson) as Map<String, dynamic>,
    ),
    history: history,
    notice: noticeId == null
        ? null
        : (id: noticeId, receivedAt: received == null ? null : _utc(received)),
  );
}
