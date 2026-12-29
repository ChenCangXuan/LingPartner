/// 掌控驾驶舱「后台推进中」任务卡与已隐藏事项恢复区（并转出 `CockpitAskCard`）。
library;

import 'package:flutter/material.dart';

import '../../../../core/accessibility/motion_helper.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_radius.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_token_colors.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/theme/semantic_colors.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../ui/partner/partner_context_anchor.dart';
import '../../../../widgets/common/app_card.dart';
import '../../../../widgets/common/app_overflow_menu.dart';
import '../../../../widgets/common/app_tap_target.dart';
import '../../../../worker/mission_board_aggregator.dart';
import './cockpit_shared_widgets.dart';
import './cockpit_status_and_fast_track.dart';

export './cockpit_ask_card.dart' show CockpitAskCard;

part 'cockpit_running_readout.dart';

/// 运行项突出当前进度；手动结项不是交付验收，也不替代停止执行。
class CockpitRunningCard extends StatefulWidget {
  const CockpitRunningCard({
    super.key,
    required this.item,
    required this.busy,
    required this.now,
    required this.onAskPartner,
    required this.onMute,
    required this.onOpenDetail,
    required this.onComplete,
    this.completionScope,
    required this.onStop,
    this.onSendFastTrack,
  });

  final RootMissionItem item;
  final bool busy;
  final DateTime now;
  final void Function(PartnerContextAnchor anchor) onAskPartner;
  final VoidCallback onMute;
  final VoidCallback onOpenDetail;
  final VoidCallback onComplete;

  /// 仅让旧菜单失效，不重建整张卡片或清掉输入中的指令。
  final Record? completionScope;

  /// 菜单打开到选定之间，交付轮次、待办归属和允许结项的语境都须一致。
  static Record completionIdentity(RootMissionItem item) => (
    target: (
      item.id,
      item.assignmentId,
      item.isRemote,
      item.hostId,
      item.rootSessionId,
      item.canonicalTargetSessionId,
      item.isHandoffRerouted,
    ),
    report: (item.latestReportSeq, item.latestReportState, item.reopenCount),
    work: (
      item.activity,
      item.stopState,
      item.reviewState,
      item.mutedOnBoard,
      item.hasPendingAsk,
      item.childPendingAskCount,
      item.childSessionCount,
      item.dispatchFailureCode,
      item.isStoppedUnreported,
      item.linkedTaskId,
    ),
  );

  final VoidCallback onStop;
  final Future<bool> Function(RootMissionItem item, String instruction)?
  onSendFastTrack;

  @override
  State<CockpitRunningCard> createState() => _CockpitRunningCardState();
}

class _CockpitRunningCardState extends State<CockpitRunningCard> {
  bool _fastTrackExpanded = false;

  String _completionLabel(RootMissionItem item) {
    final pending = item.hasPendingAsk || item.childPendingAskCount > 0;
    final linked = item.linkedTaskId?.trim().isNotEmpty == true;
    final label = StringBuffer();
    if (item.stopState == 'requested') label.writeln('停止请求尚未确认');
    label.write('提前结项');
    if (pending) label.write('将结束未答复的提问');
    if (linked) label.write('并勾销关联待办');
    return label.toString();
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RootMissionItem item = widget.item;
    final String objectiveOrSummary = item.workpad.hasMeaningfulObjective
        ? item.workpad.objective.trim()
        : item.summary.trim();
    final readout = _RunningReadout(item);
    final String origin = <String>[
      item.isRemote ? '电脑端' : '手机本机',
      formatCockpitRelativeClock(item.updatedAt, widget.now),
    ].join(' · ');

    return AppCard(
      key: ValueKey<String>('cockpit_running_card_${item.id}'),
      inset: AppCardInset.none,
      selection: AppCardSelection.paper,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.half),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Stack(
              children: [
                AppTapTarget(
                  key: ValueKey<String>('cockpit_running_detail_${item.id}'),
                  borderRadius: BorderRadius.circular(
                    context.shape.listItemRadius,
                  ),
                  onTap: widget.onOpenDetail,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsetsDirectional.only(
                          end: CockpitCardTokens.actionTouchSize,
                        ),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minHeight: CockpitCardTokens.actionTouchSize,
                          ),
                          child: Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    item.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: PartnerTypography.cardTitle(
                                      tokens,
                                      size: PartnerTypography.bodyLarge,
                                      color: item.isRead
                                          ? tokens.readTitleColor
                                          : tokens.textPrimary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: AppSpacing.sm),
                                Icon(
                                  AppIcons.chevronRight,
                                  size: AppIconSize.sm,
                                  color: tokens.textTertiary,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      _RunningStatus(readout: readout, origin: origin),
                      _RunningReadingBody(
                        readout: readout,
                        objectiveOrSummary:
                            objectiveOrSummary == item.title.trim() ||
                                objectiveOrSummary == readout.focusText
                            ? ''
                            : objectiveOrSummary,
                      ),
                    ],
                  ),
                ),
                PositionedDirectional(
                  top: 0,
                  end: 0,
                  // Revoke stale menus without rebuilding the card or draft.
                  child: SizedBox.square(
                    dimension: CockpitCardTokens.actionTouchSize,
                    child: KeyedSubtree(
                      key: ValueKey((
                        CockpitRunningCard.completionIdentity(item),
                        widget.completionScope,
                        widget.busy,
                      )),
                      child: AppOverflowMenu(
                        key: ValueKey<String>(
                          'cockpit_running_menu_${item.id}',
                        ),
                        triggerIcon: AppIcons.more,
                        tooltip: '更多操作',
                        iconSize: AppIconSize.md,
                        items: [
                          AppOverflowMenuItem(
                            icon: AppIcons.eyeOff,
                            label: '不在看板显示',
                            onTap: widget.onMute,
                          ),
                          if (!widget.busy)
                            AppOverflowMenuItem(
                              dividerBefore: true,
                              label: _completionLabel(item),
                              trailing: Icon(
                                AppIcons.check,
                                key: ValueKey<String>(
                                  'cockpit_running_complete_${item.id}',
                                ),
                                size: AppIconSize.md,
                                color: tokens.textSecondary,
                              ),
                              onTap: widget.onComplete,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
            // 按需展开的一行紧致指令输入条（默认态卡内零 TextField）
            CockpitExpandingSheet(
              key: ValueKey<String>(
                'cockpit_running_fast_track_sheet_${item.id}',
              ),
              expanded: _fastTrackExpanded && widget.onSendFastTrack != null,
              child: Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                child: CockpitFastTrackInputBar(
                  item: item,
                  busy: widget.busy,
                  autofocus: true,
                  onSubmit: (String text) async {
                    final bool ok = await widget.onSendFastTrack!(item, text);
                    if (ok && mounted) {
                      setState(() => _fastTrackExpanded = false);
                    }
                    return ok;
                  },
                ),
              ),
            ),

            _RunningActions(
              collaboration: [
                if (widget.onSendFastTrack != null)
                  CockpitInlineAction(
                    key: ValueKey<String>(
                      'cockpit_running_fast_track_toggle_${item.id}',
                    ),
                    surfaceKey: ValueKey<String>(
                      'cockpit_running_fast_track_toggle_surface_${item.id}',
                    ),
                    icon: AppIcons.message,
                    label: _fastTrackExpanded ? '收起指令' : '发指令',
                    selected: _fastTrackExpanded,
                    onPressed: widget.busy
                        ? null
                        : () => setState(
                            () => _fastTrackExpanded = !_fastTrackExpanded,
                          ),
                  ),
                CockpitInlineAction(
                  key: ValueKey<String>('cockpit_running_ask_${item.id}'),
                  surfaceKey: ValueKey<String>(
                    'cockpit_running_ask_surface_${item.id}',
                  ),
                  icon: AppIcons.aiSpark,
                  label: '问伙伴',
                  onPressed: () => widget.onAskPartner(item.toContextAnchor()),
                ),
              ],
              stop: CockpitInlineAction(
                key: ValueKey<String>('cockpit_running_stop_${item.id}'),
                surfaceKey: ValueKey<String>(
                  'cockpit_running_stop_surface_${item.id}',
                ),
                icon: AppIcons.stop,
                label: '停止执行',
                onPressed: widget.busy ? null : widget.onStop,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 已隐藏事项折叠与恢复显示区。
class CockpitMutedExpansion extends StatelessWidget {
  const CockpitMutedExpansion({
    super.key,
    required this.muted,
    required this.expanded,
    required this.onToggleExpanded,
    required this.onRestore,
  });

  final List<RootMissionItem> muted;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final void Function(RootMissionItem item) onRestore;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppTapTarget(
          key: const ValueKey<String>('cockpit_muted_toggle'),
          borderRadius: BorderRadius.circular(context.shape.listItemRadius),
          onTap: onToggleExpanded,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.sm,
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  AppIcons.eyeOff,
                  size: AppIconSize.sm,
                  color: tokens.textTertiary,
                ),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  '已隐藏的事项（${muted.length}）',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    color: tokens.textSecondary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const Spacer(),
                Icon(
                  expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                  size: AppIconSize.sm,
                  color: tokens.textTertiary,
                ),
              ],
            ),
          ),
        ),
        if (MotionHelper.shouldReduceMotion(context))
          if (expanded)
            _buildMutedCard(context, tokens)
          else
            const SizedBox.shrink()
        else
          AnimatedSize(
            duration: MotionHelper.effectiveDuration(
              context,
              CockpitCardTokens.modeSwitchDuration,
            ),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: expanded
                ? _buildMutedCard(context, tokens)
                : const SizedBox.shrink(),
          ),
      ],
    );
  }

  Widget _buildMutedCard(BuildContext context, PartnerTokenColors tokens) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: AppSpacing.xs),
        AppCard(
          inset: AppCardInset.none,
          selection: AppCardSelection.paper,
          child: Column(
            children: <Widget>[
              for (int i = 0; i < muted.length; i++) ...<Widget>[
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.md,
                    vertical: AppSpacing.sm,
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        muted[i].isRemote
                            ? AppIcons.monitor
                            : AppIcons.smartphone,
                        size: AppIconSize.xs,
                        color: tokens.textTertiary,
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          muted[i].title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: PartnerTypography.cardTitle(
                            tokens,
                            size: PartnerTypography.bodySmall,
                            weight: FontWeight.w500,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      AppTapTarget(
                        key: ValueKey<String>(
                          'cockpit_muted_restore_${muted[i].id}',
                        ),
                        borderRadius: BorderRadius.circular(
                          context.shape.button,
                        ),
                        onTap: () => onRestore(muted[i]),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.xs,
                            vertical: AppSpacing.xs,
                          ),
                          child: Text(
                            '恢复显示',
                            style: TextStyle(
                              fontSize: PartnerTypography.caption,
                              fontWeight: FontWeight.w500,
                              color: tokens.primaryText,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (i < muted.length - 1)
                  Divider(
                    height: AppSpacing.hairline,
                    thickness: AppSpacing.dividerWidth,
                    indent: AppSpacing.md,
                    endIndent: AppSpacing.md,
                    color: tokens.dividerLine,
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
