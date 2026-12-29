import 'package:dsh_client/dsh_client.dart'
    show
        ApprovalAskedEvent,
        ApprovalDecidedEvent,
        ApprovalOutcome,
        ApprovalPolicyChangedEvent,
        AssistantAttemptEvent,
        AssistantMessageEvent,
        InboxSplicedEvent,
        LlmRetryEvent,
        ModelSelectedEvent,
        PermissionPresetChangedEvent,
        SandboxModeChangedEvent,
        SessionLogEvent,
        StepEndedEvent,
        StepStartedEvent,
        TitleChangedEvent,
        TodoWriteEvent,
        ToolCallEvent,
        ToolResultEvent,
        TurnEndReason,
        TurnEndedEvent,
        TurnStartedEvent,
        UnknownEvent,
        UserMessageEvent;

import 'execution_view_codec.dart';
import 'execution_view_contract.dart';

abstract final class DshDurableEventMapper {
  static TimelineItem? map(ExecutionSourceRef source, SessionLogEvent event) {
    if (event.seq < 0 || event.isSurfaceReplacement) return null;
    return _mapKnown(source, event);
  }

  static TimelineItem _build(
    ExecutionSourceRef source,
    SessionLogEvent event, {
    required String sender,
    required TimelineKind kind,
    required TimelineStatus status,
    required String method,
    String? summary,
    String? digestExtra,
    ToolCategory toolCategory = ToolCategory.none,
    List<ActionOption> actions = const <ActionOption>[],
    bool includeBody = true,
  }) {
    final turn = _eventTurn(event);
    final itemId = _eventItemId(event);
    final bodyRef = includeBody
        ? ExecutionViewCodec.bodyRef(source, turn, itemId, kind)
        : null;
    final occurredAt = event.time.millisecondsSinceEpoch > 0
        ? event.time.toUtc()
        : null;
    return TimelineItem(
      source: source,
      turn: turn,
      item: itemId,
      sender: sender,
      kind: kind,
      version: event.seq,
      order: event.seq,
      bodyRef: bodyRef,
      contentDigest: ExecutionViewCodec.digest(<String, Object?>{
        'type': event.type,
        'seq': event.seq,
        'data': event.data,
        'surfaceOp': event.surfaceOp,
        'sourceEventSeqs': event.sourceEventSeqs,
        'extra': digestExtra,
      }),
      capabilities: TimelineCapabilities(canOpenBody: bodyRef != null),
      status: status,
      origin: TimelineOrigin(provider: ExecutionProvider.dsh, method: method),
      safeSummary: summary,
      toolCategory: toolCategory,
      actions: List<ActionOption>.unmodifiable(actions),
      occurredAt: occurredAt,
    );
  }

  static TimelineItem? _mapKnown(
    ExecutionSourceRef source,
    SessionLogEvent event,
  ) {
    switch (event) {
      case UserMessageEvent(:final message):
        if (!event.isHumanPrompt) return null;
        return _build(
          source,
          event,
          sender: 'user',
          kind: TimelineKind.userMessage,
          status: TimelineStatus.completed,
          method: 'user/message',
          digestExtra: message.id,
        );
      case AssistantMessageEvent(:final message, :final interrupted):
        return _build(
          source,
          event,
          sender: 'assistant',
          kind: TimelineKind.assistantMessage,
          status: interrupted
              ? TimelineStatus.interrupted
              : TimelineStatus.completed,
          method: 'assistant/message',
          digestExtra: message.id,
        );
      case AssistantAttemptEvent(:final failure):
        return _build(
          source,
          event,
          sender: 'assistant',
          kind: TimelineKind.status,
          status: failure == null
              ? TimelineStatus.completed
              : TimelineStatus.failed,
          method: 'assistant/attempt',
          summary: failure == null ? '模型尝试结束' : '模型尝试未完成',
          includeBody: false,
        );
      case ToolCallEvent(:final callId, :final name):
        return _toolCall(source, event, callId, name);
      case ToolResultEvent():
        return _toolResult(source, event);
      case ApprovalAskedEvent(:final approvalId):
        return _approvalAsked(source, event, approvalId);
      case ApprovalDecidedEvent(:final approvalId, :final outcome):
        return _approvalDecided(source, event, approvalId, outcome);
      case TurnStartedEvent(:final turn):
        return _turn(source, event, turn, TimelineStatus.active, '本轮开始');
      case TurnEndedEvent(:final turn, :final reason):
        return _turn(
          source,
          event,
          turn,
          _terminationStatus(reason),
          _terminationSummary(reason),
        );
      case StepStartedEvent(:final step):
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.status,
          status: TimelineStatus.active,
          method: 'step/start',
          summary: '步骤 $step 开始',
          includeBody: false,
        );
      case StepEndedEvent(:final step):
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.status,
          status: TimelineStatus.completed,
          method: 'step/end',
          summary: '步骤 $step 结束',
          includeBody: false,
        );
      case TitleChangedEvent():
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.status,
          status: TimelineStatus.updated,
          method: 'session/title',
          summary: '会话标题已更新',
          includeBody: false,
        );
      case ModelSelectedEvent():
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.status,
          status: TimelineStatus.updated,
          method: 'model/selection',
          summary: '模型选择已更新',
          includeBody: false,
        );
      case InboxSplicedEvent(:final canceled):
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.status,
          status: canceled ? TimelineStatus.cancelled : TimelineStatus.updated,
          method: 'agent/inbox/spliced',
          summary: canceled ? '队列已取消' : '队列已更新',
          includeBody: false,
        );
      case LlmRetryEvent():
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.status,
          status: TimelineStatus.running,
          method: 'llm/retry',
          summary: '正在重试请求',
          includeBody: false,
        );
      case TodoWriteEvent():
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.status,
          status: TimelineStatus.updated,
          method: 'todo/write',
          summary: '步骤清单已更新',
          includeBody: false,
        );
      case ApprovalPolicyChangedEvent() ||
          PermissionPresetChangedEvent() ||
          SandboxModeChangedEvent():
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.status,
          status: TimelineStatus.updated,
          method: 'setting/changed',
          summary: '设置已更新',
          includeBody: false,
        );
      case UnknownEvent():
        return _build(
          source,
          event,
          sender: 'service',
          kind: TimelineKind.unknown,
          status: TimelineStatus.unknown,
          method: 'unknown',
          summary: '其他活动',
          includeBody: false,
        );
    }
  }

  static TimelineItem _toolCall(
    ExecutionSourceRef source,
    ToolCallEvent event,
    String callId,
    String name,
  ) {
    final category = _toolCategory(name);
    return _build(
      source,
      event,
      sender: 'tool',
      kind: TimelineKind.toolCall,
      status: TimelineStatus.pending,
      method: 'tool/call',
      summary: _toolSummary(category, TimelineStatus.pending),
      toolCategory: category,
      digestExtra: callId,
    );
  }

  static TimelineItem _toolResult(
    ExecutionSourceRef source,
    ToolResultEvent event,
  ) {
    final failed = event.isError || event.failure != null;
    return _build(
      source,
      event,
      sender: 'tool',
      kind: TimelineKind.toolCall,
      status: failed ? TimelineStatus.failed : TimelineStatus.succeeded,
      method: 'tool/result',
      summary: failed ? '工具未完成' : '工具已完成',
      toolCategory: ToolCategory.other,
      digestExtra: event.message.toolCallId,
    );
  }

  static TimelineItem _approvalAsked(
    ExecutionSourceRef source,
    ApprovalAskedEvent event,
    String approvalId,
  ) {
    final requestRef = approvalId.trim().isEmpty ? null : approvalId;
    return _build(
      source,
      event,
      sender: 'service',
      kind: TimelineKind.approval,
      status: TimelineStatus.pending,
      method: 'approval/asked',
      summary: '请求确认操作',
      actions: <ActionOption>[
        ActionOption(
          target: source,
          kind: ActionKind.answerApproval,
          requiredCapability: ExecutionCapability.answerApproval,
          state: ActionState.observed,
          expectedRevision: event.seq,
          requestRef: requestRef,
          reason: '等待确认操作',
          canExecute: false,
        ),
      ],
      digestExtra: approvalId,
    );
  }

  static TimelineItem _approvalDecided(
    ExecutionSourceRef source,
    ApprovalDecidedEvent event,
    String approvalId,
    ApprovalOutcome outcome,
  ) {
    final state = switch (outcome) {
      ApprovalOutcome.allowedOnce ||
      ApprovalOutcome.allowedSession => ActionState.answered,
      ApprovalOutcome.rejected => ActionState.rejected,
      ApprovalOutcome.cancelled => ActionState.cancelled,
      ApprovalOutcome.unavailable => ActionState.unavailable,
      ApprovalOutcome.unknown => ActionState.unknown,
    };
    final status = switch (outcome) {
      ApprovalOutcome.allowedOnce ||
      ApprovalOutcome.allowedSession => TimelineStatus.completed,
      ApprovalOutcome.rejected => TimelineStatus.rejected,
      ApprovalOutcome.cancelled => TimelineStatus.cancelled,
      ApprovalOutcome.unavailable => TimelineStatus.interrupted,
      ApprovalOutcome.unknown => TimelineStatus.unknown,
    };
    final summary = switch (outcome) {
      ApprovalOutcome.allowedOnce || ApprovalOutcome.allowedSession => '操作已允许',
      ApprovalOutcome.rejected => '操作已拒绝',
      ApprovalOutcome.cancelled => '请求已取消',
      ApprovalOutcome.unavailable => '请求未能处理',
      ApprovalOutcome.unknown => '请求已有记录',
    };
    final requestRef = approvalId.trim().isEmpty ? null : approvalId;
    return _build(
      source,
      event,
      sender: 'service',
      kind: TimelineKind.approval,
      status: status,
      method: 'approval/decided',
      summary: summary,
      actions: <ActionOption>[
        ActionOption(
          target: source,
          kind: ActionKind.answerApproval,
          requiredCapability: ExecutionCapability.answerApproval,
          state: state,
          expectedRevision: event.seq,
          requestRef: requestRef,
          reason: summary,
          canExecute: false,
        ),
      ],
      digestExtra: approvalId,
    );
  }

  static TimelineItem? _turn(
    ExecutionSourceRef source,
    SessionLogEvent event,
    int turn,
    TimelineStatus status,
    String summary,
  ) {
    if (event.seq < 0 || turn <= 0) return null;
    return TimelineItem(
      source: source,
      turn: '$turn',
      item: 'turn:$turn',
      sender: 'service',
      kind: TimelineKind.turn,
      version: event.seq,
      order: event.seq,
      bodyRef: null,
      contentDigest: ExecutionViewCodec.digest(<String, Object?>{
        'turn': turn,
        'seq': event.seq,
        'status': status.name,
        'reason': summary,
      }),
      capabilities: TimelineCapabilities.none,
      status: status,
      origin: TimelineOrigin(
        provider: ExecutionProvider.dsh,
        method: status == TimelineStatus.active ? 'turn/start' : 'turn/end',
      ),
      safeSummary: summary,
    );
  }

  static String? _eventTurn(SessionLogEvent event) => switch (event) {
    AssistantMessageEvent(:final turn) ||
    AssistantAttemptEvent(:final turn) ||
    ToolCallEvent(:final turn) ||
    ToolResultEvent(:final turn) ||
    TurnStartedEvent(:final turn) ||
    TurnEndedEvent(:final turn) ||
    StepStartedEvent(:final turn) ||
    StepEndedEvent(:final turn) ||
    LlmRetryEvent(:final turn) => turn > 0 ? '$turn' : null,
    _ => null,
  };

  static String _eventItemId(SessionLogEvent event) {
    final seqId = 'seq:${event.seq}';
    return switch (event) {
      UserMessageEvent(:final message) ||
      AssistantMessageEvent(
        :final message,
      ) => message.id.trim().isNotEmpty ? message.id : seqId,
      ToolCallEvent(:final callId) => callId.trim().isNotEmpty ? callId : seqId,
      ToolResultEvent(:final callId) =>
        callId.trim().isNotEmpty ? callId : seqId,
      ApprovalAskedEvent(:final approvalId) =>
        approvalId.trim().isNotEmpty ? 'req:$approvalId' : seqId,
      ApprovalDecidedEvent(:final approvalId) =>
        approvalId.trim().isNotEmpty ? 'req:$approvalId' : seqId,
      TurnStartedEvent(:final turn) ||
      TurnEndedEvent(:final turn) => turn > 0 ? 'turn:$turn' : seqId,
      _ => seqId,
    };
  }

  static TimelineStatus _terminationStatus(TurnEndReason reason) =>
      switch (reason.kind) {
        'completed' || 'forked' => TimelineStatus.completed,
        'aborted' => TimelineStatus.cancelled,
        'blocked' || 'error' || 'max-tokens' => TimelineStatus.failed,
        'interrupted' => TimelineStatus.interrupted,
        _ => TimelineStatus.unknown,
      };

  static String _terminationSummary(TurnEndReason reason) =>
      switch (reason.kind) {
        'completed' || 'forked' => '本轮已结束',
        'aborted' => '本轮已停止',
        'blocked' => '本轮受阻',
        'error' => '本轮未完成',
        'max-tokens' => '本轮达到长度上限',
        'interrupted' => '本轮中断',
        _ => '本轮状态未知',
      };

  static ToolCategory _toolCategory(String name) {
    final normalized = name.trim().toLowerCase();
    if (const <String>{
      'bash',
      'shell',
      'exec',
      'exec_command',
      'run_command',
      'terminal',
    }.contains(normalized)) {
      return ToolCategory.command;
    }
    if (const <String>{
      'read',
      'read_file',
      'write',
      'write_file',
      'edit',
      'edit_file',
      'apply_patch',
      'glob',
      'grep',
      'list_dir',
    }.contains(normalized)) {
      return ToolCategory.file;
    }
    if (const <String>{
      'web_search',
      'web_fetch',
      'search',
    }.contains(normalized)) {
      return ToolCategory.search;
    }
    return normalized.isEmpty ? ToolCategory.other : ToolCategory.external;
  }

  static String _toolSummary(ToolCategory category, TimelineStatus status) {
    final label = switch (category) {
      ToolCategory.command => '命令',
      ToolCategory.file => '文件操作',
      ToolCategory.search => '信息检索',
      ToolCategory.collaboration => '协作任务',
      ToolCategory.external => '外部工具',
      ToolCategory.other || ToolCategory.none => '工具',
    };
    return switch (status) {
      TimelineStatus.pending || TimelineStatus.running => '$label进行中',
      TimelineStatus.succeeded || TimelineStatus.completed => '$label已完成',
      TimelineStatus.failed => '$label未完成',
      TimelineStatus.rejected => '$label未获允许',
      TimelineStatus.cancelled => '$label已停止',
      _ => '$label状态未知',
    };
  }
}
