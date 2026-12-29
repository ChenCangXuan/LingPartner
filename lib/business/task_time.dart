/// 日期语义与提醒覆盖（契约 `12` §12.2.2、§12.2.1 覆盖表；验收 T2、T6）。
///
/// ## T2：日期语义（§12.2.2 表原文）
///
/// 一个任务的时间 = 计划开始 + 计划结束。**持续时间由二者推导，不单列**。
///
/// | 输入形态 | plannedStart | plannedEnd |
/// |---|---|---|
/// | 只有日期没有时刻 | `YYYY-MM-DD`（**全天任务**） | 通常 null |
/// | 有具体时刻 | `YYYY-MM-DDTHH:mm` | null |
/// | 时间段（"3点到5点"） | 开始时刻 | 结束时刻（同一天） |
/// | 跨日区间（"20号到27号出差"） | 开始日 | 结束日 |
/// | 循环任务（recurrence 非 null） | **保持 null** | — |
///
/// ### 全天 00:00 规则（原文照搬）
///
/// > 含时刻表示时间点，仅日期表示全天；现有时间投影无法区分 00:00 时刻
/// > 与全天，**接受该损失，00:00 起始按全天处理**，确需具体提醒时刻由
/// > `task_reminders.fixedTime` 表达。
///
/// 这句话是**一个显式接受的损失**，不是缺陷。本文件把它做成
/// [TaskTimeKind] 三值判定：`timed` / `allDay` / `range`。
///
/// ## T6：提醒覆盖闭集（§12.2.1 覆盖表）
///
/// `task_reminders` 的 `mode` **闭集四值**：`default` / `lead` / `fixed` / `off`。
/// **主键就是 {taskId}**：每任务至多一行覆盖，**缺行 = 走全局默认**。
///
/// 三条纪律：
/// 1. **`off` 即关**：不需要「另一个开关」——双开关是旧工程的缺陷；
/// 2. **tasks 表无提醒列**（§12.2.1 禁令）：提醒的一切只在这一张表；
/// 3. **缺行不等于 off**：缺行是「走默认」，`off` 是「明确不提醒」。
library;

import 'logical_day.dart';

/// 任务的时间形态（T2 的三值判定）。
enum TaskTimeKind {
  /// 有具体时刻。
  timed('timed'),

  /// 仅日期（全天任务，00:00 起始按全天处理）。
  allDay('allDay'),

  /// 时间段（有开始与结束）。
  range('range'),

  /// 无时间（无日期任务）。
  none('none');

  const TaskTimeKind(this.wire);

  final String wire;

  /// 是否可被提醒（§12.4.1「没有日期的任务不提醒」）。
  bool get isRemindable => this != none;
}

/// 一个任务的时间（计划开始 + 计划结束）。
class TaskTime {
  const TaskTime({this.plannedStart, this.plannedEnd, this.isRecurring = false});

  /// 计划开始（ISO 字符串，可为 `YYYY-MM-DD` 或 `YYYY-MM-DDTHH:mm`）。
  final String? plannedStart;

  /// 计划结束。
  final String? plannedEnd;

  /// 是否循环任务（循环任务的 `plannedStart` 必须为 null，§12.2.2）。
  final bool isRecurring;

  /// 时间形态。
  ///
  /// ## 判定规则（§12.2.2 的 00:00 规则）
  ///
  /// 关键点是：**`DateTime` 转 ISO 串必然带 `T`**（`2026-11-03T00:00:00.000`），
  /// 所以「含 T 就是有具体时刻」这条判据**永远为真**——纯日期也会被误判成
  /// `timed`。首版就是这么写的，实测导致「全天任务副标题显示 00:00 而不是全天」。
  ///
  /// 正确判据是**看时分秒是否全零**：
  /// - 时分秒毫秒全零 → **全天**（契约显式接受的损失：「00:00 起始按全天处理」）；
  /// - 有非零时刻 → `timed`；
  /// - 有 `plannedEnd` → `range`（优先级最高，因为时间段一定有结束）。
  ///
  /// ## 循环任务不再恒判 `none`（2026-11-03 裁定）
  ///
  /// 首版 `if (isRecurring) return TaskTimeKind.none;` 让循环任务**永远不可提醒**
  /// （`isRemindable == false` → `ReminderEvaluator` 直接 `skipNoTime`），
  /// 也让它不进日历、不进智能清单。按 §12.2.2 的修订段，循环任务的持久化
  /// 形态**带软件算出的锚点**，所以它的形态判定与普通任务完全同一条路径：
  /// 有日期就按日期判，没日期（模型刚提案、锚点还没算）才判 `none`。
  TaskTimeKind get kind {
    final DateTime? start = parsedStart;
    if (start == null) return TaskTimeKind.none;
    if (plannedEnd != null && plannedEnd!.isNotEmpty) {
      return TaskTimeKind.range;
    }
    return _isMidnight(start) ? TaskTimeKind.allDay : TaskTimeKind.timed;
  }

  /// 该时刻是否「午夜整点」（时分秒毫秒全零）。
  static bool _isMidnight(DateTime t) =>
      t.hour == 0 && t.minute == 0 && t.second == 0 && t.millisecond == 0;

  /// 持续时间（**由 plannedStart/plannedEnd 推导，不单列**）。
  ///
  /// 返回 null 表示无法推导（缺一端、或解析失败）。
  /// **全天任务返回 24 小时**：那是「一整天」的语义，
  /// 不是「零时长」——把全天任务算成 0 会让「今天花了多少时间」的统计失真。
  Duration? get duration {
    final DateTime? start = parsedStart;
    if (start == null) return null;
    if (kind == TaskTimeKind.allDay) {
      return const Duration(hours: 24);
    }
    final DateTime? end = parsedEnd;
    if (end == null) return null;
    final Duration d = end.difference(start);
    return d.isNegative ? null : d;
  }

  /// 解析后的开始时刻。
  DateTime? get parsedStart {
    final String? s = plannedStart;
    if (s == null || s.isEmpty) return null;
    return DateTime.tryParse(s);
  }

  /// 解析后的结束时刻。
  DateTime? get parsedEnd {
    final String? s = plannedEnd;
    if (s == null || s.isEmpty) return null;
    return DateTime.tryParse(s);
  }

  /// 是否全天任务（00:00 起始按全天处理）。
  bool get isAllDay => kind == TaskTimeKind.allDay;

  /// 形态是否合法（**持久化形态**，不是模型提案形态）。
  ///
  /// 两条禁令：
  /// 1. 有 `plannedEnd` 必须有 `plannedStart`（只有结束没有开始无从推导）；
  /// 2. 结束不得早于开始。
  ///
  /// ## 「循环任务不得有 plannedStart」不在这里（2026-11-03 裁定后移除）
  ///
  /// 那条禁令**只约束模型提案**（提示词要求循环任务的 `planned_start` 留空，
  /// 由软件算锚点），不约束持久化形态——因为完成续环生成的新实例**必须**
  /// 带软件算出的锚点（§12.4.1 第 4 条）。
  ///
  /// 按字面把它当持久化禁令的后果是灾难性的（契约 §12.2.2 修订段有完整表）：
  /// 循环任务恒判 [TaskTimeKind.none] → 不可提醒 → 不进日历 → 不进任何智能
  /// 清单 → 续环不可表达。也就是说「循环任务这个功能不存在」。
  ///
  /// 提案层的禁令由 `task_field_spec` 的提案校验负责（那是另一个层次）。
  bool get isValid {
    if (plannedEnd != null &&
        plannedEnd!.isNotEmpty &&
        (plannedStart == null || plannedStart!.isEmpty)) {
      return false;
    }
    final DateTime? s = parsedStart;
    final DateTime? e = parsedEnd;
    if (s != null && e != null && e.isBefore(s)) return false;
    return true;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'plannedStart': plannedStart,
    'plannedEnd': plannedEnd,
    'kind': kind.wire,
    'isRecurring': isRecurring,
  };
}

/// 任务逾期红字的统一判据（契约 `12` §12.2.2；迁入自 SymNex）。
///
/// **严格早于今天才算逾期**（当天不红），`completed` 不标红。
///
/// 三个消费方共用这一份口径：`task_field_config`（整页字段色）、
/// `task_sheet`（胶囊红字）、任务板卡片。
///
/// **为什么抽成顶层函数而不是各写一遍**：逾期判据的口径分歧是
/// 「同一个任务在任务板是红的、在详情页不是」这类不一致的来源，
/// 而用户无法解释它。一份实现让不一致在结构上不可能。
bool isTaskDateOverdue(
  DateTime? date, {
  String? status,
  DateTime? now,
  LogicalDaySettings? settings,
}) {
  if (date == null) return false;
  // 终态不标红：已完成/已丢弃的任务不存在「逾期」。
  if (status == 'completed' || status == 'dropped') return false;
  final DateTime ref = (now ?? DateTime.now()).toLocal();
  final DateTime localDate = date.toLocal();
  final bool isAllDay =
      localDate.hour == 0 &&
      localDate.minute == 0 &&
      localDate.second == 0 &&
      localDate.millisecond == 0;
  if (!isAllDay) {
    // 带具体时刻的任务按真实绝对时刻判逾期（不因逻辑日延后而假装未逾期）。
    return localDate.isBefore(ref);
  }
  final DateTime today = LogicalDay.logicalTodayAt(ref, settings);
  final DateTime day = LogicalDay.calendarDateOf(localDate);
  return day.isBefore(today);
}

/// 提醒覆盖的 `mode` 闭集（§12.2.1，**四值**）。
enum ReminderMode {
  /// 按全局默认。
  defaultMode('default'),

  /// 相对计划开始提前 `leadMinutes` 分钟。
  lead('lead'),

  /// 在 `fixedTime`（HH:mm）提醒，用于全天任务专属时刻。
  fixed('fixed'),

  /// **明确不提醒**。
  off('off');

  const ReminderMode(this.wire);

  final String wire;

  static ReminderMode? tryParse(String? value) {
    for (final ReminderMode m in values) {
      if (m.wire == value) return m;
    }
    return null;
  }

  /// 是否需要 `leadMinutes`。
  bool get needsLeadMinutes => this == lead;

  /// 是否需要 `fixedTime`。
  bool get needsFixedTime => this == fixed;

  /// 是否会产生提醒。
  bool get producesReminder => this != off;

  static const List<String> allWires = <String>[
    'default',
    'lead',
    'fixed',
    'off',
  ];
}

/// 一条提醒覆盖（§12.2.1 覆盖表）。
class ReminderOverride {
  const ReminderOverride({
    required this.taskId,
    required this.mode,
    this.leadMinutes,
    this.fixedTime,
    this.updatedAt,
  });

  /// 主键（**每任务至多一行**）。
  final String taskId;

  final ReminderMode mode;

  /// `lead` 模式的提前量（分钟，≥0）。
  final int? leadMinutes;

  /// `fixed` 模式的时刻（`HH:mm`）。
  final String? fixedTime;

  final DateTime? updatedAt;

  /// 形态是否合法。
  ///
  /// 三条：`lead` 必须带合法 `leadMinutes`；`fixed` 必须带合法 `fixedTime`；
  /// 其余两种不得带这两个字段（**多余字段是配置漂移的信号**）。
  bool get isValid {
    switch (mode) {
      case ReminderMode.lead:
        final int? m = leadMinutes;
        return m != null && m >= 0;
      case ReminderMode.fixed:
        final String? t = fixedTime;
        if (t == null) return false;
        final RegExp re = RegExp(r'^([01]?\d|2[0-3]):([0-5]\d)$');
        return re.hasMatch(t.trim());
      case ReminderMode.defaultMode:
      case ReminderMode.off:
        return leadMinutes == null && fixedTime == null;
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'taskId': taskId,
    'mode': mode.wire,
    if (leadMinutes != null) 'leadMinutes': leadMinutes,
    if (fixedTime != null) 'fixedTime': fixedTime,
  };
}

/// 全局提醒默认值（§12.4.1）。
class ReminderDefaults {
  const ReminderDefaults({
    this.timedLeadMinutes = 0,
    this.alldayTime = '09:00',
  });

  /// 有具体时刻的任务的默认提前量（**0 = 准点**）。
  final int timedLeadMinutes;

  /// 全天任务的默认批量时刻。
  final String alldayTime;

  static const ReminderDefaults standard = ReminderDefaults();

  /// 形态是否合法。
  bool get isValid {
    if (timedLeadMinutes < 0) return false;
    final RegExp re = RegExp(r'^([01]?\d|2[0-3]):([0-5]\d)$');
    return re.hasMatch(alldayTime.trim());
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'timedLeadMinutes': timedLeadMinutes,
    'alldayTime': alldayTime,
  };
}

/// 一次提醒求值的结果（§12.4.1）。
enum ReminderDecision {
  /// 排程（带触发时刻）。
  schedule('schedule'),

  /// 不提醒（无日期任务、或 `off`）。
  skipNoTime('skip-no-time'),

  /// 不提醒（用户明确关闭）。
  skipOff('skip-off'),

  /// 覆盖配置不合法（**拒绝而不是猜**）。
  invalidOverride('invalid-override');

  const ReminderDecision(this.wire);

  final String wire;
}

/// 提醒求值的输入（**确定性判断，不含语义**）。
class ReminderEvalInput {
  const ReminderEvalInput({
    required this.time,
    this.override,
    this.defaults = ReminderDefaults.standard,
  });

  final TaskTime time;
  final ReminderOverride? override;
  final ReminderDefaults defaults;
}

/// 提醒求值器（T6 的判据本体）。
///
/// **确定性代码**（§12.4.1「求值器是确定性代码」）：
/// 它只读任务时间事实、覆盖规则与全局默认值，产出排程。
/// **模型不能直接指挥排程**——它只能通过任务/提醒业务写链改变事实。
abstract final class ReminderEvaluator {
  /// 求值一次。
  ///
  /// 顺序（不可换）：
  /// 1. 覆盖不合法 → 拒绝（**不猜**）；
  /// 2. 覆盖是 `off` → 明确不提醒；
  /// 3. 任务无时间 → 不提醒（§12.4.1「没有日期的任务不提醒」）；
  /// 4. 否则按 mode 算触发时刻。
  static ReminderDecision decide(ReminderEvalInput input) {
    final ReminderOverride? o = input.override;
    if (o != null && !o.isValid) {
      return ReminderDecision.invalidOverride;
    }
    if (o != null && o.mode == ReminderMode.off) {
      return ReminderDecision.skipOff;
    }
    if (!input.time.kind.isRemindable) {
      return ReminderDecision.skipNoTime;
    }
    return ReminderDecision.schedule;
  }

  /// 算触发时刻。
  ///
  /// 返回 null 表示「不排程」（对应 [decide] 的非 schedule 结局）。
  ///
  /// | mode | 触发时刻 |
  /// |---|---|
  /// | 无覆盖 / `default` | 有时刻任务 = 开始 − 全局提前量；全天任务 = 全局批量时刻 |
  /// | `lead` | 开始 − `leadMinutes` |
  /// | `fixed` | 那一逻辑日的 `fixedTime`（**全天任务专属时刻**） |
  /// | `off` | 不排程 |
  ///
  /// [batchMoment] 是全天任务的批量时刻（由 `LogicalDay` 算出）。
  /// **它必须由调用方传入**：本类不持有时钟——那正是逻辑日缺陷的同源问题。
  static DateTime? triggerAt(
    ReminderEvalInput input, {
    DateTime? batchMoment,
  }) {
    final ReminderDecision decision = decide(input);
    if (decision != ReminderDecision.schedule) return null;

    final TaskTime time = input.time;
    final ReminderOverride? o = input.override;
    final ReminderDefaults d = input.defaults;

    // `fixed`：用 fixedTime 落在全天任务的批量日。
    if (o != null && o.mode == ReminderMode.fixed) {
      final String fixed = o.fixedTime!;
      final ({int hour, int minute}) hm = _parseHhmm(fixed);
      final DateTime base = batchMoment ?? time.parsedStart ?? DateTime(1970);
      return DateTime(base.year, base.month, base.day, hm.hour, hm.minute);
    }

    // 全天任务（非 fixed）：批量时刻。
    if (time.kind == TaskTimeKind.allDay) {
      if (o != null && o.mode == ReminderMode.lead) {
        // **全天任务 + lead 是矛盾组合**：全天任务没有「计划开始时刻」
        // 可以提前。按契约 §12.2.1，lead 是「相对计划开始提前 N 分钟」，
        // 而全天任务的 plannedStart 是日期不是时刻。
        // 处置：回落到批量时刻（不猜一个「凌晨减去 N 分钟」的时刻）。
        return batchMoment;
      }
      return batchMoment;
    }

    // 有具体时刻的任务。
    final DateTime? start = time.parsedStart;
    if (start == null) return null;
    final int lead = o != null && o.mode == ReminderMode.lead
        ? o.leadMinutes!
        : d.timedLeadMinutes;
    return start.subtract(Duration(minutes: lead));
  }

  static ({int hour, int minute}) _parseHhmm(String text) {
    final RegExp re = RegExp(r'^([01]?\d|2[0-3]):([0-5]\d)$');
    final RegExpMatch? m = re.firstMatch(text.trim());
    if (m == null) return (hour: 9, minute: 0);
    return (
      hour: int.tryParse(m.group(1)!) ?? 9,
      minute: int.tryParse(m.group(2)!) ?? 0,
    );
  }

  /// 覆盖表的「缺行 = 走默认」语义（§12.2.1）。
  ///
  /// **缺行不等于 off**：缺行是「用全局默认」，`off` 是「明确不提醒」。
  /// 这个区分如果混了，用户「没设过提醒」会被当成「关掉了提醒」。
  static ReminderMode effectiveMode(ReminderOverride? override) =>
      override?.mode ?? ReminderMode.defaultMode;

  /// 该覆盖是否会抑制提醒（`off`）。
  static bool suppressesReminder(ReminderOverride? override) =>
      override?.mode == ReminderMode.off;
}
