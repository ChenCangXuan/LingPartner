/// Tab 1（我的待办 / 交办的事）双模枚举、构建器签名与偏好持久化。
library;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/logging/app_logger.dart';
import '../../../core/providers/app_providers.dart' show SharedPreferencesCache;

/// Tab 1 双模偏好持久化键（与 `docs/spec/08-界面与在场.md` §8.19.1 对齐）。
const String kTaskBoardViewModePrefKey = 'task_board_view_mode_v2';

/// Tab 1 `我的待办` / `交办的事` 双模闭集（入口在顶栏右槽胶囊的目标页图标）。
enum TaskBoardViewMode {
  /// 跟进交付、主办与需要回答的问题。
  cockpit('cockpit', '交办的事'),

  /// 传统分组、看板与日程待办清单视图。
  checklist('checklist', '我的待办');

  const TaskBoardViewMode(this.wireValue, this.label);

  /// 持久化与分段控件使用的稳定协议值。
  final String wireValue;

  /// 界面展示的中文短标题。
  final String label;

  /// 解析持久化值；首次进入与未知值默认先看 [checklist]。
  static TaskBoardViewMode fromWire(String? raw) {
    return raw == cockpit.wireValue ? cockpit : checklist;
  }
}

/// 掌控模式主视图插槽构建器（供测试或定制场景覆写默认 `ControlCockpitView`）。
typedef ControlCockpitBuilder = Widget Function(
  BuildContext context,
  VoidCallback onSwitchToChecklist,
);

/// Tab 1 双模偏好的轻量读写工具（优先命中同步缓存，缺失时安全回退）。
abstract final class TaskBoardModeStorage {
  /// 从进程级同步缓存读取上次保存的模式；无缓存时返回 null。
  static TaskBoardViewMode? readSync() {
    final SharedPreferences? cached = SharedPreferencesCache.instance;
    if (cached == null) return null;
    final String? raw = cached.getString(kTaskBoardViewModePrefKey);
    if (raw == null) return null;
    return TaskBoardViewMode.fromWire(raw);
  }

  /// 异步读取已保存的模式；未记录时返回 null。
  static Future<TaskBoardViewMode?> load() async {
    final TaskBoardViewMode? syncValue = readSync();
    if (syncValue != null) return syncValue;
    try {
      final SharedPreferences prefs =
          SharedPreferencesCache.instance ??
          await SharedPreferences.getInstance();
      final String? raw = prefs.getString(kTaskBoardViewModePrefKey);
      if (raw == null) return null;
      return TaskBoardViewMode.fromWire(raw);
    } catch (error) {
      AppLogger.instance.w(
        '读取双模视图偏好失败 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
      return null;
    }
  }

  /// 异步持久化当前模式。
  static Future<void> save(TaskBoardViewMode mode) async {
    try {
      final SharedPreferences prefs =
          SharedPreferencesCache.instance ??
          await SharedPreferences.getInstance();
      await prefs.setString(kTaskBoardViewModePrefKey, mode.wireValue);
    } catch (error) {
      AppLogger.instance.w(
        '保存双模视图偏好失败 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
    }
  }
}
