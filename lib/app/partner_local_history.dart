import 'package:flutter/material.dart';

import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../ui/partner/partner_chat_controller.dart';
import '../widgets/common/app_top_bar.dart';

/// 仅展示旧手机会话和本机原稿；不挂发送器、不拼接对话、不提交旧提案。
Future<void> openPhoneHistory(
  BuildContext context,
  PartnerChatController chat, {
  required VoidCallback openHistory,
  required VoidCallback openInbox,
}) async {
  final current = chat.desktop.active;
  final owner = chat.personaKey;
  final session = chat.sessionId;
  final layer = chat.services.dataLayer;
  // 手机原记录属于当前伙伴和本机库，没有电脑对话也能打开；从电脑对话进来
  // 时仍跟住那一次配对和会话，切换后不再展示。
  bool valid() =>
      chat.attached &&
      owner == chat.personaKey &&
      session == chat.sessionId &&
      layer == chat.services.dataLayer &&
      (current == null || chat.desktop.active == current);
  if (!valid()) return;
  current?.focus.unfocus();
  final details = current == null
      ? null
      : await chat.desktop.entry?.inspect(owner, session);
  if (!context.mounted || !valid()) return;
  final action = await Navigator.of(context).push<String>(
    MaterialPageRoute(
      builder: (page) => Scaffold(
        body: Column(
          children: [
            AppTopBar(
              title: '手机旧记录',
              leading: AppTopBarButton.back(page, liftSurface: true),
            ),
            Expanded(
              child: SafeArea(
                top: false,
                child: ListenableBuilder(
                  listenable: Listenable.merge([chat.desktop, chat.messages]),
                  builder: (_, _) {
                    if (!valid()) {
                      return const Center(child: Text('账号或伙伴有变化，请返回后再打开。'));
                    }
                    final draft = chat.draftController?.text ?? '';
                    final anchor = chat.contextAnchor.value;
                    final files = chat.stagedAttachments.value;
                    final history = chat.messages.value;
                    final theme = Theme.of(page).textTheme;
                    return ListView(
                      padding: const EdgeInsets.all(AppSpacing.lg),
                      children: [
                        Text('这些内容只保存在这部手机上。', style: theme.bodyMedium),
                        if (draft.isNotEmpty ||
                            files.isNotEmpty ||
                            anchor != null) ...[
                          const SizedBox(height: AppSpacing.lg),
                          Text('未发送的草稿', style: theme.titleMedium),
                          if (anchor != null) Text('引用 · ${anchor.title}'),
                          if (draft.isNotEmpty) SelectableText(draft),
                          for (final file in files) Text(file.name),
                          const Divider(height: AppSpacing.xl),
                        ],
                        if (details?.contains('待答或待确认事项') == true)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('待答或待确认事项'),
                            trailing: const Icon(AppIcons.chevronRight),
                            onTap: () => Navigator.of(page).pop('asks'),
                          ),
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('查看往来记录'),
                          trailing: const Icon(AppIcons.chevronRight),
                          onTap: () => Navigator.of(page).pop('history'),
                        ),
                        if (history.isNotEmpty)
                          Text('本机对话', style: theme.titleMedium),
                        for (final message in history) ...[
                          const SizedBox(height: AppSpacing.md),
                          Text(
                            message.fromPartner ? '伙伴' : '我',
                            style: theme.labelMedium,
                          ),
                          if (message.text.isNotEmpty)
                            SelectableText(message.text),
                          for (final file in message.attachments)
                            Text(file.name),
                        ],
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  if (!context.mounted || !valid()) return;
  if (action == 'history') openHistory();
  if (action == 'asks') openInbox();
}
