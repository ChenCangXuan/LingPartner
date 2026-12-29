import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;

import '../business/task_repository.dart';
import '../core/work/work_account_scope.dart';
import '../core/work/work_policy.dart' show followUps;
import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/db/work_ownership_store.dart';
import '../data/db/work_coordination_store.dart';
import '../data/db/work_index.dart';
import '../data/db/work_links.dart';
import '../data/db/work_store.dart';
import 'delivery_gate.dart';
import 'work_checklist.dart';
import 'work_coordination_models.dart';
import 'work_evidence.dart';
import 'work_importer.dart';
import 'work_original_store.dart';
import 'work_query.dart';
import 'work_service.dart';

export 'work_coordination_models.dart';
export 'work_coordination_planning.dart' show planCoordination;
export 'work_coordination_proof.dart'
    show DurableCoordinationSource, UnprovenCoordinationSource;

part 'work_follow_up.dart';
part 'work_ownership.dart';
part 'work_coordination.dart';
part 'work_coordination_discussion.dart';
part 'work_coordination_dispatch.dart';
part 'work_coordination_snapshot.dart';

/// One immutable, revocable access grant. Reconnects get a new runtime.
/// A display grant contains no actor, material reader or task mutation port.
final class WorkRuntime {
  WorkRuntime.reader(
    this._db,
    this.scope,
    this._current,
    this._labels, {
    this._clock,
  }) : _writer = null,
       provenLink = null;

  WorkRuntime.authority(
    this._db,
    this.scope,
    this._current,
    this._labels, {
    required String localDevice,
    required DateTime Function() clock,
    required WorkAuthority authority,
    this.provenLink,
  }) : _clock = clock,
       _writer = _Writer(
         PartnerWorkStore(_db, scope, localDevice),
         clock,
         authority,
       );

  final PartnerDatabase _db;
  final WorkScope scope;
  final bool Function() _current;
  final WorkLabels? Function(WorkKey) _labels;
  final DateTime Function()? _clock;
  final _Writer? _writer;

  /// The link proven for this grant, when one was proven.
  ///
  /// The roster keeps its own released storage key, so ownership writes and
  /// retirement checks must look there, and only for a work scope the link
  /// actually covers. A grant without a proven link never resolves a lead.
  final ProvenAccountLink? provenLink;

  WorkQuery get query => WorkQuery(
    WorkIndex(_db, scope),
    () => _current() ? scope : null,
    _labels,
    clock: _clock,
  );

  bool _allows(WorkKey key) =>
      key.scope == scope &&
      _current() &&
      _writer?.authority.authorizes(key) == true;

  static const _denied = Mutation(MutationStatus.denied, 0, reason: 'scope');

  Future<WorkState?> read(WorkKey key) async {
    if (!_allows(key) || _labels(key) == null) return null;
    final row = await _writer!.store.read(key);
    return _allows(key) && _labels(key) != null ? row : null;
  }

  // Recheck after asynchronous DB writes, before committing. Do not hold this
  // transaction open during original inspection or the task database write.
  Future<Mutation> _write(
    WorkKey key,
    Future<Mutation> Function(_Writer) mutate, {
    bool Function()? permitted,
  }) async {
    bool allowed() => _allows(key) && (permitted?.call() ?? true);
    if (!allowed()) return _denied;
    try {
      return await _db.transaction(() async {
        if (!allowed()) return _denied;
        final result = await mutate(_writer!);
        if (!allowed()) throw const _Revoked();
        return result;
      });
    } on _Revoked {
      return _denied;
    }
  }

  /// Never accept a producer's assertion as a verification or a task receipt.
  Future<Mutation> intent(WorkCommand command) =>
      _write(command.key, (writer) async {
        final change = command.change;
        if (change is Check ||
            change is Present ||
            change is ConfirmNotice ||
            change is WorkSignal && !change.ownerIntent ||
            change is SetRequirements && change.initial != null) {
          return _denied;
        }
        final actor = Actor(scope, writer.authority.owner, WorkRole.owner);
        if (change is CloseWork) return writer.gate.close(actor, command);
        return writer.service.apply(actor, command);
      });

  Future<Mutation> present(String id, int baseVersion, ArtifactRef ref) =>
      _write(
        ref.work,
        (writer) => writer.gate.present(
          Actor(scope, writer.authority.producer, WorkRole.producer),
          id,
          baseVersion,
          ref,
        ),
      );

  // Reconstruct the exact command submitted by DeliveryGate, including its
  // evidence. A newer requirement or replacement cannot erase an old receipt.
  String? _checkFingerprint(
    WorkState? row,
    Actor verifier,
    String producer,
    String id,
    int baseVersion,
    ArtifactRef ref,
  ) {
    if (row == null || ref.rev < 1 || ref.rev > row.current.rev) return null;
    final revision = row.current.rev == ref.rev
        ? row.current
        : row.history[ref.rev - 1];
    final candidates = [
      (revision.materials[ref.part], revision.checks[ref.part]),
      for (final old in revision.superseded)
        if (old.partId == ref.part) (old.material, old.check),
    ];
    for (final (material, check) in candidates) {
      if (material == null ||
          check == null ||
          material.id != ref.material ||
          material.version != ref.version ||
          material.producer != producer ||
          material.evidenceRef != ref.originalRef ||
          check.checkedBy != verifier.id ||
          check.materialId != ref.material ||
          check.version != ref.version) {
        continue;
      }
      return LocalWorkService.fingerprint(
        verifier,
        WorkCommand(
          ref.work,
          id,
          baseVersion,
          ref.rev,
          ref.originalRef,
          Check(
            ref.part,
            ref.material,
            ref.version,
            check.evidenceRef,
            check.passed,
            originalRef: ref.originalRef,
            producer: producer,
          ),
        ),
      );
    }
    return null;
  }

  Future<Mutation> verify(String id, int baseVersion, ArtifactRef ref) async {
    if (!_allows(ref.work)) return _denied;
    final writer = _writer!;
    final trusted = writer.authority;
    final verifier = Actor(scope, trusted.verifier, WorkRole.verifier);
    final (row, prior) = await _db.transaction(() async {
      final state = await writer.store.read(ref.work);
      final digest = _checkFingerprint(
        state,
        verifier,
        trusted.producer,
        id,
        baseVersion,
        ref,
      );
      return (state, await writer.store.replay(ref.work, id, digest));
    });
    if (!_allows(ref.work)) return _denied;
    if (prior != null) return prior;
    final material = row?.current.materials[ref.part];
    if (row == null ||
        row.current.rev != ref.rev ||
        row.version != baseVersion ||
        material == null ||
        material.id != ref.material ||
        material.version != ref.version ||
        material.evidenceRef != ref.originalRef ||
        material.producer != trusted.producer) {
      return const Mutation(
        MutationStatus.stale,
        0,
        reason: 'material-version',
      );
    }
    if (row.progress.frozen ||
        row.stage != WorkStage.open ||
        row.current.checks.containsKey(ref.part) ||
        id.trim().isEmpty) {
      return const Mutation(MutationStatus.denied, 0, reason: 'inactive-check');
    }
    final original = await trusted.readOriginal(ref);
    if (!_allows(ref.work)) return _denied;
    if (original == null || !original.readable) {
      return const Mutation(MutationStatus.unknown, 0, reason: 'unreadable');
    }
    if (!ref.matches(original.ref)) {
      return const Mutation(
        MutationStatus.stale,
        0,
        reason: 'material-version',
      );
    }
    // 私有原件必须具有完整、可复核的内容快照。引用型端口没有原件文件，
    // 由已授权的读取器核实引用，不能据此替私有存储省略身份检查。
    final requireSnapshot =
        trusted._originals != null || original.hasSnapshotFields;
    if (requireSnapshot && !original.hasValidSnapshot) {
      return const Mutation(MutationStatus.unknown, 0, reason: 'unreadable');
    }
    final hasTrustedSource = [
      trusted.source.provider,
      trusted.source.account,
      trusted.source.device,
      trusted.source.service,
    ].every((value) => value.trim().isNotEmpty);
    if (trusted.owner.trim().isEmpty ||
        trusted.producer.trim().isEmpty ||
        trusted.verifier.trim().isEmpty ||
        !hasTrustedSource ||
        original.owner != trusted.owner ||
        original.source != trusted.source ||
        original.producer != trusted.producer ||
        original.producer == trusted.verifier) {
      return _denied;
    }
    final verdict = await trusted.inspect(original);
    if (!_allows(ref.work)) return _denied;
    if (verdict != null && requireSnapshot) {
      final confirmed = await trusted.readOriginal(ref);
      if (!_allows(ref.work) ||
          confirmed == null ||
          !confirmed.readable ||
          !confirmed.hasValidSnapshot ||
          confirmed.bindingKey != original.bindingKey) {
        return _denied;
      }
    }
    return _write(
      ref.work,
      (writer) => writer.gate.verify(
        verifier,
        id,
        baseVersion,
        ref,
        read: (_) async => original,
        check: (_) async => verdict,
      ),
    );
  }

  Future<int> importAssignments(Map<String, WorkKey> resolved) async {
    final authority = _writer?.authority;
    if (authority == null || !_current() || resolved.isEmpty) return 0;
    final bindings = Map<String, WorkKey>.unmodifiable(resolved);
    bool allowed() => bindings.entries.every(
      (e) => _allows(e.value) && authority.boundAssignment(e.key, e.value),
    );
    if (!allowed()) return 0;
    try {
      return await _db.transaction(() async {
        for (final key in bindings.values.toSet()) {
          if (await _writer!.store.read(key) == null) return 0;
        }
        if (!allowed()) return 0;
        final imported =
            await WorkImporter(WorkLinks(_db, scope), authority.source).attach(
              authority.source,
              bindings,
              assignments: await _db.select(_db.workerAssignments).get(),
              mirrors: await _db.select(_db.hostSessionMirror).get(),
              verifiedHandoffs: authority.handoffs,
            );
        if (!allowed()) throw const _Revoked();
        return imported;
      });
    } on _Revoked {
      return 0;
    }
  }

  Future<Mutation> reconcile(
    WorkKey key,
    int rev,
    WorkChecklistTarget target,
  ) async {
    if (!_allows(key)) return _denied;
    final writer = _writer!;
    final tasks = writer.authority.tasks;
    if (tasks == null) return _denied;
    bool allowed() =>
        _allows(key) && writer.authority.taskAllowed(key, rev, target);
    final result = await WorkChecklist(
      tasks,
      writer.service,
      writer.store.read,
      (k, revision, requested) =>
          k == key &&
          revision == rev &&
          requested.ref == target.ref &&
          allowed(),
      commitReceipt: (actor, command) => _write(
        key,
        (writer) => writer.service.apply(actor, command),
        permitted: () => writer.authority.taskAllowed(key, rev, target),
      ),
    ).reconcile(key, rev, target);
    return allowed() ? result : _denied;
  }
}

final class _Revoked implements Exception {
  const _Revoked();
}

final class _Writer {
  _Writer(this.store, DateTime Function() clock, this.authority)
    : clock = clock,
      service = LocalWorkService(store, clock);
  final PartnerWorkStore store;
  final DateTime Function() clock;
  final LocalWorkService service;
  final WorkAuthority authority;
  late final gate = DeliveryGate(service);
}

/// Constructed only by the authenticated worker adapter, never from message data.
final class WorkAuthority {
  WorkAuthority({
    required this.owner,
    required this.producer,
    required this.verifier,
    required this.source,
    required this.allows,
    required this.boundAssignment,
    required this.readOriginal,
    required this.inspect,
    required this.taskAllowed,
    this.tasks,
    Set<(String, String)> handoffs = const {},
  }) : _originals = null,
       handoffs = Set.unmodifiable(handoffs);

  /// Production constructor: the authenticated adapter binds one verified
  /// original store instead of supplying two unrelated callbacks.
  WorkAuthority.withOriginals({
    required this.owner,
    required this.producer,
    required this.verifier,
    required this.source,
    required this.boundAssignment,
    required WorkOriginalStore originals,
    required this.taskAllowed,
    this.tasks,
    Set<(String, String)> handoffs = const {},
  }) : allows = _neverAllowed,
       readOriginal = originals.readOriginal,
       inspect = originals.inspect,
       _originals = originals,
       handoffs = Set.unmodifiable(handoffs);
  final String owner, producer, verifier;
  final SourceKey source;
  final bool Function(WorkKey) allows;
  final bool Function(String, WorkKey) boundAssignment;
  final ReadOriginal readOriginal;
  final InspectOriginal inspect;
  final bool Function(WorkKey, int, WorkChecklistTarget) taskAllowed;
  final TaskRepository? tasks;
  final Set<(String, String)> handoffs;
  final WorkOriginalStore? _originals;

  bool authorizes(WorkKey work) => _originals?.authorizes(work) ?? allows(work);
}

bool _neverAllowed(WorkKey _) => false;
