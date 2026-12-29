import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/smooth_corner.dart';

/// 浮卡视觉容器：圆角 radius2xl + 双层阴影 + 面底，无描边。
///
/// 用于上下文菜单、下拉菜单等「悬浮于页面之上」的临时面板。
/// 悬浮感由阴影承担，不靠描边（描边会让它看起来像另一张卡片）。
class FloatingSurface extends StatelessWidget {
  final Widget child;

  /// null 时按内容收缩（配合 IntrinsicWidth 使用）。
  final double? width;
  final EdgeInsetsGeometry padding;

  const FloatingSurface({
    super.key,
    required this.child,
    this.width,
    this.padding = const EdgeInsets.symmetric(vertical: AppSpacing.s1_5),
  });

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final radius = BorderRadius.circular(PaletteShape.of(context).radius2xl);
    return Container(
      width: width,
      decoration: smoothDecoration(
        borderRadius: radius,
        shadows: [
          // 主影：大而软，负责「离页面有一段距离」的悬浮感。
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.18),
            blurRadius: 40,
            offset: const Offset(0, 16),
          ),
          // 贴影：小而近，压住边缘让轮廓在浅色背景上也可辨。
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Material(
        color: tokens.surfaceCard,
        elevation: 0,
        shape: SmoothRectangleBorder(borderRadius: radius),
        clipBehavior: Clip.antiAlias,
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}
