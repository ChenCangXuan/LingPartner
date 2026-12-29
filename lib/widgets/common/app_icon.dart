import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/identity_tint.dart';
import '../../core/theme/partner_token_colors.dart';

/// 闭集图标尺寸档位（严守 `check_component_usage.py` C2：不暴露裸 `double`）。
enum AppIconScale {
  xxxs(AppIconSize.xxxs),
  xxs(AppIconSize.xxs),
  xs(AppIconSize.xs),
  sm(AppIconSize.sm),
  md(AppIconSize.md),
  lg(AppIconSize.lg),
  nav(AppIconSize.nav),
  xl(AppIconSize.xl),
  xxl(AppIconSize.xxl),
  huge(AppIconSize.huge),
  massive(AppIconSize.massive);

  const AppIconScale(this.size);
  final double size;
}

/// 闭集图标着色语义（对接调色板 `iconPrimary` / `iconSecondary` 与状态色槽位）。
enum AppIconTone {
  /// 强调/激活主层色（`tokens.iconPrimary`）。
  primary,

  /// 常态/装饰中性色（`tokens.iconSecondary`）。
  secondary,

  /// 主正文色（`tokens.textPrimary`）。
  textPrimary,

  /// 次正文色（`tokens.textSecondary`）。
  textSecondary,

  /// 弱提示色（`tokens.textTertiary`）。
  textTertiary,

  /// 反色表面前景（`tokens.onInverseSurface`）。
  onInverse,

  /// 状态色：成功。
  success,

  /// 状态色：警告。
  warning,

  /// 状态色：危险/错误。
  error,

  /// 状态色：信息。
  info,
}

/// 全应用统一语义图标渲染入口。
///
/// 首版默认采用未选中 `SolarIconsOutline` + 选中 `SolarIconsBold`；
/// 色彩从 [PartnerTokenColors] 的 `iconPrimary` / `iconSecondary` / `iconDuotoneFill`
/// 读取，后续切换或调优双色主题只需在本组件与调色板层调整，无需改动业务页面。
class AppIcon extends StatelessWidget {
  const AppIcon(
    this.icon, {
    super.key,
    this.scale = AppIconScale.md,
    this.tone = AppIconTone.secondary,
    this.identityTint,
    this.semanticLabel,
  }) : pair = null,
       selected = false;

  const AppIcon.pair(
    this.pair, {
    super.key,
    required this.selected,
    this.scale = AppIconScale.md,
    this.tone = AppIconTone.secondary,
    this.identityTint,
    this.semanticLabel,
  }) : icon = null;

  final IconData? icon;
  final AppIconPair? pair;
  final bool selected;
  final AppIconScale scale;
  final AppIconTone tone;
  final IdentityTint? identityTint;
  final String? semanticLabel;

  Color _resolveColor(PartnerTokenColors tokens) {
    if (identityTint != null) {
      return identityTint!.color;
    }
    return switch (tone) {
      AppIconTone.primary => tokens.iconPrimary,
      AppIconTone.secondary => tokens.iconSecondary,
      AppIconTone.textPrimary => tokens.textPrimary,
      AppIconTone.textSecondary => tokens.textSecondary,
      AppIconTone.textTertiary => tokens.textTertiary,
      AppIconTone.onInverse => tokens.onInverseSurface,
      AppIconTone.success => tokens.statusSuccess,
      AppIconTone.warning => tokens.statusWarning,
      AppIconTone.error => tokens.statusError,
      AppIconTone.info => tokens.statusInfo,
    };
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final IconData data = pair != null
        ? pair!.resolve(selected: selected)
        : icon!;
    return Icon(
      data,
      size: scale.size,
      color: _resolveColor(tokens),
      semanticLabel: semanticLabel,
    );
  }
}
