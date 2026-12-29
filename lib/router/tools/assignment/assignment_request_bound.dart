part of 'assignment_request_flow.dart';

extension _AssignmentRequestBound on AssignmentRequestFlow {
  Future<Map<String, Object?>> _sendBound({
    required BoundActionDispatcher dispatcher,
    required _Submission send,
    required _FollowupMaterials materials,
    required WorkerAssignmentRow? row,
    required List<({String name, String path, int bytes})> uploaded,
    required DeliveryDecision decision,
    required ({bool running, String source}) liveness,
    required RequestIntent parsed,
    required bool isTerminalRow,
    required bool reopened,
    required int? reopenCount,
    required String targetSessionId,
    required String effectiveAssignmentId,
    required String rid,
    required bool directSession,
    required String effectiveText,
  }) async {
    if (!await send.prepare(decision.mode, reopen: isTerminalRow)) {
      await send.withoutPrompt();
      return materials.changed(rid);
    }
    final SubmitResult bound = await dispatcher.submit(
      BoundAction(
        actionId: rid,
        sessionId: targetSessionId,
        text: effectiveText,
        mode: decision.mode.wire,
        source: 'worker-assignment',
        assignmentId: row?.id,
        hostId: materials.host,
        origin: materials.submission?.sessionId,
        attachments: <String>[
          for (final u in uploaded) u.path,
        ],
      ),
      sender: (BoundAction action) async {
        if (!await send.maySend() || !send.current) {
          throw const UnconfirmedSubmission();
        }
        await sessions.prompt(
          targetSessionId,
          action.text,
          requestId: action.actionId,
          mode: decision.mode,
        );
        final DeliveryPlacement placement = await _placementOf(
          targetSessionId,
          action.actionId,
        );
        return placement;
      },
      sourceOf: nativeSourceOf,
    );
    if (bound.status == SubmitResultStatus.unknown) {
      await send.finish(
        DeliveryOutcome.acceptUncertain,
        resolveClaim: false,
      );
      if (row != null) {
        await store.freezeForStopVerification(effectiveAssignmentId);
      }
      return <String, Object?>{
        'outcome': DeliveryOutcome.acceptUncertain.wire,
        'retryable': false,
        'verified': false,
        'sessionId': targetSessionId,
        'requestId': rid,
        'message': bound.message,
      };
    }
    final DeliveryReceipt receipt = DeliveryReceiptResolver.resolve(
      intent: parsed,
      delivery: decision.mode,
      targetRunning: liveness.running,
      placement: switch (bound.status) {
        SubmitResultStatus.queued => DeliveryPlacement.nextTurn,
        SubmitResultStatus.started => DeliveryPlacement.nextStep,
        SubmitResultStatus.accepted => DeliveryPlacement.claimed,
        SubmitResultStatus.rejected ||
        SubmitResultStatus.unknown => DeliveryPlacement.unknown,
      },
    );
    final bool finished = await send.finish(
      receipt.outcome,
      resolveClaim: false,
    );
    if (!finished || !send.current) return send.unknown;
    if (receipt.outcome == DeliveryOutcome.acceptUncertain && row != null) {
      await store.freezeForStopVerification(effectiveAssignmentId);
    }
    return <String, Object?>{
      ...receipt.toJson(),
      'livenessSource': liveness.source,
      if (reopened) 'reopened': true,
      'reopenCount': ?reopenCount,
      if (directSession) 'directSession': true,
      if (uploaded.isNotEmpty)
        'uploadedAttachments': <Map<String, Object?>>[
          for (final ({String name, String path, int bytes}) u in uploaded)
            <String, Object?>{
              'name': u.name,
              'path': u.path,
              'bytes': u.bytes,
            },
        ],
      'sessionId': targetSessionId,
      'requestId': rid,
    };
  }

  /// 将终态工作线原地重开为运行态并递增 `reopenCount`，清空旧终态报告以便新终态落账。
  Future<int> _reopenRowInPlace(WorkerAssignmentRow row) async {
    final int nextReopenCount = row.reopenCount + 1;
    final String nowIso = clock().toIso8601String();
    await (store.db.update(
      store.db.workerAssignments,
    )..where((t) => t.id.equals(row.id))).write(
      WorkerAssignmentsCompanion(
        activity: const Value<String>('working'),
        stopState: const Value<String>('running'),
        latestReportState: const Value<String?>(null),
        dispatchFailureCode: const Value<String?>(null),
        reopenCount: Value<int>(nextReopenCount),
        updatedAt: Value<String>(nowIso),
      ),
    );
    await store.setActivity(row.id, 'working');
    return nextReopenCount;
  }

  /// 判活：宿主实时视图 → wire 端口 `isRunning` → 库里的 `activity`。
  Future<({bool running, String source})> _resolveRunning(
    String sessionId,
    WorkerAssignmentRow? row,
  ) async {
    final bool? probed = sessionRunningProbe?.call(sessionId);
    if (probed != null) {
      return (running: probed, source: 'observer');
    }
    final WorkerSessionPort port = sessions;
    if (port is DshWorkerSessionPort) {
      try {
        return (
          running: await port.isRunning(sessionId),
          source: 'session-port',
        );
      } catch (error) {
        // 判活失败不是投递失败：回落库里那列，继续走。
        AppLogger.instance.w(
          '派活判活探针失败 session=$sessionId kind=${assignmentErrorKindOf(error)}',
          tag: 'Worker',
        );
      }
    }
    return (running: row != null && row.activity == 'working', source: 'db');
  }
}
