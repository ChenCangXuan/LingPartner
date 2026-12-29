part of 'mission_board_actions.dart';

/// 绑定统一工作时的验收与结项实现：先由统一授权服务核齐，再落看板回执。
extension _MissionBoardBoundReview on MissionBoardActions {
  /// 确认验收通过：置 `approved`、若绑定 `linkedTaskId` 联动勾销清单任务、并写零 Token 回执。
  Future<MissionActionResult> _approveMission(RootMissionItem item) async {
    if (item.isFailed) {
      return const MissionActionResult(
        ok: false,
        outcome: 'failed_mission',
        message: '出错任务只能重试或忽略，不能确认完成',
      );
    }
    final bool bound = await _isBoundAssignment(item.assignmentId);
    final MissionActionResult? existing = await _existingAckDisposition(
      item,
      action: MissionAckAction.approve,
      bound: bound,
    );
    if (existing != null) return existing;
    if (bound) {
      final LegacyWorkGuardResult? guarded = await _closeBound(item);
      if (guarded != null) {
        final MissionActionResult guardResult = _guardOutcome(
          guarded,
          completed: false,
        );
        if (!guardResult.ok) return guardResult;
        return _applyAckAction(
          item,
          action: MissionAckAction.approve,
          outcome: 'approved',
          receiptSummary: '我在看板上确认完成了「${item.title}」',
          linkedTaskUpdated: guarded.linkedTaskUpdated,
          extraMeta: <String, Object?>{
            'missionAction': 'approve',
            'missionId': item.id,
            if (item.linkedTaskId != null) 'linkedTaskId': item.linkedTaskId,
            'linkedTaskUpdated': guarded.linkedTaskUpdated,
          },
        );
      }
    }
    bool linkedTaskUpdated = false;
    final String? assignmentId = item.assignmentId;
    final String? rootSessionId = item.rootSessionId;

    if (assignmentId != null && assignmentId.isNotEmpty) {
      final AssignmentPort? port = resolveAssignmentPort?.call();
      if (port != null) {
        final Map<String, Object?> res = await port.reviewAssignment(
          assignmentId: assignmentId,
          decision: 'approve',
        );
        final String outcome = (res['outcome'] as String?) ?? '';
        if (outcome != 'approved') {
          return MissionActionResult(
            ok: false,
            outcome: outcome.isEmpty ? 'approve_failed' : outcome,
            message: res['message'] as String?,
          );
        }
        linkedTaskUpdated = res['linkedTaskUpdated'] == true;
      } else if (assignmentStore != null) {
        final bool updated = await assignmentStore!.setReviewState(
          assignmentId,
          MissionReviewState.approved,
        );
        if (!updated) {
          return const MissionActionResult(
            ok: false,
            outcome: 'not-found',
            message: '未找到对应任务记录',
          );
        }
        linkedTaskUpdated = await _maybeCompleteLinkedTask(
          item,
          sourceId: assignmentId,
          at: clock(),
        );
      } else {
        return const MissionActionResult(
          ok: false,
          outcome: 'unavailable',
          message: '当前无法更新任务，请稍后重试',
        );
      }
    } else if (rootSessionId != null &&
        rootSessionId.isNotEmpty &&
        mirrorStore != null) {
      final updated = await mirrorStore!.setReportReviewState(
        rootSessionId,
        MissionReviewState.approved,
        personaKey: activePersonaKey(),
      );
      if (!updated) {
        return const MissionActionResult(
          ok: false,
          outcome: 'not-found',
          message: '未找到对应的交付记录',
        );
      }
      linkedTaskUpdated = await _maybeCompleteLinkedTask(
        item,
        sourceId: rootSessionId,
        at: clock(),
      );
    } else {
      return const MissionActionResult(
        ok: false,
        outcome: 'unsupported',
        message: '缺少可更新的任务标识',
      );
    }

    return _applyAckAction(
      item,
      action: MissionAckAction.approve,
      outcome: 'approved',
      receiptSummary: '我在看板上确认完成了「${item.title}」',
      linkedTaskUpdated: linkedTaskUpdated,
      extraMeta: <String, Object?>{
        'missionAction': 'approve',
        'missionId': item.id,
        if (item.linkedTaskId != null) 'linkedTaskId': item.linkedTaskId,
        'linkedTaskUpdated': linkedTaskUpdated,
      },
    );
  }

  /// 在掌控看板上直接标记事项已完成并结项下板。
  Future<MissionActionResult> _markMissionCompleted(RootMissionItem item) async {
    final String? assignmentId = item.assignmentId?.trim();
    final bool bound = await _isBoundAssignment(assignmentId);
    final MissionActionResult? existing = await _existingAckDisposition(
      item,
      action: MissionAckAction.complete,
      bound: bound,
    );
    if (existing != null) return existing;
    bool linkedTaskUpdated = false;
    if (bound && assignmentId != null && assignmentId.isNotEmpty) {
      final LegacyWorkGuardResult? guarded = await _closeBound(
        item,
        requireEligible: () => _requireManualCompletionProof(
          assignmentId,
          item: item,
        ),
      );
      if (guarded != null && !guarded.ok) {
        return _guardOutcome(guarded, completed: true);
      }
      linkedTaskUpdated = guarded?.linkedTaskUpdated ?? false;
    }
    final String? rootSessionId = item.rootSessionId;
    final DateTime now = clock();
    final String nowIso = now.toIso8601String();

    if (assignmentId != null && assignmentId.isNotEmpty) {
      final PartnerDatabase? db = partnerDb;
      if (db != null) {
        final bool updated = await db.transaction(() async {
          final int changed =
              await (db.update(
                db.workerAssignments,
              )..where((t) => t.id.equals(assignmentId))).write(
                WorkerAssignmentsCompanion(
                  activity: const Value<String>('idle'),
                  stopState: const Value<String>('stopped'),
                  latestReportState: Value<String?>(ReportState.completed.wire),
                  reviewState: Value<String>(
                    MissionReviewState.approved.wireValue,
                  ),
                  continuityKey: const Value<String?>(null),
                  updatedAt: Value<String>(nowIso),
                ),
              );
          if (changed == 0) return false;
          await (db.update(db.workerAsks)..where(
                (t) =>
                    t.assignmentId.equals(assignmentId) & t.resolvedAt.isNull(),
              ))
              .write(
                WorkerAsksCompanion(
                  resolvedAt: Value<String?>(nowIso),
                  resolution: const Value<String?>('manual'),
                ),
              );
          return true;
        });
        if (!updated) {
          return const MissionActionResult(
            ok: false,
            outcome: 'not-found',
            message: '未找到对应任务记录',
          );
        }
      } else if (assignmentStore != null) {
        await assignmentStore!.closeAdmission(assignmentId);
        await assignmentStore!.commitStopped(assignmentId);
        await assignmentStore!.setReviewState(
          assignmentId,
          MissionReviewState.approved,
        );
      } else {
        return const MissionActionResult(
          ok: false,
          outcome: 'unsupported',
          message: '缺少可用的任务存储句柄',
        );
      }

      if (rootSessionId != null && rootSessionId.isNotEmpty && mirrorStore != null) {
        await mirrorStore!.markBoardCompleted(rootSessionId, title: item.title, at: now);
      }
      linkedTaskUpdated =
          await _maybeCompleteLinkedTask(
            item,
            sourceId: assignmentId,
            at: now,
          ) ||
          linkedTaskUpdated;
      PartnerDomainEventBus.shared.emit(
        WorklineUpdatedEvent(
          assignmentId: assignmentId,
          activity: 'idle',
          stopState: 'stopped',
          occurredAt: now,
        ),
      );
    } else if (rootSessionId != null && rootSessionId.isNotEmpty && mirrorStore != null) {
      await mirrorStore!.markBoardCompleted(rootSessionId, title: item.title, at: now);
      await mirrorStore!.setReportReviewState(
        rootSessionId,
        MissionReviewState.approved,
        personaKey: activePersonaKey(),
      );
      linkedTaskUpdated = await _maybeCompleteLinkedTask(
        item,
        sourceId: rootSessionId,
        at: now,
      );
    } else {
      return const MissionActionResult(
        ok: false,
        outcome: 'unsupported',
        message: '缺少可结项的任务标识',
      );
    }

    return _applyAckAction(
      item,
      action: MissionAckAction.complete,
      outcome: 'completed',
      linkedTaskUpdated: linkedTaskUpdated,
      receiptSummary: '我在看板上标记完成了「${item.title}」',
      extraMeta: <String, Object?>{
        'missionAction': 'complete',
        'missionId': item.id,
        if (item.linkedTaskId != null) 'linkedTaskId': item.linkedTaskId,
        'linkedTaskUpdated': linkedTaskUpdated,
      },
    );
  }
}
