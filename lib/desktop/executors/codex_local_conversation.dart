part of 'codex_execution_service.dart';

/// 本机窗口点击查看时才请求历史。普通活动时间线始终只取摘要。
extension CodexLocalConversation on CodexExecutionService {
  Future<DesktopLocalConversationPage> readLocalConversation(
    String threadId, {
    String? cursor,
  }) async {
    if (!isThreadAuthorized(threadId)) {
      return DesktopLocalConversationPage.unavailable(
        DesktopLocalConversationIssue.unauthorized,
      );
    }
    if (cursor != null && (cursor.isEmpty || cursor.length > 2048)) {
      return DesktopLocalConversationPage.unavailable(
        DesktopLocalConversationIssue.changed,
      );
    }
    try {
      final detail = await readThread(threadId);
      if (!canReadCodexConversation(detail.thread)) {
        return DesktopLocalConversationPage.unavailable(
          DesktopLocalConversationIssue.unauthorized,
        );
      }
      final page = await _turns(
        threadId,
        cursor: cursor,
        limit: 10,
        full: true,
      );
      if (!isThreadAuthorized(threadId) ||
          (cursor != null && page.nextCursor == cursor)) {
        return DesktopLocalConversationPage.unavailable(
          DesktopLocalConversationIssue.changed,
        );
      }
      final messages = <DesktopLocalConversationMessage>[];
      for (final turn in page.turns.reversed) {
        final items = turn['items'];
        if (items is! List || turn['itemsView'] == 'notLoaded') continue;
        for (final raw in items) {
          final item = CodexProtocol.object(raw);
          if (item == null) continue;
          final visible = visibleLocalCodexMessage(item);
          if (visible != null) messages.add(visible);
        }
      }
      return DesktopLocalConversationPage(
        messages: messages,
        earlierCursor: page.nextCursor,
      );
    } on Object {
      return DesktopLocalConversationPage.unavailable(
        DesktopLocalConversationIssue.unavailable,
      );
    }
  }
}

/// 线程必须来自当前窗口已列出的本机顶层会话，读取时再次核对。
bool canReadCodexConversation(CodexObject thread) {
  final source = thread['source'];
  return thread['parentThreadId'] == null &&
      thread['ancestorThreadId'] == null &&
      thread['archived'] != true &&
      thread['isSubagent'] != true &&
      (source == null ||
          source is String &&
              const {
                'cli',
                'vscode',
                'appServer',
                'exec',
                'desktop',
              }.contains(source));
}

DesktopLocalConversationMessage? visibleLocalCodexMessage(CodexObject item) {
  final DesktopLocalConversationRole role;
  final String text;
  final moderation = item['moderation'];
  if (moderation != null) {
    if (moderation is! Map || moderation['moderated'] == true) return null;
    final display = moderation['display'];
    if (display != null && (display is! Map || display['mode'] != 'show')) {
      return null;
    }
  }
  switch (item['type']) {
    case 'userMessage':
      final content = item['content'];
      if (content is! List) return null;
      role = DesktopLocalConversationRole.user;
      text = [
        for (final part in content)
          if (part is Map && part['type'] == 'text' && part['text'] is String)
            part['text'] as String,
      ].join('\n');
    case 'agentMessage':
      if (item['delivery'] != null ||
          (item['phase'] != null && item['phase'] != 'final_answer')) {
        return null;
      }
      final answer = item['text'];
      if (answer is! String) return null;
      role = DesktopLocalConversationRole.assistant;
      text = answer;
    default:
      return null;
  }
  final body = text.trim();
  if (body.isEmpty ||
      body.startsWith('# AGENTS.md instructions') ||
      body.startsWith('<environment_context>') ||
      body.startsWith('<turn_aborted>') ||
      body.startsWith('<instructions>')) {
    return null;
  }
  // 避免将整段本机目录或常见凭据从历史带到会话预览。
  final visible = body
      .replaceAll(_privateToken, '〔已隐藏〕')
      .replaceAll(_localPath, '〔本机路径〕');
  return DesktopLocalConversationMessage(role: role, text: visible);
}

final _privateToken = RegExp(
  r'(?:bearer\s+|(?:api[_-]?key|password|token)\s*[:=]\s*|sk-)[^\s，。；]+',
  caseSensitive: false,
);
final _localPath = RegExp(
  r'(?:[a-zA-Z]:[\\/]|\\\\[^\\\s]+\\|/(?:home|Users|private|tmp)/)[^\n，。；]*',
);
