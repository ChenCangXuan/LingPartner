/// 会话面板与已归档会话面板（契约 08 8.4.1 / 8.4.1c / 8.4.1d）。
///
/// 从 lib/ui/partner_conversation_page.dart 拆出（P3 笔 2）。
///
/// ## 面板只回传字符串
///
/// 面板不认识数据库、不认识运行器、不认识当前会话：它拿一份
/// [PartnerSessionsSnapshot] 画列表，把用户点的东西**原样回传**成字符串，
/// 判定与执行全留在调用方。这样「新建要落库再切」「归档要确认再切回主对话」
/// 这些有时序要求的动作不会跑进一个 StatelessWidget 里。
///
/// 回传值集合：kNewSessionSentinel / kArchivedSessionsSentinel /
/// 重命名动作串 / 归档动作串 / 会话 id。
///
/// ## 两枚动作前缀为什么保持私有
///
/// 双下划线前缀是为了防与真实 session id 撞车：改成 rename: 之后，任何一条
/// 恰好叫这个名字的用户会话都会被 startsWith 分支当成动作。前缀不出本文件，
/// 调用方用 [PartnerSessionsPanel.isRenameAction] 一族判定，不自己拼字符串。
library;

import 'package:flutter/material.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../data/partner_data_layer.dart';
import '../../present/session_list_rows.dart'
    show PartnerConversationHistoryEntry, PartnerSessionListEntry;
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_info_pill.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_sheet_content.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_toast.dart';
import '../../router/session_registry.dart'
    show
        PartnerArchivedSessionVersion,
        PartnerLocalSessionArchiveResult,
        PartnerSessionIds;
import 'partner_chat_controller.dart';
import 'partner_chat_history_loader.dart' show PartnerChatSessionsData;
import 'partner_conversation_history_page.dart';
import 'partner_chat_dialogs.dart';
import 'partner_chat_view_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

const String _kSessionRenameActionPrefix = '__rename__:';
const String _kSessionArchiveActionPrefix = '__archive__:';

/// 面板要画的那一份数据：由调用方查库、物化好再传进来。
class PartnerSessionsSnapshot {
  const PartnerSessionsSnapshot({
    required this.entries,
    required this.archivedEntries,
  });

  /// 常规列表（主对话置顶，其余按时间倒序）。
  final List<PartnerSessionListEntry> entries;

  /// 已归档列表；为空时面板不画「已归档（N）」入口。
  final List<PartnerSessionListEntry> archivedEntries;
}

/// 会话面板（契约 08 8.4.1c / 8.4.1d）。
class PartnerSessionsPanel {
  const PartnerSessionsPanel._();

  static Future<String?> show(
    BuildContext context, {
    required PartnerSessionsSnapshot snapshot,
    required String currentSessionId,
  }) {
    final List<PartnerSessionListEntry> entries = snapshot.entries;
    final List<PartnerSessionListEntry> archivedEntries =
        snapshot.archivedEntries;
    final bool hasArchived = archivedEntries.isNotEmpty;
    final int headerCount = hasArchived ? 1 : 0;
    return AppCenterDialog.showWithTitle<String>(
      context,
      title: '会话',
      child: ListView.builder(
        // shrinkWrap + 不可滚：外层弹窗自己带滚动容器，这里再滚一层会抢手势，
        // 且会把「弹窗高度自适应内容」变成「恒占 70%」。
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: entries.length + headerCount,

        itemBuilder: (BuildContext ctx, int i) {
          final PartnerTokenColors tokens = ctx.tokenColors;
          // 已归档旧信只在只读列表里标注，不再作为新建或切换入口。
          if (hasArchived && i == 0) {
            return AppSheetRow(
              key: const ValueKey<String>('session-archived-entry'),
              leading: Icon(
                AppIcons.archive,
                size: AppIconSize.md,
                color: tokens.textSecondary,
              ),
              title: const Text('已归档'),
              // 计数走胶囊而不是括号数字：括号数字是行内文字，读起来像
              // 标题的一部分；胶囊是独立元素，扫一眼就知道是个数
              // （契约 §8.12e.3）。
              trailing: AppInfoPill(
                label: '${archivedEntries.length}',
                tone: AppInfoPillTone.tertiary,
              ),
              onTap: () =>
                  Navigator.of(ctx).pop<String>(kArchivedSessionsSentinel),
            );
          }
          final PartnerSessionListEntry entry = entries[i - headerCount];
          final bool selected = entry.id == currentSessionId;
          return Semantics(
            selected: selected,
            child: AppSheetRow(
              key: ValueKey<String>('session-row-${entry.id}'),
              title: Text(entry.title),
              subtitle: _SessionTileSubtitle(entry: entry),
              trailing: selected
                  ? Tooltip(
                      message: '当前会话',
                      child: Icon(
                        AppIcons.checkCircle,
                        size: AppIconSize.sm,
                        color: tokens.primaryText,
                      ),
                    )
                  : null,
              onTap: () => Navigator.of(ctx).pop<String>(entry.id),
            ),
          );
        },
      ),
    );
  }

  /// 回传值是否是「重命名这条」。
  static bool isRenameAction(String picked) =>
      picked.startsWith(_kSessionRenameActionPrefix);

  /// 从「重命名这条」的回传值里取出会话 id。
  static String renameTargetId(String picked) =>
      picked.substring(_kSessionRenameActionPrefix.length);

  /// 回传值是否是「归档这条」。
  static bool isArchiveAction(String picked) =>
      picked.startsWith(_kSessionArchiveActionPrefix);

  /// 从「归档这条」的回传值里取出会话 id。
  static String archiveTargetId(String picked) =>
      picked.substring(_kSessionArchiveActionPrefix.length);
}

/// 已归档会话二级面板：每行只给「删除」，点中就把会话 id 回传。
class PartnerArchivedSessionsPanel {
  const PartnerArchivedSessionsPanel._();

  static Future<String?> show(
    BuildContext context, {
    required List<PartnerSessionListEntry> entries,
  }) {
    return AppCenterDialog.showWithTitle<String>(
      context,
      title: '已归档会话',
      child: entries.isEmpty
          ? const Padding(
              padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
              child: Text('没有已归档的会话。'),
            )
          : ListView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: entries.length,

              itemBuilder: (BuildContext ctx, int i) {
                final PartnerSessionListEntry entry = entries[i];
                return AppSheetRow(
                  key: ValueKey<String>('session-archived-row-${entry.id}'),
                  title: Text(entry.title),
                  subtitle: _SessionTileSubtitle(entry: entry),
                  trailing: AppButton(
                    key: ValueKey<String>(
                      'session-archived-delete-${entry.id}',
                    ),
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    corner: AppButtonCorner.dialog,
                    label: '删除',
                    onPressed: () => Navigator.of(ctx).pop<String>(entry.id),
                  ),
                );
              },
            ),
    );
  }
}

/// 两个面板共用的副标题：摘要一行 + 时间。
class _SessionTileSubtitle extends StatelessWidget {
  const _SessionTileSubtitle({required this.entry});

  final PartnerSessionListEntry entry;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(entry.summary, maxLines: 1, overflow: TextOverflow.ellipsis),
        Text(entry.timeLabel),
      ],
    );
  }
}

typedef _HistoryView = ({int epoch, String personaKey});

/// Coordinates the existing history dialogs without owning any persistence.
class PartnerSessionPanelFlow {
  const PartnerSessionPanelFlow({
    required this.context,
    required this.controller,
    required this.isHostCurrent,
    required this.isHostVisible,
  });

  final BuildContext context;
  final PartnerChatController controller;
  final bool Function() isHostCurrent;
  final bool Function() isHostVisible;
  _HistoryView get _view => (
    epoch: controller.historyActions.viewEpoch,
    personaKey: controller.personaKey,
  );

  bool _sameHistoryView(_HistoryView expected) =>
      context.mounted &&
      isHostCurrent() &&
      controller.attached &&
      _view == expected;

  bool _canShow(_HistoryView expected) =>
      _sameHistoryView(expected) && isHostVisible();

  Future<void> open() async {
    await openConversationHistory();
  }

  /// 唯一伙伴往来入口：只查本机旧档，不切换当前会话。
  Future<void> openConversationHistory({String? legacySessionId}) async {
    final view = _view;
    if (!_canShow(view)) return;
    final String expectedMain = PartnerSessionIds.mainConversationFor(
      view.personaKey,
    );
    if (controller.sessionId != expectedMain ||
        controller.mainSessionId != expectedMain) {
      AppCenterDialog.showWithTitle<void>(
        context,
        title: '往来',
        child: const Padding(
          padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
          child: Text('当前主聊身份没有核实，往来暂时不可用。'),
        ),
      );
      return;
    }
    final PartnerDataLayer? expectedLayer =
        AppRuntimeContainer.instance.partnerDataLayer;
    final PartnerConversationHistoryIdentity expectedIdentity =
        PartnerConversationHistoryIdentity.capture(
          ownerPersonaKey: view.personaKey,
          mainSessionId: expectedMain,
          dataLayer: expectedLayer,
        );
    final List<PartnerConversationHistoryEntry>? entries = await controller
        .loadConversationHistoryFor(
          ownerPersonaKey: view.personaKey,
          expectedMainSessionId: expectedMain,
          expectedDataLayer: expectedLayer,
          isStillCurrent: () =>
              _canShow(view) &&
              expectedIdentity.isCurrent() &&
              controller.sessionId == expectedMain &&
              controller.mainSessionId == expectedMain,
        );
    if (!_canShow(view) || !expectedIdentity.isCurrent()) return;
    if (!context.mounted) return;
    if (entries == null) {
      AppCenterDialog.showWithTitle<void>(
        context,
        title: '往来',
        child: const Padding(
          padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
          child: Text('本机往来暂时不可用，请稍后再试。'),
        ),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PartnerConversationHistoryPage(
          ownerPersonaKey: view.personaKey,
          mainSessionId: expectedMain,
          entries: entries,
          dataLayer: expectedLayer,
          identity: expectedIdentity,
          initialSessionId: legacySessionId,
          onQuoteIntoCurrentConversation: (String quote) {
            if (!context.mounted ||
                !isHostCurrent() ||
                controller.sessionId != expectedMain ||
                controller.mainSessionId != expectedMain) {
              return;
            }
            controller.carryLegacyQuoteIntoComposer(quote);
          },
          loadDetail: (String sessionId) =>
              controller.loadConversationHistoryDetailFor(
                ownerPersonaKey: view.personaKey,
                targetId: sessionId,
                expectedMainSessionId: expectedMain,
                expectedDataLayer: expectedLayer,
                isStillCurrent: expectedIdentity.isCurrent,
              ),
        ),
      ),
    );
    if (!_canShow(view)) return;
    if (controller.sessionId != expectedMain ||
        controller.mainSessionId != expectedMain) {
      return;
    }
  }

  /// 旧链接按原伙伴旧档打开原文，找不到时保持原范围提示，不切走主聊。
  Future<void> openLegacyConversation(String legacySessionId) =>
      openConversationHistory(legacySessionId: legacySessionId);

  Future<void> rename(String targetId, String currentTitle) async {
    final view = _view;
    if (!_canShow(view)) return;
    final String? renamed = await PartnerSessionRenameDialog.show(
      context,
      initialName: currentTitle,
      onSave: (String title) => _sameHistoryView(view)
          ? controller.historyActions.rename(targetId, title)
          : Future<bool>.value(false),
    );
    if (renamed != null && _canShow(view)) {
      await open();
    }
  }

  Future<void> archive(String targetId) async {
    final view = _view;
    if (!_canShow(view)) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '归档这个会话？',
      content: '归档后它从列表里消失，对话记录还留着。',
      destructive: false,
      rootKey: const ValueKey<String>('session-archive-confirm'),
      confirmKey: const ValueKey<String>('session-archive-confirm-ok'),
      cancelKey: const ValueKey<String>('session-archive-confirm-cancel'),
    );
    if (confirmed != true || !_sameHistoryView(view)) return;
    final result = await controller.historyActions.archive(targetId);
    final resultEpoch = result.viewEpoch;
    if (resultEpoch == null ||
        !_canShow((epoch: resultEpoch, personaKey: view.personaKey))) {
      return;
    }
    switch (result.result) {
      case PartnerLocalSessionArchiveResult.archived:
        await open();
      case PartnerLocalSessionArchiveResult.alreadyArchived:
        if (!context.mounted) return;
        AppToast.show(context, message: '这条会话已经归档。', type: ToastType.hint);
        await open();
      case PartnerLocalSessionArchiveResult.failed:
        if (!context.mounted) return;
        AppToast.show(
          context,
          message: '归档没成功，当前对话没有切换。',
          type: ToastType.hint,
        );
    }
  }

  Future<void> openArchived() async {
    final view = _view;
    while (_canShow(view)) {
      final data = await controller.loadSessions();
      if (data == null || !_canShow(view)) return;
      if (!context.mounted) return;
      final id = await PartnerArchivedSessionsPanel.show(
        context,
        entries: data.archivedEntries,
      );
      if (id == null || !_canShow(view)) return;
      final version = _archiveVersion(data, id);
      if (version != null) await _confirmDelete(id, view, version);
    }
  }

  PartnerArchivedSessionVersion? _archiveVersion(
    PartnerChatSessionsData data,
    String targetId,
  ) {
    if (!data.archivedEntries.any((entry) => entry.id == targetId)) return null;
    for (final row in data.rows) {
      final archivedAt = row.archivedAt;
      if (row.id == targetId &&
          archivedAt != null &&
          archivedAt.trim().isNotEmpty) {
        return (createdAt: row.createdAt, archivedAt: archivedAt);
      }
    }
    return null;
  }

  Future<void> deleteArchived(String targetId) async {
    final view = _view;
    final data = await controller.loadSessions();
    if (data == null || !_canShow(view)) return;
    final version = _archiveVersion(data, targetId);
    if (version == null) return;
    await _confirmDelete(targetId, view, version);
    if (_canShow(view)) await openArchived();
  }

  Future<void> _confirmDelete(
    String targetId,
    _HistoryView view,
    PartnerArchivedSessionVersion expected,
  ) async {
    if (!_canShow(view)) return;
    final confirmed = await AppConfirmDialog.show(
      context,
      title: '永久删除这个会话？',
      content: '只删除此设备保存的会话和对话记录，不会删除电脑端的会话。',
      destructive: true,
      irreversible: true,
      rootKey: const ValueKey<String>('session-delete-confirm'),
      confirmKey: const ValueKey<String>('session-delete-confirm-ok'),
      cancelKey: const ValueKey<String>('session-delete-confirm-cancel'),
    );
    if (confirmed != true || !_sameHistoryView(view)) return;
    final deleted = await controller.deleteArchivedSession(targetId, expected);
    if (deleted || !_canShow(view)) return;
    if (!context.mounted) return;
    AppToast.show(context, message: '删除没成功，稍后再试一次。', type: ToastType.hint);
  }
}
