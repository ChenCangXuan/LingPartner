import 'package:flutter/material.dart';

import '../../core/theme/partner_colors.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import 'wheel_picker_column.dart';

class WheelTimePicker extends StatefulWidget {
  const WheelTimePicker({
    super.key,
    this.initialHour = 0,
    this.initialMinute = 0,
    this.fiveMinuteSteps = false,
    this.onChanged,
  });

  final int initialHour;
  final int initialMinute;

  /// 日历快速调整使用五分钟一档。已有的非整档分钟也要能原样显示和提交。
  final bool fiveMinuteSteps;
  final void Function(int hour, int minute)? onChanged;

  @override
  State<WheelTimePicker> createState() => _WheelTimePickerState();
}

class _WheelTimePickerState extends State<WheelTimePicker> {
  late int _hour;
  late int _minute;
  late final List<int> _minutes;

  @override
  void initState() {
    super.initState();
    _hour = widget.initialHour.clamp(0, 23);
    _minute = widget.initialMinute.clamp(0, 59);
    _minutes = [
      for (var m = 0; m < 60; m++)
        if (!widget.fiveMinuteSteps || m % 5 == 0 || m == _minute) m,
    ];
  }

  void _onHourChanged(int index) {
    setState(() { _hour = index; });
    widget.onChanged?.call(_hour, _minute);
  }

  void _onMinuteChanged(int index) {
    setState(() => _minute = _minutes[index]);
    widget.onChanged?.call(_hour, _minute);
  }

  @override
  Widget build(BuildContext context) {
    final colonColor = PartnerColors.textTertiaryOf(context);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        WheelPickerColumn(
          itemCount: 24,
          initialIndex: _hour,
          labelBuilder: (i) => i.toString().padLeft(2, '0'),
          semanticsLabel: '选择小时',
          onChanged: _onHourChanged,
        ),
        SizedBox(
          width: PartnerTheme.wheelColumnGap,
          height: PartnerTheme.wheelColumnHeight,
          child: Center(
            child: Text(
              ':',
              style: TextStyle(
                fontFamily: PartnerTypography.fontFamilySans,
                fontFamilyFallback: PartnerTypography.fontFamilyFallback,
                fontSize: PartnerTheme.wheelSelectedFontSize,
                fontWeight: FontWeight.w400,
                color: colonColor,
              ),
            ),
          ),
        ),
        WheelPickerColumn(
          itemCount: _minutes.length,
          initialIndex: _minutes.indexOf(_minute),
          labelBuilder: (i) => _minutes[i].toString().padLeft(2, '0'),
          semanticsLabel: '选择分钟',
          onChanged: _onMinuteChanged,
        ),
      ],
    );
  }
}
