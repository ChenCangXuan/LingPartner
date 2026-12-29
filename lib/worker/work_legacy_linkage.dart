/// 统一工作接管后，旧派工入口只办理统一授权服务确认过的事实。
library;

import 'package:drift/drift.dart';

import '../business/task_repository.dart';
import '../core/events/partner_domain_event_bus.dart';
import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/partner_data_layer.dart';
import 'models/workpad_proof_models.dart' show MissionReviewState;
import 'assignment_work_binding.dart'
    show AssignmentWorkBinding, AssignmentWorkIdentityPort;
import 'mission_board/linked_work_snapshot.dart';
import 'work_checklist.dart';
import 'work_evidence.dart';
import 'work_runtime.dart';

part 'work_legacy_linkage_binding.dart';

/// 旧派工入口的统一结果。`null` 始终表示该派工没有统一工作绑定，
/// 调用方继续走兼容路径。
/// [reviewWritten] 只在派工行验收态实际写回后为真；写回失败时调用方必须
/// 重试，不能把已完成的清单回执当成派工也已验收。
final class LegacyWorkGuardResult {
  const LegacyWorkGuardResult({
    required this.ok,
    required this.outcome,
    this.reason,
    this.message,
    this.linkedTaskUpdated = false,
    this.workChanged = false,
    this.linkedTaskId,
    this.reviewWritten = false,
  });

  final bool ok;
  final String outcome;
  final String? reason;
  final String? message;
  final bool linkedTaskUpdated;
  final bool workChanged;
  final String? linkedTaskId;
  final bool reviewWritten;
}

/// 连接旧派工动作和统一工作事实。绑定查询不信任业务行里的标题、摘要或
/// 报告自述；只有持久绑定、当前连接授权、工作身份和范围同时成立才接管。
final class LegacyWorkLinkage {
  LegacyWorkLinkage({
    required this.partnerDatabase,
    required this.taskDatabase,
    AssignmentWorkBinding? binding,
    Future<VerifiedWorkViewResolution> Function()? resolveView,
    VerifiedWorkView? Function()? currentGrant,
    DateTime Function()? clock,
    this.writeReviewState,
    this.beforeReviewWrite,
  }) : _binding = binding,
       _resolveView = resolveView,
       _currentGrant = currentGrant,
       _clock = clock ?? DateTime.now,
       assert(binding != null || resolveView != null || currentGrant != null);

  static LegacyWorkLinkage? forLayer(
    PartnerDataLayer layer, {
    AssignmentWorkIdentityPort? identity,
    AssignmentWorkBinding? binding,
    DateTime Function()? clock,
  }) {
    final effectiveClock = clock ?? DateTime.now;
    final effectiveBinding =
        binding ??
        (identity == null
            ? null
            : AssignmentWorkBinding(
                database: layer.partnerDatabase,
                identity: identity,
                current: () => identity.current() != null,
                clock: effectiveClock,
                taskDatabase: layer.taskDatabase,
              ));
    if (effectiveBinding == null) return null;
    return LegacyWorkLinkage(
      partnerDatabase: layer.partnerDatabase,
      taskDatabase: layer.taskDatabase,
      binding: effectiveBinding,
      clock: effectiveClock,
    );
  }

  /// 只读查询派工是否已有持久绑定，供入口在写入前选择幂等或兼容处置。
  Future<bool> isBound(String assignmentId) async {
    final id = assignmentId.trim();
    if (id.isEmpty) return false;
    final rows = await (partnerDatabase.select(
      partnerDatabase.assignmentWorkBindings,
    )..where((row) => row.assignmentId.equals(id))).get();
    return rows.isNotEmpty;
  }

  /// 只读核对当前授权与工作版本是否已经核齐，供终态回执的幂等重放使用。
  Future<LegacyWorkGuardResult?> inspectClosedIfBound({
    required String assignmentId,
    required String persona,
  }) async {
    final lookup = await _boundFor(
      assignmentId: assignmentId,
      persona: persona,
    );
    if (!lookup.hadBinding) return null;
    final bound = lookup.bound;
    if (bound == null) return lookup.denied!;
    final work = await _runtime(bound).read(bound.key);
    if (work == null) return _workMissing();
    if (work.stage == WorkStage.cancelled) return _workCancelled();
    if (work.key != bound.key ||
        work.stage != WorkStage.done ||
        work.current.parts.isEmpty ||
        !work.current.parts.keys.every(work.current.verified)) {
      return const LegacyWorkGuardResult(
        ok: false,
        outcome: 'not_approved',
        reason: 'work-changed',
        message: '统一工作当前版本尚未核齐或已经更换，未办理',
      );
    }
    final target = WorkChecklistTarget.tryParseRef(
      work.progress.completedLinks[work.current.rev],
    );
    return LegacyWorkGuardResult(
      ok: true,
      outcome: 'approved',
      message: '统一工作当前版本已经核齐',
      linkedTaskId: target == null ? null : '${target.taskId}',
    );
  }

  final PartnerDatabase partnerDatabase;
  final TaskDatabase taskDatabase;
  final AssignmentWorkBinding? _binding;
  final Future<VerifiedWorkViewResolution> Function()? _resolveView;
  final VerifiedWorkView? Function()? _currentGrant;
  final DateTime Function() _clock;

  /// Optional pre-write interruption point. The production write still uses
  /// the same conditional transaction after this asynchronous setup returns.
  final Future<void> Function()? beforeReviewWrite;
  final Future<bool> Function(String assignmentId)? writeReviewState;

  /// 用户确认验收或直接结项时，只有统一服务核齐本人有效要求才关闭。
  /// 返回 null 仅表示没有持久绑定，旧的无绑定工作继续原行为。
  Future<LegacyWorkGuardResult?> closeIfBound({
    required String assignmentId,
    required String persona,
    Future<LegacyWorkGuardResult?> Function()? requireEligible,
  }) async {
    final lookup = await _boundFor(
      assignmentId: assignmentId,
      persona: persona,
    );
    if (!lookup.hadBinding) return null;
    final bound = lookup.bound;
    if (bound == null) return lookup.denied!;
    final blocked = await _eligibilityFailure(requireEligible);
    if (blocked != null) return blocked;
    final confirmed = await _confirmClosure(
      bound: bound,
      assignmentId: assignmentId,
      requireEligible: requireEligible,
    );
    if (!confirmed.$1.ok || confirmed.$2 == null) return confirmed.$1;
    return _writeReviewState(
      bound: bound,
      assignmentId: assignmentId,
      revision: confirmed.$2!,
      confirmed: confirmed.$1,
      requireEligible: requireEligible,
    );
  }

  Future<(LegacyWorkGuardResult, int?)> _confirmClosure({
    required _BoundWork bound,
    required String assignmentId,
    Future<LegacyWorkGuardResult?> Function()? requireEligible,
  }) async {
    final blockedBefore = await _eligibilityFailure(requireEligible);
    if (blockedBefore != null) return (blockedBefore, null);
    final runtime = _runtime(bound);
    final before = await runtime.read(bound.key);
    if (before == null) return (_workMissing(), null);
    if (before.stage == WorkStage.cancelled) return (_workCancelled(), null);
    final blockedAfterRead = await _eligibilityFailure(requireEligible);
    if (blockedAfterRead != null) return (blockedAfterRead, null);
    var workChanged = false;
    var revision = before.current.rev;
    if (before.stage != WorkStage.done) {
      final closed = await runtime.intent(
        WorkCommand(
          bound.key,
          'legacy-close/${bound.key.scope.account}/'
              '${bound.key.scope.persona}/${bound.key.workId}/'
              '$revision/${before.version}',
          before.version,
          revision,
          'legacy:$assignmentId',
          const CloseWork(),
        ),
      );
      if (closed.status != MutationStatus.applied &&
          closed.status != MutationStatus.duplicate) {
        return (_closeFailure(closed), null);
      }
      final blockedAfterClose = await _eligibilityFailure(requireEligible);
      if (blockedAfterClose != null) return (blockedAfterClose, null);
      workChanged = closed.status == MutationStatus.applied;
    }
    final after = await runtime.read(bound.key);
    if (after == null) return (_workMissing(), null);
    final blockedBeforeLink = await _eligibilityFailure(requireEligible);
    if (blockedBeforeLink != null) return (blockedBeforeLink, null);
    final link = await _reconcileClosed(
      runtime,
      bound,
      revision,
      assignmentId: assignmentId,
    );
    final confirmed = LegacyWorkGuardResult(
      ok: true,
      outcome: 'approved',
      message: '已按统一工作核对结果办理',
      linkedTaskUpdated: link.updated,
      workChanged: workChanged,
      linkedTaskId: link.taskId,
      reviewWritten: true,
    );
    final blockedAfterLink = await _eligibilityFailure(requireEligible);
    if (blockedAfterLink != null) {
      return (_withConfirmedWork(confirmed, blockedAfterLink), revision);
    }
    return (confirmed, revision);
  }

  Future<LegacyWorkGuardResult> _writeReviewState({
    required _BoundWork bound,
    required String assignmentId,
    required int revision,
    required LegacyWorkGuardResult confirmed,
    Future<LegacyWorkGuardResult?> Function()? requireEligible,
  }) async {
    final before = beforeReviewWrite;
    if (before != null) await before();
    final blockedBeforeWrite = await _eligibilityFailure(requireEligible);
    if (blockedBeforeWrite != null) {
      return _withConfirmedWork(confirmed, blockedBeforeWrite);
    }
    final writer = writeReviewState;
    if (writer != null) {
      if (!await writer(assignmentId)) {
        return _rejectedWithWork(
          confirmed,
          'review-write-failed',
          'review-write-failed',
          '派工记录验收状态写入失败，请重试',
        );
      }
      return await _reviewBoundaryFailure(
            bound: bound,
            assignmentId: assignmentId,
            revision: revision,
            confirmed: confirmed,
            requireEligible: requireEligible,
          ) ??
          confirmed;
    }
    try {
      return await partnerDatabase.transaction(() async {
        final rejected = await _reviewBoundaryFailure(
          bound: bound,
          assignmentId: assignmentId,
          revision: revision,
          confirmed: confirmed,
          requireEligible: requireEligible,
        );
        if (rejected != null) return rejected;
        final changed =
            await (partnerDatabase.update(partnerDatabase.workerAssignments)
                  ..where(
                    (row) =>
                        row.id.equals(assignmentId) &
                        row.personaKey.equals(bound.key.scope.persona) &
                        row.kind.equals('remote') &
                        row.hostId.equals(bound.grant.source.device) &
                        row.originSessionId.equals(bound.binding.scope) &
                        row.archivedAt.isNull() &
                        row.sessionId.isNotValue(''),
                  ))
                .write(
                  WorkerAssignmentsCompanion(
                    reviewState: Value<String>(
                      MissionReviewState.approved.wireValue,
                    ),
                  ),
                );
        if (changed != 1) {
          return _rejectedWithWork(
            confirmed,
            'review-write-failed',
            'assignment-missing',
            '未找到对应的派工记录，未确认验收',
          );
        }
        final after = await _reviewBoundaryFailure(
          bound: bound,
          assignmentId: assignmentId,
          revision: revision,
          confirmed: confirmed,
          requireEligible: requireEligible,
        );
        if (after != null) throw _ReviewWriteRejected(after);
        return confirmed;
      });
    } on _ReviewWriteRejected catch (rejected) {
      return rejected.result;
    }
  }

  Future<LegacyWorkGuardResult?> _reviewBoundaryFailure({
    required _BoundWork bound,
    required String assignmentId,
    required int revision,
    required LegacyWorkGuardResult confirmed,
    Future<LegacyWorkGuardResult?> Function()? requireEligible,
  }) async {
    LegacyWorkGuardResult denied(String reason, String message) =>
        _rejectedWithWork(confirmed, 'denied', reason, message);
    final bindingRows = await (partnerDatabase.select(
      partnerDatabase.assignmentWorkBindings,
    )..where((row) => row.assignmentId.equals(assignmentId))).get();
    if (bindingRows.length > 1) {
      return denied('binding-conflict', '这份派工存在冲突的绑定记录，未办理');
    }
    if (bindingRows.isEmpty) {
      return denied('revoked', '这份统一工作的绑定已失效，未办理');
    }
    final binding = bindingRows.single;
    if (binding.revokedAtMicros != null) {
      return denied('revoked', '这份统一工作的授权已失效，未办理');
    }
    if (!_sameBinding(binding, bound.binding)) {
      return denied('binding-changed', '这份统一工作的绑定已变更，未办理');
    }
    final bindingPort = _binding;
    if (bindingPort != null && !bindingPort.current()) {
      return denied('authorization', '当前连接不能确认这份统一工作，未办理');
    }
    final grant = bound.grant;
    final checksCurrentGrant = _binding == null && _resolveView == null;
    final currentGrant = checksCurrentGrant ? _currentGrant?.call() : null;
    if (!(grant.stillAuthorized?.call() ?? true) ||
        (checksCurrentGrant &&
            _currentGrant != null &&
            (currentGrant == null ||
                currentGrant.scope != grant.scope ||
                currentGrant.source != grant.source))) {
      return denied('authorization', '当前连接不能确认这份统一工作，未办理');
    }
    if (grant.canRead?.call(bound.key) == false ||
        !grant.assignments.contains(assignmentId) ||
        !grant.labels.containsKey(bound.key)) {
      return denied('scope', '当前账户无法读取这份统一工作，未办理');
    }
    final assignment = await (partnerDatabase.select(
      partnerDatabase.workerAssignments,
    )..where((row) => row.id.equals(assignmentId))).getSingleOrNull();
    if (!_assignmentTargetMatches(assignment, binding)) {
      return denied('scope', '派工目标身份已变化，未办理');
    }
    final work = await _runtime(bound).read(bound.key);
    if (work == null) {
      return _rejectedWithWork(
        confirmed,
        'work_missing',
        'missing',
        '未找到对应的统一工作记录',
      );
    }
    if (work.stage == WorkStage.cancelled) {
      return _rejectedWithWork(
        confirmed,
        'work_cancelled',
        'cancelled',
        '这件工作已经取消',
      );
    }
    if (work.key != bound.key ||
        work.stage != WorkStage.done ||
        work.current.rev != revision ||
        work.current.parts.isEmpty ||
        !work.current.parts.keys.every(work.current.verified)) {
      return _rejectedWithWork(
        confirmed,
        'not_approved',
        'work-changed',
        '统一工作当前版本尚未核齐或已经更换，未办理',
      );
    }
    final blocked = await _eligibilityFailure(requireEligible);
    if (blocked != null) return _withConfirmedWork(confirmed, blocked);
    return null;
  }

  Future<LegacyWorkGuardResult?> _eligibilityFailure(
    Future<LegacyWorkGuardResult?> Function()? requireEligible,
  ) async {
    if (requireEligible == null) return null;
    final result = await requireEligible();
    return result == null || result.ok ? null : result;
  }

  static LegacyWorkGuardResult _withConfirmedWork(
    LegacyWorkGuardResult confirmed,
    LegacyWorkGuardResult rejected,
  ) => LegacyWorkGuardResult(
    ok: false,
    outcome: rejected.outcome,
    reason: rejected.reason,
    message: rejected.message,
    linkedTaskUpdated: confirmed.linkedTaskUpdated,
    workChanged: confirmed.workChanged,
    linkedTaskId: confirmed.linkedTaskId ?? rejected.linkedTaskId,
  );

  /// 报告只提供清单候选，绝不拿摘要或模型声称的完成来关闭统一工作。
  /// 仅补办已经确认关闭的原要求版本，以及该版已经存在的清单回执。
  Future<LegacyWorkGuardResult?> completeLinkedTaskIfBound({
    required String assignmentId,
    required String taskId,
    required String persona,
    DateTime? at,
  }) async {
    final lookup = await _boundFor(
      assignmentId: assignmentId,
      persona: persona,
    );
    if (!lookup.hadBinding) return null;
    final bound = lookup.bound;
    if (bound == null) return lookup.denied!;
    final expectedTask = int.tryParse(taskId.trim());
    if (expectedTask == null || expectedTask <= 0) {
      return const LegacyWorkGuardResult(
        ok: false,
        outcome: 'wrong_link',
        reason: 'invalid-task',
      );
    }
    final runtime = _runtime(bound);
    final work = await runtime.read(bound.key);
    if (work == null) {
      return const LegacyWorkGuardResult(
        ok: false,
        outcome: 'work_missing',
        reason: 'missing',
      );
    }
    final pending =
        work.progress.pendingLinks.entries
            .map(
              (entry) => (
                revision: entry.key,
                target: WorkChecklistTarget.tryParseRef(entry.value),
              ),
            )
            .where(
              (entry) =>
                  entry.target != null &&
                  entry.target!.taskId == expectedTask &&
                  _wasClosed(work, entry.revision),
            )
            .toList()
          ..sort((left, right) => right.revision.compareTo(left.revision));
    for (final entry in pending) {
      final mutation = await runtime.reconcile(
        bound.key,
        entry.revision,
        entry.target!,
      );
      if (mutation.status == MutationStatus.applied) {
        _emitLinkedTask(assignmentId, entry.target!, at ?? _clock());
        return LegacyWorkGuardResult(
          ok: true,
          outcome: 'checked',
          linkedTaskUpdated: true,
          linkedTaskId: '${entry.target!.taskId}',
        );
      }
      if (mutation.status == MutationStatus.duplicate) {
        return LegacyWorkGuardResult(
          ok: true,
          outcome: 'already_checked',
          reason: mutation.reason ?? 'checked',
          linkedTaskId: '${entry.target!.taskId}',
        );
      }
      return LegacyWorkGuardResult(
        ok: false,
        outcome: 'not_checked',
        reason: mutation.reason ?? mutation.status.name,
        message: _linkMessage(mutation),
        linkedTaskId: '${entry.target!.taskId}',
      );
    }
    final completed = work.progress.completedLinks.entries.where((entry) {
      final target = WorkChecklistTarget.tryParseRef(entry.value);
      return target != null &&
          target.taskId == expectedTask &&
          _wasClosed(work, entry.key);
    });
    if (completed.isNotEmpty) {
      return LegacyWorkGuardResult(
        ok: true,
        outcome: 'already_checked',
        reason: 'checked',
        linkedTaskId: '$expectedTask',
      );
    }
    return LegacyWorkGuardResult(
      ok: false,
      outcome: 'work_not_closed',
      reason: 'not_done',
      message: '统一工作还没有核齐成果，旧报告不能勾销清单',
      linkedTaskId: '$expectedTask',
    );
  }

  Future<({bool updated, String? taskId, String? reason})> _reconcileClosed(
    WorkRuntime runtime,
    _BoundWork bound,
    int revision, {
    required String assignmentId,
  }) async {
    final work = await runtime.read(bound.key);
    if (work == null) return (updated: false, taskId: null, reason: 'missing');
    final raw = work.progress.pendingLinks[revision];
    if (raw == null) {
      final done = work.progress.completedLinks[revision];
      final target = WorkChecklistTarget.tryParseRef(done);
      return (
        updated: false,
        taskId: target == null ? null : '${target.taskId}',
        reason: done == null ? 'no-link' : 'checked',
      );
    }
    final target = WorkChecklistTarget.tryParseRef(raw);
    if (target == null) {
      return (updated: false, taskId: null, reason: 'wrong_link');
    }
    final mutation = await runtime.reconcile(bound.key, revision, target);
    if (mutation.status == MutationStatus.applied) {
      _emitLinkedTask(assignmentId, target, _clock());
      return (updated: true, taskId: '${target.taskId}', reason: null);
    }
    return (
      updated: false,
      taskId: '${target.taskId}',
      reason: mutation.reason ?? mutation.status.name,
    );
  }

  void _emitLinkedTask(
    String assignmentId,
    WorkChecklistTarget target,
    DateTime at,
  ) {
    PartnerDomainEventBus.shared.emit(
      LinkedTaskApprovedEvent(
        taskId: '${target.taskId}',
        assignmentId: assignmentId,
        occurredAt: at,
      ),
    );
  }

  static bool _wasClosed(WorkState work, int revision) {
    if (revision == work.current.rev) return work.stage == WorkStage.done;
    return work.progress.pastNotices.containsKey(revision);
  }

  static LegacyWorkGuardResult _closeFailure(Mutation mutation) {
    final reason = mutation.reason;
    final String message;
    if (reason == 'incomplete') {
      message = '统一工作还有必交成果未核，暂时不能结项';
    } else if (reason == 'decision') {
      message = '统一工作还有需要本人处理的问题';
    } else if (reason == 'unknown') {
      message = '仍有未核动作，暂时不能结项';
    } else if (reason == 'blocked') {
      message = '统一工作当前受阻，暂时不能结项';
    } else if (reason == 'frozen') {
      message = '统一工作已经暂停或停止，不能在这里结项';
    } else if (mutation.status == MutationStatus.stale) {
      message = '统一工作已有新版本，请查看最新要求';
    } else {
      message = '统一工作当前无法结项';
    }
    return LegacyWorkGuardResult(
      ok: false,
      outcome: mutation.status == MutationStatus.stale
          ? 'stale_work'
          : 'not_approved',
      reason: reason ?? mutation.status.name,
      message: message,
    );
  }

  static String _linkMessage(Mutation mutation) =>
      mutation.reason == 'instance-changed'
      ? '关联清单已经改期或换了实例，未按旧版本勾选'
      : '关联清单当前未满足办理条件';

  static Object _bindingSignature(AssignmentWorkBindingRow row) => (
    row.accountKey,
    row.personaKey,
    row.workId,
    row.provider,
    row.sourceAccount,
    row.device,
    row.service,
    row.scope,
    row.messageId,
    row.messageDigest,
    row.assignmentId,
    row.requestId,
    row.authorityDigest,
    row.createdAtMicros,
    row.revokedAtMicros,
  );

  static bool _sameBinding(
    AssignmentWorkBindingRow left,
    AssignmentWorkBindingRow right,
  ) => _bindingSignature(left) == _bindingSignature(right);

  static bool _assignmentTargetMatches(
    WorkerAssignmentRow? assignment,
    AssignmentWorkBindingRow binding,
  ) =>
      assignment != null &&
      assignment.id == binding.assignmentId &&
      assignment.personaKey == binding.personaKey &&
      assignment.kind == 'remote' &&
      assignment.hostId == binding.device &&
      assignment.originSessionId == binding.scope &&
      assignment.sessionId.trim().isNotEmpty &&
      assignment.archivedAt == null;

  static LegacyWorkGuardResult _workMissing() => const LegacyWorkGuardResult(
    ok: false,
    outcome: 'work_missing',
    reason: 'missing',
    message: '未找到对应的统一工作记录',
  );

  static LegacyWorkGuardResult _workCancelled() => const LegacyWorkGuardResult(
    ok: false,
    outcome: 'work_cancelled',
    reason: 'cancelled',
    message: '这件工作已经取消',
  );

  static LegacyWorkGuardResult _rejectedWithWork(
    LegacyWorkGuardResult confirmed,
    String outcome,
    String reason,
    String message,
  ) => LegacyWorkGuardResult(
    ok: false,
    outcome: outcome,
    reason: reason,
    message: message,
    linkedTaskUpdated: confirmed.linkedTaskUpdated,
    workChanged: confirmed.workChanged,
    linkedTaskId: confirmed.linkedTaskId,
  );
}

final class _ReviewWriteRejected implements Exception {
  const _ReviewWriteRejected(this.result);
  final LegacyWorkGuardResult result;
}

/// 仅用于没有统一工作绑定的旧行，保留原入口的兼容写入语义。
Future<bool> completeLegacyUnboundLinkedTask(
  TaskDatabase taskDb,
  String taskId, {
  required String sourceId,
  DateTime? at,
}) async {
  final int? numericId = int.tryParse(taskId.trim());
  if (numericId == null) return false;
  final DateTime now = at ?? DateTime.now();
  final TaskRow? existing = await (taskDb.select(
    taskDb.tasks,
  )..where((t) => t.id.equals(numericId))).getSingleOrNull();
  if (existing == null || existing.deletedAt != null) return false;
  if (existing.status != 'completed') {
    await (taskDb.update(
      taskDb.tasks,
    )..where((t) => t.id.equals(numericId))).write(
      TasksCompanion(
        status: const Value<String>('completed'),
        completedAt: Value<DateTime?>(now),
        updatedAt: Value<DateTime>(now),
      ),
    );
  }
  PartnerDomainEventBus.shared.emit(
    LinkedTaskApprovedEvent(
      taskId: '$numericId',
      assignmentId: sourceId,
      occurredAt: now,
    ),
  );
  return true;
}
