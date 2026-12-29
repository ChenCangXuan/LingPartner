import 'package:flutter/material.dart';
import '../../core/theme/partner_theme.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/theme/app_spacing.dart';

class AppAnimations {
  AppAnimations._();

  static const Duration fast = PartnerTheme.fast;
  static const Duration medium = PartnerTheme.medium;
  static const Duration slow = PartnerTheme.slow;
  static const Duration pageTransition = PartnerTheme.normal;

  static const Curve defaultCurve = PartnerTheme.curveEaseOut;
  static const Curve decelerateCurve = Curves.easeOutCubic;
  static const Curve elasticCurve = Curves.elasticOut;
  static const Curve springCurve = Curves.elasticOut;

  static const double minScale = 0.95;
  static const double maxScale = 1.05;
}

class FadeIn extends StatefulWidget {
  final Widget child;
  final Duration duration;
  final Curve curve;
  final double delay;

  const FadeIn({
    super.key,
    required this.child,
    this.duration = AppAnimations.medium,
    this.curve = AppAnimations.defaultCurve,
    this.delay = 0,
  });

  @override
  State<FadeIn> createState() => _FadeInState();
}

class _FadeInState extends State<FadeIn> with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _opacityAnimation;
  late Animation<Offset> _slideAnimation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: widget.duration,
      vsync: this,
    );

    _opacityAnimation = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(parent: _controller, curve: widget.curve),
    );

    _slideAnimation = Tween<Offset>(
      begin: const Offset(0, 0.3),
      end: Offset.zero,
    ).animate(
      CurvedAnimation(parent: _controller, curve: widget.curve),
    );

    Future.delayed(Duration(milliseconds: (widget.delay * 1000).round()), () {
      if (mounted) _controller.forward();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MotionHelper.shouldReduceMotion(context)) {
      return RepaintBoundary(child: widget.child);
    }

    return RepaintBoundary(
      child: FadeTransition(
        opacity: _opacityAnimation,
        child: SlideTransition(
          position: _slideAnimation,
          child: widget.child,
        ),
      ),
    );
  }
}

class StaggeredList extends StatefulWidget {
  final List<Widget> children;
  final Duration staggerDelay;
  final Duration itemDuration;
  final double spacing;

  const StaggeredList({
    super.key,
    required this.children,
    this.staggerDelay = const Duration(milliseconds: 100),
    this.itemDuration = AppAnimations.medium,
    this.spacing = AppSpacing.sm,
  });

  @override
  State<StaggeredList> createState() => _StaggeredListState();
}

class _StaggeredListState extends State<StaggeredList>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  final List<CurvedAnimation> _animations = [];

  @override
  void initState() {
    super.initState();
    _initAnimation();
  }

  void _initAnimation() {
    for (final a in _animations) {
      a.dispose();
    }
    _animations.clear();

    _controller?.dispose();

    final totalMs = widget.itemDuration.inMilliseconds +
        widget.staggerDelay.inMilliseconds *
            (widget.children.length - 1).clamp(0, 999999);
    _controller = AnimationController(
      duration: Duration(milliseconds: totalMs),
      vsync: this,
    );

    for (var i = 0; i < widget.children.length; i++) {
      final begin = (i * widget.staggerDelay.inMilliseconds) / totalMs;
      final end =
          (begin + widget.itemDuration.inMilliseconds / totalMs).clamp(0.0, 1.0);
      _animations.add(
        CurvedAnimation(
          parent: _controller!,
          curve: Interval(begin, end, curve: Curves.easeOut),
        ),
      );
    }

    _controller!.forward();
  }

  @override
  void didUpdateWidget(StaggeredList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.children.length != widget.children.length ||
        oldWidget.staggerDelay != widget.staggerDelay ||
        oldWidget.itemDuration != widget.itemDuration) {
      _initAnimation();
    }
  }

  @override
  void dispose() {
    for (final a in _animations) {
      a.dispose();
    }
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MotionHelper.shouldReduceMotion(context);
    final controller = _controller;

    if (controller == null || reduceMotion) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: widget.children.asMap().entries.map((entry) {
          return Padding(
            padding: EdgeInsets.only(bottom: widget.spacing),
            child: RepaintBoundary(child: entry.value),
          );
        }).toList(),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: widget.children.asMap().entries.map((entry) {
        final index = entry.key;
        final child = entry.value;

        if (index >= _animations.length) {
          return Padding(
            padding: EdgeInsets.only(bottom: widget.spacing),
            child: RepaintBoundary(child: child),
          );
        }

        return Padding(
          padding: EdgeInsets.only(bottom: widget.spacing),
          child: RepaintBoundary(
            child: FadeTransition(
              opacity: _animations[index],
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, 0.3),
                  end: Offset.zero,
                ).animate(_animations[index]),
                child: child,
              ),
            ),
          ),
        );
      }).toList(),
    );
  }
}

class ViewportFadeItem extends StatefulWidget {
  final Widget child;

  const ViewportFadeItem({super.key, required this.child});

  @override
  State<ViewportFadeItem> createState() => _ViewportFadeItemState();
}

class _ViewportFadeItemState extends State<ViewportFadeItem>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fadeAnimation;
  bool _hasAnimated = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: PartnerTheme.normal,
    );
    _fadeAnimation = Tween<double>(begin: 0.5, end: 1.0).animate(
      CurvedAnimation(parent: _controller, curve: PartnerTheme.curveDecelerate),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MotionHelper.shouldReduceMotion(context)) {
      return widget.child;
    }

    if (!_hasAnimated) {
      _hasAnimated = true;
      _controller.forward();
    }

    return FadeTransition(
      opacity: _fadeAnimation,
      child: widget.child,
    );
  }
}

class PulseAnimator extends StatefulWidget {
  final Widget child;
  final double minScale;
  final double maxScale;
  final Duration duration;

  const PulseAnimator({
    super.key,
    required this.child,
    this.minScale = 1.0,
    this.maxScale = 1.05,
    this.duration = const Duration(seconds: 2),
  });

  @override
  State<PulseAnimator> createState() => _PulseAnimatorState();
}

class _PulseAnimatorState extends State<PulseAnimator>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _scaleAnimation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: widget.duration,
      vsync: this,
    )..repeat(reverse: true);

    _scaleAnimation = Tween<double>(
      begin: widget.minScale,
      end: widget.maxScale,
    ).animate(CurvedAnimation(parent: _controller, curve: PartnerTheme.curveStandard));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MotionHelper.shouldReduceMotion(context)) {
      return RepaintBoundary(child: widget.child);
    }

    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _scaleAnimation,
        builder: (context, child) {
          return Transform.scale(scale: _scaleAnimation.value, child: child);
        },
        child: widget.child,
      ),
    );
  }
}

class Pressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onPressed;
  final double scaleDown;
  final Duration duration;

  const Pressable({
    super.key,
    required this.child,
    this.onPressed,
    this.scaleDown = 0.95,
    this.duration = AppAnimations.fast,
  });

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _isPressed = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTapDown: (_) => setState(() => _isPressed = true),
      onTapUp: (_) {
        setState(() => _isPressed = false);
        widget.onPressed?.call();
      },
      onTapCancel: () => setState(() => _isPressed = false),
      child: AnimatedContainer(
        duration: widget.duration,
        transform: Matrix4.diagonal3Values(
          _isPressed ? widget.scaleDown : 1.0,
          _isPressed ? widget.scaleDown : 1.0,
          1.0,
        ),
        child: widget.child,
      ),
    );
  }
}
