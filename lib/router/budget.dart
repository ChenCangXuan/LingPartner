/// 上下文预算（契约 `04` §4.4.1、§4.5.3；M8）。
///
/// **预算的单位是 token，但计量必须能被测试断言**，所以本文件同时提供
/// 「token 估算」与「确定性分配」两件事：前者是可替换的口径，
/// 后者是不变的结构。把两者混在一起，测试就只能断言"大概没超"。
///
/// 分配顺序（§4.4.1 末段）：
/// 1. Soul 与 Core Memory 按各自**字符**上限装载（它们在 system prompt，不占 user message 预算）；
/// 2. 常驻摘要与情境召回在剩余预算内分，常驻摘要不得超过剩余的 **50%**；
/// 3. 超限时**优先压缩常驻摘要**，不把截断的半句话当事实。
library;

/// 一次装配的预算配置。
class ContextBudget {
  const ContextBudget({
    this.totalTokens = defaultTotalTokens,
    this.standingShare = 0.5,
    this.episodeSummaryLimit = 240,
    this.promotionCharsLimit = 400,
  });

  /// 默认总预算。
  ///
  /// 取值理由：Router 的 user message 追加部分（常驻摘要 + 情境召回）不该超过
  /// 上下文窗口的显著比例——它们只是"辅助材料"，主体是对话本身。8k 是保守起点，
  /// 属待标定项（见交付说明）。
  static const int defaultTotalTokens = 8000;

  /// 常驻摘要可占"剩余预算"的比例上限（§4.4.1：不得超过 50%）。
  final double standingShare;

  /// 单条召回摘要的字符上限（§4.5.4：240 字符并附省略标记）。
  final int episodeSummaryLimit;

  /// 提升档正文片段上限（§4.7.4 的 400 字符参照）。
  final int promotionCharsLimit;

  final int totalTokens;

  bool get isValid =>
      totalTokens > 0 && standingShare > 0 && standingShare <= 1;

  /// 常驻摘要的 token 上限。
  int get standingTokensLimit => (totalTokens * standingShare).floor();

  /// 情境召回可用的 token 上限 = 总预算 − 常驻摘要实际用量。
  int recallTokensLimit(int standingUsed) =>
      (totalTokens - standingUsed).clamp(0, totalTokens);
}

/// 一层装填的结果（供审计）。
class LayerUsage {
  const LayerUsage({
    required this.limit,
    required this.used,
    required this.itemCount,
  });

  final int limit;
  final int used;
  final int itemCount;

  bool get overLimit => used > limit;

  Map<String, Object?> toJson() => <String, Object?>{
    'limit': limit,
    'used': used,
    'itemCount': itemCount,
    'overLimit': overLimit,
  };
}

/// 一次装配的预算报告（进裁减审计）。
class BudgetReport {
  const BudgetReport({
    required this.standing,
    required this.recall,
    required this.totalTokens,
    this.note = '',
  });

  final LayerUsage standing;
  final LayerUsage recall;
  final int totalTokens;

  /// 超限说明。空串表示两层都在限内。
  final String note;

  int get usedTotal => standing.used + recall.used;

  bool get withinBudget => standing.overLimit == false && recall.overLimit == false;

  Map<String, Object?> toJson() => <String, Object?>{
    'totalTokens': totalTokens,
    'usedTotal': usedTotal,
    'standing': standing.toJson(),
    'recall': recall.toJson(),
    'note': note,
  };
}

/// Token 估算与 `CountTokensFn` 统一端口定义（`V1.3-W5b`）。
///
/// 全局所有预算计数、上下文引擎估算统一复用 [TokenEstimator.estimate]。
typedef CountTokensFn = int Function(String text);

/// token 估算口径。
///
/// **为什么不用 tiktoken 一类的精确分词**：本工程要的是"预算不超"这个判据，
/// 而不是"算得和 provider 一模一样"。精确分词会引入二进制依赖与模型版本耦合，
/// 而估算偏差只要**偏保守**就不会让预算失控。
///
/// 口径（偏保守）：
/// - ASCII 约 4 字符/token → 每字符 0.25 token；
/// - 非 ASCII（中文为主）约 1 字符/token → 每字符 1.0 token；
/// - 向上取整，宁可多算。
abstract final class TokenEstimator {
  static const CountTokensFn defaultCountTokens = estimate;

  static int estimate(String text) {
    if (text.isEmpty) return 0;
    double tokens = 0;
    for (final int rune in text.runes) {
      tokens += rune <= 0x7F ? 0.25 : 1.0;
    }
    return tokens.ceil();
  }

  /// 按字符数反推一个上限内的可用字符数（给摘要截断用）。
  static int charsForTokens(int tokens, {bool ascii = false}) =>
      ascii ? tokens * 4 : tokens;
}
