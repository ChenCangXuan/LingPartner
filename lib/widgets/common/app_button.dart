import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/smooth_corner.dart';

part 'app_button_styles.dart';

class AppButton extends StatefulWidget {
  static const bool useAppButtonIcon = false;

  final AppButtonVariant variant;
  final AppButtonSize size;
  final AppButtonWidth width;
  final AppButtonCorner corner;
  final String label;
  final VoidCallback? onPressed;
  final bool loading;
  final String? loadingLabel;
  final IconData? icon;
  final IconData? iconData;
  final bool isSelected;
  @Deprecated('Use width: AppButtonWidth.fill instead')
  final bool expanded;

  const AppButton({
    super.key,
    this.variant = AppButtonVariant.primary,
    this.size = AppButtonSize.medium,
    this.width = AppButtonWidth.hug,
    this.corner = AppButtonCorner.standard,
    required this.label,
    this.onPressed,
    this.loading = false,
    this.loadingLabel,
    this.icon,
    this.iconData,
    this.isSelected = false,
    @Deprecated('Use width: AppButtonWidth.fill instead') this.expanded = false,
  });

  static Widget iconButton({
    Key? key,
    required IconData iconData,
    String? semanticLabel,
    VoidCallback? onPressed,
    bool loading = false,
    bool isSelected = false,
  }) {
    if (!useAppButtonIcon && !isSelected) {
      return IconButton(
        key: key,
        icon: loading
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(iconData),
        onPressed: loading ? null : onPressed,
        tooltip: semanticLabel,
      );
    }
    return AppButton(
      key: key,
      variant: AppButtonVariant.icon,
      iconData: iconData,
      label: semanticLabel ?? '',
      onPressed: onPressed,
      loading: loading,
      isSelected: isSelected,
    );
  }

  @override
  State<AppButton> createState() => _AppButtonState();
}

class _AppButtonState extends State<AppButton> {
  bool _focused = false;
  bool _isPressed = false;

  bool get _enabled => widget.onPressed != null && !widget.loading;

  void _setPressed(bool value) {
    if (_isPressed == value) return;
    setState(() {
      _isPressed = value;
    });
  }

  /// 焦点环圆角（跟随按钮圆角语义，icon 变体为圆形取大值盖满）。
  double _focusRingRadiusValue(BuildContext context) {
    final PaletteShape shape = PaletteShape.of(context);
    switch (widget.variant) {
      case AppButtonVariant.icon:
        return 100;
      default:
        return AppButtonStyles._radiusFor(shape, widget.corner);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final tc = context.tokenColors;

    final shouldFill = _isFill;

    Widget button;

    if (widget.variant == AppButtonVariant.icon) {
      button = _buildIconButton(colorScheme, tc);
    } else {
      button = _buildTextButton(colorScheme, tc, PaletteShape.of(context));
    }

    // 按压缩放反馈
    final pressScale = _isPressed && _enabled
        ? MotionHelper.effectiveScale(context, 0.97)
        : 1.0;
    button = AnimatedScale(
      scale: pressScale,
      duration: MotionHelper.effectiveDuration(
        context,
        PartnerTheme.buttonPressDuration,
      ),
      curve: MotionHelper.effectiveCurve(
        context,
        PartnerTheme.buttonPressCurve,
      ),
      child: button,
    );

    // 按压状态追踪（Listener 不消费手势，不影响内置按钮的 ripple 和点击）
    button = Listener(
      onPointerDown: (_) => _setPressed(true),
      onPointerUp: (_) => _setPressed(false),
      onPointerCancel: (_) => _setPressed(false),
      child: button,
    );

    // 全宽包裹
    if (shouldFill) {
      button = SizedBox(width: double.infinity, child: button);
    }

    // 焦点环 + 语义化
    button = FocusableActionDetector(
      onFocusChange: (focused) => setState(() => _focused = focused),
      child: _FocusRingOverlay(
        borderRadiusX: _focusRingRadiusValue(context),
        focused: _focused,
        focusRingColor: tc.focusRing,
        child: Semantics(label: widget.label, button: true, child: button),
      ),
    );

    return button;
  }

  Widget _buildTextButton(
    ColorScheme cs,
    PartnerTokenColors tc,
    PaletteShape shape,
  ) {
    final child = _buildChild(cs, tc);
    final baseStyle = _getStyle(cs, tc, shape);
    final labelSize = AppButtonStyles._sizeToTextStyle(widget.size).fontSize!;
    // The standard 36/42 dp visual heights are the default, not a ceiling
    // when the platform makes this type larger. Keep insets, hit areas, and
    // the parent’s constraints; let the label take its intrinsic height.
    final hasLargerText =
        MediaQuery.textScalerOf(context).scale(labelSize) > labelSize;
    final style = hasLargerText
        ? baseStyle.copyWith(
            maximumSize: const WidgetStatePropertyAll(Size.infinite),
          )
        : baseStyle;
    final onPressed = _enabled ? widget.onPressed : null;

    switch (widget.variant) {
      case AppButtonVariant.primary:
      case AppButtonVariant.danger:
        return FilledButton(style: style, onPressed: onPressed, child: child);
      case AppButtonVariant.secondary:
      case AppButtonVariant.neutral:
        return OutlinedButton(style: style, onPressed: onPressed, child: child);
      case AppButtonVariant.text:
      case AppButtonVariant.ghost:
      case AppButtonVariant.neutralText:
        return TextButton(style: style, onPressed: onPressed, child: child);
      case AppButtonVariant.icon:
        throw StateError('Use _buildIconButton for icon variant');
    }
  }

  Widget _buildIconButton(ColorScheme cs, PartnerTokenColors tc) {
    final style = AppButtonStyles.icon(
      cs,
      tc,
      widget.size,
      isSelected: widget.isSelected,
    );
    final onPressed = _enabled ? widget.onPressed : null;

    final iconWidget = widget.loading
        ? SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: _enabled
                  ? (widget.isSelected ? tc.primaryText : cs.onSurfaceVariant)
                  : tc.disabledWarmFg,
            ),
          )
        : Icon(
            widget.iconData,
            size: AppButtonStyles._sizeToIconSize(widget.size),
          );

    return IconButton(icon: iconWidget, onPressed: onPressed, style: style);
  }

  bool get _isFill => widget.width == AppButtonWidth.fill || widget.expanded;

  ButtonStyle _getStyle(
    ColorScheme cs,
    PartnerTokenColors tc,
    PaletteShape shape,
  ) {
    final isFill = _isFill;
    final corner = widget.corner;
    switch (widget.variant) {
      case AppButtonVariant.primary:
        return AppButtonStyles.primary(
          cs,
          tc,
          widget.size,
          shape,
          isFill: isFill,
          corner: corner,
        );
      case AppButtonVariant.secondary:
        return AppButtonStyles.secondary(
          cs,
          tc,
          widget.size,
          shape,
          isFill: isFill,
          corner: corner,
        );
      case AppButtonVariant.text:
        return AppButtonStyles.text(cs, tc, widget.size, shape, corner: corner);
      case AppButtonVariant.neutral:
        return AppButtonStyles.neutral(
          cs,
          tc,
          widget.size,
          shape,
          isFill: isFill,
          corner: corner,
        );
      case AppButtonVariant.neutralText:
        return AppButtonStyles.neutralText(
          cs,
          tc,
          widget.size,
          shape,
          corner: corner,
        );
      case AppButtonVariant.ghost:
        return AppButtonStyles.ghost(
          cs,
          tc,
          widget.size,
          shape,
          isFill: isFill,
          corner: corner,
        );
      case AppButtonVariant.danger:
        return AppButtonStyles.danger(
          cs,
          tc,
          widget.size,
          shape,
          isFill: isFill,
          corner: corner,
        );
      case AppButtonVariant.icon:
        return AppButtonStyles.icon(cs, tc, widget.size);
    }
  }

  Widget _buildChild(ColorScheme cs, PartnerTokenColors tc) {
    if (widget.loading) {
      final spinnerColor = switch (widget.variant) {
        AppButtonVariant.primary => cs.onPrimary,
        AppButtonVariant.danger => cs.onError,
        AppButtonVariant.neutral ||
        AppButtonVariant.neutralText => tc.textPrimary,
        _ => tc.primaryText,
      };
      final spinner = SizedBox(
        height: 20,
        width: 20,
        child: CircularProgressIndicator(strokeWidth: 2, color: spinnerColor),
      );
      if (widget.loadingLabel != null) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            spinner,
            const SizedBox(width: AppSpacing.sm),
            Flexible(
              child: Text(
                widget.loadingLabel!,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
                textHeightBehavior: const TextHeightBehavior(
                  applyHeightToFirstAscent: false,
                  applyHeightToLastDescent: false,
                ),
              ),
            ),
          ],
        );
      }
      return spinner;
    }

    if (widget.icon != null) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(widget.icon, size: AppIconSize.md),
          const SizedBox(width: AppSpacing.sm),
          Flexible(
            child: Text(
              widget.label,
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
              textHeightBehavior: const TextHeightBehavior(
                applyHeightToFirstAscent: false,
                applyHeightToLastDescent: false,
              ),
            ),
          ),
        ],
      );
    }

    return Text(
      widget.label,
      overflow: TextOverflow.ellipsis,
      maxLines: 1,
      textHeightBehavior: const TextHeightBehavior(
        applyHeightToFirstAscent: false,
        applyHeightToLastDescent: false,
      ),
    );
  }
}

/// 焦点环叠加层：在子组件外侧绘制焦点环，但不占用布局空间。
///
/// 使用自定义 [RenderBox] 将焦点环绘制在子组件周围（溢出绘制），
/// 子组件的布局约束完全不受影响。
class _FocusRingOverlay extends SingleChildRenderObjectWidget {
  final double borderRadiusX;
  final bool focused;
  final Color focusRingColor;

  const _FocusRingOverlay({
    required this.borderRadiusX,
    required this.focused,
    required this.focusRingColor,
    required Widget child,
  }) : super(child: child);

  @override
  RenderObject createRenderObject(BuildContext context) {
    return RenderFocusRingOverlay(
      borderRadiusX: borderRadiusX,
      focused: focused,
      focusRingColor: focusRingColor,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    RenderFocusRingOverlay renderObject,
  ) {
    renderObject
      ..borderRadiusX = borderRadiusX
      ..focused = focused
      ..focusRingColor = focusRingColor;
  }
}

/// 自定义 RenderBox：布局完全由子组件决定，焦点环以溢出方式绘制在子组件外侧。
class RenderFocusRingOverlay extends RenderProxyBox {
  double _borderRadiusX;
  bool _focused;
  Color _focusRingColor;

  RenderFocusRingOverlay({
    required double borderRadiusX,
    required bool focused,
    required Color focusRingColor,
  }) : _borderRadiusX = borderRadiusX,
       _focused = focused,
       _focusRingColor = focusRingColor;

  double get borderRadiusX => _borderRadiusX;
  set borderRadiusX(double value) {
    if (_borderRadiusX != value) {
      _borderRadiusX = value;
      markNeedsPaint();
    }
  }

  bool get focused => _focused;
  set focused(bool value) {
    if (_focused != value) {
      _focused = value;
      markNeedsPaint();
    }
  }

  Color get focusRingColor => _focusRingColor;
  set focusRingColor(Color value) {
    if (_focusRingColor != value) {
      _focusRingColor = value;
      markNeedsPaint();
    }
  }

  @override
  void performLayout() {
    child!.layout(constraints, parentUsesSize: true);
    size = child!.size;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);

    if (_focused) {
      const ringGap = 2.0;
      const ringWidth = 2.0;
      final rect = Rect.fromLTWH(
        offset.dx - ringGap,
        offset.dy - ringGap,
        size.width + ringGap * 2,
        size.height + ringGap * 2,
      );
      final Path ringPath = buildSmoothRectPath(
        rect,
        BorderRadius.circular(_borderRadiusX + ringGap),
      );

      final paint = Paint()
        ..color = _focusRingColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = ringWidth;

      context.canvas.drawPath(ringPath, paint);

      final glowPaint = Paint()
        ..color = _focusRingColor.withValues(alpha: 0.3)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
      context.canvas.drawPath(ringPath, glowPaint);
    }
  }
}
