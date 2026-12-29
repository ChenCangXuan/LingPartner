import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/logging/app_logger.dart';
import '../../../../core/providers/app_providers.dart' show SharedPreferencesCache;
import '../../../../core/providers/repository_providers.dart';
import '../../../../data/repositories/tasks_repository_adapter.dart';
import '../../../../data/database/task_database.dart';
import '../../domain/smart_lists.dart';
import '../calendar/utils/calendar_color_utils.dart';
import 'checklist_drawer.dart' show ChecklistSelection;

/// 清单选择持久化的独立偏好键（不复用看板视图模式键）。
const String kChecklistDefaultKeyPref = 'checklist_default_key_v1';
const String kChecklistLastKeyPref = 'checklist_last_key_v1';

/// 默认落点哨兵：冷启回到用户上次停留的清单。
const String kChecklistRememberLast = 'remember_last';

/// 清单落点偏好读写：同步命中进程缓存，异步兜底并静默降级。
abstract final class ChecklistDefaultStorage {
  static String? readDefaultSync() =>
      SharedPreferencesCache.instance?.getString(kChecklistDefaultKeyPref);

  static Future<String?> loadDefault() async {
    final String? cached = readDefaultSync();
    if (cached != null) return cached;
    try {
      final SharedPreferences prefs = SharedPreferencesCache.instance ??
          await SharedPreferences.getInstance();
      return prefs.getString(kChecklistDefaultKeyPref);
    } catch (error) {
      AppLogger.instance.w('读取清单默认落点失败 type=${error.runtimeType}',
          tag: LogTag.ui);
      return null;
    }
  }

  static Future<String?> loadLast() async {
    try {
      final SharedPreferences prefs = SharedPreferencesCache.instance ??
          await SharedPreferences.getInstance();
      return prefs.getString(kChecklistLastKeyPref);
    } catch (error) {
      AppLogger.instance.w('读取上次清单落点失败 type=${error.runtimeType}',
          tag: LogTag.ui);
      return null;
    }
  }

  static Future<bool> saveDefault(String key) async {
    try {
      final SharedPreferences prefs = SharedPreferencesCache.instance ??
          await SharedPreferences.getInstance();
      final String? previous = prefs.getString(kChecklistDefaultKeyPref);
      // SharedPreferences 更新本地缓存后才写平台；失败时重读，避免下一次
      // 打开抽屉时读出一个未保存的偏好。
      bool stored;
      try {
        stored = await prefs.setString(kChecklistDefaultKeyPref, key);
      } catch (_) {
        stored = false;
      }
      if (!stored) {
        await prefs.reload();
        if (prefs.getString(kChecklistDefaultKeyPref) == key && previous != key) {
          return true;
        }
      }
      return stored;
    } catch (error) {
      AppLogger.instance.w('保存清单默认落点失败 type=${error.runtimeType}',
          tag: LogTag.ui);
      return false;
    }
  }

  static Future<bool>? _lastWrite;
  static SharedPreferences? _lastPrefs;

  static Future<bool> saveLast(String key) async {
    try {
      final prefs = SharedPreferencesCache.instance ??
          await SharedPreferences.getInstance();
      final previous = identical(_lastPrefs, prefs) ? _lastWrite : null;
      final task = () async {
        if (previous != null) await previous;
        bool stored;
        try {
          stored = await prefs.setString(kChecklistLastKeyPref, key);
        } catch (_) {
          stored = false;
        }
        if (!stored) {
          try { await prefs.reload(); } catch (_) { /* already marked failed */ }
        }
        return stored;
      }();
      _lastPrefs = prefs;
      _lastWrite = task;
      try {
        return await task;
      } finally {
        if (identical(task, _lastWrite)) {
          _lastPrefs = null;
          _lastWrite = null;
        }
      }
    } catch (error) {
      AppLogger.instance.w('保存上次清单落点失败 type=${error.runtimeType}',
          tag: LogTag.ui);
      return false;
    }
  }

  /// 记住上次停留时用上次选择，否则用固定默认；缺省走出厂默认。
  static String resolve(String? configured, String? last) {
    if (configured == kChecklistRememberLast) {
      return last ?? ChecklistSelection.defaultKey;
    }
    return configured ?? ChecklistSelection.defaultKey;
  }
}

/// 冷启从偏好解析出的落点，供 [ActiveChecklistNotifier] 首帧后补齐。
final persistedChecklistKeyProvider = FutureProvider<String>((ref) async {
  return ChecklistDefaultStorage.resolve(
    await ChecklistDefaultStorage.loadDefault(),
    await ChecklistDefaultStorage.loadLast(),
  );
});

/// 全部活跃清单（侧栏「我的清单」）。
final taskListsProvider = StreamProvider.autoDispose<List<TaskList>>((ref) {
  return ref.watch(taskListsRepositoryProvider).watchLists();
});

/// 任务取色映射：分组色 > 清单色（标签体系下线后日历/卡片的唯一颜色源）。
///
/// 覆盖全部活跃清单与全部分组（不只当前清单），因为日历跨清单展示任务。
/// 非 autoDispose：日历各视图与卡片在同一帧内多处读取，避免反复重订阅。
final taskColorMapForCalendarProvider = Provider<Map<String, Color>>((ref) {
  final lists = ref.watch(taskListsProvider).value ?? const <TaskList>[];
  final groups =
      ref.watch(allTaskListGroupsProvider).value ??
      const <TaskListGroup>[];

  final map = <String, Color>{};
  for (final group in groups) {
    final color = CalendarColorUtils.parseHexColor(group.color);
    if (color != null) map['group:${group.id}'] = color;
  }
  for (final list in lists) {
    final color = CalendarColorUtils.parseHexColor(list.color);
    if (color != null) map['list:${list.id}'] = color;
  }
  return map;
});

/// 全部活跃分组（跨清单），供 [taskColorMapForCalendarProvider] 建映射。
final allTaskListGroupsProvider =
    StreamProvider<List<TaskListGroup>>((ref) {
      return ref.watch(taskListsRepositoryProvider).watchAllGroups();
    });

/// 全库活跃任务（未删除全集）的实时流：真实清单计数的数据源。
///
/// 与看板的日期桶流分开：桶流按日期分桶且抽屉侧只取非完成桶，拿它数
/// 「清单内任务行」会漏掉无日期任务。这里只要未删任务的全集
/// （同 [TasksRepository.watchActiveTasks] 语义），非 autoDispose 与
/// [allTaskListGroupsProvider] 同理。
final allActiveTasksProvider = StreamProvider<List<Task>>((ref) {
  return ref.watch(tasksRepositoryProvider).watchActiveTasks();
});

/// 真实清单的任务计数（抽屉行尾数字）：键为清单 id。
///
/// 口径委托 [SmartLists.countInList]：父任务与子任务都计入（与该清单
/// 最终渲染的任务行数一致），排除 completed/dropped。未分清单
/// （listId == null）不产出键——收集箱是智能清单，计数走侧栏 smartCounts。
final listTaskCountsProvider = Provider<Map<int, int>>((ref) {
  final tasks = ref.watch(allActiveTasksProvider).value ?? const <Task>[];
  final byList = <int, List<Task>>{};
  for (final t in tasks) {
    final listId = t.listId;
    if (listId == null) continue;
    (byList[listId] ??= <Task>[]).add(t);
  }
  return {
    for (final entry in byList.entries)
      entry.key: SmartLists.countInList(entry.value),
  };
});

/// 当前选中的清单键（`smart:<id>` 或 `list:<id>`）。
///
/// 首帧取同步缓存里的偏好落点，异步回读随后补齐；不放进 `TaskBoardState`
/// 是因为它被 drawer / 内容区 / 分组条三方读取，单独 provider 避免整页 rebuild。
class ActiveChecklistNotifier extends Notifier<String> {
  bool _userTouched = false;

  @override
  String build() {
    final String initial = ChecklistDefaultStorage.resolve(
      ChecklistDefaultStorage.readDefaultSync(),
      null,
    );
    ref.listen(persistedChecklistKeyProvider, (_, AsyncValue<String> next) {
      if (_userTouched) return;
      final String? key = next.value;
      if (key == null) return;
      final valid = _validKey(key);
      if (valid != state) state = valid;
    });
    ref.listen(taskListsProvider, (_, AsyncValue<List<TaskList>> next) {
      if (next is AsyncData<List<TaskList>>) {
        final valid = _validKey(state, knownLists: next.value);
        if (valid != state) state = valid;
      }
    });
    ref.listen(visibleSmartListsProvider, (_, List<SmartListDef> visible) {
      if (ChecklistSelection.isSmart(state) &&
          !visible.any((entry) => ChecklistSelection.smart(entry.id) == state)) {
        state = ChecklistSelection.defaultKey;
      }
    });
    return _validKey(initial);
  }

  String _validKey(String key, {List<TaskList>? knownLists}) {
    final id = ChecklistSelection.listIdOf(key);
    if (id != null) {
      final snapshot = ref.read(taskListsProvider);
      final lists = knownLists ??
          (snapshot is AsyncData<List<TaskList>> ? snapshot.value : null);
      if (lists == null || lists.any((list) => list.id == id)) return key;
    } else if (ref
        .read(visibleSmartListsProvider)
        .any((entry) => ChecklistSelection.smart(entry.id) == key)) {
      return key;
    }
    return ChecklistSelection.defaultKey;
  }

  void select(String key) {
    _userTouched = true;
    state = key;
    unawaited(ChecklistDefaultStorage.saveLast(key).then<void>((_) {}));
  }

  /// 当前是否是真实清单（决定右侧走分组轴还是时间轴）。
  bool get isCustomList => ChecklistSelection.listIdOf(state) != null;

  /// 当前真实清单 id（智能清单返回 null）。
  int? get listId => ChecklistSelection.listIdOf(state);

  /// 当前智能清单 id（真实清单返回 null）。
  String? get smartId => ChecklistSelection.smartIdOf(state);
}

final activeChecklistProvider =
    NotifierProvider<ActiveChecklistNotifier, String>(
  ActiveChecklistNotifier.new,
);

/// 用户自设的默认落点；持久化为独立偏好，与上次停留键互不复用。
class ChecklistDefaultNotifier extends Notifier<String> {
  @override
  String build() =>
      ChecklistDefaultStorage.readDefaultSync() ?? ChecklistSelection.defaultKey;

  /// 传 [kChecklistRememberLast] 表示默认落点跟随上次停留。
  Future<bool> setDefault(String key, {String? selection}) async {
    if (key == kChecklistRememberLast && selection != null &&
        !await ChecklistDefaultStorage.saveLast(selection)) {
      return false;
    }
    final stored = await ChecklistDefaultStorage.saveDefault(key);
    if (stored && ref.mounted) state = key;
    return stored;
  }
}

final checklistDefaultProvider =
    NotifierProvider<ChecklistDefaultNotifier, String>(
  ChecklistDefaultNotifier.new,
);

/// 当前真实清单下的分组。
final activeListGroupsProvider =
    StreamProvider.autoDispose<List<TaskListGroup>>((ref) {
  final key = ref.watch(activeChecklistProvider);
  final listId = ChecklistSelection.listIdOf(key);
  if (listId == null) return Stream.value(const <TaskListGroup>[]);
  return ref.watch(taskListsRepositoryProvider).watchGroups(listId);
});

/// 当前选中的分组（真实清单内；null = 全部）。
class ActiveGroupNotifier extends Notifier<int?> {
  @override
  int? build() {
    // 切清单时重置分组选择，避免上一清单的分组 id 残留。
    ref.listen(activeChecklistProvider, (_, _) => state = null);
    return null;
  }

  void select(int? groupId) => state = groupId;
}

final activeGroupProvider = NotifierProvider<ActiveGroupNotifier, int?>(
  ActiveGroupNotifier.new,
);

/// 智能清单的启用集合（后续接设置页；当前用默认值 + 锁定项）。
final enabledSmartListsProvider = Provider<Set<String>>((ref) {
  return SmartLists.effectiveEnabledIds(SmartLists.defaultEnabledIds());
});

/// 侧栏要显示的智能清单。
final visibleSmartListsProvider = Provider<List<SmartListDef>>((ref) {
  return SmartLists.visible(ref.watch(enabledSmartListsProvider));
});
