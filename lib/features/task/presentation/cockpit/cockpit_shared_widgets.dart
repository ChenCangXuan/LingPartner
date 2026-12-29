/// 掌控驾驶舱公共小组件与时间格式化辅助。
library;

import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/cockpit_tokens.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_token_colors.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/theme/folio_tokens.dart';
import '../../../../widgets/common/app_tap_target.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 交办列表各段共用标题层级，颜色只标识本段状态。
class CockpitSectionHeader extends StatelessWidget {
  const CockpitSectionHeader({
    super.key,
    required this.title,
    this.count,
    this.tone,
    this.trailing,
  });

  final String title;
  final int? count;
  final Color? tone;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Row(
      children: [
        Expanded(
          child: Row(
            children: [
              Flexible(
                child: Text(
                  title,
                  style: FolioTokens.heading(tokens).copyWith(
                    fontSize: PartnerTypography.bodyMedium,
                    fontWeight: FontWeight.w500,
                    color: tone ?? tokens.textSecondary,
                  ),
                ),
              ),
              if (count != null)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                  ),
                  child: Text('$count', style: FolioTokens.caption(tokens)),
                ),
            ],
          ),
        ),
        ?trailing,
      ],
    );
  }
}

/// 让原地审批、交付与执行项沿用工作列表的细分隔线。
class CockpitRowDivider extends StatelessWidget {
  const CockpitRowDivider({super.key});

  @override
  Widget build(BuildContext context) => Divider(
    height: FolioTokens.rule,
    thickness: FolioTokens.rule,
    color: context.tokenColors.dividerLine,
  );
}

/// 卡片分组内部顶行标题（如今日待办 / 定时例行任务 / 本机自动触发规则）。
class CockpitGroupedCardHeader extends StatelessWidget {
  const CockpitGroupedCardHeader({
    super.key,
    required this.icon,
    required this.title,
    required this.count,
  });

  final IconData icon;
  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2_5),
      child: Row(
        children: <Widget>[
          Icon(icon, size: AppIconSize.xs, color: tokens.textSecondary),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              title,
              style: PartnerTypography.sectionTitleOf(
                tokens,
                size: PartnerTypography.bodyMedium,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text('$count', style: FolioTokens.caption(tokens)),
        ],
      ),
    );
  }
}

/// 紧凑轻量「问伙伴」轻触入口（由 `AppTapTarget` 保障 48dp 舒适热区）。
class CockpitAskPartnerAction extends StatelessWidget {
  const CockpitAskPartnerAction({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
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
}

/// 极简文字链接入口（文字 + 小右箭头）。
class CockpitMinimalTextLink extends StatelessWidget {
  const CockpitMinimalTextLink({
    super.key,
    required this.label,
    required this.onTap,
  });

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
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
            Text(
              label,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                fontWeight: FontWeight.w500,
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(width: AppSpacing.half),
            Icon(
              AppIcons.chevronRight,
              size: AppIconSize.xs,
              color: tokens.textTertiary,
            ),
          ],
        ),
      ),
    );
  }
}

/// 相对时间格式化（用于审批与运行中任务卡片时间戳）。
String formatCockpitRelativeClock(DateTime dt, DateTime now) {
  final DateTime local = dt.toLocal();
  final Duration diff = now.difference(local);
  if (diff.inSeconds >= 0 && diff.inMinutes < 1) {
    return '刚刚';
  }
  if (diff.inMinutes >= 1 && diff.inHours < 1) {
    return '${diff.inMinutes} 分钟前';
  }
  final String hh = local.hour.toString().padLeft(2, '0');
  final String mm = local.minute.toString().padLeft(2, '0');
  if (local.year == now.year &&
      local.month == now.month &&
      local.day == now.day) {
    return '$hh:$mm';
  }
  return '${local.month}/${local.day} $hh:$mm';
}

/// 两种事项共用的纸面操作。按钮名始终可读，文字放大时由外层 Wrap 换行。
class CockpitInlineAction extends StatelessWidget {
  const CockpitInlineAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    required this.surfaceKey,
    this.selected = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final Key surfaceKey;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final color = onPressed == null
        ? ink.textTertiary
        : selected
        ? ink.primaryText
        : ink.textSecondary;
    return Semantics(
      enabled: onPressed != null,
      selected: selected,
      child: AppTapTarget(
        borderRadius: BorderRadius.circular(context.shape.button),
        onTap: onPressed,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: CockpitCardTokens.actionTouchSize,
            minHeight: CockpitCardTokens.actionTouchSize,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox.square(
                key: surfaceKey,
                dimension: CockpitCardTokens.actionIconSize,
                child: Icon(icon, color: color, size: AppIconSize.sm),
              ),
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                    color: color,
                    fontSize: PartnerTypography.bodySmall,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
            ],
          ),
        ),
      ),
    );
  }
}
