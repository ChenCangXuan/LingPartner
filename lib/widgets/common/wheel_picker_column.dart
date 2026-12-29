import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/partner_colors.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/app_spacing.dart';

class WheelPickerColumn extends StatefulWidget {
  const WheelPickerColumn({
    super.key,
    required this.itemCount,
    required this.initialIndex,
    required this.labelBuilder,
    this.unitLabel,
    this.semanticsLabel,
    this.onChanged,
  });

  final int itemCount;
  final int initialIndex;
  final String Function(int) labelBuilder;
  final String? unitLabel;
  final String? semanticsLabel;
  final ValueChanged<int>? onChanged;

  @override
  State<WheelPickerColumn> createState() => _WheelPickerColumnState();
}

class _WheelPickerColumnState extends State<WheelPickerColumn> {
  late FixedExtentScrollController _controller;
  int _selectedIndex = 0;
  bool _isDisposed = false;

  bool _isCenterIndex(int index) => index == _selectedIndex;

  @override
  void initState() {
    super.initState();
    _selectedIndex = widget.initialIndex;
    _controller = FixedExtentScrollController(initialItem: widget.initialIndex);
    _controller.addListener(_onScroll);
  }

  @override
  void didUpdateWidget(WheelPickerColumn oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialIndex != widget.initialIndex && !_controller.hasClients) {
      _selectedIndex = widget.initialIndex;
    }
  }

  void _onScroll() {
    if (_isDisposed || !_controller.hasClients) return;
  }

  void _onSelectedItemChanged(int index) {
    _selectedIndex = index;
    HapticFeedback.selectionClick();
    widget.onChanged?.call(index);
  }

  @override
  void dispose() {
    _isDisposed = true;
    _controller.removeListener(_onScroll);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Semantics(
      slider: true,
      label: widget.semanticsLabel ?? '选择',
      value: widget.labelBuilder(_selectedIndex),
      increasedValue: widget.labelBuilder((_selectedIndex + 1).clamp(0, widget.itemCount - 1)),
      decreasedValue: widget.labelBuilder((_selectedIndex - 1).clamp(0, widget.itemCount - 1)),
      onIncrease: () {
        final next = (_selectedIndex + 1).clamp(0, widget.itemCount - 1);
        _controller.animateToItem(next,
          duration: const Duration(milliseconds: PartnerTheme.wheelSnapDurationMs),
          curve: PartnerTheme.curveDecelerate,
        );
      },
      onDecrease: () {
        final prev = (_selectedIndex - 1).clamp(0, widget.itemCount - 1);
        _controller.animateToItem(prev,
          duration: const Duration(milliseconds: PartnerTheme.wheelSnapDurationMs),
          curve: PartnerTheme.curveDecelerate,
        );
      },
      child: SizedBox(
        height: PartnerTheme.wheelColumnHeight,
        width: PartnerTheme.wheelColumnWidth,
        child: Stack(
          children: [
            ListWheelScrollView.useDelegate(
              controller: _controller,
              itemExtent: PartnerTheme.wheelItemExtent,
              physics: const FixedExtentScrollPhysics(
                parent: BouncingScrollPhysics(),
              ),
              onSelectedItemChanged: _onSelectedItemChanged,
              childDelegate: ListWheelChildListDelegate(
                children: List.generate(widget.itemCount, (i) =>
                  _buildItem(context, i, isDark)),
              ),
            ),
            _buildSeparatorLines(context),
          ],
        ),
      ),
    );
  }

  Widget _buildItem(BuildContext context, int index, bool isDark) {
    final isSelected = _isCenterIndex(index);
    final textColor = isSelected
        ? (PartnerColors.textPrimaryOf(context))
        : (PartnerColors.textTertiaryOf(context));

    return Center(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(
            widget.labelBuilder(index),
            style: TextStyle(
              fontFamily: PartnerTypography.fontFamilySans,
              fontFamilyFallback: PartnerTypography.fontFamilyFallback,
              fontSize: isSelected ? 24.0 : 20.0,
              fontWeight: isSelected ? FontWeight.w700 : FontWeight.w400,
              color: textColor,
            ),
          ),
          if (widget.unitLabel != null) ...[
            const SizedBox(width: AppSpacing.half),
            Text(
              widget.unitLabel!,
              style: TextStyle(
                fontFamily: PartnerTypography.fontFamilySans,
                fontFamilyFallback: PartnerTypography.fontFamilyFallback,
                fontSize: PartnerTypography.uiSmall,
                fontWeight: FontWeight.w400,
                color: textColor,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSeparatorLines(BuildContext context) {
    final lineColor = PartnerColors.outlineVariantOf(context);

    return IgnorePointer(
      child: Stack(
        children: [
          Positioned(
            top: (PartnerTheme.wheelColumnHeight - PartnerTheme.wheelItemExtent) / 2,
            left: 4,
            right: 4,
            child: Container(height: PartnerTheme.wheelSeparatorThickness, color: lineColor),
          ),
          Positioned(
            top: (PartnerTheme.wheelColumnHeight + PartnerTheme.wheelItemExtent) / 2,
            left: 4,
            right: 4,
            child: Container(height: PartnerTheme.wheelSeparatorThickness, color: lineColor),
          ),
        ],
      ),
    );
  }
}
