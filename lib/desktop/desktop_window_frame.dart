import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_top_bar_geometry.dart';
import '../core/theme/palette/palette_shape.dart';
import '../core/theme/smooth_corner.dart';
import 'desktop_brand.dart';
import 'desktop_shell.dart';

/// Installed only by the interactive Windows entry point. Wrap the navigator
/// inside MaterialApp so the title shares its theme and stays above all routes.
class DesktopWindowFrame extends InheritedWidget {
  const DesktopWindowFrame({
    super.key,
    required this.shell,
    required this.onCommand,
    required super.child,
  });

  final DesktopShellController shell;
  final ValueChanged<DesktopWindowCommand> onCommand;

  // The runner scales this single logical measurement per monitor. The final
  // three squares are flush right, including their transparent hit margins.
  static const extent = AppTopBarGeometry.buttonDiameter;

  static Widget wrapNavigator(BuildContext context, Widget? navigator) {
    final frame = context
        .dependOnInheritedWidgetOfExactType<DesktopWindowFrame>();
    if (frame == null) return navigator!;
    return Overlay.wrap(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Caption(frame: frame),
          Expanded(
            child: ClipRect(
              child: LayoutBuilder(
                builder: (context, bounds) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(size: bounds.biggest),
                  child: Semantics(
                    container: true,
                    explicitChildNodes: true,
                    child: navigator!,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  bool updateShouldNotify(DesktopWindowFrame oldWidget) =>
      shell != oldWidget.shell || onCommand != oldWidget.onCommand;
}

class _Caption extends StatelessWidget {
  const _Caption({required this.frame});

  final DesktopWindowFrame frame;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final shell = frame.shell;
    return SizedBox(
      height: DesktopWindowFrame.extent,
      child: Material(
        color: colors.surfaceBase,
        child: Row(
          textDirection: TextDirection.ltr,
          children: [
            Expanded(
              child: DesktopToolbar(
                shell: shell,
                extent: DesktopWindowFrame.extent,
              ),
            ),
            _WindowButton(
              command: DesktopWindowCommand.minimizeWindow,
              onCommand: frame.onCommand,
              label: '最小化窗口',
            ),
            ListenableBuilder(
              listenable: shell,
              builder: (context, _) => _WindowButton(
                command: DesktopWindowCommand.toggleMaximizeWindow,
                onCommand: frame.onCommand,
                label: shell.maximized ? '还原窗口' : '最大化窗口',
                nativeHover: shell.maximizeHovered,
                nativePress: shell.maximizePressed,
                maximized: shell.maximized,
              ),
            ),
            _WindowButton(
              command: DesktopWindowCommand.closeWindow,
              onCommand: frame.onCommand,
              label: '关闭窗口',
            ),
          ],
        ),
      ),
    );
  }
}

class _WindowButton extends StatefulWidget {
  const _WindowButton({
    required this.command,
    required this.onCommand,
    required this.label,
    this.maximized = false,
    this.nativeHover = false,
    this.nativePress = false,
  });

  final DesktopWindowCommand command;
  final ValueChanged<DesktopWindowCommand> onCommand;
  final String label;
  final bool maximized;
  final bool nativeHover;
  final bool nativePress;

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;

  void _activate() => widget.onCommand(widget.command);

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final hovered = _hovered || widget.nativeHover;
    final pressed = _pressed || (widget.nativePress && widget.nativeHover);
    final close = hovered && widget.command == DesktopWindowCommand.closeWindow;
    final fill = close
        ? colors.statusErrorTint
        : pressed
        ? colors.iconPressedBg
        : hovered || _focused
        ? colors.surfaceRaised
        : Colors.transparent;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 120);
    return Semantics(
      container: true,
      excludeSemantics: true,
      button: true,
      focusable: true,
      focused: _focused,
      onTap: _activate,
      label: widget.label,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.basic,
        onShowFocusHighlight: (value) => setState(() => _focused = value),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _activate();
              return null;
            },
          ),
        },
        child: MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            key: ValueKey(widget.command),
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _pressed = true),
            onTapCancel: () => setState(() => _pressed = false),
            onTapUp: (_) => setState(() => _pressed = false),
            onTap: _activate,
            child: SizedBox.square(
              dimension: DesktopWindowFrame.extent,
              child: Center(
                child: AnimatedContainer(
                  duration: duration,
                  curve: Curves.easeOutCubic,
                  width: AppSpacing.xxl,
                  height: AppSpacing.xxl,
                  alignment: Alignment.center,
                  decoration: smoothDecoration(
                    radius: PaletteShape.pebbleRadiusFor(AppSpacing.xxl),
                    color: fill,
                    borderColor: _focused ? colors.focusRing : null,
                  ),
                  child: IconTheme(
                    data: IconThemeData(
                      color: close
                          ? colors.statusError
                          : hovered || _focused || pressed
                          ? colors.iconPrimary
                          : colors.iconSecondary,
                    ),
                    child: AnimatedScale(
                      duration: duration,
                      curve: Curves.easeOutCubic,
                      scale: pressed ? 0.9 : 1,
                      child: Builder(
                        builder: (context) => CustomPaint(
                          size: const Size.square(AppIconSize.xxs),
                          painter: _FrameGlyph(
                            widget.command,
                            widget.maximized,
                            IconTheme.of(context).color!,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 窗口使用约定俗成的短横、方框、双框和交叉线，线条随系统缩放。
class _FrameGlyph extends CustomPainter {
  const _FrameGlyph(this.command, this.maximized, this.ink);
  final DesktopWindowCommand command;
  final bool maximized;
  final Color ink;
  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = PartnerTheme.borderWidthThin
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final rect = (Offset.zero & size).deflate(pen.strokeWidth);
    switch (command) {
      case DesktopWindowCommand.minimizeWindow:
        canvas.drawLine(rect.centerLeft, rect.centerRight, pen);
      case DesktopWindowCommand.closeWindow:
        canvas.drawLine(rect.topLeft, rect.bottomRight, pen);
        canvas.drawLine(rect.topRight, rect.bottomLeft, pen);
      case DesktopWindowCommand.toggleMaximizeWindow:
        final gap = maximized ? AppSpacing.half : 0.0;
        final box = Rect.fromLTRB(
          rect.left,
          rect.top + gap,
          rect.right - gap,
          rect.bottom,
        );
        canvas.drawRect(box, pen);
        if (maximized) {
          canvas.drawPath(
            Path()
              ..moveTo(rect.left + gap, box.top)
              ..lineTo(rect.left + gap, rect.top)
              ..lineTo(rect.right, rect.top)
              ..lineTo(rect.right, rect.bottom - gap)
              ..lineTo(box.right, rect.bottom - gap),
            pen,
          );
        }
    }
  }

  @override
  bool shouldRepaint(_FrameGlyph old) =>
      old.command != command || old.maximized != maximized || old.ink != ink;
}
