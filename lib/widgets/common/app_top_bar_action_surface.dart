import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/smooth_corner.dart';

/// 共用顶栏动作表面：只由需要轻悬浮的单键或组合键显式采用。
///
/// 外侧画柔影，内侧裁切反馈。它不提供尺寸、手势识别、焦点或语义，
/// 原按钮仍独立负责这些能力。
class AppTopBarActionSurface extends StatefulWidget {
  const AppTopBarActionSurface({
    super.key,
    required this.child,
    this.enabled = true,
    this.tintOnPress = true,
    this.clipContent = true,
  });

  final Widget child;
  final bool enabled;

  /// 自带局部按压反馈的动作只需收影，不给整枚壳再染一层。
  final bool tintOnPress;

  /// 内容自带墨迹边界时可仅保留外壳形状，让原矩形按钮独立命中。
  final bool clipContent;

  /// Keeps the active read-aloud glyph visible without altering the shared fill.
  /// Apply only to the active read-aloud slot's existing Material Ink.
  static ({Color hover, Color focus, Color highlight, Color splash})
  activeReadAloudInk(BuildContext context) {
    final ink = AppElevation.level1(context).single.color;
    final dark = context.isDarkMode;
    // The four translucent layers can overlap. Keep the light stack below 8%;
    // darkening the dark fill instead of whitening it preserves glyph contrast.
    return (
      hover: ink.withValues(alpha: dark ? 0.10 : 0.013),
      focus: ink.withValues(alpha: dark ? 0.18 : 0.022),
      highlight: ink.withValues(alpha: dark ? 0.12 : 0.017),
      splash: ink.withValues(alpha: dark ? 0.14 : 0.020),
    );
  }

  @override
  State<AppTopBarActionSurface> createState() => _AppTopBarActionSurfaceState();
}

/// 命中区保留整格，按压只在图标周围反馈，松手即退出。
class _SlotFeedback extends StatefulWidget {
  const _SlotFeedback({required this.child});
  final Widget child;

  @override
  State<_SlotFeedback> createState() => _SlotFeedbackState();
}

mixin _PressTracking<W extends StatefulWidget> on State<W> {
  int? _pressedPointer;

  void _release(int pointer) {
    if (_pressedPointer == pointer) {
      setState(() => _pressedPointer = null);
    }
  }

  Widget tracking(Widget child, {bool enabled = true}) => Listener(
    onPointerDown: (event) {
      if (enabled &&
          _pressedPointer == null &&
          (event.buttons & kPrimaryButton) != 0) {
        setState(() => _pressedPointer = event.pointer);
      }
    },
    onPointerMove: (event) {
      if (_pressedPointer == event.pointer &&
          !(Offset.zero & context.size!).contains(event.localPosition)) {
        _release(event.pointer);
      }
    },
    onPointerUp: (event) => _release(event.pointer),
    onPointerCancel: (event) => _release(event.pointer),
    child: child,
  );
}

class _SlotFeedbackState extends State<_SlotFeedback>
    with _PressTracking<_SlotFeedback> {
  @override
  Widget build(BuildContext context) {
    final pressed = _pressedPointer != null;
    // 深色表面压暗底色，避免稀释正在朗读时的强调色。
    final pressColor = context.isDarkMode
        ? AppTopBarActionSurface.activeReadAloudInk(context).highlight
        : context.tokenColors.iconPressedBg;
    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.s0_75),
            child: AnimatedOpacity(
              key: const ValueKey('topBar.slot.press'),
              duration: pressed
                  ? Duration.zero
                  : MotionHelper.effectiveDuration(
                      context,
                      PartnerTheme.buttonPressDuration,
                    ),
              opacity: pressed ? 1 : 0,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: pressColor,
                ),
              ),
            ),
          ),
        ),
        tracking(widget.child),
      ],
    );
  }
}

class _AppTopBarActionSurfaceState extends State<AppTopBarActionSurface>
    with _PressTracking<AppTopBarActionSurface> {
  @override
  void didUpdateWidget(covariant AppTopBarActionSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) _pressedPointer = null;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final radius = BorderRadius.circular(context.shape.topBarPebble);
    final fill = Color.lerp(
      tokens.surfaceBase,
      AppElevation.floatingControlFill(context, tokens),
      context.isDarkMode ? 0.12 : 0.35,
    )!;
    final pressed = _pressedPointer != null;
    final contact = AppElevation.level1(context).single;
    final pressure = pressed ? 0.5 : 1.0;

    final content = tracking(widget.child, enabled: widget.enabled);
    return AnimatedContainer(
      duration: MotionHelper.effectiveDuration(
        context,
        PartnerTheme.buttonPressDuration,
      ),
      decoration: smoothDecoration(
        color: pressed && widget.tintOnPress
            ? Color.lerp(fill, Color.alphaBlend(tokens.iconHoverBg, fill), 0.6)
            : fill,
        borderRadius: radius,
        shadows: [
          BoxShadow(
            color: contact.color.withValues(alpha: contact.color.a * pressure),
            offset: contact.offset,
            blurRadius: contact.blurRadius,
            spreadRadius: contact.spreadRadius,
            blurStyle: contact.blurStyle,
          ),
        ],
      ),
      child: widget.clipContent
          ? ClipSmoothRect(borderRadius: radius, child: content)
          : content,
    );
  }
}

/// 组合动作共享一个轮廓，每个槽的点击、焦点、长按和读屏各自独立。
class AppTopBarActionGroup extends StatelessWidget {
  const AppTopBarActionGroup({
    super.key,
    required this.left,
    required this.right,
    this.first,
    this.lifted = true,
  });
  final Widget left;
  final Widget right;
  final Widget? first;
  final bool lifted;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    Widget divider(String id) => SizedBox(
      key: ValueKey(id),
      width: AppSpacing.dividerWidth,
      height: AppIconSize.md,
      child: ColoredBox(color: lifted ? ink.dividerSubtle : ink.dividerLine),
    );
    Widget slot(Widget child) => SizedBox(
      width: AppTopBarGeometry.actionSlot,
      height: AppTopBarGeometry.buttonDiameter,
      child: _SlotFeedback(
        child: Material(type: MaterialType.transparency, child: child),
      ),
    );
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (first != null) ...[
          slot(first!),
          divider('top_bar_dual_capsule_divider_read_aloud'),
        ],
        slot(left),
        divider('top_bar_dual_capsule_divider'),
        slot(right),
      ],
    );
    if (lifted) return AppTopBarActionSurface(tintOnPress: false, child: row);
    final radius = BorderRadius.circular(context.shape.topBarPebble);
    return Container(
      height: AppTopBarGeometry.buttonDiameter,
      decoration: smoothDecoration(
        color: AppElevation.floatingControlFill(context, ink),
        borderRadius: radius,
      ),
      foregroundDecoration: smoothDecoration(
        borderRadius: radius,
        side: BorderSide(
          color: context.isDarkMode ? ink.glassOverlayBorder : ink.dividerLine,
          width: AppSpacing.dividerWidth,
        ),
      ),
      child: ClipSmoothRect(borderRadius: radius, child: row),
    );
  }
}
