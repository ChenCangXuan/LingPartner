import 'package:flutter/material.dart';

import '../theme/palette/palette_slots.dart';
import '../theme/partner_token_colors.dart';

extension ContextExtension on BuildContext {
  ThemeData get theme => Theme.of(this);
  ColorScheme get colorScheme => Theme.of(this).colorScheme;
  TextTheme get textTheme => Theme.of(this).textTheme;
  MediaQueryData get mediaQuery => MediaQuery.of(this);
  Size get screenSize => MediaQuery.of(this).size;
  bool get isDarkMode => Theme.of(this).brightness == Brightness.dark;
  /// 当前主题的圆角阶梯。调用点写 `context.shape.card` / `.radiusXs`，
  /// 不再直连 `AppRadius` 常量，换预设时圆角才会真的跟着变。
  PaletteShape get shape => PaletteShape.of(this);
  /// Partner 主题令牌色。若当前 Theme 未注入 PartnerTokenColors（典型场景：单测
  /// 用裸 MaterialApp，未套 PartnerThemeData），回退到 light 默认值，避免在
  /// widget build 路径上抛 Null check error。
  PartnerTokenColors get tokenColors =>
      Theme.of(this).extension<PartnerTokenColors>() ?? PartnerTokenColors.light;
}
