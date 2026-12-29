/// 主动关怀（CareEpisode）领域模型。
///
/// 这一层只放可序列化的值对象与闭集枚举，不读时钟、不碰存储、不做判定。
/// 时间统一用毫秒整数保存（[DateTime.millisecondsSinceEpoch]），避免
/// 时区与本地时间在重启、跨端同步时产生歧义。
library;

/// 识别器对一段活动与当前计划目标关系的结论。
///
/// 只表达「识别事实」，不表达「该不该提醒」：是否计时、冷却、过期、展示
/// 全部由协调器按程序时钟决定。
enum CareRelation {
  /// 与目标相关（课程、题目、计划内的资料）。
  related('related'),

  /// 明确与目标无关（娱乐、分心）。
  unrelated('unrelated'),

  /// 内容不确定、无法判断。
  unknown('unknown'),

  /// 多任务交错、混合活动。
  mixed('mixed');

  const CareRelation(this.wire);

  final String wire;

  static CareRelation parse(
    Object? value, {
    CareRelation fallback = CareRelation.unknown,
  }) {
    if (value is String) {
      for (final CareRelation relation in values) {
        if (relation.wire == value) return relation;
      }
    }
    return fallback;
  }
}

/// 一条关怀决定（CareEpisode）的生命周期状态。
enum CareDecisionState {
  /// 已生成候选，等待手机展示并回执。
  prepared('prepared'),

  /// 手机确认已展示（冷却与打扰次数只在这一步开始计）。
  displayed('displayed'),

  /// 超过证据截止时间未展示。
  expired('expired'),

  /// 计划版本变化或活动已恢复，旧候选作废。
  superseded('superseded'),

  /// 被撤销、纠正或用户明确处理而收回。
  withdrawn('withdrawn');

  const CareDecisionState(this.wire);

  final String wire;

  static CareDecisionState parse(Object? value) {
    if (value is String) {
      for (final CareDecisionState state in values) {
        if (state.wire == value) return state;
      }
    }
    return CareDecisionState.prepared;
  }
}

/// 用户对一次关怀提示的回应类型。
enum CareResponseKind {
  backToTask('back_to_task'),
  restOnly('rest_only'),
  remindAfter('remind_after'),
  thisResourceIsCourse('this_resource_is_course'),
  dismissIgnore('dismiss_ignore');

  const CareResponseKind(this.wire);

  final String wire;

  static CareResponseKind? tryParse(Object? value) {
    if (value is! String) return null;
    for (final CareResponseKind kind in values) {
      if (kind.wire == value) return kind;
    }
    return null;
  }
}

/// `observeCare` 的结果：抑制或准备候选。
enum CareObserveStatus { suppress, prepare }

/// `ackCarePresentation` 的结果。
enum CareAckStatus { displayed, duplicate, expired }

/// `applyCareResponse` 的结果。
enum CareResponseStatus { outcome, superseded }

/// 关怀策略参数。阈值与冷却来自用户设置，不写死在判定分支里。
class CareConfig {
  const CareConfig({
    this.thresholdSeconds = 480,
    this.cooldownSeconds = 1200,
    this.judgeSeconds = 60,
    this.sampleSeconds = 5,
    this.candidateTtlSeconds = 90,
    this.maxPromptsPerPlan = 2,
    this.defaultRestSeconds = 600,
    this.defaultRemindAfterSeconds = 600,
    this.maxGapSeconds = 10,
  });

  /// 连续偏离达到多少秒才生成候选（默认 8 分钟，与设置页一致）。
  final int thresholdSeconds;

  /// 展示后冷却秒数（默认 20 分钟）。
  final int cooldownSeconds;

  /// 每多少秒结算一次判断（默认 60 秒）。
  final int judgeSeconds;

  /// 采样步长（默认 5 秒）。
  final int sampleSeconds;

  /// 候选从「最后证据时刻」起最多存活多少秒（默认 90 秒）。
  final int candidateTtlSeconds;

  /// 同一计划实例默认至多主动关怀几次。
  final int maxPromptsPerPlan;

  /// 「歇十分钟」的默认暂停秒数。
  final int defaultRestSeconds;

  /// 「十分钟后叫我」的默认提醒秒数。
  final int defaultRemindAfterSeconds;

  /// 相邻样本可连接的最大间隔（默认两倍采样周期）。
  final int maxGapSeconds;

  int get thresholdMs => thresholdSeconds * 1000;
  int get cooldownMs => cooldownSeconds * 1000;
  int get judgeMs => judgeSeconds * 1000;
  int get candidateTtlMs => candidateTtlSeconds * 1000;
  int get maxGapMs => maxGapSeconds * 1000;

  CareConfig copyWith({
    int? thresholdSeconds,
    int? cooldownSeconds,
    int? judgeSeconds,
    int? sampleSeconds,
    int? candidateTtlSeconds,
    int? maxPromptsPerPlan,
    int? defaultRestSeconds,
    int? defaultRemindAfterSeconds,
    int? maxGapSeconds,
  }) => CareConfig(
    thresholdSeconds: thresholdSeconds ?? this.thresholdSeconds,
    cooldownSeconds: cooldownSeconds ?? this.cooldownSeconds,
    judgeSeconds: judgeSeconds ?? this.judgeSeconds,
    sampleSeconds: sampleSeconds ?? this.sampleSeconds,
    candidateTtlSeconds: candidateTtlSeconds ?? this.candidateTtlSeconds,
    maxPromptsPerPlan: maxPromptsPerPlan ?? this.maxPromptsPerPlan,
    defaultRestSeconds: defaultRestSeconds ?? this.defaultRestSeconds,
    defaultRemindAfterSeconds:
        defaultRemindAfterSeconds ?? this.defaultRemindAfterSeconds,
    maxGapSeconds: maxGapSeconds ?? this.maxGapSeconds,
  );
}

/// 左闭右开的时间区间 `[startMs, endMs)`。
class CareInterval {
  const CareInterval(this.startMs, this.endMs);

  final int startMs;
  final int endMs;

  int get durationMs => endMs > startMs ? endMs - startMs : 0;

  Map<String, Object?> toJson() => <String, Object?>{
    'startMs': startMs,
    'endMs': endMs,
  };

  static CareInterval fromJson(Map<String, Object?> json) =>
      CareInterval(_intOf(json['startMs']), _intOf(json['endMs']));
}

/// 识别器交来的一条活动事实（测试桩与生产视觉理解共用同一形状）。
class CareActivitySample {
  const CareActivitySample({
    required this.evidenceId,
    required this.startAt,
    required this.endAt,
    required this.relation,
    this.topicKey,
    this.activityLabel,
    this.summary,
    this.primaryGoalKey,
    this.relatedGoalKeys = const <String>{},
    this.confidence = 1.0,
  });

  /// 幂等键：同一段证据重复到达只记一次。
  final String evidenceId;
  final DateTime startAt;
  final DateTime endAt;

  /// 相对 [primaryGoalKey] 的识别结论；[primaryGoalKey] 为空时对所有计划生效。
  final CareRelation relation;

  /// 资源主题身份（只作更正范围与展示，不用于按应用名一刀切）。
  final String? topicKey;
  final String? activityLabel;
  final String? summary;
  final String? primaryGoalKey;

  /// 识别为「对其它哪些目标相关」的集合（重叠计划用）。
  final Set<String> relatedGoalKeys;
  final double confidence;
}

/// 已登记的计划窗（运行时从任务计划缓存同步）。
class CareWindowSpec {
  const CareWindowSpec({
    required this.occurrenceId,
    required this.start,
    required this.end,
    this.planLabel,
    this.goalKey,
    this.isPaused = false,
    this.planVersion,
    this.sourceDevice,
  });

  final String occurrenceId;
  final DateTime start;
  final DateTime end;
  final String? planLabel;
  final String? goalKey;
  final bool isPaused;

  /// 显式计划版本（电脑改期时给出）；为空则由窗口指纹变化递增。
  final int? planVersion;
  final String? sourceDevice;
}

/// 计划实例的持久状态（冷却、暂停、次数、候选指针、提醒）。
class CarePlanState {
  CarePlanState({
    required this.occurrenceId,
    required this.planVersion,
    this.planLabel,
    this.goalKey,
    this.windowStartMs,
    this.windowEndMs,
    this.windowFingerprint,
    this.paused = false,
    this.pausedUntilMs,
    this.pauseReason,
    this.cooldownUntilMs,
    this.promptCount = 0,
    this.spentEpisodeStartMs,
    this.pendingDecisionId,
    this.lastDecisionId,
    this.lastShownAtMs,
    this.floorMs,
    this.sourceDevice,
    List<CareScheduledAlarm>? alarms,
  }) : alarms = alarms ?? <CareScheduledAlarm>[];

  final String occurrenceId;
  int planVersion;
  String? planLabel;
  String? goalKey;
  int? windowStartMs;
  int? windowEndMs;
  String? windowFingerprint;
  bool paused;
  int? pausedUntilMs;
  String? pauseReason;
  int? cooldownUntilMs;
  int promptCount;
  int? spentEpisodeStartMs;
  String? pendingDecisionId;
  String? lastDecisionId;
  int? lastShownAtMs;

  /// 早于该时刻的证据不再计入（暂停结束、纠正、改期或重启后的新起点）。
  int? floorMs;
  String? sourceDevice;
  final List<CareScheduledAlarm> alarms;

  bool isPausedAt(int nowMs) =>
      paused || (pausedUntilMs != null && nowMs < pausedUntilMs!);

  bool coversAt(int nowMs) =>
      windowStartMs != null &&
      windowEndMs != null &&
      nowMs >= windowStartMs! &&
      nowMs < windowEndMs!;

  Map<String, Object?> toJson() => <String, Object?>{
    'occurrenceId': occurrenceId,
    'planVersion': planVersion,
    'planLabel': planLabel,
    'goalKey': goalKey,
    'windowStartMs': windowStartMs,
    'windowEndMs': windowEndMs,
    'windowFingerprint': windowFingerprint,
    'paused': paused,
    'pausedUntilMs': pausedUntilMs,
    'pauseReason': pauseReason,
    'cooldownUntilMs': cooldownUntilMs,
    'promptCount': promptCount,
    'spentEpisodeStartMs': spentEpisodeStartMs,
    'pendingDecisionId': pendingDecisionId,
    'lastDecisionId': lastDecisionId,
    'lastShownAtMs': lastShownAtMs,
    'floorMs': floorMs,
    'sourceDevice': sourceDevice,
    'alarms': <Object?>[for (final CareScheduledAlarm a in alarms) a.toJson()],
  };

  static CarePlanState fromJson(Map<String, Object?> json) => CarePlanState(
    occurrenceId: (json['occurrenceId'] ?? '').toString(),
    planVersion: _intOf(json['planVersion'], fallback: 1),
    planLabel: _strOrNull(json['planLabel']),
    goalKey: _strOrNull(json['goalKey']),
    windowStartMs: _intOrNull(json['windowStartMs']),
    windowEndMs: _intOrNull(json['windowEndMs']),
    windowFingerprint: _strOrNull(json['windowFingerprint']),
    paused: json['paused'] == true,
    pausedUntilMs: _intOrNull(json['pausedUntilMs']),
    pauseReason: _strOrNull(json['pauseReason']),
    cooldownUntilMs: _intOrNull(json['cooldownUntilMs']),
    promptCount: _intOf(json['promptCount']),
    spentEpisodeStartMs: _intOrNull(json['spentEpisodeStartMs']),
    pendingDecisionId: _strOrNull(json['pendingDecisionId']),
    lastDecisionId: _strOrNull(json['lastDecisionId']),
    lastShownAtMs: _intOrNull(json['lastShownAtMs']),
    floorMs: _intOrNull(json['floorMs']),
    sourceDevice: _strOrNull(json['sourceDevice']),
    alarms: <CareScheduledAlarm>[
      for (final Object? raw
          in (json['alarms'] as List<Object?>? ?? const <Object?>[]))
        if (raw is Map)
          CareScheduledAlarm.fromJson(Map<String, Object?>.from(raw)),
    ],
  );
}

/// 一条本地提醒（只有用户明确点「十分钟后叫我」才会产生）。
class CareScheduledAlarm {
  const CareScheduledAlarm({
    required this.alarmId,
    required this.actionId,
    required this.occurrenceId,
    required this.decisionId,
    required this.triggerAtMs,
    required this.createdAtMs,
    required this.seconds,
    this.kind = 'remind_after',
  });

  final String alarmId;
  final String actionId;
  final String occurrenceId;
  final String decisionId;
  final int triggerAtMs;
  final int createdAtMs;
  final int seconds;
  final String kind;

  Map<String, Object?> toJson() => <String, Object?>{
    'alarmId': alarmId,
    'actionId': actionId,
    'occurrenceId': occurrenceId,
    'decisionId': decisionId,
    'triggerAtMs': triggerAtMs,
    'createdAtMs': createdAtMs,
    'seconds': seconds,
    'kind': kind,
  };

  static CareScheduledAlarm fromJson(Map<String, Object?> json) =>
      CareScheduledAlarm(
        alarmId: (json['alarmId'] ?? '').toString(),
        actionId: (json['actionId'] ?? '').toString(),
        occurrenceId: (json['occurrenceId'] ?? '').toString(),
        decisionId: (json['decisionId'] ?? '').toString(),
        triggerAtMs: _intOf(json['triggerAtMs']),
        createdAtMs: _intOf(json['createdAtMs']),
        seconds: _intOf(json['seconds']),
        kind: (json['kind'] ?? 'remind_after').toString(),
      );
}

/// 一次主动关怀候选/决定（CareEpisode 的持久记录）。
class CareEpisodeRecord {
  CareEpisodeRecord({
    required this.decisionId,
    required this.occurrenceId,
    required this.planVersion,
    required this.sourceDevice,
    required this.coveredIntervals,
    required this.relation,
    required this.reason,
    required this.expiresAtMs,
    required this.createdAtMs,
    this.state = CareDecisionState.prepared,
    this.responseRef,
    this.shownAtMs,
    this.presentationRef,
    this.deviceId,
    this.topicKey,
    this.activityLabel,
    this.summary,
    this.episodeStartMs,
    this.lastEvidenceAtMs,
    this.stateReason,
  });

  final String decisionId;
  final String occurrenceId;
  final int planVersion;
  final String sourceDevice;
  final List<CareInterval> coveredIntervals;
  final CareRelation relation;
  final String reason;
  final int expiresAtMs;
  final int createdAtMs;
  CareDecisionState state;
  String? responseRef;
  int? shownAtMs;
  String? presentationRef;
  String? deviceId;
  String? topicKey;
  String? activityLabel;
  String? summary;
  int? episodeStartMs;
  int? lastEvidenceAtMs;
  String? stateReason;

  Map<String, Object?> toJson() => <String, Object?>{
    'decisionId': decisionId,
    'occurrenceId': occurrenceId,
    'planVersion': planVersion,
    'sourceDevice': sourceDevice,
    'coveredIntervals': <Object?>[
      for (final CareInterval i in coveredIntervals) i.toJson(),
    ],
    'relation': relation.wire,
    'reason': reason,
    'expiresAtMs': expiresAtMs,
    'createdAtMs': createdAtMs,
    'state': state.wire,
    'responseRef': responseRef,
    'shownAtMs': shownAtMs,
    'presentationRef': presentationRef,
    'deviceId': deviceId,
    'topicKey': topicKey,
    'activityLabel': activityLabel,
    'summary': summary,
    'episodeStartMs': episodeStartMs,
    'lastEvidenceAtMs': lastEvidenceAtMs,
    'stateReason': stateReason,
  };

  static CareEpisodeRecord fromJson(
    Map<String, Object?> json,
  ) => CareEpisodeRecord(
    decisionId: (json['decisionId'] ?? '').toString(),
    occurrenceId: (json['occurrenceId'] ?? '').toString(),
    planVersion: _intOf(json['planVersion'], fallback: 1),
    sourceDevice: (json['sourceDevice'] ?? '').toString(),
    coveredIntervals: <CareInterval>[
      for (final Object? raw
          in (json['coveredIntervals'] as List<Object?>? ?? const <Object?>[]))
        if (raw is Map) CareInterval.fromJson(Map<String, Object?>.from(raw)),
    ],
    relation: CareRelation.parse(json['relation']),
    reason: (json['reason'] ?? '').toString(),
    expiresAtMs: _intOf(json['expiresAtMs']),
    createdAtMs: _intOf(json['createdAtMs']),
    state: CareDecisionState.parse(json['state']),
    responseRef: _strOrNull(json['responseRef']),
    shownAtMs: _intOrNull(json['shownAtMs']),
    presentationRef: _strOrNull(json['presentationRef']),
    deviceId: _strOrNull(json['deviceId']),
    topicKey: _strOrNull(json['topicKey']),
    activityLabel: _strOrNull(json['activityLabel']),
    summary: _strOrNull(json['summary']),
    episodeStartMs: _intOrNull(json['episodeStartMs']),
    lastEvidenceAtMs: _intOrNull(json['lastEvidenceAtMs']),
    stateReason: _strOrNull(json['stateReason']),
  );
}

/// 交给 `observeCare` 的证据包：当前连续偏离的覆盖区间与截止时间依据。
class CareObservation {
  const CareObservation({
    required this.coveredIntervals,
    required this.relation,
    required this.reason,
    required this.lastEvidenceAt,
    required this.episodeStart,
    required this.continuousSeconds,
    this.topicKey,
    this.activityLabel,
    this.summary,
  });

  final List<CareInterval> coveredIntervals;
  final CareRelation relation;
  final String reason;
  final DateTime lastEvidenceAt;
  final DateTime episodeStart;
  final int continuousSeconds;
  final String? topicKey;
  final String? activityLabel;
  final String? summary;
}

/// `applyCareResponse` 的回应命令。
class CareResponse {
  const CareResponse({
    required this.kind,
    this.restSeconds,
    this.remindAfterSeconds,
    this.actionId,
    this.resourceTopicKey,
  });

  final CareResponseKind kind;
  final int? restSeconds;
  final int? remindAfterSeconds;
  final String? actionId;
  final String? resourceTopicKey;
}

class CareObserveResult {
  const CareObserveResult({required this.status, this.reason, this.episode});

  final CareObserveStatus status;
  final String? reason;
  final CareEpisodeRecord? episode;

  bool get prepared => status == CareObserveStatus.prepare;
}

class CareAckResult {
  const CareAckResult({
    required this.status,
    this.episode,
    this.counted = false,
  });

  final CareAckStatus status;
  final CareEpisodeRecord? episode;
  final bool counted;
}

class CareResponseOutcome {
  const CareResponseOutcome({
    required this.status,
    this.reason,
    this.episode,
    this.alarm,
    this.alarmCreated = false,
    this.correctedGoalKey,
    this.correctedTopicKey,
  });

  final CareResponseStatus status;
  final String? reason;
  final CareEpisodeRecord? episode;
  final CareScheduledAlarm? alarm;
  final bool alarmCreated;
  final String? correctedGoalKey;
  final String? correctedTopicKey;

  bool get superseded => status == CareResponseStatus.superseded;
  bool get applied => status == CareResponseStatus.outcome;
}

/// 一次结算得到的连续偏离评估（只描述事实，不含是否该开口的最终结论）。
class CareEvaluation {
  const CareEvaluation({
    required this.occurrenceId,
    required this.planVersion,
    required this.active,
    required this.coveredMs,
    required this.coveredIntervals,
    this.episodeStartMs,
    this.lastEvidenceAtMs,
    this.topicKey,
    this.activityLabel,
    this.summary,
    required this.thresholdReached,
    this.suggestedDecisionId,
    this.suggestedExpiresAtMs,
  });

  final String occurrenceId;
  final int planVersion;
  final bool active;
  final int coveredMs;
  final List<CareInterval> coveredIntervals;
  final int? episodeStartMs;
  final int? lastEvidenceAtMs;
  final String? topicKey;
  final String? activityLabel;
  final String? summary;
  final bool thresholdReached;
  final String? suggestedDecisionId;
  final int? suggestedExpiresAtMs;

  CareObservation? toObservation({String? reason}) {
    if (lastEvidenceAtMs == null || episodeStartMs == null) return null;
    return CareObservation(
      coveredIntervals: coveredIntervals,
      relation: CareRelation.unrelated,
      reason: reason ?? 'sustained-deviation',
      lastEvidenceAt: DateTime.fromMillisecondsSinceEpoch(lastEvidenceAtMs!),
      episodeStart: DateTime.fromMillisecondsSinceEpoch(episodeStartMs!),
      continuousSeconds: (coveredMs / 1000).floor(),
      topicKey: topicKey,
      activityLabel: activityLabel,
      summary: summary,
    );
  }
}

/// 一次结算的结果（评估 + 是否新生成候选）。
class CareSettlement {
  const CareSettlement({
    required this.evaluation,
    this.observe,
    this.newlyPrepared = false,
  });

  final CareEvaluation evaluation;
  final CareObserveResult? observe;
  final bool newlyPrepared;
}

/// 一条按计划范围生效的更正记录（只针对当前资源与当前任务）。
class CareCorrectionRecord {
  const CareCorrectionRecord({
    required this.goalKey,
    required this.topicKey,
    required this.correctedAtMs,
    required this.decisionId,
  });

  final String goalKey;
  final String topicKey;
  final int correctedAtMs;
  final String decisionId;

  Map<String, Object?> toJson() => <String, Object?>{
    'goalKey': goalKey,
    'topicKey': topicKey,
    'correctedAtMs': correctedAtMs,
    'decisionId': decisionId,
  };

  static CareCorrectionRecord fromJson(
    String goalKey,
    Map<String, Object?> json,
  ) => CareCorrectionRecord(
    goalKey: goalKey,
    topicKey: (json['topicKey'] ?? '').toString(),
    correctedAtMs: _intOf(json['correctedAtMs']),
    decisionId: (json['decisionId'] ?? '').toString(),
  );
}

int _intOf(Object? value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}

int? _intOrNull(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

String? _strOrNull(Object? value) {
  if (value == null) return null;
  final String s = value.toString();
  return s.isEmpty ? null : s;
}
