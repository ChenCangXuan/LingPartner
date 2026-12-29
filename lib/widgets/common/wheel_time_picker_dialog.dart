import 'package:flutter/material.dart';

import 'app_center_dialog.dart';
import 'app_date_time_picker.dart';

/// 保留日期面板与记忆设置的入口。桌面支持键入，手机默认显示滚轮。
class WheelTimePickerDialog extends StatelessWidget {
  const WheelTimePickerDialog({super.key, required this.initialTime});

  final TimeOfDay initialTime;

  static Future<TimeOfDay?> show(
    BuildContext context, {
    required TimeOfDay initialTime,
  }) => AppCenterDialog.showBuilder<TimeOfDay>(
    context,
    builder: (_) => WheelTimePickerDialog(initialTime: initialTime),
  );

  @override
  Widget build(BuildContext context) => AppTimePicker(initialTime: initialTime);
}
