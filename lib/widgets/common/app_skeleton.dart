import 'package:flutter/material.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/accessibility/motion_helper.dart';

enum SkeletonShape { box, circle, text, ring }

/// 骨架占位尺寸口径。
///
/// 骨架的职责是「占位与实物同高同宽」，这些尺寸跟真实控件走，不跟间距档走，
/// 所以单列在这里而不是塞进 AppSpacing——改一个不会牵动任何真控件。
class SkeletonMetrics {
  SkeletonMetrics._();

  /// 空心圈占位直径（勾选圈、日历当前日圈）。
  static const double ring = 28;

  /// 时间/日期标签占位宽度。
  static const double labelWidth = 36;

  /// 列表首行占位高度。
  static const double rowHeight = 44;

  /// 列表行占位高度。
  static const double listRowHeight = 56;

  /// 胶囊占位宽度（中）。
  static const double capsuleMd = 56;

  /// 胶囊占位宽度（大）。
  static const double capsuleLg = 72;

  /// 分组标题占位宽度。
  static const double groupTitle = 96;
}
class AppSkeleton extends StatefulWidget {
  final SkeletonShape shape;
  final double width;
  final double height;
  final BorderRadius? borderRadius;

  const AppSkeleton({
    super.key,
    this.shape = SkeletonShape.box,
    this.width = double.infinity,
    this.height = 16,
    this.borderRadius,
  });

  @override
  State<AppSkeleton> createState() => _AppSkeletonState();
}

class _AppSkeletonState extends State<AppSkeleton>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  Shader? _cachedShader;
  Rect? _lastBounds;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      // 脉冲周期 2s（§3.7）：比原 1.5s 更缓，扫光不刺眼。
      duration: PartnerTheme.pulse,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final shouldReduce = MotionHelper.shouldReduceMotion(context);
    if (_reduceMotion != shouldReduce) {
      _reduceMotion = shouldReduce;
      if (_reduceMotion) {
        _controller.stop();
      } else {
        _controller.repeat();
      }
    }
    if (!_reduceMotion && !_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _cachedShader = null;
    _lastBounds = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 底色 = surfaceSunken（§3.7）：下沉面。
    // 扫光高亮取 surfaceCard（面底）：surfaceBase 在 v1 预设下与 surfaceSunken
    // 同值（都是 gray50），高亮会等于底色、脉冲不可见；surfaceCard 两套预设
    // 都比 sunken 亮一档，扫光始终成立。
    final tokens = context.tokenColors;
    final shape = PaletteShape.of(context);
    // 底色 = 页面底上叠 14% 三级文字色：浅色下对页面底约 1.15–1.20:1，
    // 深色下约 1.15–1.25:1，都高于可感知阈值（旧底色 surfaceSunken 在浅色
    // 只有 1.02–1.06，等于看不见）。扫光高亮取同一叠加的 6%，
    // 比底色亮一档、两套主题下脉冲都成立。
    final Color baseColor = Color.alphaBlend(
      tokens.textTertiary.withValues(alpha: 0.14),
      tokens.surfaceBase,
    );
    final Color highlightColor = Color.alphaBlend(
      tokens.textTertiary.withValues(alpha: 0.06),
      tokens.surfaceBase,
    );

    if (_reduceMotion) {
      return _buildShape(baseColor, shape);
    }

    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          return ShaderMask(
            blendMode: BlendMode.srcATop,
            shaderCallback: (bounds) {
              if (_lastBounds != bounds) {
                _lastBounds = bounds;
                _cachedShader = _createGradient(bounds, baseColor, highlightColor);
              }
              return _cachedShader!;
            },
            child: child,
          );
        },
        child: _buildShape(baseColor, shape),
      ),
    );
  }

  Widget _buildShape(Color fillColor, PaletteShape shape) {
    switch (widget.shape) {
      case SkeletonShape.box:
        return Container(
          width: widget.width,
          height: widget.height,
          decoration: smoothDecoration(
            color: fillColor,
            borderRadius: widget.borderRadius ??
                BorderRadius.circular(shape.radiusSm),
          ),
        );
      case SkeletonShape.circle:
        return Container(
          width: widget.width != double.infinity ? widget.width : widget.height,
          height: widget.height,
          decoration: BoxDecoration(
            color: fillColor,
            shape: BoxShape.circle,
          ),
        );
      case SkeletonShape.text:
        return Container(
          width: widget.width,
          height: widget.height,
          decoration: smoothDecoration(
            color: fillColor,
            radius: shape.radiusSm,
          ),
        );
      case SkeletonShape.ring:
        // 空心描边圆：真实界面里的勾选圈 / 日期圈是描边圆，实心球占位会
        // 让人误判成「已选中」。
        return Container(
          width: widget.width != double.infinity ? widget.width : widget.height,
          height: widget.height,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: fillColor, width: PartnerTheme.borderWidthMedium),
          ),
        );
    }
  }

  Shader _createGradient(Rect bounds, Color baseColor, Color highlightColor) {
    return LinearGradient(
      colors: [baseColor, highlightColor, baseColor],
      stops: const [0.0, 0.5, 1.0],
      begin: Alignment(-1.0 + 2.0 * _controller.value, 0),
      end: Alignment(1.0 + 2.0 * _controller.value, 0),
    ).createShader(bounds);
  }
}
