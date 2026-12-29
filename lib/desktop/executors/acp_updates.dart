part of 'acp_execution_service.dart';

/// 仅供已授权会话的本机展示。text 是原始增量，不写入日志或 safeSummary。
/// 按流顺序追加文字，按 toolCallId 更新工具，按 planId 替换计划。
final class AcpEvent {
  const AcpEvent._(
    this.sessionId,
    this.turnId,
    this.kind,
    this.status, {
    this.text,
    this.replay = false,
    this.toolCallId,
    this.toolCategory = ToolCategory.none,
    this.planId,
    this.entries = const [],
    this.requestRef,
    this.stopReason,
    this.issue,
  });

  final String sessionId;
  final String? turnId;
  final TimelineKind kind;
  final TimelineStatus status;
  final String? text;
  final bool replay;
  final String? toolCallId;
  final ToolCategory toolCategory;
  final String? planId;
  final List<({String content, TimelineStatus status})> entries;
  final String? requestRef;
  final String? stopReason;
  final String? issue;

  int get _length =>
      (text?.length ?? 0) +
      (toolCallId?.length ?? 0) +
      (planId?.length ?? 0) +
      entries.fold<int>(0, (n, e) => n + e.content.length + 64);
}

final _childPrefix = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}:',
  caseSensitive: false,
);

bool _childTool(String session, String id) =>
    _childPrefix.hasMatch(id) &&
    !id.toLowerCase().startsWith('${session.toLowerCase()}:');

TimelineStatus _status(Object? value) => switch (value) {
  'pending' => TimelineStatus.pending,
  'in_progress' => TimelineStatus.running,
  'completed' => TimelineStatus.completed,
  'failed' => TimelineStatus.failed,
  _ => TimelineStatus.unknown,
};

ToolCategory _category(Object? kind) => switch (kind) {
  'execute' => ToolCategory.command,
  'read' || 'edit' || 'delete' || 'move' => ToolCategory.file,
  'search' => ToolCategory.search,
  'fetch' => ToolCategory.external,
  _ => ToolCategory.other,
};

AcpEvent? _update(String session, String? turn, _Json update, bool replay) {
  final type = update['sessionUpdate'];
  switch (type) {
    case 'user_message_chunk':
    case 'agent_message_chunk':
      if (type == 'user_message_chunk' && !replay) return null;
      final content = update['content'];
      if (content is! _Json) throw _invalid;
      if (content['type'] != 'text') return null;
      final text = content['text'];
      if (text is! String) throw _invalid;
      return AcpEvent._(
        session,
        turn,
        type == 'user_message_chunk'
            ? TimelineKind.userMessage
            : TimelineKind.assistantMessage,
        replay ? TimelineStatus.updated : TimelineStatus.streaming,
        replay: replay,
        text: text,
      );
    case 'tool_call':
    case 'tool_call_update':
      final id = _id(update['toolCallId']);
      if (id == null) throw _invalid;
      if (_childTool(session, id)) return null;
      final title = update['title'];
      return AcpEvent._(
        session,
        turn,
        TimelineKind.toolCall,
        _status(update['status']),
        toolCallId: id,
        replay: replay,
        toolCategory: _category(update['kind']),
        text: title is String && title.trim().isNotEmpty ? title : null,
      );
    case 'plan':
    case 'plan_update':
      final plan = type == 'plan' ? update : update['plan'];
      if (plan is! _Json) throw _invalid;
      final id = _id(plan['planId']);
      if (type == 'plan_update') {
        if (id == null) throw _invalid;
        if (plan['type'] == 'markdown' && plan['content'] is String) {
          return AcpEvent._(
            session,
            turn,
            TimelineKind.plan,
            TimelineStatus.updated,
            replay: replay,
            planId: id,
            text: plan['content'] as String,
          );
        }
        if (plan['type'] != 'items') return null;
      }
      final raw = plan['entries'];
      if (raw is! List || raw.length > 1024) throw _invalid;
      final entries = <({String content, TimelineStatus status})>[];
      for (final entry in raw) {
        if (entry is! _Json || entry['content'] is! String) throw _invalid;
        entries.add((
          content: entry['content'] as String,
          status: _status(entry['status']),
        ));
      }
      return AcpEvent._(
        session,
        turn,
        TimelineKind.plan,
        TimelineStatus.updated,
        replay: replay,
        planId: id,
        entries: List.unmodifiable(entries),
      );
    case 'plan_removed':
      final id = _id(update['planId']);
      if (id == null) throw _invalid;
      return AcpEvent._(
        session,
        turn,
        TimelineKind.plan,
        TimelineStatus.cancelled,
        replay: replay,
        planId: id,
      );
    default:
      // 不展示内部推理、未知扩展或子会话报告。
      return null;
  }
}
