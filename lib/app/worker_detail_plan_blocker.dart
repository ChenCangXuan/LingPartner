/// Worker 详情页「计划与卡点」段（契约 `08` §8.5.2「上果下程」）。
///
/// 只做一件事：把报告带来的三项——计划清单、下一步、当前卡点——如实画出来。
/// 数据源就是 [RootMissionItem] 里那三个字段，不另造一份；三项全空时整段不
/// 出现，不占位、不写「暂无」。完成计数按报告给的真实状态算，**不伪造百分比**；
/// 长文本靠普通 [Text] 自动换行，不设 maxLines、不截断。
library;

import 'package:flutter/material.dart';

import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/semantic_colors.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_info_pill.dart';
import '../worker/mission_board/mission_board_models.dart' show RootMissionItem;
import '../worker/report_tool.dart' show ReportPlanItem;
import 'package:dshpartner/core/theme/app_icons.dart';

/// 本段的稳定 Key（三项全空时整段不出现，便于断言「不占位」）。
const Key kWorkerDetailPlanSectionKey = ValueKey<String>(
  'worker_detail_plan_blocker',
);

/// 这一段该不该出现：三项全空就整段不出现。
bool hasPlanOrBlocker(RootMissionItem mission) =>
    mission.planItems.isNotEmpty ||
    (mission.nextText ?? '').trim().isNotEmpty ||
    (mission.blockerText ?? '').trim().isNotEmpty;

/// 计划项状态词（闭集四态；宿主旧载荷的 in_progress 已在解析层归一成 active）。
String planStatusLabel(String status) => switch (status) {
  'done' => '已完成',
  'active' => '进行中',
  'blocked' => '卡住',
  _ => '待开始',
};

/// 计划项状态色：完成走成功色，卡住走错误色，进行中走主色，待开始走弱化色。
Color planStatusColor(BuildContext context, String status) => switch (status) {
  'done' => SemanticColors.successOf(context),
  'blocked' => SemanticColors.errorOf(context),
  'active' => context.tokenColors.primaryText,
  _ => SemanticColors.textTertiaryOf(context),
};

/// 「计划与卡点」卡片：计划清单逐项带状态 + 头部完成计数 + 下一步 + 当前卡点。
class WorkerDetailPlanBlockerCard extends StatelessWidget {
  const WorkerDetailPlanBlockerCard({super.key, required this.mission});

  final RootMissionItem mission;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<ReportPlanItem> plan = mission.planItems;
    final int doneCount = plan.where((ReportPlanItem i) => i.isDone).length;
    final String next = (mission.nextText ?? '').trim();
    final String blocker = (mission.blockerText ?? '').trim();

    return AppCard(
      key: kWorkerDetailPlanSectionKey,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                AppIcons.listChecks,
                size: AppIconSize.xs,
                color: tokens.primaryText,
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                '计划与卡点',
                style: PartnerTypography.sectionTitleOf(
                  tokens,
                  size: PartnerTypography.bodyMedium,
                ),
              ),
              if (plan.isNotEmpty) ...<Widget>[
                const SizedBox(width: AppSpacing.sm),
                AppInfoPill(
                  label: '$doneCount/${plan.length}',
                  tone: AppInfoPillTone.secondary,
                ),
              ],
            ],
          ),
          if (plan.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            for (final ReportPlanItem item in plan)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                child: _PlanRow(item: item),
              ),
          ],
          if (next.isNotEmpty) ...<Widget>[
            if (plan.isNotEmpty) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              Divider(
                height: AppSpacing.hairline,
                thickness: AppSpacing.dividerWidth,
                color: tokens.dividerSubtle,
              ),
              const SizedBox(height: AppSpacing.sm),
            ] else
              const SizedBox(height: AppSpacing.sm),
            _PlanLine(
              icon: AppIcons.arrowRight,
              iconColor: SemanticColors.infoOf(context),
              label: '下一步',
              text: next,
            ),
          ],
          if (blocker.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            _PlanLine(
              icon: AppIcons.warning,
              iconColor: SemanticColors.errorOf(context),
              label: '当前卡点',
              text: blocker,
            ),
          ],
        ],
      ),
    );
  }
}

/// 一条计划项：状态点 + 正文（自动换行）+ 状态词。
class _PlanRow extends StatelessWidget {
  const _PlanRow({required this.item});

  final ReportPlanItem item;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color color = planStatusColor(context, item.status);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.half),
          child: Icon(
            item.isDone
                ? AppIcons.checkCircle
                : (item.status == 'blocked' ? AppIcons.error : AppIcons.circleDot),
            size: AppIconSize.xs,
            color: color,
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Text(
            item.text,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: item.isDone ? tokens.textTertiary : tokens.textPrimary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Text(
          planStatusLabel(item.status),
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            color: color,
          ),
        ),
      ],
    );
  }
}

/// 「下一步」/「当前卡点」一行：标题 + 一句话正文，长文本整段换行不截断。
class _PlanLine extends StatelessWidget {
  const _PlanLine({
    required this.icon,
    required this.iconColor,
    required this.label,
    required this.text,
  });

  final IconData icon;
  final Color iconColor;
  final String label;
  final String text;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(icon, size: AppIconSize.xs, color: iconColor),
            const SizedBox(width: AppSpacing.xs),
            Text(
              label,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textTertiary,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.half),
        Padding(
          padding: const EdgeInsets.only(left: AppSpacing.md),
          child: Text(
            text,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textPrimary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ),
      ],
    );
  }
}
