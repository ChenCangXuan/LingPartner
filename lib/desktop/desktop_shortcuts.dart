import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'desktop_navigation.dart';

enum DesktopAction {
  quick('唤起快聊', 0x320),
  partner('伙伴', 0x231),
  work('交办', 0x232),
  calendar('日历', 0x233),
  notes('记录', 0x234),
  settings('设置', 0x235),
  search('全局搜索', 0x24b),
  directory('展开或收起目录', 0x242),
  create('新建笔记、交办或待办', 0x24e),
  save('保存笔记或交办', 0x253),
  find('搜索交办或待办', 0x246),
  submit('保存待办', 0x20d),
  path('编辑文件夹路径', 0x24c),
  up('返回上级文件夹', 0x126);

  const DesktopAction(this.label, this.initial);
  final String label;
  final int initial;
  String get title => index >= 1 && index <= DesktopSection.roots.length
      ? '打开${DesktopSection.roots[index - 1].label}'
      : label;
}

/// 低字节为 Win32 虚拟键，高字节为 Alt / Ctrl / Shift 组合。
final class DesktopKeys extends ChangeNotifier {
  DesktopKeys(this.edition, {this.register = _register});
  final String edition;
  final Future<bool> Function(int) register;
  static const _shell = MethodChannel('dshpartner/desktop_shell');
  String get storageKey => 'desktop.shortcuts.v1.$edition';
  static Future<bool> _register(int code) async {
    try {
      return await _shell.invokeMethod<bool>('setQuickChatHotkey', code) ==
          true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<void> finishQuickChat() async {
    try {
      await _shell.invokeMethod<void>('finishQuickChat');
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  static final keys = <int, LogicalKeyboardKey>{
    0x20: LogicalKeyboardKey.space,
    0x26: LogicalKeyboardKey.arrowUp,
    0x25: LogicalKeyboardKey.arrowLeft,
    0x27: LogicalKeyboardKey.arrowRight,
    0x28: LogicalKeyboardKey.arrowDown,
    0x0d: LogicalKeyboardKey.enter,
    for (var i = 0; i < 10; i++) 48 + i: LogicalKeyboardKey(48 + i),
    for (var i = 0; i < 26; i++) 65 + i: LogicalKeyboardKey(97 + i),
    for (var i = 0; i < 11; i++)
      112 + i: LogicalKeyboardKey(LogicalKeyboardKey.f1.keyId + i),
  };
  static int? encode(
    LogicalKeyboardKey key, {
    required bool ctrl,
    required bool alt,
    required bool shift,
  }) {
    if (!ctrl && !alt) return null;
    for (final e in keys.entries) {
      if (e.value == key) {
        return e.key | (ctrl ? 512 : 0) | (alt ? 256 : 0) | (shift ? 1024 : 0);
      }
    }
    return null;
  }

  static String describe(int code) {
    if (code == 0) return '已关闭';
    final key = code & 255;
    return [
      if (code & 512 != 0) 'Ctrl',
      if (code & 256 != 0) 'Alt',
      if (code & 1024 != 0) 'Shift',
      if (key == 32)
        '空格'
      else if (key == 13)
        'Enter'
      else if (key >= 37 && key <= 40)
        const ['左', '上', '右', '下'][key - 37]
      else
        keys[key]!.keyLabel.toUpperCase(),
    ].join(' + ');
  }

  static bool valid(int code) =>
      code == 0 ||
      code > 0 &&
          code <= 0x7ff &&
          (code & 768) != 0 &&
          keys.containsKey(code & 255) &&
          code != 0x173;
  static SingleActivator activator(int code) => SingleActivator(
    keys[code & 255]!,
    control: code & 512 != 0,
    alt: code & 256 != 0,
    shift: code & 1024 != 0,
    includeRepeats: false,
  );

  Map<DesktopAction, int> _codes = {};
  int code(DesktopAction action) => _codes[action] ?? action.initial;
  bool _disposed = false;
  bool busy = false;
  bool globalActive = false;
  String? warning;
  void Function(int)? captureGlobal;
  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() async {
    busy = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw != null) {
        final saved = jsonDecode(raw) as Map<String, dynamic>;
        final loaded = {
          for (final a in DesktopAction.values)
            a: (saved[a.name] as int?) ?? a.initial,
        };
        final used = loaded.values.where((v) => v != 0);
        if (loaded.values.every(valid) && used.length == used.toSet().length) {
          _codes = loaded;
        }
      }
    } catch (_) {
      warning = '未能读取快捷键，已使用默认值。';
    }
    if (_disposed) return;
    final value = code(DesktopAction.quick);
    globalActive = value != 0 && await register(value);
    if (!globalActive && value != 0) warning = '快聊快捷键无法注册，可能已被其他应用占用。请重新设置。';
    busy = false;
    _changed();
  }

  Future<String?> change(DesktopAction action, int value) async {
    if (busy || _disposed) return '请稍后重试';
    if (!valid(value)) return '请换一个组合键';
    for (final other in DesktopAction.values) {
      if (other != action && value != 0 && value == code(other)) {
        return '已用于「${other.title}」';
      }
    }
    return _save({..._codes, action: value}, action == DesktopAction.quick);
  }

  Future<String?> reset() => _save({}, true);
  Future<String?> _save(Map<DesktopAction, int> next, bool global) async {
    if (busy || _disposed) return '请稍后重试';
    busy = true;
    _changed();
    final old = globalActive ? code(DesktopAction.quick) : 0;
    final value = next[DesktopAction.quick] ?? DesktopAction.quick.initial;
    final update = global && value != old;
    var changed = false;
    try {
      if (update) {
        if (!await register(value)) return '组合键被占用或不可用，请换一个';
        changed = true;
      }
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(
        storageKey,
        jsonEncode({for (final e in next.entries) e.key.name: e.value}),
      )) {
        throw StateError('save');
      }
      _codes = next;
      if (changed || value == 0) {
        globalActive = value != 0;
        warning = null;
      }
      return null;
    } catch (_) {
      if (changed && !await register(old)) {
        globalActive = false;
        warning = '快聊快捷键未生效，请重新设置。';
      }
      return '保存失败，请重试';
    } finally {
      busy = false;
      _changed();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    captureGlobal = null;
    super.dispose();
  }
}

class DesktopKeyScope extends InheritedNotifier<DesktopKeys> {
  const DesktopKeyScope({
    super.key,
    required DesktopKeys keys,
    required super.child,
  }) : super(notifier: keys);
  static DesktopKeys? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DesktopKeyScope>()?.notifier;
  static Map<ShortcutActivator, VoidCallback> bindings(
    BuildContext context,
    Map<DesktopAction, VoidCallback> actions,
  ) {
    final model = of(context);
    return {
      for (final entry in actions.entries)
        if ((model?.code(entry.key) ?? entry.key.initial) != 0)
          DesktopKeys.activator(model?.code(entry.key) ?? entry.key.initial):
              entry.value,
    };
  }
}
