part of 'app_button.dart';

/// 按钮层级。
///
/// - `primary` / `danger`：实心填充，承担「这件事会真的发生」。
/// - `secondary` / `text` / `ghost`：带主色文字的辅助动作（跳转、展开、筛选）。
/// - `neutral` / `neutralText`：**不推进任何事**的退路动作（取消、关闭、跳过、重置）。
///   退路按钮用墨色而不是主色，否则一屏里「取消」和「确认」同色同级，用户读不出
///   哪个才是真正要发生的事。
enum AppButtonVariant {
  primary,
  secondary,
  text,
  ghost,
  danger,
  icon,
  neutral,
  neutralText,
}

enum AppButtonSize { small, medium, large }

enum AppButtonWidth { hug, fill }

/// 操作的放置位置。单行按钮在页面和弹窗上使用相同的胶囊。
enum AppButtonCorner { standard, dialog }

class AppButtonStyles {
  AppButtonStyles._();

  static double _radiusFor(PaletteShape shape, AppButtonCorner corner) =>
      shape.pill;

  static ButtonStyle primary(
    ColorScheme cs,
    PartnerTokenColors tc,
    AppButtonSize size,
    PaletteShape shape, {
    bool isFill = false,
    AppButtonCorner corner = AppButtonCorner.standard,
  }) {
    return FilledButton.styleFrom(
      foregroundColor: cs.onPrimary,
      disabledBackgroundColor: tc.disabledWarmBg,
      disabledForegroundColor: tc.disabledWarmFg,
      backgroundColor: cs.primary,
      shape: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusFor(shape, corner)),
      ),
      minimumSize: _buttonMinSize(size, isFill: isFill),
      maximumSize: _buttonMaxSize(size, isFill: isFill),
      padding: _sizeToPadding(size, isFill: isFill),
      textStyle: _sizeToTextStyle(size),
      tapTargetSize: MaterialTapTargetSize.padded,
    ).copyWith(
      overlayColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.pressed)) return tc.primaryPressed;
        return Colors.transparent;
      }),
    );
  }

  static ButtonStyle secondary(
    ColorScheme cs,
    PartnerTokenColors tc,
    AppButtonSize size,
    PaletteShape shape, {
    bool isFill = false,
    AppButtonCorner corner = AppButtonCorner.standard,
  }) {
    return OutlinedButton.styleFrom(
      foregroundColor: tc.primaryText,
      disabledForegroundColor: tc.disabledWarmFg,
      shape: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusFor(shape, corner)),
      ),
      minimumSize: _buttonMinSize(size, isFill: isFill),
      maximumSize: _buttonMaxSize(size, isFill: isFill),
      padding: _sizeToPadding(size, isFill: isFill),
      textStyle: _sizeToTextStyle(size),
      tapTargetSize: MaterialTapTargetSize.padded,
    ).copyWith(
      side: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return BorderSide(color: tc.secondaryDisabledBorder);
        }
        return BorderSide(color: cs.outline);
      }),
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return Colors.transparent;
        if (states.contains(WidgetState.pressed)) return tc.secondaryPressedBg;
        if (states.contains(WidgetState.hovered)) return tc.secondaryHoverBg;
        return Colors.transparent;
      }),
    );
  }

  static ButtonStyle text(
    ColorScheme cs,
    PartnerTokenColors tc,
    AppButtonSize size,
    PaletteShape shape, {
    AppButtonCorner corner = AppButtonCorner.standard,
  }) {
    return TextButton.styleFrom(
      backgroundColor: Colors.transparent,
      foregroundColor: tc.primaryText,
      disabledForegroundColor: tc.disabledWarmFg,
      shape: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusFor(shape, corner)),
      ),
      minimumSize: _buttonMinSize(size),
      maximumSize: _buttonMaxSize(size),
      padding: _sizeToPadding(size, isText: true),
      textStyle: _sizeToTextStyle(size),
      tapTargetSize: MaterialTapTargetSize.padded,
    );
  }

  /// 退路动作的描边按钮：墨色文字 + 中性描边 + 中性按压底。
  static ButtonStyle neutral(
    ColorScheme cs,
    PartnerTokenColors tc,
    AppButtonSize size,
    PaletteShape shape, {
    bool isFill = false,
    AppButtonCorner corner = AppButtonCorner.standard,
  }) {
    return OutlinedButton.styleFrom(
      foregroundColor: tc.textPrimary,
      disabledForegroundColor: tc.disabledWarmFg,
      shape: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusFor(shape, corner)),
      ),
      minimumSize: _buttonMinSize(size, isFill: isFill),
      maximumSize: _buttonMaxSize(size, isFill: isFill),
      padding: _sizeToPadding(size, isFill: isFill),
      textStyle: _sizeToTextStyle(size),
      tapTargetSize: MaterialTapTargetSize.padded,
    ).copyWith(
      side: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return BorderSide(color: tc.secondaryDisabledBorder);
        }
        return BorderSide(color: tc.dividerLine);
      }),
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return Colors.transparent;
        if (states.contains(WidgetState.pressed)) return tc.surfaceHover;
        if (states.contains(WidgetState.hovered)) return tc.surfaceHover;
        return Colors.transparent;
      }),
    );
  }

  /// 退路动作的文字按钮：墨色文字，按压与悬停给中性底作反馈。
  static ButtonStyle neutralText(
    ColorScheme cs,
    PartnerTokenColors tc,
    AppButtonSize size,
    PaletteShape shape, {
    AppButtonCorner corner = AppButtonCorner.standard,
  }) {
    return TextButton.styleFrom(
      foregroundColor: tc.textPrimary,
      disabledForegroundColor: tc.disabledWarmFg,
      shape: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusFor(shape, corner)),
      ),
      minimumSize: _buttonMinSize(size),
      maximumSize: _buttonMaxSize(size),
      padding: _sizeToPadding(size, isText: true),
      textStyle: _sizeToTextStyle(size),
      tapTargetSize: MaterialTapTargetSize.padded,
    ).copyWith(
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return Colors.transparent;
        if (states.contains(WidgetState.pressed)) return tc.surfaceHover;
        if (states.contains(WidgetState.hovered)) return tc.surfaceHover;
        return Colors.transparent;
      }),
    );
  }

  static ButtonStyle ghost(
    ColorScheme cs,
    PartnerTokenColors tc,
    AppButtonSize size,
    PaletteShape shape, {
    bool isFill = false,
    AppButtonCorner corner = AppButtonCorner.standard,
  }) {
    return TextButton.styleFrom(
      foregroundColor: tc.primaryText,
      disabledForegroundColor: tc.disabledWarmFg,
      shape: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusFor(shape, corner)),
      ),
      minimumSize: _buttonMinSize(size, isFill: isFill),
      maximumSize: _buttonMaxSize(size, isFill: isFill),
      padding: _sizeToPadding(size, isFill: isFill),
      textStyle: _sizeToTextStyle(size),
      tapTargetSize: MaterialTapTargetSize.padded,
    ).copyWith(
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return Colors.transparent;
        if (states.contains(WidgetState.pressed)) return tc.ghostPressedBg;
        if (states.contains(WidgetState.hovered)) return tc.ghostHoverBg;
        // 默认态**不铺底**（方案 §2.6「默认 = 无」）：ghost 是「只有文字」的
        // 最低层级按钮，铺 8% 主色底后一屏多个 ghost 就变成一片粉块。
        // 底色只在 hover/pressed 出现，作为交互反馈而不是静态装饰。
        return Colors.transparent;
      }),
    );
  }

  static ButtonStyle danger(
    ColorScheme cs,
    PartnerTokenColors tc,
    AppButtonSize size,
    PaletteShape shape, {
    bool isFill = false,
    AppButtonCorner corner = AppButtonCorner.standard,
  }) {
    return FilledButton.styleFrom(
      foregroundColor: cs.onError,
      disabledBackgroundColor: tc.disabledWarmBg,
      disabledForegroundColor: tc.disabledWarmFg,
      backgroundColor: cs.error,
      shape: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusFor(shape, corner)),
      ),
      minimumSize: _buttonMinSize(size, isFill: isFill),
      maximumSize: _buttonMaxSize(size, isFill: isFill),
      padding: _sizeToPadding(size, isFill: isFill),
      textStyle: _sizeToTextStyle(size),
      tapTargetSize: MaterialTapTargetSize.padded,
    ).copyWith(
      overlayColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.pressed)) return tc.dangerPressedBg;
        return Colors.transparent;
      }),
    );
  }

  static ButtonStyle icon(
    ColorScheme cs,
    PartnerTokenColors tc,
    AppButtonSize size, {
    bool isSelected = false,
  }) {
    return IconButton.styleFrom(
      foregroundColor: isSelected ? tc.primaryText : cs.onSurfaceVariant,
      disabledForegroundColor: tc.disabledWarmFg,
      shape: const CircleBorder(),
      minimumSize: _sizeToMinSize(size),
      padding: const EdgeInsets.all(AppSpacing.sm),
      iconSize: _sizeToIconSize(size),
      tapTargetSize: MaterialTapTargetSize.padded,
    ).copyWith(
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return Colors.transparent;
        if (isSelected) {
          if (states.contains(WidgetState.pressed)) return tc.iconPressedBg;
          if (states.contains(WidgetState.hovered)) return tc.iconHoverBg;
          return cs.primary.withValues(alpha: PartnerTheme.opacityTint);
        }
        if (states.contains(WidgetState.pressed)) return tc.iconPressedBg;
        if (states.contains(WidgetState.hovered)) return tc.iconHoverBg;
        return Colors.transparent;
      }),
    );
  }

  /// 标准字号的文字按钮有两档视觉高度：内容宽（hug）36dp、铺满（fill）42dp。
  ///
  /// 尺寸档（small / medium / large）只管字号、图标大小与左右内边距，不再决定
  /// 高度：同一屏里出现 32 / 36 / 42 / 43dp 四种主按钮高度时，人分不出层级。
  static Size _buttonMinSize(AppButtonSize size, {bool isFill = false}) =>
      isFill ? const Size(64, 42) : const Size(36, 36);

  /// 默认字号的视觉高度上限。系统放大标签时，[AppButton] 解除上限，
  /// 按标签自然增高，保留内边距与触区。
  static Size _buttonMaxSize(AppButtonSize size, {bool isFill = false}) =>
      isFill
      ? const Size(double.infinity, 42)
      : const Size(double.infinity, 36);

  static Size _sizeToMinSize(AppButtonSize size) {
    switch (size) {
      case AppButtonSize.small:
        return const Size(32, 32);
      case AppButtonSize.medium:
        return const Size(36, 36);
      case AppButtonSize.large:
        return const Size(44, 44);
    }
  }

  static EdgeInsetsGeometry _sizeToPadding(
    AppButtonSize size, {
    bool isText = false,
    bool isFill = false,
  }) {
    if (isFill && !isText) {
      switch (size) {
        case AppButtonSize.small:
          return PartnerTheme.buttonPaddingFillSM;
        case AppButtonSize.medium:
          return PartnerTheme.buttonPaddingFillMD;
        case AppButtonSize.large:
          return PartnerTheme.buttonPaddingFillLG;
      }
    }
    switch (size) {
      case AppButtonSize.small:
        return isText
            ? PartnerTheme.buttonTextPaddingSM
            : PartnerTheme.buttonPaddingSM;
      case AppButtonSize.medium:
        return isText
            ? PartnerTheme.buttonTextPaddingMD
            : PartnerTheme.buttonPaddingMD;
      case AppButtonSize.large:
        return isText
            ? PartnerTheme.buttonTextPaddingLG
            : PartnerTheme.buttonPaddingLG;
    }
  }

  static TextStyle _sizeToTextStyle(AppButtonSize size) {
    // 常规按钮标签统一使用现代无衬线字体链，与 ThemeData 按钮主题及分段控制器同源。
    switch (size) {
      case AppButtonSize.small:
        return const TextStyle(
          fontFamily: PartnerTypography.fontFamilySans,
          fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
          fontSize: PartnerTypography.bodyMedium,
          fontWeight: FontWeight.w600,
        );
      case AppButtonSize.medium:
        return const TextStyle(
          fontFamily: PartnerTypography.fontFamilySans,
          fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
          fontSize: PartnerTheme.buttonFontSizeMD,
          fontWeight: FontWeight.w600,
        );
      case AppButtonSize.large:
        return const TextStyle(
          fontFamily: PartnerTypography.fontFamilySans,
          fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
          fontSize: PartnerTheme.buttonFontSizeLG,
          fontWeight: FontWeight.w600,
        );
    }
  }

  static double _sizeToIconSize(AppButtonSize size) {
    switch (size) {
      case AppButtonSize.small:
        return PartnerTheme.buttonIconSizeSM;
      case AppButtonSize.medium:
        return PartnerTheme.buttonIconSizeMD;
      case AppButtonSize.large:
        return PartnerTheme.buttonIconSizeLG;
    }
  }
}
