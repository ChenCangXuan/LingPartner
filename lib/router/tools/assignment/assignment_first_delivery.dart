part of 'assignment_create_flow.dart';

/// 手机本地 Worker 产出的终态报告唤醒回调（由展示/回收层接管投递，不复制队列构造）。
typedef LocalReportWakeSink = bool Function({
  required String assignmentId,
  required String sessionId,
  required String title,
  required ReportState state,
  required String summary,
  required DateTime at,
});

const Set<String> _confirmedPromptRejections = <String>{
  'gateway/not-found',
  'gateway/bad-request',
  'gateway/arguments-invalid',
  'gateway/input-invalid',
  'session/not-found',
  'subagent/not-found',
};

const Set<int> _confirmedHttpRejections = <int>{401, 403, 404, 415};

/// 首派在建会话前记录请求，确认和失败均更新同一条记录。
extension _AssignmentFirstDelivery on AssignmentCreateFlow {
  Future<AssignmentWorkBindingResult> _bindWork({
    required String assignmentId,
    required InputRef inputRef,
    required String requestId,
  }) async {
    try {
      final callback = onAssignmentCreated;
      if (callback == null) {
        return const AssignmentWorkBindingResult(status: 'not-configured');
      }
      return await callback(
        assignmentId: assignmentId,
        inputRef: inputRef,
        requestId: requestId,
      );
    } catch (_) {
      return const AssignmentWorkBindingResult(
        status: 'denied',
        reason: 'binding-failed',
      );
    }
  }

  bool _confirmedNotSent(Object error) {
    if (error is DispatchPrerequisiteFailure) return true;
    // 已进入发送阶段后，链路类异常只说明当前连不上或回执丢了，不能证明
    // 原生发送前已经拒绝。只有预处理明确失败或宿主返回确定拒绝码才可判未发。
    if (error is HostLinkError) return false;
    final code = hostErrorCodeOf(error);
    if (code != null) return _confirmedPromptRejections.contains(code);
    try {
      final status = (error as dynamic).statusCode;
      return status is int && _confirmedHttpRejections.contains(status);
    } catch (_) {
      return false;
    }
  }

  Future<void> _recordFirst(
    String assignmentId,
    String requestId,
    DeliveryOutcome outcome, {
    String? errorKind,
    bool markSideEffectStarted = true,
  }) => store.recordDelivery(
    id: 'dl-$requestId',
    assignmentId: assignmentId,
    requestId: requestId,
    intent: RequestIntent.nextStep.wire,
    deliveryMode: DeliveryMode.queue.wire,
    degraded: false,
    outcome: outcome.wire,
    errorKind: errorKind,
    sideEffectStartedAt: markSideEffectStarted ? clock() : null,
    markSideEffectStarted: markSideEffectStarted,
  );

  /// 先登记同一请求，再核对原话来源；未确认或来源有歧义时不创建会话、不发送。
  Future<({Map<String, Object?>? response, AssignmentWorkBindingResult? binding})>
  _beginFirstDelivery({
    required AssignmentOutcome outcome,
    required String assignmentId,
    required String requestId,
    required InputRef? trustedInputRef,
    required bool sourceAmbiguous,
    required String? instructions,
    required List<PendingWorkspaceFile> requiredFiles,
    required bool Function() stillCurrent,
    required Future<ModelApplyOutcome> Function(String)? selectModel,
    required String? effectiveModel,
    required String? effort,
  }) async {
    try {
      await _recordFirst(
        assignmentId,
        requestId,
        DeliveryOutcome.acceptUncertain,
        markSideEffectStarted: false,
      );
    } catch (_) {
      await store.markDispatchFailed(
        assignmentId,
        kDispatchFailureDeliveryFailed,
      );
      return (
        response: <String, Object?>{
          ...outcome.toJson(),
          'outcome': 'dispatch_failed',
          'activity': 'error',
          'kind': 'remote',
          'dispatchFailureCode': kDispatchFailureDeliveryFailed,
          'message': '未登记投递，未向电脑发送指令',
        },
        binding: null,
      );
    }
    AssignmentWorkBindingResult? workBinding;
    if (onAssignmentCreated != null && outcome.outcome == 'created') {
      if (sourceAmbiguous) {
        workBinding = const AssignmentWorkBindingResult(
          status: 'pending',
          reason: 'source-ambiguous',
        );
      } else if (trustedInputRef != null) {
        workBinding = await _bindWork(
          assignmentId: assignmentId,
          inputRef: trustedInputRef,
          requestId: requestId,
        );
      }
    }
    final binding = workBinding;
    if (binding == null || binding.status == 'bound') {
      return (response: null, binding: binding);
    }
    try {
      await _parkFirstDelivery(
        assignmentId: assignmentId,
        requestId: requestId,
        binding: binding,
      );
    } catch (_) {
      await store.markDispatchFailed(
        assignmentId,
        kDispatchFailureDeliveryFailed,
      );
      return (
        response: <String, Object?>{
          ...outcome.toJson(),
          'outcome': 'dispatch_failed',
          'kind': 'remote',
          'activity': 'error',
          'dispatchFailureCode': kDispatchFailureDeliveryFailed,
          'requestId': requestId,
          'workBinding': binding.toJson(),
          'message': '未登记来源等待，未向电脑发送指令',
        },
        binding: binding,
      );
    }
    final bool waiting = binding.status == 'pending';
    if (waiting && binding.continuation != null) {
      unawaited(
        _resumePendingFirstDelivery(
          outcome: outcome,
          instructions: instructions,
          requestId: requestId,
          requiredFiles: requiredFiles,
          stillCurrent: stillCurrent,
          selectModel: selectModel,
          continuation: binding.continuation!,
        ),
      );
    }
    return (
      response: <String, Object?>{
        ...outcome.toJson(),
        if (!waiting) 'outcome': 'dispatch_failed',
        if (!waiting) 'activity': 'error',
        if (!waiting) 'dispatchFailureCode': kDispatchFailureDeliveryFailed,
        if (!waiting) 'message': '未确认原话来源，未向电脑发送指令',
        if (waiting) 'delivery': DeliveryOutcome.bindingPending.wire,
        'kind': 'remote',
        if (effectiveModel != null) 'modelApplied': null,
        if (effort != null) 'effortApplied': null,
        'requestId': requestId,
        'workBinding': binding.toJson(),
      },
      binding: binding,
    );
  }

  /// 真正开始首派前落标记并异步建会话；失败时同一投递号收口。
  Future<Map<String, Object?>?> _launchFirstDelivery({
    required AssignmentOutcome outcome,
    required String assignmentId,
    required String requestId,
    required String? instructions,
    required List<PendingWorkspaceFile> requiredFiles,
    required bool Function() stillCurrent,
    required Future<ModelApplyOutcome> Function(String)? selectModel,
    required String? targetHost,
    required AssignmentWorkBindingResult? binding,
  }) async {
    try {
      await _recordFirst(
        assignmentId,
        requestId,
        DeliveryOutcome.acceptUncertain,
      );
    } catch (_) {
      await store.markDispatchFailed(
        assignmentId,
        kDispatchFailureDeliveryFailed,
      );
      return <String, Object?>{
        ...outcome.toJson(),
        'outcome': 'dispatch_failed',
        'activity': 'error',
        'kind': 'remote',
        'dispatchFailureCode': kDispatchFailureDeliveryFailed,
        'requestId': requestId,
        if (binding != null) 'workBinding': binding.toJson(),
        'message': '未登记投递，未向电脑发送指令',
      };
    }
    AppLogger.instance.i(
      '派活已建账 assignment=$assignmentId session=${outcome.sessionId ?? '-'} '
      'outcome=${outcome.outcome} host=${targetHost ?? 'none'} '
      'workspace=${outcome.workspaceId ?? 'none'} attachments=${requiredFiles.length}',
      tag: 'Worker',
    );
    unawaited(
      _dispatchLater(
        outcome,
        instructions,
        requestId: requestId,
        requiredFiles: requiredFiles,
        stillCurrent: stillCurrent,
        selectModel: selectModel,
      ),
    );
    return null;
  }

  Future<void> _dispatchLater(
    AssignmentOutcome outcome,
    String? instructions, {
    required String requestId,
    required List<PendingWorkspaceFile> requiredFiles,
    required bool Function() stillCurrent,
    required Future<ModelApplyOutcome> Function(String)? selectModel,
  }) async {
    final assignmentId = outcome.assignmentId!;
    final sessionId = outcome.sessionId!;
    var attempted = false;
    try {
      await service.dispatch(
        created: outcome,
        instructions: instructions,
        requestId: requestId,
        requiredFiles: requiredFiles,
        stillCurrent: stillCurrent,
        selectConfirmedModel: selectModel == null
            ? null
            : () => selectModel(sessionId),
        beforePrompt: () async {
          final row = await store.findById(assignmentId);
          if (row == null ||
              row.sessionId != sessionId ||
              row.stopState != 'running' ||
              !stillCurrent()) {
            throw const DispatchPrerequisiteFailure('source-changed');
          }
          attempted = true;
        },
      );
    } catch (error) {
      final kind = assignmentErrorKindOf(error);
      final hostCode = hostErrorCodeOf(error);
      final code = error is HostLinkError
          ? kDispatchFailureHostUnreachable
          : kDispatchFailureDeliveryFailed;
      final bool confirmedNotSent = !attempted || _confirmedNotSent(error);
      try {
        await _recordFirst(
          assignmentId,
          requestId,
          confirmedNotSent
              ? DeliveryOutcome.notDelivered
              : DeliveryOutcome.acceptUncertain,
          errorKind: kind,
        );
      } catch (writeError) {
        AppLogger.instance.w(
          '首派结果未写入 type=${writeError.runtimeType}',
          tag: 'Worker',
        );
      }
      try {
        if (!confirmedNotSent) {
          await store.freezeForStopVerification(assignmentId);
          return;
        }
        if (!await store.markDispatchFailed(assignmentId, code)) return;
        onLocalTerminalReport?.call(
          assignmentId: assignmentId,
          sessionId: sessionId,
          title: outcome.title ?? assignmentId,
          state: ReportState.failed,
          summary: switch (hostCode) {
            'host-unreachable' => '电脑端当前不可用，未发送指令，可重试',
            'workspace/not-found' => '指定工作区已失效，未发送指令，可重试',
            'model-not-applied' => '指定模型或渠道未生效，未发送指令，可重试',
            'attachment-unreadable' ||
            'attachment-incomplete' ||
            'attachment-upload-failed' ||
            'attachment-upload-unavailable' => '所需图片或文件未全部上传，未发送指令，可重试',
            'source-changed' => '目标电脑或连接已变化，未发送指令，可重试',
            _ => '派发到电脑端失败（$code），未发送指令，可重试',
          },
          at: clock(),
        );
      } catch (writeError) {
        AppLogger.instance.w(
          '首派异常未能更新 type=${writeError.runtimeType}',
          tag: 'Worker',
        );
      }
      return;
    }
    // prompt 成功仅表示宿主接受了指令，不能据此断言已开始新回合。
    // 如本地确认失败，前置记录仍为未知；不能改判未投递或另造请求。
    try {
      await _recordFirst(assignmentId, requestId, DeliveryOutcome.accepted);
    } catch (error) {
      AppLogger.instance.w('首派回执待核实 type=${error.runtimeType}', tag: 'Worker');
      try {
        await store.freezeForStopVerification(assignmentId);
      } catch (_) {}
    }
  }

  Future<void> _parkFirstDelivery({
    required String assignmentId,
    required String requestId,
    required AssignmentWorkBindingResult binding,
  }) async {
    if (binding.status == 'pending') {
      await _recordFirst(
        assignmentId,
        requestId,
        DeliveryOutcome.bindingPending,
        errorKind: binding.reason,
        markSideEffectStarted: false,
      );
      return;
    }
    await _recordFirst(
      assignmentId,
      requestId,
      DeliveryOutcome.notDelivered,
      errorKind: binding.reason ?? binding.status,
      markSideEffectStarted: false,
    );
    await store.markDispatchFailed(
      assignmentId,
      kDispatchFailureDeliveryFailed,
    );
  }

  Future<void> _resumePendingFirstDelivery({
    required AssignmentOutcome outcome,
    required String? instructions,
    required String requestId,
    required List<PendingWorkspaceFile> requiredFiles,
    required bool Function() stillCurrent,
    required Future<ModelApplyOutcome> Function(String)? selectModel,
    required Future<AssignmentWorkBindingResult> continuation,
  }) async {
    final assignmentId = outcome.assignmentId;
    if (assignmentId == null || assignmentId.isEmpty) return;
    AssignmentWorkBindingResult binding;
    try {
      binding = await continuation;
    } catch (_) {
      binding = const AssignmentWorkBindingResult(
        status: 'denied',
        reason: 'binding-failed',
      );
    }
    if (binding.status == 'pending') return;
    if (binding.status != 'bound') {
      try {
        await _recordFirst(
          assignmentId,
          requestId,
          DeliveryOutcome.notDelivered,
          errorKind: binding.reason ?? binding.status,
          markSideEffectStarted: false,
        );
        await store.markDispatchFailed(
          assignmentId,
          kDispatchFailureDeliveryFailed,
        );
      } catch (_) {
        AppLogger.instance.w(
          '待定绑定未能登记失败原因 assignment=$assignmentId',
          tag: 'Worker',
        );
      }
      return;
    }
    try {
      await _recordFirst(
        assignmentId,
        requestId,
        DeliveryOutcome.acceptUncertain,
      );
    } catch (_) {
      await store.markDispatchFailed(
        assignmentId,
        kDispatchFailureDeliveryFailed,
      );
      return;
    }
    await _dispatchLater(
      outcome,
      instructions,
      requestId: requestId,
      requiredFiles: requiredFiles,
      stillCurrent: stillCurrent,
      selectModel: selectModel,
    );
  }
}
