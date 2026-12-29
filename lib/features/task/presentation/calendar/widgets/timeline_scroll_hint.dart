import 'dart:async';
import 'package:flutter/material.dart';
import '../../../../../core/theme/app_icon_size.dart';
import '../../../../../core/theme/semantic_colors.dart';
import '../../../../../core/theme/smooth_corner.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../compat/symnex_names.dart';
import '../../../../../core/theme/app_spacing.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
class TimelineScrollHint extends StatefulWidget {
  const TimelineScrollHint({
    super.key,
    required this.scrollController,
    required this.taskTopOffsets,
    this.clipTopBound = double.infinity,
  });

  final ScrollController scrollController;
  final List<double> taskTopOffsets;
  final double clipTopBound;

  @override
  State<TimelineScrollHint> createState() => _TimelineScrollHintState();
}

class _TimelineScrollHintState extends State<TimelineScrollHint>
    with SingleTickerProviderStateMixin {
  int _hiddenCount = 0;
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
    widget.scrollController.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _recompute();
      _maybeShowDelayed();
    });
  }

  @override
  void didUpdateWidget(TimelineScrollHint old) {
    super.didUpdateWidget(old);
    if (old.scrollController != widget.scrollController) {
      old.scrollController.removeListener(_onScroll);
      widget.scrollController.addListener(_onScroll);
    }
    if (old.taskTopOffsets != widget.taskTopOffsets) {
      _recompute();
    }
  }

  @override
  void dispose() {
    widget.scrollController.removeListener(_onScroll);
    _delayTimer?.cancel();
    _animCtrl.dispose();
    super.dispose();
  }

  void _onScroll() => _recompute();

  void _recompute() {
    if (!widget.scrollController.hasClients) return;
    final vpBottom = widget.scrollController.offset +
        widget.scrollController.position.viewportDimension;
    var count = 0;
    for (final top in widget.taskTopOffsets) {
      if (top < 0) continue;                      // 新增：排除顶部裁剪
      if (top > widget.clipTopBound) continue;    // 新增：排除底部裁剪
      if (top > vpBottom - 8) count++;
    }
    if (count == _hiddenCount) return;
    setState(() => _hiddenCount = count);
    if (count > 0 && !_shown) {
      _maybeShowDelayed();
    } else if (count == 0 && _shown) {
      _hide();
    }
  }

  void _maybeShowDelayed() {
    _delayTimer?.cancel();
    _delayTimer = Timer(const Duration(milliseconds: 600), () {
      if (_hiddenCount > 0 && mounted) {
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

  void _scrollToNext() {
    if (!widget.scrollController.hasClients || widget.taskTopOffsets.isEmpty) return;
    final vpBottom = widget.scrollController.offset +
        widget.scrollController.position.viewportDimension;
    double? next;
    for (final top in widget.taskTopOffsets) {
      if (top < 0) continue;                      // 新增
      if (top > widget.clipTopBound) continue;    // 新增
      if (top > vpBottom - 8) {
        next = top;
        break;
      }
    }
    if (next == null) return;
    final target = (next - widget.scrollController.position.viewportDimension / 3)
        .clamp(0.0, widget.scrollController.position.maxScrollExtent);
    widget.scrollController.animateTo(target,
        duration: const Duration(milliseconds: 400), curve: Curves.easeInOut);
  }

  @override
  Widget build(BuildContext context) {
    if (!_shown || _hiddenCount == 0) return const SizedBox.shrink();
    final surface = Theme.of(context).colorScheme.surface;
    final primary = SemanticColors.primaryOf(context);

    return FadeTransition(
      opacity: _fadeAnim,
      child: GestureDetector(
        onTap: _scrollToNext,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          height: 36,
          child: Center(
            child: Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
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
                    '$_hiddenCount',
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
                  Icon(AppIcons.chevronDown, size: AppIconSize.xxxs, color: primary),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
