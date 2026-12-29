import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/smooth_corner.dart';
import '../core/theme/partner_token_colors.dart';

/// 桌面只有一个主工作面。窗口控制、导航和快速目录共用外围纸色。
/// 对话、列表、正文共用内部纸色，二级栏沿用当前工作面。
class DesktopWorkspaceSurface extends StatelessWidget {
  const DesktopWorkspaceSurface({
    super.key,
    required this.child,
    required this.wide,
  });
  final Widget child;
  final bool wide;

  /// 目录与其中的二级菜单继承同一块纸面，避免子层另起底色。
  static Color paperOf(BuildContext context) {
    final ink = context.tokenColors;
    return Color.lerp(
      ink.surfaceBase,
      ink.surfaceCard,
      context.isDarkMode ? .53 : .92,
    )!;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ink = context.tokenColors;
    final paper = paperOf(context);
    final edge = ink.dividerSubtle;
    final radius = BorderRadius.horizontal(
      left: Radius.circular(
        wide ? context.shape.radius2xl : context.shape.radiusLg,
      ),
    );
    final inner = theme.copyWith(
      scaffoldBackgroundColor: paper,
      canvasColor: paper,
      colorScheme: theme.colorScheme.copyWith(
        surface: paper,
        surfaceContainerLow: paper,
      ),
      extensions: [
        for (final extension in theme.extensions.values)
          if (extension is! PartnerTokenColors) extension,
        ink.copyWith(surfaceBase: paper),
      ],
    );
    return Material(
      key: const ValueKey('desktop.workspace.paper'),
      color: paper,
      shape: SmoothRectangleBorder(borderRadius: radius),
      clipBehavior: Clip.antiAlias,
      child: CustomPaint(
        foregroundPainter: _WorkspaceSeam(radius, edge),
        child: Theme(data: inner, child: child),
      ),
    );
  }
}

/// 只沿标题和导航画交界线。右、下两笔移出裁剪区，内容延伸到窗口边缘。
class _WorkspaceSeam extends CustomPainter {
  const _WorkspaceSeam(this.radius, this.color);
  final BorderRadius radius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const rule = AppSpacing.hairline;
    final frame = Rect.fromLTWH(rule / 2, rule / 2, size.width, size.height);
    canvas.drawPath(
      buildSmoothRectPath(frame, radius),
      Paint()
        ..color = color
        ..strokeWidth = rule
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(_WorkspaceSeam old) =>
      radius != old.radius || color != old.color;
}
