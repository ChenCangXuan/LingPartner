/// 压缩算法核的公共值类型（纯 Dart 零 IO）。
///
/// 本库只描述数据结构与纯函数输入，不读时钟、不读文件、不发网络。
library;

import 'acp_budget.dart';

/// 消息种类。人格层种类由 [AcpConfig.nonCompressibleKinds] 物理禁折。
enum AcpMessageKind {
  user,
  assistant,
  toolCall,
  toolResult,
  reasoning,
  system,
  persona,
  l0,
  l1,
  l2,
  l4,
  memoryIndex,
}

/// 一条不可变消息。身份是 [id]，引用标签由 acp_refs 分配且永不复用。
class AcpMessage {
  const AcpMessage({
    required this.id,
    required this.kind,
    this.text = '',
    this.toolCallId,
    this.toolName,
    this.ledgerSeq,
    this.timestampMs,
  });

  final String id;
  final AcpMessageKind kind;
  final String text;
  final String? toolCallId;
  final String? toolName;
  final int? ledgerSeq;
  final int? timestampMs;

  String get role {
    switch (kind) {
      case AcpMessageKind.user:
        return 'user';
      case AcpMessageKind.assistant:
        return 'assistant';
      case AcpMessageKind.toolResult:
        return 'tool';
      case AcpMessageKind.system:
        return 'system';
      default:
        return 'context';
    }
  }

  AcpMessage copyWith({
    String? id,
    AcpMessageKind? kind,
    String? text,
    String? toolCallId,
    String? toolName,
    int? ledgerSeq,
    int? timestampMs,
  }) {
    return AcpMessage(
      id: id ?? this.id,
      kind: kind ?? this.kind,
      text: text ?? this.text,
      toolCallId: toolCallId ?? this.toolCallId,
      toolName: toolName ?? this.toolName,
      ledgerSeq: ledgerSeq ?? this.ledgerSeq,
      timestampMs: timestampMs ?? this.timestampMs,
    );
  }
}

/// 一个压缩块。摘要为模型生成物，原文由上层端口按消息身份保存。
class AcpBlock {
  AcpBlock({
    required this.blockId,
    required this.tier,
    required this.summary,
    required this.directMessageIds,
    required this.effectiveMessageIds,
    this.directBlockIds = const <String>[],
    this.topic,
    this.active = true,
    this.retired = false,
    this.expanded = false,
    this.compressedTokens = 0,
    this.previousSummary,
  });

  final String blockId;
  final int tier;
  final String summary;
  final List<String> directMessageIds;
  final List<String> effectiveMessageIds;
  final List<String> directBlockIds;
  String? topic;
  bool active;
  bool retired;
  bool expanded;
  int compressedTokens;
  String? previousSummary;

  AcpBlock copy() => AcpBlock(
        blockId: blockId,
        tier: tier,
        summary: summary,
        directMessageIds: List<String>.of(directMessageIds),
        effectiveMessageIds: List<String>.of(effectiveMessageIds),
        directBlockIds: List<String>.of(directBlockIds),
        topic: topic,
        active: active,
        retired: retired,
        expanded: expanded,
        compressedTokens: compressedTokens,
        previousSummary: previousSummary,
      );
}

/// 双向引用表：原始身份到展示标签，以及展示标签到原始身份。
class AcpRefMap {
  AcpRefMap({Map<String, String>? byRaw, Map<String, String>? byRef})
      : byRaw = <String, String>{...?byRaw},
        byRef = <String, String>{...?byRef};

  final Map<String, String> byRaw;
  final Map<String, String> byRef;

  String? refForRaw(String rawId) => byRaw[rawId];
  String? rawForRef(String ref) => byRef[ref];

  AcpRefMap copy() => AcpRefMap(byRaw: byRaw, byRef: byRef);
}

/// 压缩工作态。上层负责持久化，本核只做确定性变换。
class AcpState {
  AcpState({
    List<AcpBlock>? blocks,
    AcpRefMap? refs,
    Map<String, int>? tokenSnapshot,
    this.nextBlockId = 1,
    this.nextRefIndex = 1,
  })  : blocks = <AcpBlock>[...?blocks],
        refs = refs ?? AcpRefMap(),
        tokenSnapshot = <String, int>{...?tokenSnapshot};

  final List<AcpBlock> blocks;
  AcpRefMap refs;
  Map<String, int> tokenSnapshot;
  int nextBlockId;
  int nextRefIndex;

  AcpState copy() => AcpState(
        blocks: blocks.map((b) => b.copy()).toList(),
        refs: refs.copy(),
        tokenSnapshot: tokenSnapshot,
        nextBlockId: nextBlockId,
        nextRefIndex: nextRefIndex,
      );
}

/// 配置。可用窗口按单一公式派生，禁止第二套常数。
class AcpConfig {
  const AcpConfig({
    this.contextWindow = 128000,
    this.outputReserve = 8192,
    this.headroom = 4096,
    this.preserveRecentMessages = 3,
    this.tier2Trigger = 1000,
    this.tier3Trigger = 2000,
    this.emergencyThresholdPct = 0.95,
    this.requireUsageSampleForPressure = true,
    this.maxEstimateHoldRounds = kMaxEstimateHoldRounds,
    this.minPressureBenefitTokens = 0,
    this.activeRawSoftLimitTokens = kActiveRawSoftLimitTokens,
    this.recentProtectedVerbatimTokens = kRecentProtectedVerbatimTokens,
    this.recentProtectedMinTurnGroups = kRecentProtectedMinTurnGroups,
    this.activeHardEmergencyTokens = kActiveHardEmergencyTokens,
    this.tier2BlockMergeThreshold = kTier2BlockMergeThreshold,
    this.tier2BlockMergeCount = kTier2BlockMergeCount,
    this.protectFirstUser = true,
    this.nonCompressibleKinds = AcpDefaults.nonCompressibleKinds,
  });

  final int contextWindow;
  final int outputReserve;
  final int headroom;
  final int preserveRecentMessages;
  final int tier2Trigger;
  final int tier3Trigger;
  final double emergencyThresholdPct;
  final bool requireUsageSampleForPressure;
  final int maxEstimateHoldRounds;
  final int minPressureBenefitTokens;
  final int activeRawSoftLimitTokens;
  final int recentProtectedVerbatimTokens;
  final int recentProtectedMinTurnGroups;
  final int activeHardEmergencyTokens;
  final int tier2BlockMergeThreshold;
  final int tier2BlockMergeCount;
  final bool protectFirstUser;
  final Set<AcpMessageKind> nonCompressibleKinds;

  int get usableWindow {
    final raw = contextWindow - outputReserve - headroom;
    return raw > 4096 ? raw : 4096;
  }

  int get tier2TokenLimit {
    final scaled = (usableWindow * 0.70).round();
    final floor = tier2Trigger > 16000 ? tier2Trigger : 16000;
    return scaled < floor ? floor : scaled;
  }

  List<String> validate() {
    final errors = <String>[];
    if (contextWindow <= 0) errors.add('contextWindow must be positive');
    if (preserveRecentMessages < 0) {
      errors.add('preserveRecentMessages must be non-negative');
    }
    if (tier3Trigger <= tier2Trigger) {
      errors.add('tier3Trigger must exceed tier2Trigger');
    }
    if (emergencyThresholdPct <= 0 || emergencyThresholdPct > 1) {
      errors.add('emergencyThresholdPct must be in (0, 1]');
    }
    return errors;
  }
}

/// 不随时间变化的默认值。人格层闭集与低水位预算常量同源。
abstract final class AcpDefaults {
  static const Set<AcpMessageKind> nonCompressibleKinds = <AcpMessageKind>{
    AcpMessageKind.persona,
    AcpMessageKind.l0,
    AcpMessageKind.l1,
    AcpMessageKind.l2,
    AcpMessageKind.l4,
  };
  static const int minCompressRangeTokens = 500;
  static const int minSummaryLength = 50;
  static const int maxSummaryLength = 20000;
  static const int activeRawSoftLimitTokens = kActiveRawSoftLimitTokens;
  static const int recentProtectedVerbatimTokens =
      kRecentProtectedVerbatimTokens;
  static const int recentProtectedMinTurnGroups =
      kRecentProtectedMinTurnGroups;
  static const int activeHardEmergencyTokens = kActiveHardEmergencyTokens;
  static const int tier2BlockMergeThreshold = kTier2BlockMergeThreshold;
  static const int tier2BlockMergeCount = kTier2BlockMergeCount;
  static const int maxEstimateHoldRounds = kMaxEstimateHoldRounds;
}

/// 一段可压缩区间。索引均为消息数组的闭区间。
class AcpRange {
  const AcpRange({
    required this.startIndex,
    required this.endIndex,
    this.startRef = '',
    this.endRef = '',
    this.count = 0,
    this.tokens = 0,
    this.tier = 1,
    this.reversedNote,
  });

  final int startIndex;
  final int endIndex;
  final String startRef;
  final String endRef;
  final int count;
  final int tokens;
  final int tier;
  final String? reversedNote;

  int get length => endIndex - startIndex + 1;

  AcpRange copyWith({
    int? startIndex,
    int? endIndex,
    String? startRef,
    String? endRef,
    int? count,
    int? tokens,
    int? tier,
  }) {
    return AcpRange(
      startIndex: startIndex ?? this.startIndex,
      endIndex: endIndex ?? this.endIndex,
      startRef: startRef ?? this.startRef,
      endRef: endRef ?? this.endRef,
      count: count ?? this.count,
      tokens: tokens ?? this.tokens,
      tier: tier ?? this.tier,
      reversedNote: reversedNote,
    );
  }
}

/// 用量样本。没有真实样本时禁止高压轻推与紧急硬压。
class AcpUsage {
  const AcpUsage({
    required this.isRealSample,
    this.promptTokens = 0,
    this.completionTokens = 0,
  });

  final bool isRealSample;
  final int promptTokens;
  final int completionTokens;

  int get total => promptTokens + completionTokens;
}

/// 稳定拒绝码。覆盖禁折区、边界错误与覆盖回归均显式返回，绝不静默吞掉。
class AcpRefusal implements Exception {
  const AcpRefusal(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'AcpRefusal($code): $message';
}

/// 统一 token 计量端口。上层只有一种实现，压缩核只接受函数。
typedef TokenCounter = int Function(String text);

/// 轻推决策。全部字段由输入派生，不读时钟。
class AcpNudgeDecision {
  const AcpNudgeDecision({
    required this.tier,
    required this.emergency,
    required this.suppressed,
    required this.reason,
    required this.usedTokens,
    required this.threshold,
    this.estimateRounds = 0,
    this.benefitTokens = 0,
  });

  final int tier;
  final bool emergency;
  final bool suppressed;
  final String reason;
  final int usedTokens;
  final int threshold;
  final int estimateRounds;
  final int benefitTokens;
}

/// 已覆盖消息的账本序号区间。
class AcpSeqInterval {
  const AcpSeqInterval(this.start, this.end);
  final int start;
  final int end;
  bool contains(int seq) => seq >= start && seq <= end;
}