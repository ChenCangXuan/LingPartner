/// 对话页里与导航、确认框相关的页面动作。
///
/// 从 lib/ui/partner_conversation_page.dart 移出：分层门禁把薄壳限在 400 行内，
/// 只留装配。这些动作只借 context 推页面或弹确认框，不持页面状态，
/// 放在 app 层既不给薄壳加行，也不让逻辑文件依赖视图。
library;

import 'dart:async';

import 'phone_schedule_binding.dart';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';

import '../core/config/debug_tools.dart';
import '../core/theme/app_icons.dart';
import '../ui/partner/partner_chat_debug_probes.dart';
import '../widgets/common/app_overflow_menu.dart';

import 'settings/pages/partner_link_page.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../present/presence_coordinator.dart';
import '../ui/partner/partner_chat_controller.dart';
import '../ui/partner/partner_desktop_check.dart';
import '../ui/partner/partner_desktop_source.dart';
import '../widgets/common/common_copy.dart';
import '../widgets/common/app_toast.dart';
import 'runtime/app_runtime_container.dart';
import 'partner_local_history.dart';

/// The in-memory UI preview can navigate its own synthetic sessions.
abstract interface class InMemorySessionPreview {
  Widget previewSession(String sessionId);
}

/// Legacy links identify old sessions only. Never submit them to the paired computer.
void openRemoteWorkbenchPage(BuildContext context, {String? initialSessionId}) {
  if (initialSessionId != null) {
    if (kDebugMode) {
      final port = AppRuntimeContainer.instance.remoteSessionPort;
      if (port case InMemorySessionPreview preview) {
        unawaited(
          Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => preview.previewSession(initialSessionId),
            ),
          ),
        );
        return;
      }
    }
    AppToast.show(context, message: '这是旧电脑的会话，请在原工具中查看。');
    return;
  }
  unawaited(openComputerWork(context));
}

/// 清空当前对话的二次确认：清空后应用内没有任何找回入口。
Future<void> confirmAndClearMessages(
  BuildContext context, {
  required VoidCallback clearMessages,
}) async {
  final bool? confirmed = await AppConfirmDialog.show(
    context,
    title: '清空当前对话？',
    content: '当前会话里的消息会全部删掉。',
    confirmLabel: CommonCopy.clear,
    destructive: true,
    irreversible: true,
  );
  if (confirmed != true) return;
  clearMessages();
}

/// 切换伙伴显隐并给出与当前可见性一致的人话提示。
Future<void> togglePartnerHiddenVisibility(
  BuildContext context,
  PartnerChatController chat,
) async {
  final PresenceCoordinator? coordinator =
      AppRuntimeContainer.instance.presenceCoordinator;
  if (coordinator == null) return;
  final bool next = !chat.partnerHidden;
  chat.setPartnerHiddenLocally(next);
  await coordinator.setUserHidden(next);
  if (!context.mounted) return;
  final bool deferred = !next && coordinator.fullPageVisible;
  AppToast.show(
    context,
    message: next
        ? '伙伴已隐藏，可在同一菜单里重新显示'
        : deferred
        ? '伙伴已恢复显示，离开对话页后出现'
        : '伙伴已显示',
    type: ToastType.hint,
    autoDismissDuration: const Duration(milliseconds: 1800),
  );
}

AppOverflowMenuItem? _cockpitAction(
  PartnerChatController chat,
  VoidCallback? open,
) {
  if (chat.quickOverlay || !chat.desktop.personal || open == null) return null;
  return AppOverflowMenuItem(
    icon: AppIcons.gauge,
    label: '掌控看板',
    onTap: () {
      if (!chat.attached) return;
      chat.desktop.active?.focus.unfocus();
      chat.draftFocus?.unfocus();
      open();
    },
  );
}

AppOverflowMenuItem _reminderDraft(
  BuildContext context,
  PartnerChatController chat,
) => AppOverflowMenuItem(
  icon: AppIcons.clock,
  label: '起草手机提醒',
  onTap: () {
    if (!chat.attached || !context.mounted) return;
    final text =
        chat.desktop.active?.field.text ?? chat.draftController?.text ?? '';
    chat.draftFocus?.unfocus();
    chat.desktop.active?.focus.unfocus();
    unawaited(draftPhoneReminder(context, initial: text));
  },
);

List<AppOverflowMenuItem> partnerConversationActions(
  BuildContext context,
  PartnerChatController chat, {
  required VoidCallback openPartnerHome,
  required VoidCallback openHostAskInbox,
  VoidCallback? openCockpit,
}) {
  return <AppOverflowMenuItem>[
    if (!chat.quickOverlay)
      AppOverflowMenuItem(
        icon: AppIcons.monitor,
        label: chat.desktop.personal ? '与电脑配对' : '打开远程对话',
        onTap: () => unawaited(
          chat.desktop.personal
              ? requestDesktopPairing(context, chat)
              : continueOnDesktop(context, chat),
        ),
      ),
    AppOverflowMenuItem(
      icon: AppIcons.user,
      label: '伙伴信息',
      onTap: openPartnerHome,
    ),
    ?_cockpitAction(chat, openCockpit),
    if (supportsPhoneSchedules) _reminderDraft(context, chat),
    AppOverflowMenuItem(
      icon: AppIcons.taskInbox,
      label: '待处理事项',
      onTap: openHostAskInbox,
    ),
    AppOverflowMenuItem(
      icon: AppIcons.delete,
      label: '清空当前对话',
      isDestructive: true,
      onTap: () => unawaited(
        confirmAndClearMessages(context, clearMessages: chat.clearMessages),
      ),
    ),
    AppOverflowMenuItem(
      icon: chat.partnerHidden ? AppIcons.observation : AppIcons.eyeOff,
      label: chat.partnerHidden ? '显示伙伴' : '隐藏伙伴',
      dividerBefore: true,
      onTap: () => unawaited(togglePartnerHiddenVisibility(context, chat)),
    ),
    if (kDebugMode && debugToolsNotifier.value.writeChainProbe)
      AppOverflowMenuItem(
        icon: AppIcons.edit,
        label: '验证写入链路（开发期）',
        dividerBefore: true,
        semanticsLabel: 'dev.verifyWriteChain',
        onTap: () => unawaited(verifyWriteChain(chat)),
      ),
    if (kDebugMode && debugToolsNotifier.value.writeChainProbe)
      AppOverflowMenuItem(
        icon: AppIcons.taskInbox,
        label: '预览待答卡（开发期）',
        semanticsLabel: 'dev.previewHostAsk',
        onTap: () => previewHostAsk(chat),
      ),
  ];
}

Future<void> continueOnDesktop(
  BuildContext context,
  PartnerChatController chat,
) async {
  if (!context.mounted || !chat.attached) return;
  final result = await chat.desktop.open(automatic: chat.desktop.personal);
  if (!context.mounted || !chat.attached) return;
  switch (result) {
    case DesktopOpenResult.needsPairing:
      await requestDesktopPairing(context, chat);
    case DesktopOpenResult.unavailable:
      chat.host.showToast('暂时读不到电脑对话，请检查电脑连接后再试', warning: true);
    case DesktopOpenResult.opened:
      chat.draftFocus?.unfocus();
    case DesktopOpenResult.cancelled:
      return;
  }
}

Future<void> requestDesktopPairing(
  BuildContext context,
  PartnerChatController chat, {
  bool forChecks = false,
}) async {
  final open = openDesktopPairing;
  final confirm = await AppConfirmDialog.show(
    context,
    title: '与电脑配对',
    content: forChecks
        ? '本人配对包含“确认伙伴草稿”和“负责人只读检查”。请在自己的电脑上生成配对码，用手机扫码，核对两端六位数字后确认。'
        : '扫描电脑设置里的配对码，核对数字后就能接着聊。本机的旧记录和草稿不会自动发出。',
    confirmLabel: open == null ? '知道了' : '去配对',
  );
  if (!context.mounted || confirm != true || open == null) return;
  chat.desktop.close();
  try {
    await open(context);
    if (context.mounted && chat.attached && chat.desktop.personal) {
      chat.recheckDesktopPairing();
    }
  } on Object {
    if (context.mounted) chat.host.showToast('暂时无法打开配对，请稍后再试', warning: true);
  }
}

/// 电脑主聊没有手机的查往来、清空和调试写入操作。
List<AppOverflowMenuItem> desktopConversationActions(
  BuildContext context,
  PartnerChatController chat,
  DesktopConversation conversation, {
  required VoidCallback loadOlder,
  required VoidCallback openHistory,
  required VoidCallback openInbox,
  VoidCallback? openCockpit,
}) => [
  if (!conversation.personal)
    AppOverflowMenuItem(
      icon: AppIcons.close,
      label: '结束远程查看',
      onTap: chat.desktop.close,
    ),
  if (conversation.personal) ...[
    AppOverflowMenuItem(
      icon: AppIcons.history,
      label: '手机旧记录',
      onTap: () => unawaited(
        openPhoneHistory(
          context,
          chat,
          openHistory: openHistory,
          openInbox: openInbox,
        ),
      ),
    ),
    ?_cockpitAction(chat, openCockpit),
    AppOverflowMenuItem(
      icon: AppIcons.taskInbox,
      label: '待处理事项',
      onTap: openInbox,
    ),
  ],
  if (supportsPhoneSchedules) _reminderDraft(context, chat),
  AppOverflowMenuItem(
    icon: AppIcons.search,
    label: '请负责人检查',
    onTap: () async {
      if (!context.mounted || chat.desktop.active != conversation) return;
      conversation.focus.unfocus();
      final pair = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => PartnerDesktopCheckPage(conversation: conversation),
        ),
      );
      if (pair == true &&
          context.mounted &&
          chat.desktop.active == conversation) {
        await requestDesktopPairing(context, chat, forChecks: true);
      }
    },
  ),
  if (conversation.canLoadOlder)
    AppOverflowMenuItem(
      icon: AppIcons.history,
      label: '查看更早消息',
      onTap: loadOlder,
    ),
  if (conversation.needsPairing)
    AppOverflowMenuItem(
      icon: AppIcons.partnerComputer,
      label: '与电脑配对',
      onTap: () => unawaited(requestDesktopPairing(context, chat)),
    ),
];

Future<void> confirmNewDesktopSend(
  BuildContext context,
  DesktopConversation conversation,
) async {
  final draft = conversation.field.text;
  final confirm = await AppConfirmDialog.show(
    context,
    title: '另发一条消息？',
    content: '电脑对话已有更新，上条消息可能已经送达。请先核对记录，以免重复发送。',
    confirmLabel: '另发一条',
  );
  if (context.mounted && confirm == true && conversation.field.text == draft) {
    await conversation.send(fresh: true);
  }
}
