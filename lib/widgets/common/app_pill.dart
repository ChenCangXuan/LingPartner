import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import 'app_tap_target.dart';

/// 胶囊色档（闭集）。视觉色由组件按令牌取，调用点只声明「这枚胶囊是哪一档」。
enum AppPillTone {
  /// 主色档：一般标签、计数。
  primary,

  /// 强调档：筛选条里的选中项（accent 令牌）。
  accent,

  /// 筛选条里的未选中项：淡底 + 次要文字。
  filterIdle,

  /// 筛选条里的选中项：选中底 + 选中字 + 加粗。
  filterActive,
}

class AppPill extends StatelessWidget {
  final String label;
  final int? count;
  final Widget? labelWidget;
  final IconData? icon;
  final AppPillTone tone;

  /// 非空时整枚胶囊可点（默认 null，保持既有不可点行为）。
  final VoidCallback? onTap;

  const AppPill({
    super.key,
    required this.label,
    this.count,
    this.labelWidget,
    this.icon,
    this.tone = AppPillTone.primary,
    this.onTap,
  });

  /// 底色透明度：前景色 20% 淡染（与 [AppInfoPill] 同口径，方案 §3.3）。
  ///
  /// 改前主色分支用 `primaryTint2`（primary@10%），统一后为 primary@20%——
  /// moli 阶段胶囊底色会加深，这是方案注明的可感知变化。
  static const double _bgAlpha = 0.20;

  /// 筛选档垂直内距：项目没有 5 这一档间距令牌，故用同文件具名常量承载，
  /// 不新增公开 double 参数。
  static const double _filterPadV = 5;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final isFilter =
        tone == AppPillTone.filterIdle || tone == AppPillTone.filterActive;

    late final Color fgColor;
    late final Color bgColor;
    late final BorderRadius radius;
    late final TextStyle textStyle;
    late final EdgeInsetsGeometry padding;

    if (isFilter) {
      final isActive = tone == AppPillTone.filterActive;
      fgColor = isActive ? tokens.pillFilterSelectedFg : tokens.textSecondary;
      bgColor = isActive ? tokens.pillFilterSelectedBg : tokens.pillFilterBg;
      radius = AppRadius.borderFull;
      padding = const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: _filterPadV,
      );
      // 筛选胶囊走现代无衬线 + 等宽数字特性，计数不变宽跳动。
      textStyle = TextStyle(
        fontFamily: PartnerTypography.fontFamilySans,
        fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
        fontSize: PartnerTypography.bodySmall,
        color: fgColor,
        fontWeight: isActive ? FontWeight.w600 : FontWeight.w500,
        fontFeatures: const [FontFeature.tabularFigures()],
      );
    } else {
      fgColor = tone == AppPillTone.accent
          ? tokens.accent
          : context.tokenColors.primaryText;
      bgColor = fgColor.withValues(alpha: _bgAlpha);
      radius = BorderRadius.circular(PaletteShape.of(context).radiusSm);
      padding = const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs + 2,
        vertical: 1,
      );
      textStyle = PartnerTypography.pill.copyWith(color: fgColor);
    }

    final Widget pill = Container(
      padding: padding,
      decoration: smoothDecoration(color: bgColor, borderRadius: radius),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: count == null
            ? MainAxisAlignment.start
            : MainAxisAlignment.spaceBetween,
        children: [
          if (icon != null) ...[
            Icon(icon, size: AppIconSize.xxs, color: fgColor),
            const SizedBox(width: AppSpacing.half),
          ],
          if (count == null)
            labelWidget ?? Text(label, style: textStyle)
          else
            Flexible(
              child:
                  labelWidget ??
                  Text(
                    label,
                    style: textStyle,
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                  ),
            ),
          if (count != null) ...[
            const SizedBox(width: AppSpacing.xs),
            Text(
              '$count',
              style: textStyle.copyWith(fontWeight: FontWeight.w600),
            ),
          ],
        ],
      ),
    );

    if (onTap == null) return pill;
    return Semantics(
      label: count == null ? label : '$label，$count',
      button: true,
      selected: tone == AppPillTone.filterActive,
      child: AppTapTarget(onTap: onTap, child: pill),
    );
  }
}
