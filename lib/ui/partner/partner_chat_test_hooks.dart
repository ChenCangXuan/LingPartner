/// 测试入口：把 State 上的钩子接到控制器（P3 笔 6 从页面拆出）。
///
/// 页面被拆成「薄壳 + 控制器」之后，测试仍在 `PartnerConversationPageState`
/// 上取 state 并调这批钩子。钩子本体只是转发，故单独放这里，页面只声明
/// 一个 [testController] 取数口。
///
/// **为什么不能直接写在控制器上**：`test/ui/` 里既有断言用的是
/// `tester.state<PartnerConversationPageState>(...)`（裁-11 要求类名保持公开），
/// 换到控制器上等于改测试，属于禁止项。
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../present/presentation_state.dart';
import '../../router/conversation_runner.dart' show PartnerConversationRunner;
import '../../services/file_library/chat_attachment_service.dart'
    show ChatStagedAttachment;
import 'partner_chat_controller.dart';
import 'partner_chat_view_models.dart';

/// 页面侧的测试取数口与转发钩子。
mixin PartnerChatTestHooks<T extends StatefulWidget> on State<T> {
  /// 本页的控制器（由页面实现）。
  PartnerChatController get testController;

  /// 测试入口：直接灌一批气泡（造出真实可滚动布局与已挂载的控制器）。
  @visibleForTesting
  void seedMessagesForTest(List<PartnerMessage> messages) =>
      testController.seedMessages(messages);

  /// 测试入口：触发一次「历史取数」，走生产同一段恢复逻辑。
  @visibleForTesting
  void loadWindowForTest(List<PartnerMessage> restored) =>
      testController.applyRestoredWindow(restored);

  /// 测试入口：把列表拉回底部（贴底语义，与生产同一段内核）。
  @visibleForTesting
  void scrollToBottomForTest() => testController.scrollToBottom();

  /// 测试入口：读取当前页面指向的会话 id。
  @visibleForTesting
  String get currentSessionIdForTest => testController.sessionId;

  @visibleForTesting
  TextEditingController get controllerForTest => testController.draftController!;

  @visibleForTesting
  void sendForTest() => unawaited(testController.send());

  @visibleForTesting
  void useRunnerForTest(PartnerConversationRunner runner) {
    if (!mounted) return;
    setState(() => testController.adoptRunner(runner));
  }

  @visibleForTesting
  List<PartnerMessage> get messagesForTest =>
      List<PartnerMessage>.unmodifiable(testController.messages.value);

  @visibleForTesting
  List<ChatStagedAttachment> get stagedAttachmentsForTest =>
      List<ChatStagedAttachment>.unmodifiable(
        testController.stagedAttachments.value,
      );

  @visibleForTesting
  bool get isSendingForTest => testController.sending.value;

  @visibleForTesting
  PresentationState get stateForTest => testController.state;

  /// 测试入口：等价于把一段回话直接投进运行器。
  @visibleForTesting
  void deliverForTest(String text) => unawaited(testController.deliverForTest(text));
}
