import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../data/outreach_quiet_hours_store.dart';
import '../desktop_preference_widgets.dart';
import '../desktop_shell.dart';
import '../local_rpc.dart';
import '../desktop_notes_connection.dart';
import 'desktop_tray_alert.dart';

/// One owner per signed-in window. Do not show private text over Windows
/// notifications. The main conversation can show the title inside the app.
class DesktopAttention extends ChangeNotifier {
  DesktopAttention(this.shell);
  final DesktopShellController shell;
  final _tray = const DesktopTrayAlert();
  DesktopNotesConnection? _connection;
  Timer? _timer;
  bool enabled = false, _disposed = false;
  RpcValues? due;
  bool _snoozing = false;
  bool get snoozing => _snoozing;

  String get _key => 'desktop.${shell.channel}.alerts';

  Future<void> start(DesktopNotesConnection connection) async {
    _connection = connection;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed || !identical(_connection, connection)) return;
      enabled = prefs.getBool(_key) ?? false;
      if (prefs.getBool('$_key.tray') case final bool tray) {
        await shell.setCloseToTray(tray);
      }
      if (!_disposed) notifyListeners();
      if (enabled) unawaited(check());
    } catch (_) {
      // Reading settings must never prevent the conversation from opening.
    }
  }

  Future<void> change(bool value, {bool tray = false}) async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed) return;
    if (tray) {
      await shell.setCloseToTray(value);
      if (!await prefs.setBool('$_key.tray', value)) throw StateError('tray');
      return;
    }
    if (!await prefs.setBool(_key, value)) throw StateError('alerts');
    if (_disposed) return;
    enabled = value;
    if (!enabled) {
      _timer?.cancel();
      due = null;
    } else {
      unawaited(check());
    }
    notifyListeners();
  }

  Future<bool> _available() async {
    if (!enabled || _disposed || shell.pausedNewWork || shell.quitting) {
      return false;
    }
    try {
      final windows = await OutreachQuietHoursStore().read();
      final now = DateTime.now();
      return enabled && !_disposed && !windows.any((w) => w.contains(now));
    } catch (_) {
      return false;
    }
  }

  Future<void> alert(String publicMessage) async {
    if (await _available()) await _tray.show(publicMessage);
  }

  Future<void> check() async {
    _timer?.cancel();
    final link = _connection;
    if (link == null || !enabled || _disposed) return;
    try {
      if (_snoozing || !await _available()) return;
      final previous = due;
      final item = await link.request('agenda.due', const {});
      if (_disposed ||
          !enabled ||
          link != _connection ||
          _snoozing ||
          !identical(previous, due)) {
        return;
      }
      if (item.isEmpty || item['id'] == due?['id']) return;
      due = item;
      notifyListeners();
      if (await _tray.show(DesktopTrayAlert.general)) await _ack(item);
    } catch (_) {
      // Keep an unacknowledged occurrence eligible for the next check.
    } finally {
      if (!_disposed && enabled && link == _connection) {
        _timer = Timer(const Duration(minutes: 1), check);
      }
    }
  }

  Future<void> _ack(RpcValues item) async {
    final connection = _connection;
    if (connection == null || _disposed) return;
    await connection.request('agenda.shown', {
      'slot': item['id'],
      'expectedVersion': 0,
      'operationId': const Uuid().v4(),
    });
  }

  Future<DateTime?> snooze(String reminderId) async {
    final item = due;
    final link = _connection;
    if (_disposed ||
        !enabled ||
        _snoozing ||
        link == null ||
        item == null ||
        item['snoozeId'] != reminderId) {
      return null;
    }
    _snoozing = true;
    notifyListeners();
    try {
      final result = await link.request('agenda.snooze', {
        'reminderId': reminderId,
        'expectedVersion': 0,
        'operationId': const Uuid().v4(),
      });
      if (_disposed || link != _connection || !identical(item, due)) {
        return null;
      }
      final ms = result['remindAt'];
      if (ms is! int || ms <= 0) throw LocalRpcError.invalidResult;
      final when = DateTime.fromMillisecondsSinceEpoch(ms);
      due = null;
      return when;
    } finally {
      _snoozing = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> dismiss() async {
    final item = due;
    if (item == null || _snoozing) return;
    due = null;
    notifyListeners();
    try {
      await _ack(item);
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _connection = null;
    super.dispose();
  }
}

class DesktopBackgroundPreferences extends StatelessWidget {
  const DesktopBackgroundPreferences({super.key, required this.attention});
  final DesktopAttention attention;

  Future<void> _save(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('未能保存这项设置，请检查系统权限。')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final shell = attention.shell;
    return ListenableBuilder(
      listenable: Listenable.merge([shell, attention]),
      builder: (context, _) => DesktopPreferenceGroup(
        title: '后台与提醒',
        children: [
          DesktopPreferenceToggle(
            title: '登录 Windows 时启动',
            subtitle: '安静地留在托盘，不弹出主窗口',
            value: shell.startupEnabled,
            onChanged: (value) => _save(context, () async {
              if (await shell.setStartup(value) != value) {
                throw StateError('startup');
              }
            }),
          ),
          DesktopPreferenceToggle(
            title: '关闭窗口后留在托盘',
            value: shell.closeToTray,
            onChanged: (value) =>
                _save(context, () => attention.change(value, tray: true)),
          ),
          DesktopPreferenceToggle(
            title: '允许桌面提醒',
            subtitle: '待办到点、伙伴回复或手机请求确认时，托盘只显示简短提示',
            value: attention.enabled,
            onChanged: (value) => _save(context, () => attention.change(value)),
          ),
          DesktopPreferenceToggle(
            title: '暂停接新工作',
            value: shell.pausedNewWork,
            onChanged: (value) =>
                _save(context, () => shell.setPausedNewWork(value)),
          ),
        ],
      ),
    );
  }
}
