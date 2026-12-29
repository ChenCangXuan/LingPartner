/// 桌面工具页按会话只读查看本机对话的最小契约。
///
/// 这份契约只承载用户本人发送的消息与助手可见回复，不进入通用执行时间线，
/// 也不参与持久化或跨设备同步。
library;

/// 对话气泡属于哪一方。
enum DesktopLocalConversationRole {
  /// 用户本人在原会话里发送的消息。
  user,

  /// 助手在原会话里向用户展示的回复。
  assistant,
}

/// 本机暂时不能读取对话时，供界面翻译成人话的原因。
enum DesktopLocalConversationIssue {
  /// 当前用户没有查看这条会话的权限。
  unauthorized,

  /// 当前工具或协议不支持按会话只读查看。
  unsupported,

  /// 读取期间原会话或连接状态发生变化。
  changed,

  /// 本机来源暂不可用、已断开或读取失败。
  unavailable,
}

/// 一条可在本机阅读的可见消息。
///
/// [text] 只包含用户原话或助手给用户看的回复正文，不得混入内部步骤、工具结果、
/// 路径、密钥、思考过程或调试编号。
final class DesktopLocalConversationMessage {
  const DesktopLocalConversationMessage({
    required this.role,
    required this.text,
  });

  final DesktopLocalConversationRole role;
  final String text;
}

/// 按会话读取到的一页可见对话。
///
/// [messages] 在页内按时间从早到晚排列。首次请求返回最近一页；[earlierCursor]
/// 非空时，把它原样作为下一次读取的 `cursor` 参数，可继续读取更早一页。
final class DesktopLocalConversationPage {
  DesktopLocalConversationPage({
    required List<DesktopLocalConversationMessage> messages,
    this.earlierCursor,
    this.issue,
  }) : messages = List<DesktopLocalConversationMessage>.unmodifiable(messages);

  factory DesktopLocalConversationPage.unavailable(
    DesktopLocalConversationIssue issue,
  ) => DesktopLocalConversationPage(
    messages: const <DesktopLocalConversationMessage>[],
    issue: issue,
  );

  final List<DesktopLocalConversationMessage> messages;

  /// 继续读取更早一页时传回的游标；为空表示没有更早一页。
  final String? earlierCursor;

  final DesktopLocalConversationIssue? issue;

  bool get isAvailable => issue == null;

  bool get hasEarlier {
    final cursor = earlierCursor?.trim();
    return issue == null && cursor != null && cursor.isNotEmpty;
  }
}

/// 按原会话编号只读读取本人消息与助手可见回复。
///
/// [threadId] 是工具页显示的原始会话编号，一次只读取这一条会话。
/// [cursor] 为空时读取最近一页；非空时传回上一页的
/// [DesktopLocalConversationPage.earlierCursor]。
///
/// 回调只能读取本机已经核实允许查看的内容，不得启动或接手会话、发送消息、
/// 写入记录、持久化正文或转发到其他设备。无权限或无法读取时返回
/// [DesktopLocalConversationPage.unavailable]，不要抛出包含内部信息的异常。
typedef DesktopLocalConversationReader =
    Future<DesktopLocalConversationPage> Function(
      String threadId, {
      String? cursor,
    });
