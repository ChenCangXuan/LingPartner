import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_typography.dart';
import '../../ui/partner/partner_chat_view_models.dart';
import '../../ui/partner/partner_collection.dart' show CollectionOpen;
import '../../ui/partner/partner_context_anchor.dart';
import '../../ui/partner/partner_todo_preview.dart' show PartnerTodoEdit;
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_top_bar.dart';
import '../../widgets/common/app_top_bar_action_surface.dart';
import '../../widgets/common/partner_model_manager.dart' show ModelCommand;
import '../../widgets/common/partner_surface.dart';
import 'desktop_partner_composer.dart';
import 'desktop_partner_conversation.dart';

export '../../ui/partner/partner_chat_view_models.dart'
    show PartnerMessage, PartnerSeatVm;
export 'desktop_partner_attachments.dart' show DesktopPartnerAttachment;
export 'desktop_partner_composer.dart'
    show DesktopPartnerDraft, DesktopPartnerSender, DesktopSendNotice;

/// The host owns the transcript. Never infer a successful turn from a draft.
class DesktopPartnerPage extends StatefulWidget {
  const DesktopPartnerPage({
    super.key,
    required this.onDirectory,
    this.floating,
    required this.onPair,
    required this.onSettings,
    required this.onAssign,
    this.history = const [],
    this.onSend,
    this.models,
    this.notice,
    this.onRetry,
    this.phonePending = 0,
    this.onReviewPhone,
    this.reminder,
    this.onReminder,
    this.onDismissReminder,
    this.onSnoozeReminder,
    this.snoozing = false,
    this.partnerName,
    this.userName,
    this.avatar,
    this.seat,
    this.status,
    this.onProfile,
    this.onHistory,
    this.onConfirmCard,
    this.onCancelCard,
    this.onUndoBatch,
    this.todoEdit,
    this.onOpenReference,
    this.openCollection,
    this.pickAttachments,
    this.onToggleReadAloud,
    this.readAloud = false,
  });

  final VoidCallback? onDirectory;
  final ({
    bool pinned,
    VoidCallback pin,
    VoidCallback expand,
    VoidCallback close,
  })?
  floating;
  final VoidCallback onPair;
  final VoidCallback onSettings;
  final ValueChanged<String> onAssign;
  final List<PartnerMessage> history;
  final DesktopPartnerSender? onSend;
  final ModelCommand? models;
  final String? notice;
  final VoidCallback? onRetry;
  final int phonePending;
  final VoidCallback? onReviewPhone, onReminder, onDismissReminder;
  final String? reminder;
  final VoidCallback? onSnoozeReminder;
  final bool snoozing;
  final String? partnerName;
  final String? userName;
  final Widget? avatar;
  final PartnerSeatVm? seat;
  final String? status;
  final VoidCallback? onProfile;
  final VoidCallback? onHistory;
  final ValueChanged<String>? onConfirmCard;
  final ValueChanged<String>? onCancelCard;
  final Future<void> Function(String)? onUndoBatch;
  final PartnerTodoEdit? Function(PartnerMessage message)? todoEdit;
  final ValueChanged<PartnerContextAnchor>? onOpenReference;
  final CollectionOpen? openCollection;
  final DesktopPartnerPicker? pickAttachments;
  final VoidCallback? onToggleReadAloud;
  final bool readAloud;

  @override
  DesktopPartnerPageState createState() => DesktopPartnerPageState();
}

class DesktopPartnerPageState extends State<DesktopPartnerPage> {
  final _composer = GlobalKey<DesktopPartnerComposerState>();
  final _conversation = GlobalKey<DesktopPartnerConversationState>();

  /// A title from another page is a removable citation, never a fabricated ID.
  void askAbout(String title, {String? workId}) {
    if (title.trim().isEmpty) return;
    _composer.currentState?.askAbout(title.trim(), workId: workId);
  }

  bool get hasDraft => _composer.currentState?.hasDraft ?? false;
  void focusInput() => _composer.currentState?.focusInput();
  Future<void> attachFiles(List<String> paths) async {
    await _composer.currentState?.attachFiles(paths);
  }

  bool transferTo(DesktopPartnerPageState target) {
    final next = target._composer.currentState;
    return next != null && (_composer.currentState?.transferTo(next) ?? true);
  }

  Widget _reminder(String title, bool compact) {
    final task = PartnerActionRow(
      icon: AppIcons.calendarDays,
      title: title,
      subtitle: '到时间了',
      onTap: widget.snoozing ? null : widget.onReminder,
    );
    final actions = [
      if (widget.onSnoozeReminder case final snooze?)
        AppButton(
          label: '10 分钟后再提醒',
          variant: AppButtonVariant.neutralText,
          loading: widget.snoozing,
          loadingLabel: '正在保存',
          onPressed: snooze,
        ),
      AppButton(
        label: '知道了',
        variant: AppButtonVariant.neutralText,
        onPressed: widget.snoozing ? null : widget.onDismissReminder,
      ),
    ];
    if (compact && widget.onSnoozeReminder != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          task,
          Wrap(alignment: WrapAlignment.end, children: actions),
        ],
      );
    }
    return Row(
      children: [
        Expanded(child: task),
        ...actions,
      ],
    );
  }

  void _assign() => _composer.currentState?.assign();
  void _attach() => _composer.currentState?.pickFiles();

  @override
  Widget build(BuildContext context) {
    return Material(
      color: context.tokenColors.surfaceBase,
      child: LayoutBuilder(
        builder: (context, bounds) {
          final compact = bounds.maxWidth < 620 || bounds.maxHeight < 510;
          final floating = widget.floating != null;
          final gutter = floating || compact
              ? AppSpacing.pageMargin
              : AppSpacing.xxl;
          const edge = PartnerChatMetrics.pageMargin;
          final inset = gutter - edge;
          final bottom = floating
              ? gutter
              : compact
              ? AppSpacing.md
              : AppSpacing.xl;
          return Stack(
            fit: StackFit.expand,
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: PartnerLayout.readable + 2 * gutter,
                  ),
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: inset),
                    child: Column(
                      children: [
                        Expanded(
                          child: DesktopPartnerConversation(
                            key: _conversation,
                            floating: floating,
                            compact: compact,
                            messages: widget.history,
                            name: widget.partnerName,
                            avatar: widget.avatar,
                            seat: widget.seat,
                            status: widget.status,
                            onProfile: widget.onProfile ?? widget.onSettings,
                            onConfirmCard: widget.onConfirmCard,
                            onCancelCard: widget.onCancelCard,
                            onUndoBatch: widget.onUndoBatch,
                            todoEdit: widget.todoEdit,
                            onOpenReference: widget.onOpenReference,
                            openCollection: widget.openCollection,
                            onQuote: (quote) =>
                                _composer.currentState?.quote(quote),
                            empty: _Welcome(
                              userName: widget.userName,
                              compact: compact,
                              onAssign: _assign,
                              onAttach: _attach,
                              onPair: widget.onPair,
                              showPair: widget.onSend == null,
                            ),
                          ),
                        ),
                        if (widget.reminder case final title?)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: edge,
                            ),
                            child: _reminder(title, bounds.maxWidth < 520),
                          ),
                        if (widget.phonePending > 0)
                          Padding(
                            padding: const EdgeInsets.only(
                              bottom: AppSpacing.sm,
                            ),
                            child: AppButton(
                              icon: AppIcons.smartphone,
                              label: '手机发来 ${widget.phonePending} 件事，等你确认',
                              onPressed: widget.onReviewPhone,
                              variant: AppButtonVariant.neutral,
                            ),
                          ),
                        if (widget.notice case final message?)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: edge,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    message,
                                    style: context.textTheme.bodySmall
                                        ?.copyWith(
                                          color:
                                              context.tokenColors.statusWarning,
                                        ),
                                  ),
                                ),
                                AppButton(
                                  label: '刷新',
                                  variant: AppButtonVariant.neutralText,
                                  onPressed: widget.onRetry,
                                ),
                              ],
                            ),
                          ),
                        Padding(
                          padding: EdgeInsets.only(
                            left: edge,
                            right: edge,
                            bottom: bottom,
                          ),
                          child: DesktopPartnerComposer(
                            key: _composer,
                            onAssign: widget.onAssign,
                            onSettings: widget.onSettings,
                            onSend: widget.onSend,
                            models: widget.models,
                            onSent: () =>
                                _conversation.currentState?.showLatest(),
                            pickAttachments: widget.pickAttachments,
                            showSetup:
                                widget.history.isEmpty && widget.onSend == null,
                            availableHeight: bounds.maxHeight,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (widget.floating case final controls?)
                Positioned(
                  top: gutter,
                  left: gutter,
                  child: AppTopBarPair(
                    key: const ValueKey('desktop.quickChat.windowActions'),
                    left: AppTopBarButton(
                      icon: AppIcons.maximize,
                      tooltip: '展开到伙伴对话',
                      onPressed: controls.expand,
                    ),
                    right: AppTopBarButton(
                      icon: controls.pinned ? AppIcons.pinBold : AppIcons.pin,
                      tooltip: controls.pinned ? '取消置顶' : '置顶快聊',
                      onPressed: controls.pin,
                    ),
                  ),
                )
              else if (widget.onDirectory != null)
                Positioned(
                  top: AppSpacing.sm,
                  left: AppSpacing.md,
                  child: AppButton.iconButton(
                    iconData: AppIcons.panelLeft,
                    semanticLabel: '伙伴目录',
                    onPressed: widget.onDirectory,
                  ),
                ),
              Positioned(
                top: floating ? gutter : AppSpacing.sm,
                right: floating ? gutter : AppSpacing.md,
                child: _tools(bounds.maxWidth),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _tools(double width) {
    final voice = widget.onToggleReadAloud;
    final voiceIcon = widget.readAloud
        ? AppIcons.readAloudActive
        : AppIcons.readAloudOff;
    final voiceLabel = widget.readAloud ? '关闭朗读' : '打开朗读';
    final controls = widget.floating;
    final showAction = controls == null && width >= PartnerLayout.compact;
    final menu = AppOverflowMenu(
      tooltip: '对话选项',
      triggerStyle: controls == null
          ? AppOverflowMenuTriggerStyle.standard
          : AppOverflowMenuTriggerStyle.groupedTopBar,
      items: [
        AppOverflowMenuItem(
          icon: AppIcons.user,
          label: '伙伴信息',
          onTap: widget.onProfile ?? widget.onSettings,
        ),
        if (widget.onHistory case final history?)
          AppOverflowMenuItem(
            icon: AppIcons.history,
            label: '查往来',
            onTap: history,
          ),
        AppOverflowMenuItem(
          icon: AppIcons.partnerWorkline,
          label: '交办一件事',
          onTap: _assign,
        ),
        if (!showAction && voice != null)
          AppOverflowMenuItem(icon: voiceIcon, label: voiceLabel, onTap: voice),
        AppOverflowMenuItem(
          icon: AppIcons.smartphone,
          label: '配对手机',
          onTap: widget.onPair,
        ),
        AppOverflowMenuItem(
          icon: AppIcons.navSettings,
          label: '设备与设置',
          onTap: widget.onSettings,
        ),
      ],
      child: controls == null
          ? null
          : const AppTopBarButton(
              icon: AppIcons.more,
              tooltip: '对话选项',
              surface: AppTopBarButtonSurface.plain,
              isMenuTrigger: true,
            ),
    );
    if (controls != null) {
      return AppTopBarActionGroup(
        key: const ValueKey('desktop.quickChat.chatActions'),
        left: menu,
        right: AppTopBarButton(
          icon: AppIcons.close,
          tooltip: '收起快聊',
          surface: AppTopBarButtonSurface.plain,
          onPressed: controls.close,
        ),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showAction && voice != null)
          AppButton.iconButton(
            iconData: voiceIcon,
            semanticLabel: voiceLabel,
            onPressed: voice,
          ),
        menu,
      ],
    );
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome({
    required this.userName,
    required this.compact,
    required this.onAssign,
    required this.onAttach,
    required this.onPair,
    required this.showPair,
  });

  final String? userName;
  final bool compact;
  final VoidCallback onAssign;
  final VoidCallback onAttach;
  final VoidCallback onPair;
  final bool showPair;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final name = userName?.trim() ?? '';
    Widget action(IconData icon, String label, VoidCallback onTap) => AppButton(
      variant: AppButtonVariant.neutral,
      icon: icon,
      label: label,
      onPressed: onTap,
    );

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.sm,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (name.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                child: Text(
                  '你好，$name',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PartnerTypography.chatBodyStyle(colors.textSecondary),
                ),
              ),
            Text(
              '今天想一起做点什么？',
              textAlign: TextAlign.center,
              style: context.textTheme.headlineSmall?.copyWith(
                fontSize: compact ? PartnerTypography.uiTitle : null,
                fontFamily: PartnerTypography.fontFamilySans,
                fontWeight: FontWeight.w600,
                color: colors.textPrimary,
              ),
            ),
            SizedBox(height: compact ? AppSpacing.lg : AppSpacing.xl),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              children: [
                action(AppIcons.partnerWorkline, '交办一件事', onAssign),
                action(AppIcons.paperclip, '一起看份资料', onAttach),
              ],
            ),
            if (!showPair && !compact) ...[
              const SizedBox(height: AppSpacing.lg),
              Text(
                '试着说「按这份报价做一张预算表，附上费用说明」',
                textAlign: TextAlign.center,
                style: context.textTheme.bodySmall?.copyWith(
                  color: colors.textSecondary,
                ),
              ),
            ],
            if (showPair) ...[
              const SizedBox(height: AppSpacing.md),
              AppButton(
                variant: AppButtonVariant.neutralText,
                icon: AppIcons.smartphone,
                label: '接回手机上的伙伴',
                onPressed: onPair,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
