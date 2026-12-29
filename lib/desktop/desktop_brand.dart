import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/smooth_corner.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_icons.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_shell.dart';

/// 主导航只显示原字标中的名称。产品图形由「伙伴」入口承担。
class DesktopBrand extends StatelessWidget {
  const DesktopBrand({super.key});

  @override
  Widget build(BuildContext context) {
    // 原字标 906 × 154，字母从 x=143 开始。只裁剪留白，不拉伸字形。
    const width = 906.0, height = 154.0, word = width - 143.0;
    const scale = AppIconSize.nav / height;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height < 420
          ? AppSpacing.section
          : AppSpacing.space16,
      child: Padding(
        padding: const EdgeInsets.only(left: AppSpacing.space5),
        child: Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            key: const ValueKey('desktop.name'),
            width: word * scale,
            height: height * scale,
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.centerRight,
                minWidth: width * scale,
                maxWidth: width * scale,
                minHeight: height * scale,
                maxHeight: height * scale,
                child: SvgPicture.asset(
                  context.isDarkMode
                      ? 'assets/brand/LingPartner-Gummy-row-reverse.svg'
                      : 'assets/brand/LingPartner-Gummy-row.svg',
                  semanticsLabel: 'LingPartner',
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 窗口动作始终留在同一行。命中区域与 Win32Window::FrameHitTest 对齐。
class DesktopToolbar extends StatefulWidget {
  const DesktopToolbar({super.key, required this.shell, required this.extent});
  final DesktopShellController shell;
  final double extent;

  @override
  State<DesktopToolbar> createState() => _DesktopToolbarState();
}

class _DesktopToolbarState extends State<DesktopToolbar> {
  double get start => AppSpacing.xxl - widget.extent / 2;

  (DesktopShellController, int, int)? _placement;

  void _placeActions(int directoryStart) {
    final bounds = (widget.shell, start.round(), directoryStart);
    if (_placement == bounds) return;
    _placement = bounds;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _placement != bounds) return;
      final platform = widget.shell.platform;
      if (platform is MethodChannelDesktopShellPlatform &&
          widget.shell.initialized) {
        platform.placeToolbar(bounds.$2, bounds.$3);
      }
    });
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String?>(
    valueListenable: widget.shell.directoryName,
    builder: (context, directory, _) {
      final size = MediaQuery.sizeOf(context);
      final wide =
          size.width >= PartnerLayout.compact &&
          size.height - widget.extent >= 420;
      final afterGlobal = start + widget.extent * 2;
      final anchor = wide ? PartnerLayout.rail : afterGlobal;
      _placeActions(directory == null ? 0 : anchor.round());
      return Row(
        textDirection: TextDirection.ltr,
        children: [
          SizedBox(width: start),
          _ToolbarAction(
            id: 'desktop.search.open',
            extent: widget.extent,
            label: '搜索',
            icon: AppIcons.search,
            onTap: () => widget.shell.onSearch?.call(),
          ),
          _ToolbarAction(
            id: 'desktop.devices.open',
            extent: widget.extent,
            label: '设备与配对',
            icon: AppIcons.partnerComputer,
            onTap: () => widget.shell.onDevices?.call(),
          ),
          if (directory != null) ...[
            SizedBox(width: anchor - afterGlobal),
            ValueListenableBuilder<bool>(
              valueListenable: widget.shell.directoryExpanded,
              builder: (context, expanded, _) => _ToolbarAction(
                id: 'desktop.directory.toggle',
                extent: widget.extent,
                label: expanded ? '收起$directory' : '展开$directory',
                onTap: () => widget.shell.onDirectory?.call(),
                expanded: expanded,
              ),
            ),
          ],
        ],
      );
    },
  );
}

class _ToolbarAction extends StatefulWidget {
  const _ToolbarAction({
    required this.id,
    required this.extent,
    required this.label,
    required this.onTap,
    this.icon,
    this.expanded,
  });
  final String id, label;
  final double extent;
  final IconData? icon;
  final bool? expanded;
  final VoidCallback onTap;

  @override
  State<_ToolbarAction> createState() => _ToolbarActionState();
}

class _ToolbarActionState extends State<_ToolbarAction> {
  bool _hover = false;
  bool _pressed = false;
  bool _focused = false;

  bool get _keyboard =>
      _focused &&
      FocusManager.instance.highlightMode == FocusHighlightMode.traditional;

  void _highlightChanged() {
    if (mounted) setState(() {});
  }

  void _focusChanged(bool value) {
    if (_focused == value) return;
    if (value) {
      FocusManager.instance.addListener(_highlightChanged);
    } else {
      FocusManager.instance.removeListener(_highlightChanged);
    }
    setState(() {
      _focused = value;
      if (!value) _pressed = false;
    });
  }

  void _press(bool value) {
    if (_pressed == value) return;
    setState(() => _pressed = value);
  }

  void _leave() {
    if (!_hover && !_pressed) return;
    setState(() {
      _hover = false;
      _pressed = false;
    });
  }

  @override
  void dispose() {
    if (_focused) FocusManager.instance.removeListener(_highlightChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final tint = _hover || _pressed ? ink.textPrimary : ink.textSecondary;
    final open = widget.expanded;
    final fill = _pressed
        ? ink.iconPressedBg
        : _hover
        ? ink.iconHoverBg
        : Colors.transparent;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 90);
    return Tooltip(
      message: widget.label,
      excludeFromSemantics: true,
      preferBelow: true,
      positionDelegate: MediaQuery.sizeOf(context).width < 480
          ? null
          : (box) => Offset(
              PartnerLayout.rail + widget.extent + AppSpacing.sm,
              box.target.dy - box.tooltipSize.height / 2,
            ),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.s1_5,
      ),
      decoration: smoothDecoration(
        color: ink.inverseSurface,
        radius: context.shape.radiusMd,
      ),
      waitDuration: const Duration(milliseconds: 500),
      child: Semantics(
        button: true,
        label: widget.label,
        expanded: open,
        child: MouseRegion(
          onExit: (_) => _leave(),
          child: InkWell(
            key: ValueKey(widget.id),
            hoverColor: Colors.transparent,
            focusColor: Colors.transparent,
            highlightColor: Colors.transparent,
            splashFactory: NoSplash.splashFactory,
            customBorder: const CircleBorder(),
            onHover: (value) {
              if (_hover == value) return;
              setState(() => _hover = value);
            },
            onFocusChange: _focusChanged,
            onTapDown: (_) => _press(true),
            onTapCancel: () => _press(false),
            onTapUp: (_) => _press(false),
            onTap: widget.onTap,
            child: SizedBox.square(
              dimension: widget.extent,
              child: Center(
                child: AnimatedContainer(
                  duration: duration,
                  alignment: Alignment.center,
                  width: AppSpacing.xxl,
                  height: AppSpacing.xxl,
                  decoration: smoothDecoration(
                    color: fill,
                    radius: context.shape.radiusMd,
                    borderColor: _keyboard ? ink.focusRing : null,
                  ),
                  child: open == null
                      ? Icon(widget.icon, size: AppIconSize.lg, color: tint)
                      : CustomPaint(
                          key: ValueKey(
                            open ? 'desktop.collapse' : 'desktop.expand',
                          ),
                          size: const Size.square(AppIconSize.lg),
                          painter: _SidebarGlyph(open, tint),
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

/// 展开和收起共用同一块侧栏轮廓，箭头朝实际移动方向。
class _SidebarGlyph extends CustomPainter {
  const _SidebarGlyph(this.expanded, this.ink);
  final bool expanded;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = PartnerTheme.borderWidthMedium
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..color = ink;
    canvas.drawRRect(
      RRect.fromRectXY(
        Rect.fromLTRB(w * .09, h * .13, w * .91, h * .87),
        w * .18,
        h * .18,
      ),
      pen,
    );
    canvas.drawLine(Offset(w * .35, h * .15), Offset(w * .35, h * .85), pen);
    final from = w * (expanded ? .68 : .56), to = w * (expanded ? .56 : .68);
    canvas.drawPath(
      Path()
        ..moveTo(from, h * .38)
        ..lineTo(to, h * .5)
        ..lineTo(from, h * .62),
      pen,
    );
  }

  @override
  bool shouldRepaint(_SidebarGlyph old) =>
      old.expanded != expanded || old.ink != ink;
}
