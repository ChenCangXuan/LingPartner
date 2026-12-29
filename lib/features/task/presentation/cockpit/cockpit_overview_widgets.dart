/// 交办概览与待办提醒。
library;

import 'package:flutter/material.dart';

import '../../../../business/logical_day.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_token_colors.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/theme/cockpit_tokens.dart';
import '../../../../core/theme/folio_tokens.dart';
import '../../../../widgets/common/app_tap_target.dart';

/// 顶部平静状态横幅卡（当前无待拍板/待验收/运行中事项时展示）。
class CockpitCalmStateCard extends StatelessWidget {
  const CockpitCalmStateCard({
    super.key,
    required this.doneCount,
    required this.now,
    required this.totalCount,
    required this.onSwitchToChecklist,
  });

  final DateTime now;
  final int doneCount;
  final int totalCount;
  final VoidCallback onSwitchToChecklist;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;

    final day = LogicalDay.logicalTodayAt(now);
    final weekday = '星期${'一二三四五六日'[day.weekday - 1]}';
    return AppTapTarget(
      key: const ValueKey<String>('cockpit_calm_card'),
      onTap: onSwitchToChecklist,
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${day.month}月${day.day}日  $weekday',
                    style: PartnerTypography.cardTitle(
                      tokens,
                      size: PartnerTypography.h3,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text('暂时没有需要跟进的交办', style: FolioTokens.caption(tokens)),
                ],
              ),
            ),
            if (totalCount > 0) ...[
              const SizedBox(width: AppSpacing.sm),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    '$doneCount/$totalCount',
                    style: FolioTokens.number(tokens.primaryText),
                  ),
                  Text('今日完成', style: FolioTokens.caption(tokens)),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 概览数字跳转到对应分段，按实际宽度换行。
class CockpitOverviewMetricBar extends StatelessWidget {
  const CockpitOverviewMetricBar({
    super.key,
    required this.askCount,
    required this.reviewCount,
    required this.runningCount,
    required this.doneCount,
    required this.totalCount,
    this.failedCount = 0,
    required this.onTapNeedsYou,
    required this.onTapPendingReview,
    required this.onTapRunning,
    this.onTapSchedule,
  });

  final int askCount;
  final int reviewCount;
  final int runningCount;
  final int doneCount;
  final int totalCount;
  final int failedCount;
  final VoidCallback onTapNeedsYou;
  final VoidCallback onTapPendingReview;
  final VoidCallback onTapRunning;
  final VoidCallback? onTapSchedule;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final chips = <_OverviewMetricChip>[
      if (askCount > 0)
        _OverviewMetricChip(
          label: '等我决定',
          value: '$askCount',
          color: tokens.primaryText,
          onTap: onTapNeedsYou,
        ),
      if (reviewCount > 0)
        _OverviewMetricChip(
          label: failedCount > 0 ? '交付/异常' : '待处理',
          value: '$reviewCount',
          color: failedCount > 0 ? tokens.statusError : tokens.statusSuccess,
          onTap: onTapPendingReview,
        ),
      if (runningCount > 0)
        _OverviewMetricChip(
          label: '进行中',
          value: '$runningCount',
          color: tokens.statusInfo,
          onTap: onTapRunning,
        ),
      if (onTapSchedule != null)
        _OverviewMetricChip(
          label: '今日',
          value: totalCount == 0 ? '0' : '$doneCount/$totalCount',
          color: tokens.textPrimary,
          onTap: onTapSchedule!,
        ),
    ];

    return Wrap(
      key: const ValueKey<String>('cockpit_overview_metrics'),
      spacing: AppSpacing.lg,
      children: chips,
    );
  }
}

class _OverviewMetricChip extends StatelessWidget {
  const _OverviewMetricChip({
    required this.label,
    required this.value,
    required this.color,
    required this.onTap,
  });

  final String label;
  final String value;
  final Color color;
  final VoidCallback onTap;

  TextStyle get _countStyle => PartnerTypography.monoNum(
    color,
    size: PartnerTypography.titleMedium,
    weight: FontWeight.w600,
  );

  TextStyle _labelStyle(PartnerTokenColors ink) => TextStyle(
    color: ink.textSecondary,
    fontSize: PartnerTypography.bodySmall,
    fontWeight: FontWeight.w500,
  );

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return AppTapTarget(
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: CockpitCardTokens.actionTouchSize,
        ),
        child: Center(
          widthFactor: 1,
          child: Wrap(
            spacing: AppSpacing.s1_5,
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(label, style: _labelStyle(tokens)),
              Text(value, style: _countStyle),
            ],
          ),
        ),
      ),
    );
  }
}
