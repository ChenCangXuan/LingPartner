/// 主动关怀的纯规则函数：相关性解析、候选截止时间、决定编号与更正范围键。
///
/// 这里不放时钟、不放存储，也不做「该不该开口」的最终放行——
/// 那些由协调器结合持久状态与注入时钟决定。
library;

import 'care_models.dart';

/// 把一条活动事实映射为「对某个计划目标」的相关性结论。
///
/// 生产侧由观察判定（视觉理解）给出事实；重放桩按客观识别标签给出事实。
typedef CareRelevanceResolver = CareRelation Function(
  CarePlanState plan,
  CareActivitySample sample,
);

/// 缺省相关性解析：只使用证据里已声明的识别事实，不按应用名或文案猜测。
CareRelation defaultCareRelevanceResolver(
  CarePlanState plan,
  CareActivitySample sample,
) {
  final String goal = plan.goalKey ?? plan.occurrenceId;
  if (sample.primaryGoalKey == null) {
    if (sample.relatedGoalKeys.contains(goal)) return CareRelation.related;
    return sample.relation;
  }
  if (sample.primaryGoalKey == goal) return sample.relation;
  if (sample.relatedGoalKeys.contains(goal)) return CareRelation.related;
  if (sample.relation == CareRelation.unknown ||
      sample.relation == CareRelation.mixed) {
    return sample.relation;
  }
  return CareRelation.unrelated;
}

/// 候选证据截止时间：`min(最后证据时刻 + 90 秒, 计划结束时刻)`。
int computeCandidateExpiresAtMs({
  required int lastEvidenceAtMs,
  required int windowEndMs,
  required int ttlMs,
}) {
  final int byEvidence = lastEvidenceAtMs + ttlMs;
  return byEvidence < windowEndMs ? byEvidence : windowEndMs;
}

/// 固定决定编号：同一计划版本、同一连续偏离段、同一尝试序号只生成一次候选。
String decisionIdFor({
  required String occurrenceId,
  required int planVersion,
  required int episodeStartMs,
  required int attempt,
}) => 'care-$occurrenceId-v$planVersion-e$episodeStartMs-a$attempt';

/// 更正与暂停范围使用的目标键（任务目标的稳定身份）。
String goalKeyOf(CarePlanState plan) {
  final String? goal = plan.goalKey;
  if (goal != null && goal.trim().isNotEmpty) return goal.trim();
  final String? label = plan.planLabel;
  if (label != null && label.trim().isNotEmpty) return label.trim();
  return plan.occurrenceId;
}

/// 更正范围使用的资源主题键；没有主题身份时用空串占位（仍受目标范围约束）。
String topicKeyOf(String? topicKey) => (topicKey ?? '').trim();

/// 窗口指纹：起止时刻变化即视为改期（计划版本递增、旧候选作废）。
String windowFingerprintOf(int startMs, int endMs) => '$startMs:$endMs';
