import 'dart:async';
import 'package:flutter/material.dart';
import '../../../../../core/theme/app_icon_size.dart';
import '../../../../../core/theme/semantic_colors.dart';
import '../../../../../core/theme/smooth_corner.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../compat/symnex_names.dart';
import '../../../../../core/theme/app_spacing.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
enum ClipHintDirection { top, bottom }

class TimelineClipHint extends StatefulWidget {
  const TimelineClipHint({
    super.key,
    required this.direction,
    required this.clippedCount,
    required this.onExpand,
  });

  final ClipHintDirection direction;
  final int clippedCount;
  final VoidCallback onExpand;

  @override
  State<TimelineClipHint> createState() => _TimelineClipHintState();
}

class _TimelineClipHintState extends State<TimelineClipHint>
    with SingleTickerProviderStateMixin {
  bool _shown = false;
  late AnimationController _animCtrl;
  late Animation<double> _fadeAnim;
  Timer? _delayTimer;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
    );
    _fadeAnim = CurvedAnimation(parent: _animCtrl, curve: Curves.easeInOut);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maybeShowDelayed();
    });
  }

  @override
  void didUpdateWidget(TimelineClipHint old) {
    super.didUpdateWidget(old);
    if (old.clippedCount != widget.clippedCount) {
      if (widget.clippedCount > 0 && !_shown) {
        _maybeShowDelayed();
      } else if (widget.clippedCount == 0 && _shown) {
        _hide();
      }
    }
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    _animCtrl.dispose();
    super.dispose();
  }

  void _maybeShowDelayed() {
    _delayTimer?.cancel();
    _delayTimer = Timer(const Duration(milliseconds: 600), () {
      if (widget.clippedCount > 0 && mounted) {
        setState(() => _shown = true);
        _animCtrl.forward();
      }
    });
  }

  void _hide() {
    _delayTimer?.cancel();
    _animCtrl.reverse().then((_) {
      if (mounted) setState(() => _shown = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_shown || widget.clippedCount == 0) return const SizedBox.shrink();
    final surface = Theme.of(context).colorScheme.surface;
    final primary = SemanticColors.primaryOf(context);
    final isTop = widget.direction == ClipHintDirection.top;
    final arrow = isTop ? AppIcons.chevronUp : AppIcons.chevronDown;

    return FadeTransition(
      opacity: _fadeAnim,
      child: GestureDetector(
        onTap: widget.onExpand,
        behavior: HitTestBehavior.opaque,
        child: Semantics(
          label: isTop
              ? '${widget.clippedCount} 个任务在起始时间之前，点击调整时间轴'
              : '${widget.clippedCount} 个任务在结束时间之后，点击调整时间轴',
          button: true,
          child: SizedBox(
            height: 36,
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: smoothDecoration(
                  color: surface.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(context.shape.radiusXl),
                  borderColor: primary.withValues(alpha: 0.25),
                  borderWidth: 1,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '${widget.clippedCount}',
                      style: TextStyle(
                        fontFamily: SymNexTypography.fontFamilySans,
                        fontFamilyFallback: SymNexTypography.fontFamilyFallback,
                        fontSize: SymNexTypography.uiSmall,
                        fontWeight: FontWeight.w600,
                        color: primary,
                        height: 1.0,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.half),
                    Icon(arrow, size: AppIconSize.xxxs, color: primary),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
