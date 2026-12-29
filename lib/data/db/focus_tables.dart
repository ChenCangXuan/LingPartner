/// 专注运行态表（契约 `12` §12.5；验收 T10、T11）。
///
/// ## 表结构逐列对齐契约
///
/// 契约原文（`旧契约:435`）：
///
/// ```
/// focus_sessions(sessionId, taskId, plannedMinutes, startedAt, deadlineAt,
///                remainingMs, state, settledAt, updatedAt)
/// ```
///
/// 九列一列不多。**不加「任务标题」「清单名」这类冗余列**：它们是任务域的
/// 事实，抄一份到运行态会让「任务改名后专注记录还显示旧名字」成为可能。
///
/// ## 为什么在伙伴域
///
/// 契约明写「物理位置在 `dshpartner_partner` 库」。理由与提醒默认值同源：
/// 专注是**伙伴的行为**（他陪你计时），不是任务的属性；且伙伴域是 reset
/// 幸存面（`05` §5.2）。
///
/// ## `state` 是显式列，不是 `paused` 布尔
///
/// SymNex 用「`paused` 布尔 + 内存存活近似」。落成四值显式列的理由：
/// 「取消」与「暂停」是两种不同的处境，压成一个布尔会让「用户放弃了」
/// 与「用户先停一下」在统计里长得一样。
library;

import 'package:drift/drift.dart';

/// `focus_sessions`：专注运行态（§12.5）。
///
/// **personaKey 维度**：专注按伙伴隔离（伙伴域的性质），
/// 与任务域（无 personaKey、全局共享）刻意不同。
@DataClassName('FocusSessionRow')
class FocusSessions extends Table {
  /// 幂等 id：`focus-<taskId>-<startedAtMillis>`（§12.5 的 sessionId 构造规则）。
  TextColumn get sessionId => text()();

  /// 正在专注的任务 id。
  IntColumn get taskId => integer()();

  /// 计划时长（分钟，必须在预设闭集内）。
  IntColumn get plannedMinutes => integer()();

  /// 开始时刻。
  IntColumn get startedAt => integer()();

  /// 到点时刻（**持久化基准**，不靠 Timer 次数累加）。
  IntColumn get deadlineAt => integer()();

  /// 暂停时冻结的剩余毫秒（`state=paused` 时非空）。
  IntColumn get remainingMs => integer().nullable()();

  /// `running` / `paused` / `settled` / `cancelled`（四值闭集）。
  TextColumn get state => text()();

  /// 结算时刻（**幂等标记**：非空即已结算，二次结算必须是空操作）。
  IntColumn get settledAt => integer().nullable()();

  /// 归属伙伴（伙伴域按 personaKey 隔离）。
  TextColumn get personaKey => text()();

  IntColumn get updatedAt => integer()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{sessionId};

  @override
  List<String> get customConstraints => <String>[
    // 四值闭集（与 FocusSessionState 逐字一致）。
    "CHECK (state IN ('running','paused','settled','cancelled'))",
    'CHECK (planned_minutes > 0)',
    'CHECK (deadline_at > started_at)',
    // 暂停必须有剩余毫秒；非暂停不得有（多余字段是状态漂移的信号）。
    "CHECK (state <> 'paused' OR remaining_ms IS NOT NULL)",
    // 已结算必须有 settledAt（否则「结算了但没有标记」会让幂等失效）。
    "CHECK (state <> 'settled' OR settled_at IS NOT NULL)",
  ];
}
