/// 主动关怀协调器：CareEpisode 的状态机与三个原子操作。
///
/// 职责边界：
/// - 程序用注入时钟计算连续偏离时长、冷却、过期与提醒时刻；
/// - 是否开口只看识别事实与程序状态，不按应用名或中文文案硬匹配；
/// - 冷却、暂停、已展示次数、更正范围、提醒与候选决定全部落持久存储，
///   重启后不重置冷却，不把未知间隔补成偏离；
/// - 手机是唯一主动呈现人：只有 `ackCarePresentation` 返回 `displayed`
///   才开始冷却、累计打扰次数并记一条对话历史。
///
/// 计划窗操作、证据台账与回应处理分布在同库的 part 文件里（同一库内
/// 共享私有状态，外部只 import 本文件即可）。
library;

// ignore_for_file: prefer_initializing_formals

import 'care_episode_store.dart';
import 'care_interval_ledger.dart';
import 'care_models.dart';
import 'care_policy.dart';

part 'care_coordinator_ops.dart';
part 'care_coordinator_response.dart';

class CareCoordinator {
  CareCoordinator({
    required CareEpisodeStore store,
    required DateTime Function() clock,
    CareConfig config = const CareConfig(),
    CareRelevanceResolver? relevanceResolver,
    String sourceDevice = 'android-main',
  }) : _store = store,
       _clock = clock,
       _config = config,
       _resolver = relevanceResolver ?? defaultCareRelevanceResolver,
       _sourceDevice = sourceDevice;

  factory CareCoordinator.inMemory({
    DateTime Function()? clock,
    CareConfig config = const CareConfig(),
    CareRelevanceResolver? relevanceResolver,
    String sourceDevice = 'android-main',
  }) => CareCoordinator(
    store: InMemoryCareEpisodeStore(),
    clock: clock ?? DateTime.now,
    config: config,
    relevanceResolver: relevanceResolver,
    sourceDevice: sourceDevice,
  );

  final CareEpisodeStore _store;
  final DateTime Function() _clock;
  CareConfig _config;
  final CareRelevanceResolver _resolver;
  final String _sourceDevice;
  final Map<String, CareIntervalLedger> _ledgers =
      <String, CareIntervalLedger>{};

  static const String _globalKey = 'global:state';

  CareConfig get config => _config;

  void updateConfig(CareConfig next) {
    _config = next;
  }

  int _ms(DateTime? at) => (at ?? _clock()).millisecondsSinceEpoch;

  /// 当前注入时钟刻度（与运行时共用同一时钟）。
  DateTime now() => _clock();

  // ---------------------------------------------------------------------------
  // 全局状态
  // ---------------------------------------------------------------------------

  Map<String, Object?> _global() =>
      _store.readJson(_globalKey) ?? const <String, Object?>{};

  bool get observationEnabled => _global()['observationEnabled'] != false;

  int? get quietUntilMs {
    final Object? raw = _global()['quietUntilMs'];
    return raw is int ? raw : null;
  }

  bool isQuietAt(int nowMs) {
    final int? until = quietUntilMs;
    return until != null && nowMs < until;
  }

  void setQuietUntil(DateTime until) {
    final Map<String, Object?> state = Map<String, Object?>.from(_global());
    state['observationEnabled'] = state['observationEnabled'] != false;
    state['quietUntilMs'] = until.millisecondsSinceEpoch;
    _store.writeJson(_globalKey, state);
  }

  void clearQuiet() {
    final Map<String, Object?> state = Map<String, Object?>.from(_global());
    state['observationEnabled'] = state['observationEnabled'] != false;
    state['quietUntilMs'] = null;
    _store.writeJson(_globalKey, state);
  }

  void revokeObservation({DateTime? now}) {
    final int nowMs = _ms(now);
    final Map<String, Object?> state = Map<String, Object?>.from(_global());
    state['observationEnabled'] = false;
    state['revokedAtMs'] = nowMs;
    _store.writeJson(_globalKey, state);
    for (final CarePlanState plan in _allPlans()) {
      _ledgerFor(plan.occurrenceId).clear();
      _withdrawPending(plan, 'observation-revoked', nowMs);
      plan.floorMs = nowMs;
      _savePlan(plan);
    }
  }

  void restoreObservation() {
    final Map<String, Object?> state = Map<String, Object?>.from(_global());
    state['observationEnabled'] = true;
    state['revokedAtMs'] = null;
    _store.writeJson(_globalKey, state);
  }

  // ---------------------------------------------------------------------------
  // 查询
  // ---------------------------------------------------------------------------

  CarePlanState? planState(String occurrenceId) => _planOf(occurrenceId);

  CareEpisodeRecord? decision(String decisionId) => _decisionOf(decisionId);

  /// 关闭一条尚未展示给用户的候选（沉默、被顶替或延后丢弃），不计打扰次数。
  void closeUnpresentedDecision(
    String decisionId, {
    String reason = 'not-shown',
    DateTime? now,
  }) {
    final CareEpisodeRecord? record = _decisionOf(decisionId);
    if (record == null || record.state != CareDecisionState.prepared) return;
    _closeDecision(
      record,
      CareDecisionState.withdrawn,
      reason,
      _ms(now),
    );
  }

  List<CareEpisodeRecord> decisionsFor(String occurrenceId) {
    final List<CareEpisodeRecord> out = <CareEpisodeRecord>[];
    for (final Map<String, Object?> row in _store.readByPrefix('decision:')) {
      final CareEpisodeRecord record = CareEpisodeRecord.fromJson(row);
      if (record.occurrenceId == occurrenceId) out.add(record);
    }
    out.sort((CareEpisodeRecord a, CareEpisodeRecord b) {
      final int byTime = a.createdAtMs.compareTo(b.createdAtMs);
      return byTime != 0 ? byTime : a.decisionId.compareTo(b.decisionId);
    });
    return out;
  }

  int historyCountFor(String decisionId) =>
      _store.readJson('history:$decisionId') == null ? 0 : 1;

  List<CareScheduledAlarm> alarmsFor(String occurrenceId) =>
      List<CareScheduledAlarm>.unmodifiable(
        _planOf(occurrenceId)?.alarms ?? const <CareScheduledAlarm>[],
      );

  CareCorrectionRecord? correctionFor(String goalKey, String? topicKey) {
    final Map<String, Object?>? raw = _store.readJson('correction:$goalKey');
    if (raw == null) return null;
    final Object? topics = raw['topics'];
    if (topics is! Map) return null;
    final Object? item = topics[topicKeyOf(topicKey)];
    if (item is! Map) return null;
    return CareCorrectionRecord.fromJson(
      goalKey,
      Map<String, Object?>.from(item),
    );
  }

  // ---------------------------------------------------------------------------
  // 评估与结算
  // ---------------------------------------------------------------------------

  CareEvaluation evaluate(String occurrenceId, {DateTime? now}) {
    final int nowMs = _ms(now);
    final CarePlanState? plan = _planOf(occurrenceId);
    if (plan == null) return _inactive(occurrenceId, 0);
    final int version = plan.planVersion;
    if (!observationEnabled ||
        plan.windowStartMs == null ||
        plan.windowEndMs == null ||
        !plan.coversAt(nowMs) ||
        plan.isPausedAt(nowMs)) {
      return _inactive(occurrenceId, version);
    }
    final CareStreak? streak = _ledgerFor(occurrenceId).trailingStreak(
      asOfMs: nowMs,
      windowStartMs: plan.windowStartMs!,
      windowEndMs: plan.windowEndMs!,
      maxGapMs: _config.maxGapMs,
    );
    if (streak == null) return _inactive(occurrenceId, version);
    final bool thresholdReached = streak.coveredMs >= _config.thresholdMs;
    final int expiresAtMs = computeCandidateExpiresAtMs(
      lastEvidenceAtMs: streak.endMs,
      windowEndMs: plan.windowEndMs!,
      ttlMs: _config.candidateTtlMs,
    );
    return CareEvaluation(
      occurrenceId: occurrenceId,
      planVersion: version,
      active: true,
      coveredMs: streak.coveredMs,
      coveredIntervals: streak.intervals,
      episodeStartMs: streak.startMs,
      lastEvidenceAtMs: streak.endMs,
      topicKey: streak.topicKey,
      activityLabel: streak.activityLabel,
      summary: streak.summary,
      thresholdReached: thresholdReached,
      suggestedDecisionId: thresholdReached
          ? decisionIdFor(
              occurrenceId: occurrenceId,
              planVersion: version,
              episodeStartMs: streak.startMs,
              attempt: plan.promptCount + 1,
            )
          : null,
      suggestedExpiresAtMs: thresholdReached ? expiresAtMs : null,
    );
  }

  CareEvaluation _inactive(String occurrenceId, int version) => CareEvaluation(
    occurrenceId: occurrenceId,
    planVersion: version,
    active: false,
    coveredMs: 0,
    coveredIntervals: const <CareInterval>[],
    thresholdReached: false,
  );

  /// 一次结算：达到阈值时调用 `observeCare` 尝试生成候选。
  CareSettlement settle(String occurrenceId, {DateTime? now}) {
    final CareEvaluation eval = evaluate(occurrenceId, now: now);
    if (!eval.thresholdReached ||
        eval.suggestedDecisionId == null ||
        eval.suggestedExpiresAtMs == null) {
      return CareSettlement(evaluation: eval);
    }
    final String decisionId = eval.suggestedDecisionId!;
    final CarePlanState? plan = _planOf(occurrenceId);
    final bool alreadyPending =
        plan?.pendingDecisionId == decisionId &&
        _decisionOf(decisionId)?.state == CareDecisionState.prepared;
    final CareObservation? observation = eval.toObservation();
    if (observation == null) return CareSettlement(evaluation: eval);
    final CareObserveResult result = observeCare(
      occurrenceId: occurrenceId,
      planVersion: eval.planVersion,
      decisionId: decisionId,
      evidence: observation,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        eval.suggestedExpiresAtMs!,
      ),
      now: now,
    );
    return CareSettlement(
      evaluation: eval,
      observe: result,
      newlyPrepared: result.prepared && !alreadyPending,
    );
  }

  // ---------------------------------------------------------------------------
  // 原子操作一：observeCare
  // ---------------------------------------------------------------------------

  CareObserveResult observeCare({
    required String occurrenceId,
    required int planVersion,
    required String decisionId,
    required CareObservation evidence,
    required DateTime expiresAt,
    DateTime? now,
  }) {
    final int nowMs = _ms(now);
    final CarePlanState? plan = _planOf(occurrenceId);
    if (plan == null) return _suppress('unknown-plan');
    if (!observationEnabled) return _suppress('observation-revoked');
    if (plan.planVersion != planVersion) return _suppress('stale-plan-version');
    if (plan.windowStartMs == null ||
        plan.windowEndMs == null ||
        nowMs < plan.windowStartMs! ||
        nowMs >= plan.windowEndMs!) {
      return _suppress('outside-window');
    }
    if (plan.isPausedAt(nowMs)) return _suppress('paused');
    if (isQuietAt(nowMs)) return _suppress('quiet');
    if (correctionFor(goalKeyOf(plan), evidence.topicKey) != null) {
      return _suppress('corrected');
    }
    final CareEpisodeRecord? existing = _decisionOf(decisionId);
    if (existing != null) {
      if (existing.state == CareDecisionState.prepared) {
        return CareObserveResult(
          status: CareObserveStatus.prepare,
          episode: existing,
        );
      }
      return _suppress('decision-closed');
    }
    if (plan.promptCount >= _config.maxPromptsPerPlan) {
      return _suppress('prompt-limit');
    }
    final int episodeStartMs = evidence.episodeStart.millisecondsSinceEpoch;
    if (plan.spentEpisodeStartMs != null &&
        plan.spentEpisodeStartMs == episodeStartMs) {
      return _suppress('episode-spent');
    }
    if (plan.cooldownUntilMs != null && nowMs < plan.cooldownUntilMs!) {
      return _suppress('cooldown');
    }
    if (evidence.relation != CareRelation.unrelated) {
      return _suppress('not-unrelated');
    }
    int coveredMs = 0;
    for (final CareInterval interval in evidence.coveredIntervals) {
      coveredMs += interval.durationMs;
    }
    if (coveredMs < _config.thresholdMs) {
      return _suppress('below-threshold');
    }
    final int lastEvidenceMs = evidence.lastEvidenceAt.millisecondsSinceEpoch;
    final int computedExpiresMs = computeCandidateExpiresAtMs(
      lastEvidenceAtMs: lastEvidenceMs,
      windowEndMs: plan.windowEndMs!,
      ttlMs: _config.candidateTtlMs,
    );
    int expiresMs = expiresAt.millisecondsSinceEpoch;
    if (expiresMs > computedExpiresMs) expiresMs = computedExpiresMs;
    if (nowMs > expiresMs || nowMs > lastEvidenceMs + _config.candidateTtlMs) {
      return _suppress('evidence-stale');
    }
    final CareEpisodeRecord record = CareEpisodeRecord(
      decisionId: decisionId,
      occurrenceId: occurrenceId,
      planVersion: planVersion,
      sourceDevice: plan.sourceDevice ?? _sourceDevice,
      coveredIntervals: List<CareInterval>.unmodifiable(
        evidence.coveredIntervals,
      ),
      relation: evidence.relation,
      reason: evidence.reason,
      expiresAtMs: expiresMs,
      createdAtMs: nowMs,
      state: CareDecisionState.prepared,
      topicKey: evidence.topicKey,
      activityLabel: evidence.activityLabel,
      summary: evidence.summary,
      episodeStartMs: episodeStartMs,
      lastEvidenceAtMs: lastEvidenceMs,
    );
    _saveDecision(record);
    plan.pendingDecisionId = decisionId;
    plan.lastDecisionId = decisionId;
    plan.spentEpisodeStartMs = episodeStartMs;
    _savePlan(plan);
    return CareObserveResult(
      status: CareObserveStatus.prepare,
      episode: record,
    );
  }

  CareObserveResult _suppress(String reason) =>
      CareObserveResult(status: CareObserveStatus.suppress, reason: reason);

  // ---------------------------------------------------------------------------
  // 原子操作二：展示前复查与 ackCarePresentation
  // ---------------------------------------------------------------------------

  /// 手机展示前的复查：过期、计划版本变化、暂停、免打扰、已恢复或已纠正
  /// 时返回 false；候选随之作废，不展示也不计打扰。
  bool checkPresentation(String decisionId, {DateTime? now}) {
    final int nowMs = _ms(now);
    final CareEpisodeRecord? record = _decisionOf(decisionId);
    if (record == null) return false;
    if (record.state != CareDecisionState.prepared) return false;
    if (nowMs > record.expiresAtMs) {
      _closeDecision(record, CareDecisionState.expired, 'expired', nowMs);
      return false;
    }
    if (!observationEnabled) {
      _closeDecision(
        record,
        CareDecisionState.withdrawn,
        'observation-revoked',
        nowMs,
      );
      return false;
    }
    final CarePlanState? plan = _planOf(record.occurrenceId);
    if (plan == null) {
      _closeDecision(
        record,
        CareDecisionState.superseded,
        'unknown-plan',
        nowMs,
      );
      return false;
    }
    if (plan.planVersion != record.planVersion) {
      _closeDecision(
        record,
        CareDecisionState.superseded,
        'stale-plan-version',
        nowMs,
      );
      return false;
    }
    if (plan.isPausedAt(nowMs)) {
      _closeDecision(record, CareDecisionState.withdrawn, 'paused', nowMs);
      return false;
    }
    if (isQuietAt(nowMs)) return false;
    if (correctionFor(goalKeyOf(plan), record.topicKey) != null) {
      _closeDecision(record, CareDecisionState.withdrawn, 'corrected', nowMs);
      return false;
    }
    final CareStreak? streak = _streakAt(plan, nowMs);
    if (streak == null) {
      _closeDecision(
        record,
        CareDecisionState.superseded,
        'no-longer-deviating',
        nowMs,
      );
      return false;
    }
    if (record.episodeStartMs != null &&
        streak.startMs != record.episodeStartMs) {
      _closeDecision(
        record,
        CareDecisionState.superseded,
        'episode-changed',
        nowMs,
      );
      return false;
    }
    return true;
  }

  CareAckResult ackCarePresentation({
    required String decisionId,
    required String deviceId,
    required DateTime shownAt,
    required String presentationRef,
    DateTime? now,
  }) {
    final int nowMs = _ms(now);
    final int shownMs = shownAt.millisecondsSinceEpoch;
    final CareEpisodeRecord? record = _decisionOf(decisionId);
    if (record == null) {
      return const CareAckResult(status: CareAckStatus.expired);
    }
    if (record.state == CareDecisionState.displayed) {
      return CareAckResult(status: CareAckStatus.duplicate, episode: record);
    }
    if (record.state != CareDecisionState.prepared) {
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    if (shownMs > record.expiresAtMs) {
      _closeDecision(record, CareDecisionState.expired, 'expired', nowMs);
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    if (!observationEnabled) {
      _closeDecision(
        record,
        CareDecisionState.withdrawn,
        'observation-revoked',
        nowMs,
      );
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    final CarePlanState? plan = _planOf(record.occurrenceId);
    if (plan == null || plan.planVersion != record.planVersion) {
      _closeDecision(
        record,
        CareDecisionState.superseded,
        'stale-plan-version',
        nowMs,
      );
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    if (plan.isPausedAt(shownMs) || plan.isPausedAt(nowMs)) {
      _closeDecision(record, CareDecisionState.withdrawn, 'paused', nowMs);
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    if (isQuietAt(shownMs) || isQuietAt(nowMs)) {
      _closeDecision(record, CareDecisionState.expired, 'quiet', nowMs);
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    if (correctionFor(goalKeyOf(plan), record.topicKey) != null) {
      _closeDecision(record, CareDecisionState.withdrawn, 'corrected', nowMs);
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    final CareStreak? streak = _streakAt(plan, shownMs);
    if (streak == null) {
      _closeDecision(
        record,
        CareDecisionState.superseded,
        'no-longer-deviating',
        nowMs,
      );
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    if (record.episodeStartMs != null &&
        streak.startMs != record.episodeStartMs) {
      _closeDecision(
        record,
        CareDecisionState.superseded,
        'episode-changed',
        nowMs,
      );
      return CareAckResult(status: CareAckStatus.expired, episode: record);
    }
    record.state = CareDecisionState.displayed;
    record.shownAtMs = shownMs;
    record.deviceId = deviceId;
    record.presentationRef = presentationRef;
    _saveDecision(record);
    plan.promptCount += 1;
    plan.cooldownUntilMs = shownMs + _config.cooldownMs;
    plan.lastShownAtMs = shownMs;
    if (plan.pendingDecisionId == decisionId) plan.pendingDecisionId = null;
    _savePlan(plan);
    _recordHistory(record);
    return CareAckResult(
      status: CareAckStatus.displayed,
      episode: record,
      counted: true,
    );
  }

  CareStreak? _streakAt(CarePlanState plan, int asOfMs) {
    final int? start = plan.windowStartMs;
    final int? end = plan.windowEndMs;
    if (start == null || end == null) return null;
    return _ledgerFor(plan.occurrenceId).trailingStreak(
      asOfMs: asOfMs,
      windowStartMs: start,
      windowEndMs: end,
      maxGapMs: _config.maxGapMs,
    );
  }

  // ---------------------------------------------------------------------------
  // 内部读写
  // ---------------------------------------------------------------------------

  CareIntervalLedger _ledgerFor(String occurrenceId) =>
      _ledgers.putIfAbsent(occurrenceId, CareIntervalLedger.new);

  CarePlanState? _planOf(String occurrenceId) {
    final Map<String, Object?>? raw = _store.readJson('plan:$occurrenceId');
    if (raw == null) return null;
    return CarePlanState.fromJson(raw);
  }

  CareEpisodeRecord? _decisionOf(String decisionId) {
    final Map<String, Object?>? raw = _store.readJson('decision:$decisionId');
    if (raw == null) return null;
    return CareEpisodeRecord.fromJson(raw);
  }

  List<CarePlanState> _allPlans() => <CarePlanState>[
    for (final Map<String, Object?> row in _store.readByPrefix('plan:'))
      CarePlanState.fromJson(row),
  ];

  void _savePlan(CarePlanState plan) {
    _store.writeJson('plan:${plan.occurrenceId}', plan.toJson());
  }

  void _saveDecision(CareEpisodeRecord record) {
    _store.writeJson('decision:${record.decisionId}', record.toJson());
  }

  void _closeDecision(
    CareEpisodeRecord record,
    CareDecisionState state,
    String reason,
    int nowMs,
  ) {
    record.state = state;
    record.stateReason = reason;
    _saveDecision(record);
    final CarePlanState? plan = _planOf(record.occurrenceId);
    if (plan != null && plan.pendingDecisionId == record.decisionId) {
      plan.pendingDecisionId = null;
      _savePlan(plan);
    }
  }

  void _withdrawPending(
    CarePlanState plan,
    String reason,
    int nowMs, {
    String? except,
    CareDecisionState state = CareDecisionState.withdrawn,
  }) {
    for (final Map<String, Object?> row in _store.readByPrefix('decision:')) {
      final CareEpisodeRecord record = CareEpisodeRecord.fromJson(row);
      if (record.occurrenceId != plan.occurrenceId) continue;
      if (record.decisionId == except) continue;
      if (record.state != CareDecisionState.prepared) continue;
      record.state = state;
      record.stateReason = reason;
      _saveDecision(record);
    }
    if (plan.pendingDecisionId != null && plan.pendingDecisionId != except) {
      final CareEpisodeRecord? pending = _decisionOf(plan.pendingDecisionId!);
      if (pending == null || pending.state != CareDecisionState.prepared) {
        plan.pendingDecisionId = null;
      }
    }
  }

  void _recordCorrection(
    String goalKey,
    String topicKey,
    String decisionId,
    int nowMs,
  ) {
    final Map<String, Object?> existing =
        _store.readJson('correction:$goalKey') ?? <String, Object?>{};
    final Map<String, Object?> topics = <String, Object?>{
      if (existing['topics'] is Map)
        for (final MapEntry<Object?, Object?> entry
            in (existing['topics'] as Map).entries)
          if (entry.key != null) entry.key.toString(): entry.value,
    };
    topics[topicKey] = CareCorrectionRecord(
      goalKey: goalKey,
      topicKey: topicKey,
      correctedAtMs: nowMs,
      decisionId: decisionId,
    ).toJson();
    _store.writeJson('correction:$goalKey', <String, Object?>{
      'goalKey': goalKey,
      'topics': topics,
    });
  }

  void _recordHistory(CareEpisodeRecord record) {
    final String key = 'history:${record.decisionId}';
    if (_store.readJson(key) != null) return;
    _store.writeJson(key, <String, Object?>{
      'decisionId': record.decisionId,
      'occurrenceId': record.occurrenceId,
      'shownAtMs': record.shownAtMs,
      'createdAtMs': record.shownAtMs ?? record.createdAtMs,
      'activityLabel': record.activityLabel,
    });
  }

  /// 关闭底层存储（只应在拥有存储生命周期的一侧调用）。
  void close() => _store.close();
}
