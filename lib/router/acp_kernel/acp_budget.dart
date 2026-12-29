/// 低水位持续上下文引擎预算常量（契约 `04` §4.7.1、§4.10；纯 Dart 零 IO）。
///
/// 全部低水位自动压缩阈值单一真源收口于本文件，由 [AcpDefaults]、[AcpConfig]
/// 与 [PostTurnAutoCompressor] 共同消费，严禁在业务代码散落重复字面量。
library;

/// 活跃未压缩原文软水位（tokens）：超过即在回合结算后触发后台异步自动压缩。
const int kActiveRawSoftLimitTokens = 28000;

/// 尾部原样保留区 token 下限（tokens）：保障当前话题语境连贯无损。
const int kRecentProtectedVerbatimTokens = 7000;

/// 尾部原样保留区最少保护的完整用户/助手交互轮次组数。
const int kRecentProtectedMinTurnGroups = 6;

/// 单轮超大工具返回触及的紧急兜底硬阈值（tokens）。
const int kActiveHardEmergencyTokens = 64000;

/// 一级历史摘要块累积满此数量时，自动触发二级阶段摘要归并。
const int kTier2BlockMergeThreshold = 8;

/// 触发二级归并时一次合入的最早一级块数。
const int kTier2BlockMergeCount = 5;

/// 连续缺失服务端真实 usage 达到此轮数时，自动晋升本地估算值进入水位判定。
const int kMaxEstimateHoldRounds = 2;
