part of 'app_segmented_control.dart';

const ValueKey<String> _paperFocusRingKey = ValueKey<String>(
  'segmented.paper.focusRing',
);

/// Hover affects only the label. Press and keyboard focus stay separate.
class _PaperSegmentInk extends StatefulWidget {
  const _PaperSegmentInk({
    required this.onTap,
    required this.builder,
    this.onLongPress,
  });

  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Widget Function(BuildContext context, bool hovered, bool focused)
  builder;

  @override
  State<_PaperSegmentInk> createState() => _PaperSegmentInkState();
}

class _PaperSegmentInkState extends State<_PaperSegmentInk> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return InkWell(
      customBorder: const _LabelPressBorder(),
      splashFactory: NoSplash.splashFactory,
      hoverColor: Colors.transparent,
      focusColor: Colors.transparent,
      highlightColor: tokens.iconHoverBg,
      onHover: (hovering) {
        if (_hovered == hovering) return;
        setState(() => _hovered = hovering);
      },
      onFocusChange: (focused) {
        if (_focused == focused) return;
        setState(() => _focused = focused);
      },
      onLongPress: widget.onLongPress,
      onTap: widget.onTap,
      child: widget.builder(context, _hovered, _focused && !_hovered),
    );
  }
}

class _PaperFocusRing extends StatelessWidget {
  const _PaperFocusRing({required this.focused, required this.child});

  final bool focused;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!focused) return child;
    final color = context.tokenColors.focusRing;
    return ListenableBuilder(
      listenable: FocusManager.instance,
      child: child,
      builder: (context, child) {
        if (FocusManager.instance.highlightMode !=
            FocusHighlightMode.traditional) {
          return child!;
        }
        return CustomPaint(
          key: _paperFocusRingKey,
          foregroundPainter: _PaperFocusRingPainter(color),
          child: child,
        );
      },
    );
  }
}

class _PaperFocusRingPainter extends CustomPainter {
  const _PaperFocusRingPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const inset = EdgeInsets.symmetric(
      horizontal: AppSpacing.xs,
      vertical: AppSpacing.half,
    );
    final rect = inset.inflateRect(Offset.zero & size);
    final shape = RRect.fromRectAndRadius(
      rect,
      const Radius.circular(AppRadius.md),
    );
    canvas.drawRRect(
      shape,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = AppSpacing.half,
    );
  }

  @override
  bool shouldRepaint(_PaperFocusRingPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// 文字导航把按压反馈限制在字标附近，整行仍可点，底线始终独立可见。
class _LabelPressBorder extends RoundedRectangleBorder {
  const _LabelPressBorder()
    : super(
        borderRadius: const BorderRadius.all(Radius.circular(AppRadius.md)),
      );

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) {
    const inset = EdgeInsets.symmetric(
      horizontal: AppSpacing.half,
      vertical: AppSpacing.sm,
    );
    return super.getOuterPath(
      inset.deflateRect(rect),
      textDirection: textDirection,
    );
  }
}

extension _SegmentedPaper<T> on _AppSegmentedControlState<T> {
  Widget _buildTopBarCenterItem(
    BuildContext context,
    SegmentItem<T> segment,
    Key segmentKey,
    PartnerTokenColors tokens,
    Duration duration,
    Curve curve,
  ) {
    final selected = widget.selected.contains(segment.value);
    return Semantics(
      key: segmentKey,
      container: true,
      label: segment.label,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      button: true,
      child: Material(
        type: MaterialType.transparency,
        child: _PaperSegmentInk(
          onTap: () => widget.onSelectionChanged({segment.value}),
          builder: (context, hovered, focused) => Stack(
            fit: StackFit.expand,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
                child: Center(
                  child: _PaperFocusRing(
                    focused: focused,
                    child: _buildTopBarCenterContent(
                      context,
                      segment,
                      selected,
                      tokens,
                      duration,
                      curve,
                      hovered: hovered,
                    ),
                  ),
                ),
              ),
              Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.s1_5),
                  child: IgnorePointer(
                    child: AnimatedOpacity(
                      key: ValueKey((
                        'segmented.topBarCenter.mark',
                        segment.value,
                      )),
                      opacity: selected ? 1 : 0,
                      duration: duration,
                      curve: curve,
                      child: Container(
                        width: _paperIndicatorWidth,
                        height: AppSpacing.half,
                        decoration: BoxDecoration(
                          color: _paperIndicatorColor(tokens),
                          borderRadius: AppRadius.borderFull,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTopBarCenterContent(
    BuildContext context,
    SegmentItem<T> segment,
    bool isSelected,
    PartnerTokenColors tokens,
    Duration duration,
    Curve curve, {
    required bool hovered,
  }) {
    if (segment.statefulLabelBuilder != null ||
        segment.labelBuilder != null ||
        segment.icon != null) {
      return _buildSegmentContent(
        context,
        segment,
        isSelected,
        tokens,
        hovered: hovered,
      );
    }
    final TextStyle baseStyle =
        Theme.of(context).textTheme.bodyMedium ??
        const TextStyle(fontSize: PartnerTypography.bodyMedium);
    final TextStyle effectiveStyle = baseStyle.copyWith(
      color: isSelected || hovered ? tokens.textPrimary : tokens.textSecondary,
      fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
    );
    return AnimatedDefaultTextStyle(
      duration: duration,
      curve: curve,
      style: effectiveStyle,
      child: ExcludeSemantics(
        key: segment.labelKey,
        child: Text(
          segment.label,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }

  /// 段标签：有滑块时选中态与未选中态交叉渐变（与滑块同一时长与曲线），
  /// 静止时只留一份，不会出现「滑块在动、文字颜色瞬切」。
  Widget _buildSegmentLabel(
    BuildContext context,
    SegmentItem<T> segment,
    bool isSelected,
    PartnerTokenColors tokens, {
    required bool hovered,
  }) {
    if (_selectedIndex() < 0) {
      return _buildSegmentContent(
        context,
        segment,
        isSelected,
        tokens,
        hovered: hovered,
      );
    }
    final Curve curve = MotionHelper.effectiveCurve(
      context,
      Curves.easeOutCubic,
    );
    return AnimatedSwitcher(
      duration: MotionHelper.effectiveDuration(
        context,
        CockpitCardTokens.modeSwitchDuration,
      ),
      switchInCurve: curve,
      switchOutCurve: curve,
      child: KeyedSubtree(
        key: ValueKey<bool>(isSelected),
        child: _buildSegmentContent(
          context,
          segment,
          isSelected,
          tokens,
          hovered: hovered,
        ),
      ),
    );
  }

  Widget _buildSegmentContent(
    BuildContext context,
    SegmentItem<T> segment,
    bool isSelected,
    PartnerTokenColors tokens, {
    required bool hovered,
  }) {
    final textColor = isSelected || hovered
        ? tokens.textPrimary
        : tokens.textSecondary;
    final type = Theme.of(context).textTheme;
    final secondary = switch (widget.placement) {
      SegmentedPlacement.groupToolbar ||
      SegmentedPlacement.pageToolbar ||
      SegmentedPlacement.sharedToolRow ||
      SegmentedPlacement.subToolbar => true,
      _ => false,
    };
    final textStyle = (secondary ? type.bodySmall : type.bodyMedium)?.copyWith(
      color: textColor,
      fontWeight:
          isSelected &&
              (!_usesPaperIndicator ||
                  widget.placement == SegmentedPlacement.sharedToolRow ||
                  widget.placement == SegmentedPlacement.topBarCenter)
          ? FontWeight.w600
          : FontWeight.w500,
    );

    // 渲染优先级：statefulLabelBuilder > labelBuilder > icon > Text。
    if (segment.statefulLabelBuilder != null) {
      return segment.statefulLabelBuilder!(
        context,
        segment.label,
        segment.count,
        isSelected,
      );
    }
    if (segment.labelBuilder != null) {
      return segment.labelBuilder!(context, segment.label, segment.count);
    }

    if (segment.icon != null) {
      return Row(
        key: segment.labelKey,
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(segment.icon, size: AppIconSize.xs, color: textColor),
          const SizedBox(width: AppSpacing.xs),
          ExcludeSemantics(
            child: Text(
              segment.label,
              style: textStyle,
              maxLines: 1,
              softWrap: false,
            ),
          ),
        ],
      );
    }
    // The segment already owns the accessible name; keep the InkWell's
    // tap/focus semantics and the caller's custom labels above untouched.
    return ExcludeSemantics(
      key: segment.labelKey,
      child: Text(
        segment.label,
        style: textStyle,
        maxLines: _usesPaperIndicator ? 1 : null,
        softWrap: _usesPaperIndicator ? false : null,
        overflow: _usesPaperIndicator ? TextOverflow.ellipsis : null,
      ),
    );
  }
}
