library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/folio_tokens.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_tap_target.dart';

/// 待处理的总计与分类：直接排在纸面上，只列非空分组，不套白框。
Widget buildHostAskOverview(
  BuildContext context, {
  required int approvals,
  required int questions,
  required int proposals,
  required int reviews,
}) {
  final PartnerTokenColors tokens = context.tokenColors;
  final int total = approvals + questions + proposals + reviews;
  final List<String> categories = <String>[
    if (approvals > 0) '执行审批 $approvals',
    if (questions > 0) '澄清提问 $questions',
    if (proposals > 0) '业务变更 $proposals',
    if (reviews > 0) '新交付 $reviews',
  ];

  return Padding(
    key: const ValueKey<String>('hostAskInbox.overview'),
    padding: const EdgeInsets.only(top: AppSpacing.xs, bottom: AppSpacing.md),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: <Widget>[
            Text(
              '$total',
              style: PartnerTypography.metricDigit.copyWith(
                color: tokens.primaryText,
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Text(
              '件等你处理',
              style: PartnerTypography.cardTitle(
                tokens,
                size: PartnerTypography.bodyLarge,
              ),
            ),
          ],
        ),
        if (categories.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            categories.join(' · '),
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
              height: AppSpacing.textLineHeightCompact,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          ),
        ],
      ],
    ),
  );
}

/// 纸面分节头：墨色标题、可读数字与延伸细线，不用重复胶囊。
Widget buildHostAskSectionHeader(
  BuildContext context, {
  required String title,
  required int count,
  bool accentTone = false,
}) {
  final PartnerTokenColors tokens = context.tokenColors;
  return Row(
    crossAxisAlignment: CrossAxisAlignment.center,
    children: <Widget>[
      Flexible(child: Text(title, style: FolioTokens.heading(tokens))),
      const SizedBox(width: AppSpacing.sm),
      Text(
        '$count',
        style: PartnerTypography.monoNum(
          accentTone ? tokens.primaryText : tokens.textSecondary,
          size: PartnerTypography.bodyMedium,
          weight: FontWeight.w600,
        ),
      ),
      const SizedBox(width: AppSpacing.sm),
      Expanded(
        child: SizedBox(
          height: AppSpacing.dividerWidth,
          child: ColoredBox(color: tokens.dividerLine),
        ),
      ),
    ],
  );
}

/// 紧凑清爽且由 `AppTapTarget` 保障 48dp 触控热区的「问伙伴」入口。
Widget buildHostAskPartnerButton(
  BuildContext context, {
  required VoidCallback onTap,
}) {
  final PartnerTokenColors tokens = context.tokenColors;
  return AppTapTarget(
    borderRadius: BorderRadius.circular(context.shape.button),
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: AppSpacing.half,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            AppIcons.aiSpark,
            size: AppIconSize.xs,
            color: tokens.primaryText,
          ),
          const SizedBox(width: AppSpacing.xs),
          Text(
            '问伙伴',
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              fontWeight: FontWeight.w500,
              color: tokens.primaryText,
            ),
          ),
        ],
      ),
    ),
  );
}

/// 一行紧凑的纸面状态说明（等待确认、正在提交等）。
Widget buildHostAskNotice(
  BuildContext context, {
  required IconData icon,
  required String text,
  required Color tone,
}) {
  final PartnerTokenColors tokens = context.tokenColors;
  return Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Padding(
        padding: const EdgeInsets.only(top: AppSpacing.half),
        child: Icon(icon, size: AppIconSize.sm, color: tone),
      ),
      const SizedBox(width: AppSpacing.xs),
      Expanded(
        child: Text(
          text,
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            color: tokens.textSecondary,
            height: AppSpacing.textLineHeightCompact,
          ),
        ),
      ),
    ],
  );
}
