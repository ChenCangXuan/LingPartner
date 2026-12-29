/// 后台任务浮卡子组件：双端分段头区（「电脑 | 手机」+「执行会话 ›」）与可直停行卡。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/utils/task_date_utils.dart';
import '../../devtest/automation_keys.dart';
import 'partner_active_session_controller.dart';
import 'partner_active_session_panel.dart';

/// 后台任务浮卡所选分栏：电脑端 Worker / 手机端 Worker。
enum WorkerPanelTab { remote, local }

/// 顶栏一体头区：左侧「电脑 | 手机」圆石双段开关，右侧主色微胶囊「执行会话 ›」。
class WorkerPanelHeader extends StatelessWidget {
  const WorkerPanelHeader({
    super.key,
    required this.selectedTab,
    required this.onlineHostCount,
    required this.remoteRunningCount,
    required this.localRunningCount,
    required this.onSelectTab,
    required this.onOpenRemote,
  });

  final WorkerPanelTab selectedTab;
  final int onlineHostCount;
  final int remoteRunningCount;
  final int localRunningCount;
  final ValueChanged<WorkerPanelTab> onSelectTab;
  final VoidCallback onOpenRemote;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Row(
      children: <Widget>[
        Container(
          padding: const EdgeInsets.all(AppSpacing.half),
          decoration: smoothDecoration(
            color: tokens.surfaceSunken,
            borderRadius: AppRadius.borderFull,
            borderColor: tokens.dividerSubtle,
            borderWidth: AppSpacing.dividerWidth,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _TabPill(
                key: const ValueKey<String>('worker_panel_tab_remote'),
                label: remoteRunningCount > 0 ? '电脑 $remoteRunningCount' : '电脑',
                selected: selectedTab == WorkerPanelTab.remote,
                statusDotColor: onlineHostCount > 0
                    ? SemanticColors.successOf(context)
                    : null,
                onTap: () => onSelectTab(WorkerPanelTab.remote),
              ),
              const SizedBox(width: AppSpacing.half),
              _TabPill(
                key: const ValueKey<String>('worker_panel_tab_local'),
                label: localRunningCount > 0 ? '手机 $localRunningCount' : '手机',
                selected: selectedTab == WorkerPanelTab.local,
                statusDotColor: localRunningCount > 0
                    ? SemanticColors.successOf(context)
                    : null,
                onTap: () => onSelectTab(WorkerPanelTab.local),
              ),
            ],
          ),
        ),
        const Spacer(),
        const SizedBox(width: AppSpacing.sm),
        Material(
          color: Colors.transparent,
          shape: SmoothRectangleBorder(borderRadius: AppRadius.borderFull),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: AutomationKeys.partnerActiveSessionOpenRemote,
            customBorder: SmoothRectangleBorder(
              borderRadius: AppRadius.borderFull,
            ),
            onTap: onOpenRemote,
            child: Ink(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm,
                vertical: AppSpacing.s1_5,
              ),
              decoration: smoothDecoration(
                color: tokens.primaryTint1,
                borderRadius: AppRadius.borderFull,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    '执行会话',
                    style: TextStyle(
                      fontSize: PartnerTypography.caption,
                      fontWeight: FontWeight.w500,
                      color: tokens.primaryText,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.half),
                  Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.xxs,
                    color: tokens.primaryText,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _TabPill extends StatelessWidget {
  const _TabPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.statusDotColor,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? statusDotColor;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Material(
      color: Colors.transparent,
      shape: SmoothRectangleBorder(borderRadius: AppRadius.borderFull),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        customBorder: SmoothRectangleBorder(borderRadius: AppRadius.borderFull),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm + AppSpacing.half,
            vertical: AppSpacing.s1_5,
          ),
          decoration: smoothDecoration(
            color: selected ? tokens.surfaceCard : Colors.transparent,
            borderRadius: AppRadius.borderFull,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (statusDotColor != null) ...<Widget>[
                Container(
                  width: ActiveSessionPanelTokens.statusDotSize,
                  height: ActiveSessionPanelTokens.statusDotSize,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: statusDotColor,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? tokens.textPrimary : tokens.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 分组抬头。
class WorkerPanelGroupLabel extends StatelessWidget {
  const WorkerPanelGroupLabel({super.key, required this.label});

  final String? label;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(
        left: AppSpacing.xs,
        top: AppSpacing.xs,
      ),
      child: Text(
        label ?? '',
        style: TextStyle(
          fontSize: PartnerTypography.caption,
          fontWeight: FontWeight.w500,
          color: tokens.textTertiary,
        ),
      ),
    );
  }
}

/// 同心 12dp 柔底行卡：支持运行态右侧一键停止按钮与未读左滑标已读。
class WorkerPanelSessionRow extends StatelessWidget {
  const WorkerPanelSessionRow({
    super.key,
    required this.item,
    required this.stopping,
    required this.onTap,
    required this.onMarkRead,
    this.onStop,
  });

  final ActiveSessionItem item;
  final bool stopping;
  final VoidCallback onTap;
  final VoidCallback onMarkRead;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final BorderRadius cardRadius = BorderRadius.circular(
      context.shape.radiusXl,
    );
    final Color cardFill =
        item.status == ActiveSessionStatus.awaitingUser && item.unread
        ? tokens.primaryTint1
        : tokens.surfaceRaised;
    final bool canStop =
        !item.isHistory &&
        item.status == ActiveSessionStatus.running &&
        onStop != null;
    // 第二行 = 状态词 + 最近一次活动时间；时间取不到就只给状态词，不拿别的时刻顶替。
    final String? progressText = item.progressLabel?.trim();
    final String? activityText =
        item.mission?.lastActivityAt?.toLocal().toUiDateTime();
    final List<String> secondLine = <String>[
      if (progressText != null && progressText.isNotEmpty) progressText,
      ?activityText,
    ];

    final Widget row = Material(
      color: cardFill,
      shape: SmoothRectangleBorder(borderRadius: cardRadius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey<String>('active_session_row_${item.id}'),
        customBorder: SmoothRectangleBorder(borderRadius: cardRadius),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: ActiveSessionPanelTokens.rowMinHeight,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                ActiveSessionStatusDot(
                  status: item.status,
                  dimmed: !item.unread || item.isHistory,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: PartnerTypography.bodyMedium,
                          fontWeight: item.unread
                              ? FontWeight.w500
                              : FontWeight.w400,
                          color: item.unread
                              ? tokens.textPrimary
                              : tokens.readTitleColor,
                        ),
                      ),
                      if (secondLine.isNotEmpty) ...<Widget>[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  secondLine.join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: item.unread
                        ? tokens.textSecondary
                        : tokens.readBodyColor,
                  ),
                ),
              ],
                    ],
                  ),
                ),
                if (canStop) ...<Widget>[
                  const SizedBox(width: AppSpacing.sm),
                  _StopWorkerPebbleButton(
                    itemId: item.id,
                    stopping: stopping,
                    onPressed: stopping ? null : onStop,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    if (!item.unread) {
      return row;
    }
    return ClipSmoothRect(
      borderRadius: cardRadius,
      child: Dismissible(
        key: ValueKey<String>('active_session_dismiss_${item.id}'),
        direction: DismissDirection.endToStart,
        background: const SizedBox.shrink(),
        confirmDismiss: (DismissDirection _) async {
          onMarkRead();
          return false;
        },
        child: row,
      ),
    );
  }
}

class _StopWorkerPebbleButton extends StatelessWidget {
  const _StopWorkerPebbleButton({
    required this.itemId,
    required this.stopping,
    required this.onPressed,
  });

  final String itemId;
  final bool stopping;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color errorColor = SemanticColors.errorOf(context);
    return Tooltip(
      message: '停止此任务',
      child: Material(
        color: Colors.transparent,
        shape: SmoothRectangleBorder(borderRadius: AppRadius.borderFull),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey<String>('active_session_stop_$itemId'),
          customBorder: SmoothRectangleBorder(
            borderRadius: AppRadius.borderFull,
          ),
          onTap: onPressed,
          child: Ink(
            width: AppSpacing.xl,
            height: AppSpacing.xl,
            decoration: smoothDecoration(
              color: tokens.statusErrorTint,
              borderRadius: AppRadius.borderFull,
              borderColor: errorColor.withValues(alpha: 0.22),
              borderWidth: AppSpacing.dividerWidth,
            ),
            child: Center(
              child: stopping
                  ? SizedBox(
                      width: AppIconSize.xs,
                      height: AppIconSize.xs,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: errorColor,
                      ),
                    )
                  : Icon(
                      AppIcons.stop,
                      size: AppIconSize.xs,
                      color: errorColor,
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
