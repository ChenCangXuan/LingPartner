/// 主动触达表（契约 `07` §7.7.2、§7.7.3；V41、V22）。
///
/// **两张表，职责不同**：
///
/// | 表 | 存什么 | 谁写 |
/// |---|---|---|
/// | `outreach` | **待决意图**（`pending`/`snoozed`/`resolved`/`expired`/`cancelled`） | 伙伴域（Router 决定介入时创建） |
/// | `outreach_effects` | **三族记录**（展示回执 / 用户回应 / 效果） | 伙伴域同一服务；观察侧只读并回填 `behaviorDelta` |
///
/// ## V41 的核心：三族字段**不合并**
///
/// | 记录 | 值 | 是什么 |
/// |---|---|---|
/// | 展示回执 `shownReceipt` | `shown`/`expanded`/`dismissed`/`unread_marked` | 触达面发生过什么，**与用户是否处理无关** |
/// | 用户回应 `userResponse` | `none`/`reply_text`/`action:<key>`/`snooze`/`dismiss` | 用户做了什么动作 |
/// | 效果 `outcome` | `business_changed`/`no_change`/`unknown` | 业务事实是否真的变了，由 `06` 章回执推导 |
///
/// **为什么必须三列而不是一个布尔**：`shown` 不等于「已读」，`dismissed` 不等于
/// 「已同意」，`timeout` 不等于「已完成」。压成一个 `handled` 布尔之后，
/// 这三种「用户没理」与三种「用户处理了」就分不开了——
/// 而那正是介入效果评估的唯一输入。
///
/// **禁令的可执行形式**：本文件里**不存在**名为 `handled` / `processed` / `done`
/// 的列。`test/` 里有一条 grep 断言。
///
/// **归属**：落在 `dshpartner_partner` 库（§5.1.2 已登记）。观察侧**不建副本**，
/// 只在窗口结束后回填 `behaviorDelta`（§8.10.5）。
library;

import 'package:drift/drift.dart';

/// `outreach`：待决意图状态机（§7.7.2）。
///
/// **它由伙伴域所有**；气泡和未读标记只是投影。
class Outreach extends Table {
  TextColumn get id => text()();

  /// 意图类别（与 `07` §7.13.2 的 `OutreachKind` 对应）。
  TextColumn get kind => text()();

  /// 同一任务/同一会话/同一能力项（§7.13.3 归并的第二个键）。
  TextColumn get sourceId => text()();

  /// 文案（由 Router 给；仲裁器不改）。
  ///
  /// **列名不能叫 `text`**：`Table.text` 是 Drift 声明 TEXT 列的方法，
  /// 同名会遮蔽它，`text()()` 变成调用自己（递归 getter）。
  TextColumn get bodyText => text().withDefault(const Constant(''))();

  /// 待决状态：`pending` / `snoozed` / `resolved` / `expired` / `cancelled`。
  TextColumn get state => text()();

  IntColumn get occurrenceAt => integer()();
  IntColumn get firstPendingAt => integer()();
  IntColumn get expiresAt => integer().nullable()();

  /// `snoozed` 的到点时刻（回到 `pending` 参与仲裁）。
  IntColumn get snoozedUntil => integer().nullable()();

  IntColumn get createdAt => integer()();
  IntColumn get updatedAt => integer()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // 五态闭集。注意：**`dismissed` 不是状态**——它是展示回执的值
    // （见 outreach_effects），混进待决状态会让「用户划掉了」
    // 与「这条意图不再有效」变成同一件事。
    "CHECK (state IN ('pending','snoozed','resolved','expired','cancelled'))",
    'CHECK (expires_at IS NULL OR expires_at >= first_pending_at)',
  ];
}

/// `outreach_effects`：三族记录（§7.7.2；V41 主判据）。
///
/// **一行是一次触达的完整效果记录**。三族字段各自独立成列，
/// **不共享列、不互相推导**。
class OutreachEffects extends Table {
  TextColumn get id => text()();

  /// 关联的待决意图。
  TextColumn get outreachId => text()();

  // ---------------------------------------------------------------------
  // 第一族：展示回执（触达面发生过什么，与用户是否处理无关）
  // ---------------------------------------------------------------------

  /// `shown` / `expanded` / `dismissed` / `unread_marked`。
  ///
  /// **`dismissed` 在这里而不是在 `outreach.state` 里**——划掉只是
  /// 「关掉了这个面」，不等于「这条意图失效」（§7.7.1「划掉只记 dismissed，
  /// 不等于已读、同意或任务完成，不删除待决项」）。
  TextColumn get shownReceipt => text()();

  /// 展示发生在哪个面（`overlay-bubble` / `full-page-strip` / `wake-card` /
  /// `outreach-notification` / `unread-badge`）。
  TextColumn get shownSurface => text().nullable()();

  IntColumn get shownAt => integer().nullable()();

  // ---------------------------------------------------------------------
  // 第二族：用户回应（用户做了什么动作）
  // ---------------------------------------------------------------------

  /// `none` / `reply_text` / `action:<key>` / `snooze` / `dismiss`。
  ///
  /// **`action:<key>` 是前缀形式**：具体动作键由业务给，
  /// 但族本身只有这五类。用前缀而不是自由文本，是为了让
  /// 「用户有没有回应」可以用 `!= 'none'` 判断，而不必枚举所有动作。
  TextColumn get userResponse => text()();

  IntColumn get respondedAt => integer().nullable()();

  // ---------------------------------------------------------------------
  // 第三族：效果（业务事实是否真的变了，由 06 章回执推导）
  // ---------------------------------------------------------------------

  /// `business_changed` / `no_change` / `unknown`。
  ///
  /// **`unknown` 是必需的成员**：触达之后业务到底变没变，
  /// 有时确实不知道（用户关掉 App 了）。不给 `unknown` 一个合法位置，
  /// 实现就会把「不知道」硬编成「没变」，那会系统性地低估介入效果。
  TextColumn get outcome => text()();

  /// 由 `06` 章哪个回执推导出该 outcome（可空：`unknown` 时没有回执）。
  TextColumn get outcomeReceiptRef => text().nullable()();

  // ---------------------------------------------------------------------
  // 观察侧的唯一回填动作（§8.10.5）
  // ---------------------------------------------------------------------

  /// 提醒后 N 分钟内是否回到任务 App（纯事件层可判定）。
  ///
  /// **这是观察侧对 `outreach_effects` 的唯一写权限**：它不写上面三族，
  /// 只回填这一列，且经 `07` §7.7.3 的同一服务写入。
  IntColumn get behaviorDeltaMilli => integer().nullable()();

  IntColumn get observedAt => integer().nullable()();

  IntColumn get createdAt => integer()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // ---- 第一族闭集 ----
    "CHECK (shown_receipt IN ('shown','expanded','dismissed','unread_marked'))",
    // ---- 第二族闭集：`action:` 前缀形式，用 LIKE 表达 ----
    "CHECK (user_response IN ('none','reply_text','snooze','dismiss') "
        "OR user_response LIKE 'action:%')",
    // ---- 第三族闭集 ----
    "CHECK (outcome IN ('business_changed','no_change','unknown'))",
    // `business_changed` 必须有回执引用，否则「变了」是空口断言。
    "CHECK (outcome != 'business_changed' OR outcome_receipt_ref IS NOT NULL)",
  ];
}
