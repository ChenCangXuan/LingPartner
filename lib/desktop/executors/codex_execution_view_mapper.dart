import 'codex_protocol.dart';
import 'execution_view_codec.dart';
import 'execution_view_contract.dart';

abstract final class CodexExecutionViewMapper {
  static TimelineItem mapItem(
    ExecutionSourceRef source, {
    required String? turnId,
    required String itemId,
    required CodexObject item,
    required String method,
    required bool completed,
    required int? version,
    required int? order,
    required Object? digest,
    TimelineStatus? statusOverride,
  }) {
    final shape = _itemShape(item, completed);
    final bodyRef = shape.includeBody
        ? ExecutionViewCodec.bodyRef(source, turnId, itemId, shape.kind)
        : null;
    return TimelineItem(
      source: source,
      turn: turnId,
      item: itemId,
      sender: shape.sender,
      kind: shape.kind,
      version: version ?? ExecutionViewCodec.explicitVersion(item['revision']),
      order: order,
      bodyRef: bodyRef,
      contentDigest: ExecutionViewCodec.digest(digest),
      capabilities: TimelineCapabilities(canOpenBody: bodyRef != null),
      status: statusOverride ?? shape.status,
      origin: TimelineOrigin(provider: ExecutionProvider.codex, method: method),
      safeSummary: shape.summary,
      toolCategory: shape.category,
    );
  }

  static TimelineStatus toolStatus(CodexObject item, bool completed) {
    final exitCode = item['exitCode'];
    final hasError =
        item['error'] != null && item['error'] != false ||
        exitCode is int && exitCode != 0;
    if (hasError) return TimelineStatus.failed;
    final raw = item['status'];
    final value = raw is String ? raw : null;
    return switch (value) {
      'completed' || 'succeeded' => TimelineStatus.completed,
      'failed' || 'error' => TimelineStatus.failed,
      'declined' || 'denied' => TimelineStatus.rejected,
      'interrupted' || 'cancelled' || 'canceled' => TimelineStatus.cancelled,
      'inProgress' || 'running' || 'active' => TimelineStatus.running,
      'pending' || 'queued' => TimelineStatus.pending,
      _ => completed ? TimelineStatus.completed : TimelineStatus.unknown,
    };
  }

  static TimelineStatus turnStatus(
    Object? raw, {
    required bool completed,
    required bool hasError,
    bool threadStatus = false,
  }) {
    String? value;
    if (raw is String) {
      value = raw;
    } else if (raw is Map) {
      final type = raw['type'];
      final status = raw['status'];
      value = type is String ? type : (status is String ? status : null);
    }
    if (hasError) return TimelineStatus.failed;
    if (threadStatus) {
      return switch (value) {
        'idle' => TimelineStatus.idle,
        'active' => TimelineStatus.active,
        'systemError' => TimelineStatus.failed,
        _ => TimelineStatus.unknown,
      };
    }
    return switch (value) {
      'completed' || 'succeeded' => TimelineStatus.completed,
      'failed' || 'error' => TimelineStatus.failed,
      'interrupted' || 'cancelled' || 'canceled' => TimelineStatus.cancelled,
      _ => TimelineStatus.unknown,
    };
  }

  static String turnSummary(TimelineStatus status) => switch (status) {
    TimelineStatus.idle => '会话空闲',
    TimelineStatus.active ||
    TimelineStatus.running ||
    TimelineStatus.pending => '正在执行',
    TimelineStatus.completed || TimelineStatus.succeeded => '本轮已完成',
    TimelineStatus.failed => '本轮未完成',
    TimelineStatus.rejected => '本轮被拒绝',
    TimelineStatus.cancelled || TimelineStatus.interrupted => '本轮已停止',
    _ => '状态尚未核清',
  };

  static String toolSummary(ToolCategory category, TimelineStatus status) {
    final label = switch (category) {
      ToolCategory.command => '命令',
      ToolCategory.file => '文件操作',
      ToolCategory.external => '外部工具',
      ToolCategory.search => '信息检索',
      ToolCategory.collaboration => '协作任务',
      ToolCategory.other || ToolCategory.none => '工具',
    };
    return switch (status) {
      TimelineStatus.running ||
      TimelineStatus.pending ||
      TimelineStatus.active => '$label进行中',
      TimelineStatus.completed || TimelineStatus.succeeded => '$label已完成',
      TimelineStatus.failed => '$label未完成',
      TimelineStatus.rejected => '$label未获允许',
      TimelineStatus.cancelled || TimelineStatus.interrupted => '$label已停止',
      _ => '$label状态未知',
    };
  }

  static _ItemViewShape _itemShape(CodexObject item, bool completed) {
    final rawType = ExecutionViewCodec.string(item['type']);
    return switch (rawType) {
      'userMessage' => const _ItemViewShape(
        TimelineKind.userMessage,
        'user',
        TimelineStatus.completed,
        ToolCategory.none,
        true,
        null,
      ),
      'agentMessage' => _ItemViewShape(
        TimelineKind.assistantMessage,
        'assistant',
        completed ? TimelineStatus.completed : TimelineStatus.running,
        ToolCategory.none,
        true,
        null,
      ),
      'reasoning' => _ItemViewShape(
        TimelineKind.reasoning,
        'assistant',
        completed ? TimelineStatus.completed : TimelineStatus.running,
        ToolCategory.none,
        true,
        null,
      ),
      'plan' => _ItemViewShape(
        TimelineKind.plan,
        'assistant',
        completed ? TimelineStatus.completed : TimelineStatus.running,
        ToolCategory.none,
        true,
        completed ? '计划已更新' : '计划进行中',
      ),
      'commandExecution' => _toolShape(
        TimelineKind.toolCall,
        ToolCategory.command,
        toolStatus(item, completed),
      ),
      'fileChange' => _toolShape(
        TimelineKind.diff,
        ToolCategory.file,
        toolStatus(item, completed),
      ),
      'mcpToolCall' || 'dynamicToolCall' => _toolShape(
        TimelineKind.toolCall,
        ToolCategory.external,
        toolStatus(item, completed),
      ),
      'webSearch' => _toolShape(
        TimelineKind.toolCall,
        ToolCategory.search,
        toolStatus(item, completed),
      ),
      'collabAgentToolCall' || 'subAgentActivity' => _toolShape(
        TimelineKind.toolCall,
        ToolCategory.collaboration,
        toolStatus(item, completed),
      ),
      'contextCompaction' => _ItemViewShape(
        TimelineKind.status,
        'service',
        completed ? TimelineStatus.completed : TimelineStatus.running,
        ToolCategory.none,
        false,
        completed ? '上下文已整理' : '正在整理上下文',
      ),
      _ => const _ItemViewShape(
        TimelineKind.unknown,
        'unknown',
        TimelineStatus.unknown,
        ToolCategory.none,
        false,
        '其他活动',
      ),
    };
  }

  static _ItemViewShape _toolShape(
    TimelineKind kind,
    ToolCategory category,
    TimelineStatus status,
  ) => _ItemViewShape(
    kind,
    'tool',
    status,
    category,
    true,
    toolSummary(category, status),
  );
}

final class _ItemViewShape {
  const _ItemViewShape(
    this.kind,
    this.sender,
    this.status,
    this.category,
    this.includeBody,
    this.summary,
  );

  final TimelineKind kind;
  final String sender;
  final TimelineStatus status;
  final ToolCategory category;
  final bool includeBody;
  final String? summary;
}
