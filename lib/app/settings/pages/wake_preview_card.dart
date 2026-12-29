import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/theme/app_icons.dart';
import '../../../services/reminder/reminder_alarm_channel.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../settings_rows.dart';

/// 设备级偏好。直接读原生的实际值，不复制到角色配置、引导包或排程。
class WakePreviewCard extends StatefulWidget {
  const WakePreviewCard({super.key});

  @override
  State<WakePreviewCard> createState() => _WakePreviewCardState();
}

class _WakePreviewCardState extends State<WakePreviewCard>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel(
    MethodChannelReminderAlarmSink.channelName,
  );
  bool? _show;
  String? _system;
  bool _busy = false;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_sync());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_busy) unawaited(_sync());
  }

  Future<void> _sync([bool? next]) async {
    if (_busy || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        next == null ? 'wakePreview' : 'setWakePreview',
        next == null ? null : <String, bool>{'show': next},
      );
      if (!mounted) return;
      final show = result?['show'];
      final system = result?['system'];
      if (show is! bool ||
          system is! String ||
          (next != null && show != next)) {
        throw const FormatException();
      }
      setState(() {
        _show = show;
        _system = system;
        _error = false;
      });
    } catch (_) {
      if (mounted) setState(() => _error = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String get _summary {
    if (_error) return '状态未确认，点按重试';
    if (_system == 'BLOCKED') return '系统已关闭锁屏通知';
    if (_show == true && _system != 'DETAILS') return '受系统限制，内容仍隐藏';
    return '回复前仍需解锁';
  }

  Future<void> _choose() async {
    if (_error || _show == null) return _sync();
    final selected = await AppCenterDialog.showWithTitle<bool>(
      context,
      title: '锁屏提醒',
      subtitle: '此设置对所有伙伴生效。显示详情时，旁人也能看到提醒标题和时间。系统限制优先。',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final option in [true, false])
            SettingsChoiceRow(
              key: ValueKey('wakePreview.$option'),
              title: option ? '显示提醒详情' : '隐藏内容',
              selected: option == _show,
              onTap: () => Navigator.of(context).pop(option),
            ),
        ],
      ),
    );
    if (mounted && selected != null) await _sync(selected);
  }

  @override
  Widget build(BuildContext context) => SettingsCard(
    title: '锁屏',
    rows: [
      SettingsRow(
        rowKey: const ValueKey('wakePreview.open'),
        icon: AppIcons.lock,
        endIcon: AppIcons.chevronDown,
        title: '锁屏提醒',
        subtitle: _summary,
        value: _error
            ? null
            : switch (_show) {
                null => '读取中',
                true => '显示详情',
                false => '隐藏内容',
              },
        onTap: _busy ? null : _choose,
      ),
    ],
  );
}
