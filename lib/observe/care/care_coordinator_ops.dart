part of 'care_coordinator.dart';

/// 计划窗生命周期与证据入账（与主库共享私有状态）。
extension CarePlanActivityOps on CareCoordinator {
  /// 同步一个计划窗：首次登记建状态；窗口或版本变化即作废旧候选并重新计时。
  CarePlanState syncWindow(CareWindowSpec spec, {DateTime? now}) {
    final int nowMs = _ms(now);
    final String fingerprint = windowFingerprintOf(
      spec.start.millisecondsSinceEpoch,
      spec.end.millisecondsSinceEpoch,
    );
    CarePlanState plan =
        _planOf(spec.occurrenceId) ??
        CarePlanState(
          occurrenceId: spec.occurrenceId,
          planVersion: spec.planVersion ?? 1,
          sourceDevice: spec.sourceDevice ?? _sourceDevice,
        );
    bool dirty = false;
    if (plan.windowFingerprint == null) {
      plan.planVersion = spec.planVersion ?? plan.planVersion;
      plan.windowStartMs = spec.start.millisecondsSinceEpoch;
      plan.windowEndMs = spec.end.millisecondsSinceEpoch;
      plan.windowFingerprint = fingerprint;
      dirty = true;
    } else if (plan.windowFingerprint != fingerprint ||
        (spec.planVersion != null && spec.planVersion != plan.planVersion)) {
      final int nextVersion =
          spec.planVersion != null && spec.planVersion! > plan.planVersion
          ? spec.planVersion!
          : plan.planVersion + 1;
      plan.planVersion = nextVersion;
      plan.windowStartMs = spec.start.millisecondsSinceEpoch;
      plan.windowEndMs = spec.end.millisecondsSinceEpoch;
      plan.windowFingerprint = fingerprint;
      plan.floorMs = nowMs;
      _ledgerFor(plan.occurrenceId).clear();
      _withdrawPending(
        plan,
        'window-changed',
        nowMs,
        state: CareDecisionState.superseded,
      );
      dirty = true;
    }
    if (spec.planLabel != null) {
      plan.planLabel = spec.planLabel;
      dirty = true;
    }
    final String? goal = spec.goalKey ?? spec.planLabel;
    if (goal != null && goal.trim().isNotEmpty && plan.goalKey != goal.trim()) {
      plan.goalKey = goal.trim();
      dirty = true;
    }
    if (spec.sourceDevice != null && plan.sourceDevice != spec.sourceDevice) {
      plan.sourceDevice = spec.sourceDevice;
      dirty = true;
    }
    if (spec.isPaused && !plan.paused) {
      plan.paused = true;
      plan.pauseReason = 'task-paused';
      plan.floorMs = nowMs;
      _ledgerFor(plan.occurrenceId).clear();
      _withdrawPending(plan, 'paused', nowMs);
      dirty = true;
    } else if (!spec.isPaused && plan.paused) {
      plan.paused = false;
      plan.pauseReason = null;
      dirty = true;
    }
    if (dirty) _savePlan(plan);
    return plan;
  }

  /// 电脑改期：递增计划版本、替换时间窗、旧候选立即作废。
  CarePlanState movePlan({
    required String occurrenceId,
    required int newPlanVersion,
    required DateTime newStart,
    required DateTime newEnd,
    DateTime? now,
  }) {
    final int nowMs = _ms(now);
    CarePlanState plan =
        _planOf(occurrenceId) ??
        CarePlanState(
          occurrenceId: occurrenceId,
          planVersion: newPlanVersion > 0 ? newPlanVersion : 1,
          sourceDevice: _sourceDevice,
        );
    plan.planVersion = newPlanVersion > plan.planVersion
        ? newPlanVersion
        : plan.planVersion + 1;
    plan.windowStartMs = newStart.millisecondsSinceEpoch;
    plan.windowEndMs = newEnd.millisecondsSinceEpoch;
    plan.windowFingerprint = windowFingerprintOf(
      plan.windowStartMs!,
      plan.windowEndMs!,
    );
    plan.floorMs = nowMs;
    _ledgerFor(occurrenceId).clear();
    _withdrawPending(
      plan,
      'plan-moved',
      nowMs,
      state: CareDecisionState.superseded,
    );
    _savePlan(plan);
    return plan;
  }

  /// 暂停某个计划实例：显式暂停或休息到 [until]（不产生任何系统闹钟）。
  void pausePlan(
    String occurrenceId, {
    DateTime? until,
    bool explicitPause = false,
    DateTime? now,
    String reason = 'rest',
  }) {
    final int nowMs = _ms(now);
    CarePlanState plan =
        _planOf(occurrenceId) ??
        CarePlanState(
          occurrenceId: occurrenceId,
          planVersion: 1,
          sourceDevice: _sourceDevice,
        );
    if (explicitPause) {
      plan.paused = true;
      plan.pausedUntilMs = until?.millisecondsSinceEpoch;
      plan.pauseReason = reason;
    } else if (until != null && until.millisecondsSinceEpoch > nowMs) {
      plan.pausedUntilMs = until.millisecondsSinceEpoch;
      plan.pauseReason = reason;
    } else {
      plan.pausedUntilMs = null;
      plan.pauseReason = null;
    }
    plan.floorMs =
        until != null && until.millisecondsSinceEpoch > nowMs && !explicitPause
        ? until.millisecondsSinceEpoch
        : nowMs;
    _ledgerFor(occurrenceId).clear();
    _withdrawPending(plan, 'paused', nowMs);
    _savePlan(plan);
  }

  void resumePlan(String occurrenceId, {DateTime? now}) {
    final CarePlanState? plan = _planOf(occurrenceId);
    if (plan == null) return;
    plan.paused = false;
    plan.pausedUntilMs = null;
    plan.pauseReason = null;
    _savePlan(plan);
  }

  /// 进程重启后断开连续段：不把未知间隔补成偏离，也不重置冷却与次数。
  void markRestart({DateTime? now}) {
    final int nowMs = _ms(now);
    for (final CarePlanState plan in _allPlans()) {
      _ledgerFor(plan.occurrenceId).clear();
      _withdrawPending(
        plan,
        'restarted',
        nowMs,
        state: CareDecisionState.superseded,
      );
      plan.floorMs = nowMs;
      _savePlan(plan);
    }
  }

  /// 记录一条识别事实。同一时刻会按所有已登记计划分别判断相关性：
  /// 只要有一个在有效时段内且未暂停的计划能解释该活动，就不算其它计划的偏离。
  bool recordActivity(CareActivitySample sample, {DateTime? now}) {
    if (!observationEnabled) return false;
    final int nowMs = _ms(now);
    final int sampleStartMs = sample.startAt.millisecondsSinceEpoch;
    final int sampleEndMs = sample.endAt.millisecondsSinceEpoch;
    if (sampleEndMs <= sampleStartMs) return false;
    final List<CarePlanState> plans = _allPlans();
    if (plans.isEmpty) return false;
    bool any = false;
    for (final CarePlanState plan in plans) {
      final int? windowStart = plan.windowStartMs;
      final int? windowEnd = plan.windowEndMs;
      if (windowStart == null || windowEnd == null) continue;
      if (sampleEndMs <= windowStart || sampleStartMs >= windowEnd) continue;
      if (plan.isPausedAt(nowMs)) continue;
      final int floorMs = plan.floorMs ?? 0;
      final int startMs = sampleStartMs < windowStart
          ? windowStart
          : (sampleStartMs < floorMs ? floorMs : sampleStartMs);
      final int endMs = sampleEndMs > windowEnd ? windowEnd : sampleEndMs;
      if (endMs <= startMs) continue;
      CareRelation relation = _resolveRelation(plan, sample);
      if (relation == CareRelation.unrelated) {
        relation = _explainedByAnotherPlan(
          plans,
          plan,
          sample,
          nowMs,
          fallback: relation,
        );
      }
      if (relation == CareRelation.unrelated &&
          correctionFor(goalKeyOf(plan), sample.topicKey) != null) {
        relation = CareRelation.related;
      }
      final bool added = _ledgerFor(plan.occurrenceId).add(
        CareEvidenceEntry(
          evidenceId: '${plan.occurrenceId}|${sample.evidenceId}',
          startMs: startMs,
          endMs: endMs,
          relation: relation,
          topicKey: sample.topicKey,
          activityLabel: sample.activityLabel,
          summary: sample.summary,
        ),
      );
      any = any || added;
    }
    return any;
  }

  CareRelation _resolveRelation(CarePlanState plan, CareActivitySample sample) {
    if (correctionFor(goalKeyOf(plan), sample.topicKey) != null) {
      return CareRelation.related;
    }
    return _resolver(plan, sample);
  }

  CareRelation _explainedByAnotherPlan(
    List<CarePlanState> plans,
    CarePlanState plan,
    CareActivitySample sample,
    int nowMs, {
    required CareRelation fallback,
  }) {
    final int sampleStartMs = sample.startAt.millisecondsSinceEpoch;
    final int sampleEndMs = sample.endAt.millisecondsSinceEpoch;
    for (final CarePlanState other in plans) {
      if (other.occurrenceId == plan.occurrenceId) continue;
      final int? start = other.windowStartMs;
      final int? end = other.windowEndMs;
      if (start == null || end == null) continue;
      if (sampleEndMs <= start || sampleStartMs >= end) continue;
      if (other.isPausedAt(nowMs)) continue;
      if (_resolver(other, sample) == CareRelation.related) {
        return CareRelation.related;
      }
    }
    return fallback;
  }
}
