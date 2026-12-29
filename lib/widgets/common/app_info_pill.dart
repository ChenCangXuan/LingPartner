import 'package:flutter/material.dart';

import 'package:dshpartner/core/extensions/context_extension.dart';
import 'package:dshpartner/core/theme/app_spacing.dart';
import 'package:dshpartner/core/theme/compact_task_card_tokens.dart';
import 'package:dshpartner/core/theme/identity_tint.dart';
import 'package:dshpartner/core/theme/palette/palette_slots.dart';
import 'package:dshpartner/core/theme/partner_typography.dart';
import 'package:dshpartner/core/theme/semantic_colors.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';

/// 信息胶囊的语义色档（闭集）。调用点只声明「这枚胶囊在讲什么状态」，
/// 具体色值由组件按令牌取（契约 08 §8.12）。
enum AppInfoPillTone {
  /// 出错/超期。
  error,

  /// 需要注意（优先级中、临近到期）。
  warning,

  /// 已就绪：已开启、已生效、正在使用。
  ///
  /// 与 [primary] 的区别：primary 讲「归属」，success 讲「状态已到位」。
  /// 「已开启」配暖粉底读起来像警示（契约 08 §8.12a.1），故单设一档。
  success,

  /// 主色档：分组归属等主色语义。
  primary,

  /// 次色档：一般信息（默认）。
  secondary,

  /// 最弱档：未分组、空缺归属。
  tertiary,
}

/// 通用信息胶囊：图标（+ 可选文字），仅背景色 + 图标 + 文字三件套
/// （对齐任务卡 _Pill 形态）。[label] 为空时退化为 icon-only 胶囊。
///
/// 全软件唯一的胶囊原语（2026-09-26 事件卡/结构树重构）。
/// 底色 = 前景色 20% 淡染（0.20 令牌）：10% 时中性灰/琥珀底与卡底色差
/// 不足 13，胶囊块边界不可见，右对齐列会「看似裸文字、右缘不成列」；
/// 0.20 下各语义色与卡底色差 ≥20（像素实测），无描边也成块。
/// 用户裁决（2026-09-26）：胶囊一律不用描边，只靠背景色。
/// [onTap] 非空时外包 Semantics(button) + InkWell（待前置弹前驱浮卡等入口）。
///
/// ## 色只走两条道（契约 08 §8.12）
///
/// - **语义档**：[AppInfoPillTone]，组件按令牌取色。超期、优先级、分组归属
///   这类「这张卡处于什么状态」的语义全部落在这里。
/// - **身份色**：[AppInfoPill.identity]，色来自业务数据（这条任务归属哪个
///   清单/分组），必须与它在列表、日历、详情里一致，所以只能由调用点传入。
///   走 [IdentityTint] 而不是裸 [Color]，是为了让「这是一次身份传递」在代码里
///   显形；随手传颜色的口子已经封掉。
class AppInfoPill extends StatelessWidget {
  /// 图标（可选）。
  final IconData? icon;

  /// 文字（可选）；为空时退化为 icon-only 胶囊。
  final String? label;

  /// 语义色档；与 [identityTint] 二选一。
  final AppInfoPillTone? tone;

  /// 身份色；与 [tone] 二选一。
  final IdentityTint? identityTint;

  final VoidCallback? onTap;

  /// 是否使用紧凑卡片尺寸（8sp 紧凑档，默认使用任务卡 9sp 档）。
  final bool compact;

  /// 当颜色承担小号信息的阅读责任时，保留身份底色并校验文字对比度。
  final bool legibleText;

  /// 按语义档取色（默认档：[AppInfoPillTone.secondary]）。
  const AppInfoPill({
    super.key,
    this.icon,
    this.label,
    this.tone = AppInfoPillTone.secondary,
    this.onTap,
    this.compact = false,
    this.legibleText = false,
  }) : identityTint = null;

  /// 按业务身份色取色（清单色 / 分组色 / 分类色）。
  const AppInfoPill.identity({
    super.key,
    this.icon,
    this.label,
    required IdentityTint identity,
    this.onTap,
    this.compact = false,
    this.legibleText = false,
  }) : tone = null,
       identityTint = identity;

  /// 解析出的前景色：身份色优先，否则按语义档取令牌。
  Color _resolveColor(BuildContext context) {
    final IdentityTint? tint = identityTint;
    if (tint != null) return tint.color;
    return switch (tone ?? AppInfoPillTone.secondary) {
      AppInfoPillTone.error => SemanticColors.errorOf(context),
      AppInfoPillTone.warning => SemanticColors.warningOf(context),
      AppInfoPillTone.success => SemanticColors.statusSuccessOf(context),
      AppInfoPillTone.primary => context.tokenColors.primaryText,
      AppInfoPillTone.secondary => SemanticColors.textSecondaryOf(context),
      AppInfoPillTone.tertiary => SemanticColors.textTertiaryOf(context),
    };
  }

  /// 胶囊底色透明度：见类注释（0.10 不可见问题的像素实测裁决）。
  static const double _bgAlpha = 0.20;

  Color _readableForeground(BuildContext context, Color tint, Color fill) {
    if (!legibleText) return tint;
    final surface = context.tokenColors.surfaceCard;
    final background = Color.alphaBlend(fill, surface);
    final a = tint.computeLuminance();
    final b = background.computeLuminance();
    final ratio = a >= b ? (a + 0.05) / (b + 0.05) : (b + 0.05) / (a + 0.05);
    return ratio >= 4.5 ? tint : context.tokenColors.textPrimary;
  }

  @override
  Widget build(BuildContext context) {
    final Color tint = _resolveColor(context);
    final Color fill = tint.withValues(alpha: _bgAlpha);
    final Color color = _readableForeground(context, tint, fill);
    final hasLabel = label != null && label!.isNotEmpty;
    final CardTokens t = CardTokens.resolve(compact);
    final radius = BorderRadius.circular(PaletteShape.of(context).radiusSm);
    Widget pill = Container(
      padding: hasLabel
          ? EdgeInsets.symmetric(
              horizontal: t.pillPaddingH,
              vertical: t.pillPaddingV,
            )
          : EdgeInsets.symmetric(
              horizontal: t.pillPaddingH,
              vertical: t.pillPaddingV,
            ),
      decoration: smoothDecoration(
        color: fill,
        borderRadius: radius,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: t.pillFontSize, color: color),
            if (hasLabel) const SizedBox(width: AppSpacing.s0_75),
          ],
          if (hasLabel)
            Text(
              label!,
              style: PartnerTypography.pill.copyWith(
                fontSize: t.pillFontSize,
                height: 1.2,
                leadingDistribution: TextLeadingDistribution.even,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
                fontVariations: const [FontVariation('wght', 500)],
              ),
              textHeightBehavior: const TextHeightBehavior(
                applyHeightToFirstAscent: false,
                applyHeightToLastDescent: false,
              ),
              strutStyle: StrutStyle(
                fontFamily: PartnerTypography.fontFamilySans,
                fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
                fontSize: t.pillFontSize,
                height: 1.2,
                leadingDistribution: TextLeadingDistribution.even,
                forceStrutHeight: true,
              ),
            ),
        ],
      ),
    );
    if (onTap == null) return pill;
    return Semantics(
      button: true,
      label: label,
      child: InkWell(
        onTap: onTap,
        customBorder: SmoothRectangleBorder(borderRadius: radius),
        child: pill,
      ),
    );
  }
}
