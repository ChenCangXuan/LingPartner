import '../../../business/logical_day.dart';
import '../../../data/database/task_database.dart';

/// 智能清单定义（Phase 3.5）。
///
/// **为什么是独立聚合器，不复用看板的时间桶**：
/// `TasksRepository.watchBucketed` 只有 8 个桶（overdue/today/thisWeek/
/// thisMonth/further/unscheduled/completed/completedThisWeek），
/// 缺 tomorrow / 最近7天 / 最近30天 / 收集箱；且它的 `today` 对 allday 用
/// 逻辑日、对 timed 用物理日，未排除 `dropped`，也未只取根任务。
/// 直接拿它当智能清单数据源会得出与定义不符的集合。
///
/// 这里全部是纯函数：输入任务集 + 逻辑今天，输出入选 id 集，便于单测。
class SmartListDef {
  /// 稳定 id（持久化启用集合用，不得随意改名）。
  final String id;
  final String label;

  /// 设置页里的一行口径说明。
  final String settingDescription;

  /// 默认是否启用。
  final bool defaultEnabled;

  /// 是否锁定启用（锁定项强制启用，防止用户得到一个空侧栏）。
  final bool locked;

  const SmartListDef({
    required this.id,
    required this.label,
    required this.settingDescription,
    required this.defaultEnabled,
    required this.locked,
  });
}

class SmartLists {
  SmartLists._();

  /// 今天（`dueDate` == 逻辑今天）。
  static const String today = 'today';

  /// 明天。
  static const String tomorrow = 'tomorrow';

  /// 本周（本周一至周日，含已逾期的本周部分）。
  static const String week = 'week';

  /// 最近 7 天（今天及此前 6 天）。
  static const String last7d = 'last7d';

  /// 最近 30 天（今天及此前 29 天）。
  static const String last30d = 'last30d';

  /// 收集箱（未归入任何清单）。
  static const String inbox = 'inbox';

  /// 近三日（已逾期 + 今天 + 明天 + 后天）。
  static const String next3d = 'next3d';

  /// 全部（所有未完成未放弃任务，含无日期任务）。
  static const String allOpen = 'allOpen';

  /// 全部内置智能清单，顺序即侧栏顺序。
  ///
  /// 口径统一约定（实现与测试都必须遵守）：
  /// - 根任务与子任务都按**自身** dueDate 判定入选；子任务在其父也入选时
  ///   不重复计数（[aggregateOf] 返回 id 集合，同一任务只算一次）；
  /// - 排除 `completed` 与 `dropped`；
  /// - 时间型按 `dueDate` 的**本地日历日**；
  /// - 无 `dueDate` 的任务不进任何时间型清单。
  ///
  /// 侧栏数字的口径是「该清单最终渲染出来的任务行数」：父任务与其跟随
  /// 显示的子任务全部计入。`SmartLists.contains` 被 task_board_page.dart
  /// 的智能清单过滤复用（那边对入选的根补全子树、用 `!out.any(...)` 去重），
  /// 放开子任务按自身日期入选后，那边会自然多出「子任务自己被命中」的情况，
  /// 且因 Set 去重不会重复渲染——那边无需随本口径修改。
  static const List<SmartListDef> all = <SmartListDef>[
    SmartListDef(
      id: next3d,
      label: '近三日',
      settingDescription: '已逾期、今天、明天与后天',
      defaultEnabled: true,
      locked: true,
    ),
    SmartListDef(
      id: today,
      label: '今天',
      settingDescription: '截止日是今天',
      defaultEnabled: true,
      locked: true,
    ),
    SmartListDef(
      id: tomorrow,
      label: '明天',
      settingDescription: '截止日是明天',
      defaultEnabled: false,
      locked: false,
    ),
    SmartListDef(
      id: week,
      label: '本周',
      settingDescription: '本周一至周日',
      defaultEnabled: false,
      locked: false,
    ),
    SmartListDef(
      id: last7d,
      label: '最近 7 天',
      settingDescription: '今天及此前 6 天',
      defaultEnabled: false,
      locked: false,
    ),
    SmartListDef(
      id: last30d,
      label: '最近 30 天',
      settingDescription: '今天及此前 29 天',
      defaultEnabled: false,
      locked: false,
    ),
    SmartListDef(
      id: allOpen,
      label: '全部',
      settingDescription: '所有未完成与未放弃任务，含无日期任务',
      defaultEnabled: true,
      locked: true,
    ),
    SmartListDef(
      id: inbox,
      label: '收集箱',
      settingDescription: '尚未归入清单的任务',
      defaultEnabled: true,
      locked: true,
    ),
  ];

  /// 按 id 找定义；不存在返回 null（真实清单走另一条路）。
  static SmartListDef? find(String? id) {
    for (final def in all) {
      if (def.id == id) return def;
    }
    return null;
  }

  /// 是否智能清单 id。
  static bool isSmart(String? id) => find(id) != null;

  /// 默认启用集合。
  static Set<String> defaultEnabledIds() =>
      {for (final d in all) if (d.defaultEnabled) d.id};

  /// 实际可用集合：存储值并上锁定项。
  ///
  /// 设置被改坏或旧版本留下空集合时，用户也不会得到一个空侧栏。
  static Set<String> effectiveEnabledIds(Set<String> stored) => {
        ...stored,
        for (final d in all)
          if (d.locked) d.id,
      };

  /// 侧栏要显示的智能清单（保持注册表顺序）。
  static List<SmartListDef> visible(Set<String> enabled) =>
      [for (final d in all) if (enabled.contains(d.id)) d];

  /// 是否属于「时间型」清单（决定是否需要与筛选器的日期范围互斥）。
  static bool isTimeBased(String? id) =>
      id == today ||
      id == tomorrow ||
      id == week ||
      id == last7d ||
      id == last30d ||
      id == next3d;

  /// 归一化到本地日历日（去掉时分秒，统一委托 [LogicalDay]）。
  static DateTime dateOnly(DateTime d) => LogicalDay.calendarDateOf(d);

  /// 任务是否属于某智能清单。
  ///
  /// [logicalToday] 必须已是日历日（调用方用 [dateOnly] 归一）。
  ///
  /// 口径：根任务与子任务都按**自身** dueDate 判定；子任务在其父也入选时
  /// 不重复计数（[aggregateOf] 返回 id 集合，天然去重）。排除已完成/已放弃。
  static bool contains(String listId, Task task, DateTime logicalToday) {
    // 所有清单口径的共同前提：排除已完成/已放弃（根任务与子任务同判）。
    if (task.status == 'completed' || task.status == 'dropped') return false;

    // 「全部」是唯一放行无 dueDate 任务的清单：无日期不代表不活跃。
    if (listId == allOpen) return true;

    if (listId == inbox) {
      // 新库以 listId 为唯一真源：未分清单 = listId 为 null。
      return task.listId == null;
    }

    final due = task.plannedStart;
    if (due == null) return false;
    final dueDay = dateOnly(due);
    final todayDay = dateOnly(logicalToday);

    switch (listId) {
      case next3d:
        // 已逾期 + 今天 + 明天 + 后天：dueDay 早于「今天 + 3 天」即入选。
        return dueDay.isBefore(todayDay.add(const Duration(days: 3)));
      case today:
        return dueDay == todayDay;
      case tomorrow:
        return dueDay == todayDay.add(const Duration(days: 1));
      case week:
        // 本周一至周日：含本周已逾期的部分（不是「今天往后算」）。
        final monday = todayDay.subtract(Duration(days: todayDay.weekday - 1));
        final sunday = monday.add(const Duration(days: 6));
        return !dueDay.isBefore(monday) && !dueDay.isAfter(sunday);
      case last7d:
        final start = todayDay.subtract(const Duration(days: 6));
        return !dueDay.isBefore(start) && !dueDay.isAfter(todayDay);
      case last30d:
        final start = todayDay.subtract(const Duration(days: 29));
        return !dueDay.isBefore(start) && !dueDay.isAfter(todayDay);
      default:
        return false;
    }
  }

  /// 聚合：返回该智能清单入选的任务 id 集合。
  ///
  /// 返回的是 id 集合（`Set`），同一任务（无论根/子）只出现一次，
  /// 不会因父子同时入选而重复计数。
  static Set<int> aggregateOf(
    String listId,
    Iterable<Task> tasks,
    DateTime logicalToday,
  ) {
    if (!isSmart(listId)) return const <int>{};
    final out = <int>{};
    for (final t in tasks) {
      if (contains(listId, t, logicalToday)) out.add(t.id);
    }
    return out;
  }

  /// 真实清单的任务计数（父与子都计入，与列表实际行数一致）。
  ///
  /// [tasks] 传入已限定在该清单内的任务集（listId == 目标清单）。
  /// 排除 completed 与 dropped，与智能清单口径一致。
  static int countInList(Iterable<Task> tasks) =>
      tasks.where((t) => t.status != 'completed' && t.status != 'dropped')
          .length;

  /// 一次算全部启用清单的计数（侧栏用，避免每项各扫一遍全表）。
  static Map<String, int> countsOf(
    Iterable<SmartListDef> defs,
    Iterable<Task> tasks,
    DateTime logicalToday,
  ) {
    final list = tasks.toList();
    return {
      for (final def in defs)
        def.id: aggregateOf(def.id, list, logicalToday).length,
    };
  }
}
