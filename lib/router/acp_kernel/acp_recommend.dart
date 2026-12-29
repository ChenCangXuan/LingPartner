/// 推荐与执行唯一同源：区间筛选、近期保护、阶梯合并与高压判定（纯 Dart 零 IO）。
library;

import 'acp_types.dart';
import 'acp_refs.dart';
import 'acp_boundaries.dart';
import 'acp_prune.dart';
import 'acp_pairs.dart';

/// 推荐单元。startRef/endRef 一旦产出，执行端必须原样解析。
class AcpRecommendedUnit {
  const AcpRecommendedUnit({
    required this.startRef,
    required this.endRef,
    required this.startIndex,
    required this.endIndex,
    required this.tokens,
    required this.count,
  });
  final String startRef;
  final String endRef;
  final int startIndex;
  final int endIndex;
  final int tokens;
  final int count;
}

/// 计算近期保护身份：最近 N 条消息与显式不可折种类。
Set<String> computeProtectedRefs(
  List<AcpMessage> messages,
  AcpState state,
  AcpConfig config, {
  Set<String> extraProtectedIds = const <String>{},
}) {
  final protected = <String>{};
  for (final index in protectedIndices(messages, config,
      extraProtectedIds: extraProtectedIds)) {
    if (index >= 0 && index < messages.length) {
      protected.add(messages[index].id);
    }
  }
  return protected;
}

/// 连续可压区间的起点候选。
List<int> _runStarts(
  List<AcpMessage> messages,
  Set<String> protectedIds,
  AcpState state,
) {
  final covered = coveredMessageIds(state);
  final result = <int>[];
  for (var i = 0; i < messages.length; i++) {
    if (protectedIds.contains(messages[i].id) || covered.contains(messages[i].id)) {
      continue;
    }
    if (i == 0 ||
        protectedIds.contains(messages[i - 1].id) ||
        covered.contains(messages[i - 1].id)) {
      result.add(i);
    }
  }
  return result;
}

/// 把区间表按阈值合并成批次，批次内所有单元一次投递。
List<List<AcpRecommendedUnit>> mergeRangesToThreshold(
  List<AcpRecommendedUnit> units,
  int threshold,
) {
  final batches = <List<AcpRecommendedUnit>>[];
  var current = <AcpRecommendedUnit>[];
  var total = 0;
  for (final unit in units) {
    if (current.isNotEmpty && total + unit.tokens > threshold) {
      batches.add(current);
      current = <AcpRecommendedUnit>[];
      total = 0;
    }
    current.add(unit);
    total += unit.tokens;
  }
  if (current.isNotEmpty) batches.add(current);
  return batches;
}

/// 推荐出可被同一套边界解析执行的单元。
List<AcpRecommendedUnit> screenRecommendedUnits({
  required List<AcpMessage> messages,
  required AcpState state,
  required AcpConfig config,
  required TokenCounter countTokens,
  Set<String> extraProtectedIds = const <String>{},
}) {
  final protectedIds = computeProtectedRefs(messages, state, config,
      extraProtectedIds: extraProtectedIds);
  final shared = buildProjectionShared(messages);
  final covered = coveredMessageIds(state);
  final units = <AcpRecommendedUnit>[];
  for (final start in _runStarts(messages, protectedIds, state)) {
    var end = start;
    while (end + 1 < messages.length &&
        !protectedIds.contains(messages[end + 1].id) &&
        !covered.contains(messages[end + 1].id)) {
      end++;
    }
    var range = AcpRange(startIndex: start, endIndex: end);
    range = adjustBoundariesForToolPairs(range, messages,
        extremes: shared.toolPairExtremes);
    range = adjustBoundariesForReasoningPairs(range, messages);
    if (protectedIndices(messages, config,
            extraProtectedIds: extraProtectedIds)
        .any((index) => index >= range.startIndex && index <= range.endIndex)) {
      continue;
    }
    final startRef = state.refs.refForRaw(messages[range.startIndex].id);
    final endRef = state.refs.refForRaw(messages[range.endIndex].id);
    if (startRef == null || endRef == null ||
        startRef == kBlockedRef || endRef == kBlockedRef) {
      continue;
    }
    var tokens = 0;
    for (var i = range.startIndex; i <= range.endIndex; i++) {
      tokens += countTokens(messages[i].text);
    }
    if (tokens < AcpDefaults.minCompressRangeTokens) continue;
    units.add(AcpRecommendedUnit(
      startRef: startRef,
      endRef: endRef,
      startIndex: range.startIndex,
      endIndex: range.endIndex,
      tokens: tokens,
      count: range.length,
    ));
  }
  return units;
}

/// 高压轻推判定。无真实样本时按住，除非收益超过硬下限。
AcpNudgeDecision decideNudge({
  required int usedTokens,
  required AcpConfig config,
  required AcpUsage usage,
  required int benefitTokens,
  int estimateRounds = 0,
}) {
  final threshold = (config.usableWindow * config.emergencyThresholdPct).round();
  final emergency = usedTokens >= threshold;
  if (!emergency) {
    return AcpNudgeDecision(
      tier: 0,
      emergency: false,
      suppressed: false,
      reason: 'below-threshold',
      usedTokens: usedTokens,
      threshold: threshold,
    );
  }
  final hasReal = usage.isRealSample && usage.total > 0;
  final benefitEnough = benefitTokens >= config.minPressureBenefitTokens &&
      benefitTokens > 0;
  if (!hasReal &&
      config.requireUsageSampleForPressure &&
      !benefitEnough &&
      estimateRounds <= config.maxEstimateHoldRounds) {
    return AcpNudgeDecision(
      tier: 0,
      emergency: false,
      suppressed: true,
      reason: 'no-real-usage-sample',
      usedTokens: usedTokens,
      threshold: threshold,
      estimateRounds: estimateRounds,
      benefitTokens: benefitTokens,
    );
  }
  return AcpNudgeDecision(
    tier: 2,
    emergency: true,
    suppressed: false,
    reason: !hasReal ? 'estimate-hold-backstop' : 'emergency-distillation',
    usedTokens: usedTokens,
    threshold: threshold,
    estimateRounds: estimateRounds,
    benefitTokens: benefitTokens,
  );
}
