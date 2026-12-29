// 字符预算的唯一真源（契约 04 §4.10；M3B / D23 单一真源）。
// 引用一律 §章号 或 路径::类名.成员；注释与文档禁止写行号。
library;

/// 字符预算的唯一真源（契约 `04` §4.10）。
///
/// §4.10 的四个数字全部在本类声明，别处一律派生、不得重写：
/// 常驻 `standingChars` ≤ 1200、召回 `recallChars` ≤ 2000、
/// 单条 `itemChars` ≤ 200、两者合计 ≤ 3200。
///
/// - 前三个是**构造参数**（可配）；
/// - `totalChars` 是 `standingChars + recallChars` 的**只读派生值**：
///   不存储、也不作为构造参数，因此不存在「合计与两个分项各写一份、互相对不上」的状态。
///
/// 需要字符口径召回预算的地方（如 `lib/router/recall_service.dart::RecallBudget`）
/// 一律由本类派生（`RecallBudget.from`），**禁止另传这三个数**。
///
/// 字符口径**不是** token 口径：`lib/router/budget.dart::ContextBudget` 是 token 预算，
/// 两者并存、不互相换算（实施计划 §1 裁定 J5）。
class StandingBudget {
  const StandingBudget({
    this.standingChars = 1200,
    this.recallChars = 2000,
    this.itemChars = 200,
  });

  /// 常驻摘要上限（字符，`04` §4.10）。
  final int standingChars;

  /// 情境召回上限（字符，`04` §4.10）。
  final int recallChars;

  /// 单条召回摘要上限（字符，`04` §4.10）。
  final int itemChars;

  /// 常驻 + 召回合计上限（字符，`04` §4.10）。
  ///
  /// 只读派生：恒等于 `standingChars + recallChars`，无对应存储字段、无构造参数。
  int get totalChars => standingChars + recallChars;
}
