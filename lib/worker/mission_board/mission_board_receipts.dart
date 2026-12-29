part of 'mission_board_actions.dart';

/// 将实际处理结果折叠为三端统一回执，不把过期回包报成成功。
extension _MissionBoardReceipts on MissionBoardActions {
  Future<LegacyWorkGuardResult?> _closeBound(
    RootMissionItem item, {
    Future<LegacyWorkGuardResult?> Function()? requireEligible,
  }) async {
    return legacyWorkLinkage?.closeIfBound(
      assignmentId: item.assignmentId ?? '',
      persona: activePersonaKey(),
      requireEligible: requireEligible,
    );
  }

  MissionActionResult _guardOutcome(
    LegacyWorkGuardResult guarded, {
    required bool completed,
  }) {
    return MissionActionResult(
      ok: guarded.ok,
      outcome: guarded.ok
          ? (completed ? 'completed' : 'approved')
          : guarded.outcome,
      message: guarded.message,
      linkedTaskUpdated: guarded.linkedTaskUpdated,
    );
  }

  Future<bool> _isBoundAssignment(String? assignmentId) async {
    final id = assignmentId?.trim() ?? '';
    if (id.isEmpty) return false;
    return await legacyWorkLinkage?.isBound(id) ?? false;
  }

  Future<MissionActionResult?> _existingAckDisposition(
    RootMissionItem item, {
    required MissionAckAction action,
    required bool bound,
  }) async {
    await _acks.hydrate();
    final MissionAck? previous = _acks.latestAckOf(_ackRootKeyOf(item));
    if (previous == null) return null;
    if (previous.uptoReportSeq > item.latestReportSeq) {
      return const MissionActionResult(
        ok: false,
        outcome: 'stale_mission',
        message: '这条汇报已更新或已被处理，请查看最新状态',
      );
    }
    if (previous.uptoReportSeq < item.latestReportSeq) return null;
    final bool terminalAck =
        previous.isFinalReview || previous.action == MissionAckAction.complete;
    if (!terminalAck) return null;
    final String previousOwner = previous.assignmentId?.trim() ?? '';
    final String itemOwner = item.assignmentId?.trim() ?? '';
    if (previousOwner != itemOwner) {
      return const MissionActionResult(
        ok: false,
        outcome: 'stale_mission',
        message: '这条事项已有新的处置记录，请查看最新状态',
      );
    }
    if (action == MissionAckAction.approve) {
      if (!bound && previous.isFinalReview) {
        return const MissionActionResult(
          ok: false,
          outcome: 'stale_mission',
          message: '这条汇报已更新或已被处理，请查看最新状态',
        );
      }
      if (bound) {
        final LegacyWorkGuardResult? current = await legacyWorkLinkage
            ?.inspectClosedIfBound(
              assignmentId: item.assignmentId ?? '',
              persona: activePersonaKey(),
            );
        if (current == null) {
          return const MissionActionResult(
            ok: false,
            outcome: 'stale_mission',
            message: '绑定状态已经变化，请查看最新状态',
          );
        }
        if (!current.ok) return _guardOutcome(current, completed: false);
        if (previous.action == MissionAckAction.complete) {
          return const MissionActionResult(
            ok: true,
            outcome: 'completed',
            message: '这条事项已经完成结项',
          );
        }
        return const MissionActionResult(
          ok: true,
          outcome: 'approved',
          message: '这条成果已经确认完成',
        );
      }
    }
    if (action == MissionAckAction.complete) {
      if (bound) {
        final LegacyWorkGuardResult? current = await legacyWorkLinkage
            ?.inspectClosedIfBound(
              assignmentId: item.assignmentId ?? '',
              persona: activePersonaKey(),
            );
        if (current == null) {
          return const MissionActionResult(
            ok: false,
            outcome: 'stale_mission',
            message: '绑定状态已经变化，请查看最新状态',
          );
        }
        if (!current.ok) return _guardOutcome(current, completed: true);
        if (previous.isFinalReview) {
          return const MissionActionResult(
            ok: true,
            outcome: 'approved',
            message: '这条成果已经验收，未再次变更任务状态',
          );
        }
      }
      return const MissionActionResult(
        ok: true,
        outcome: 'completed',
        message: '这条事项已经完成结项',
      );
    }
    return null;
  }

  Future<LegacyWorkGuardResult?> _requireManualCompletionProof(
    String assignmentId, {
    RootMissionItem? item,
  }) async {
    final WorkerAssignmentStore? store = assignmentStore;
    if (store == null) {
      return const LegacyWorkGuardResult(
        ok: false,
        outcome: 'pending_review',
        reason: 'unverified-state',
        message: '暂时无法核对任务状态，未标记完成',
      );
    }
    final WorkerAssignmentRow? row = await store.findById(assignmentId);
    if (row == null) {
      return const LegacyWorkGuardResult(
        ok: false,
        outcome: 'not-found',
        reason: 'assignment-missing',
        message: '未找到对应任务记录，未标记完成',
      );
    }
    final List<WorkerAskRow> openAsks = await store.openAsks(assignmentId);
    final Set<String> targetSessions = <String>{
      row.sessionId.trim(),
      item?.rootSessionId?.trim() ?? '',
      item?.canonicalTargetSessionId?.trim() ?? '',
    }..remove('');
    final List<HostAskEntry> pendingHostAsks =
        pendingAsksProvider?.call() ?? const <HostAskEntry>[];
    final bool hasPendingHostAsk =
        (item?.hasPendingAsk ?? false) ||
        (item?.childPendingAskCount ?? 0) > 0 ||
        pendingHostAsks.any(
          (ask) =>
              ask.isPending &&
              targetSessions.contains(ask.request.sessionId.trim()),
        );
    if (openAsks.isNotEmpty || hasPendingHostAsk) {
      return const LegacyWorkGuardResult(
        ok: false,
        outcome: 'pending_review',
        reason: 'pending-asks',
        message: '仍有未处理的审批或提问，未标记完成',
      );
    }
    final HostSessionMirrorRow? mirror = await mirrorStore?.mirrorOf(
      row.sessionId,
    );
    if (row.activity == 'working' ||
        row.stopState == 'running' ||
        row.stopState == 'requested' ||
        mirror?.activity == 'working') {
      return const LegacyWorkGuardResult(
        ok: false,
        outcome: 'pending_review',
        reason: 'still-running',
        message: '任务仍在运行或停止结果尚未确认，未标记完成',
      );
    }
    final ReportState? latest = ReportState.tryParse(
      row.latestReportState ?? '',
    );
    if (row.activity != 'idle' ||
        row.stopState != 'stopped' ||
        latest != ReportState.completed) {
      return const LegacyWorkGuardResult(
        ok: false,
        outcome: 'pending_review',
        reason: 'unverified-completion',
        message: '还不能确认任务已经完成，未标记完成',
      );
    }
    return null;
  }

  Future<bool> _maybeCompleteLinkedTask(
    RootMissionItem item, {
    required String sourceId,
    DateTime? at,
  }) async {
    final String? linked = item.linkedTaskId?.trim();
    if (linked == null || linked.isEmpty || taskDb == null) return false;
    final guarded = await legacyWorkLinkage?.completeLinkedTaskIfBound(
      assignmentId: sourceId,
      taskId: linked,
      persona: activePersonaKey(),
      at: at,
    );
    if (guarded != null) return guarded.linkedTaskUpdated;
    return completeLinkedTask(taskDb!, linked, sourceId: sourceId, at: at);
  }

  String _ackRootKeyOf(RootMissionItem item, {String? resolvedRootId}) {
    final String? r = resolvedRootId?.trim();
    if (r != null && r.isNotEmpty) return r;
    final String? root = item.rootSessionId?.trim();
    if (root != null && root.isNotEmpty) return root;
    return item.id;
  }

  Future<MissionActionResult> _applyAckAction(
    RootMissionItem item, {
    required MissionAckAction action,
    required String outcome,
    required String receiptSummary,
    String? resolvedRootId,
    Map<String, Object?>? extraMeta,
    bool linkedTaskUpdated = false,
    String? message,
  }) async {
    final ack = await _acks.applyAck(
      MissionAck(
        rootSessionId: _ackRootKeyOf(item, resolvedRootId: resolvedRootId),
        uptoReportSeq: item.latestReportSeq,
        action: action,
        origin: MissionAckOrigin.cockpit,
        at: clock(),
        assignmentId: item.assignmentId,
        missionTitle: item.title,
        receiptSummary: receiptSummary,
        anchor: item.toContextAnchor(),
        extraMeta: extraMeta,
      ),
      receiptWriterOverride: recordActionReceipt,
    );
    if (!ack.applied &&
        (action == MissionAckAction.dismissError ||
            action == MissionAckAction.approve)) {
      return const MissionActionResult(
        ok: false,
        outcome: 'ack_not_applied',
        message: '这条汇报已更新或已被处理，请查看最新状态',
      );
    }
    return MissionActionResult(
      ok: true,
      outcome: outcome,
      message: message,
      linkedTaskUpdated: linkedTaskUpdated,
    );
  }
}
