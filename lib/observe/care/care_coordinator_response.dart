part of 'care_coordinator.dart';

/// 原子操作三：用户回应、休息/提醒与资源更正。
extension CareResponseOps on CareCoordinator {
  CareResponseOutcome applyCareResponse({
    required String decisionId,
    required CareResponse response,
    required int expectedPlanVersion,
    DateTime? now,
  }) {
    final int nowMs = _ms(now);
    final CareEpisodeRecord? record = _decisionOf(decisionId);
    if (record == null) return _superseded('unknown-decision');
    final CarePlanState? plan = _planOf(record.occurrenceId);
    if (plan == null) return _superseded('unknown-plan');
    if (record.planVersion != expectedPlanVersion ||
        plan.planVersion != expectedPlanVersion) {
      return _superseded('stale-plan-version');
    }
    if (record.state == CareDecisionState.superseded ||
        record.state == CareDecisionState.withdrawn) {
      return _superseded('decision-closed');
    }
    switch (response.kind) {
      case CareResponseKind.backToTask:
        record.responseRef = 'back_to_task';
        _saveDecision(record);
        _ledgerFor(plan.occurrenceId).clear();
        _withdrawPending(plan, 'back-to-task', nowMs, except: decisionId);
        plan.floorMs = nowMs;
        plan.spentEpisodeStartMs = null;
        _savePlan(plan);
        return CareResponseOutcome(
          status: CareResponseStatus.outcome,
          episode: record,
        );
      case CareResponseKind.restOnly:
        final int seconds = response.restSeconds ?? _config.defaultRestSeconds;
        record.responseRef = 'rest_only';
        _saveDecision(record);
        _startRest(plan, nowMs, seconds, 'rest', except: decisionId);
        return CareResponseOutcome(
          status: CareResponseStatus.outcome,
          episode: record,
        );
      case CareResponseKind.remindAfter:
        final int seconds =
            response.remindAfterSeconds ?? _config.defaultRemindAfterSeconds;
        record.responseRef = 'remind_after';
        _saveDecision(record);
        _startRest(plan, nowMs, seconds, 'remind_after', except: decisionId);
        return _scheduleAlarm(plan, record, response, seconds, nowMs);
      case CareResponseKind.thisResourceIsCourse:
        final String topic = topicKeyOf(
          response.resourceTopicKey ?? record.topicKey,
        );
        record.responseRef = 'this_resource_is_course';
        _saveDecision(record);
        final String goal = goalKeyOf(plan);
        _recordCorrection(goal, topic, decisionId, nowMs);
        _ledgerFor(plan.occurrenceId).clear();
        _withdrawPending(plan, 'corrected', nowMs, except: decisionId);
        plan.floorMs = nowMs;
        plan.spentEpisodeStartMs = null;
        _savePlan(plan);
        return CareResponseOutcome(
          status: CareResponseStatus.outcome,
          episode: record,
          correctedGoalKey: goal,
          correctedTopicKey: topic,
        );
      case CareResponseKind.dismissIgnore:
        record.responseRef = 'ignored';
        _saveDecision(record);
        _ledgerFor(plan.occurrenceId).clear();
        _withdrawPending(plan, 'ignored', nowMs, except: decisionId);
        plan.floorMs = nowMs;
        _savePlan(plan);
        return CareResponseOutcome(
          status: CareResponseStatus.outcome,
          episode: record,
        );
    }
  }

  /// 运行时按计划实例发起回应（气泡按钮未必携带决定编号时的入口）。
  CareResponseOutcome applyResponseForOccurrence({
    required String occurrenceId,
    required CareResponse response,
    DateTime? now,
  }) {
    final int nowMs = _ms(now);
    final CarePlanState? plan = _planOf(occurrenceId);
    if (plan == null) return _superseded('unknown-plan');
    final String? lastId = plan.pendingDecisionId ?? plan.lastDecisionId;
    if (lastId != null) {
      final CareEpisodeRecord? record = _decisionOf(lastId);
      if (record != null &&
          (record.state == CareDecisionState.prepared ||
              record.state == CareDecisionState.displayed)) {
        return applyCareResponse(
          decisionId: lastId,
          response: response,
          expectedPlanVersion: plan.planVersion,
          now: now,
        );
      }
    }
    switch (response.kind) {
      case CareResponseKind.backToTask:
        _ledgerFor(occurrenceId).clear();
        _withdrawPending(plan, 'back-to-task', nowMs);
        plan.floorMs = nowMs;
        plan.spentEpisodeStartMs = null;
        _savePlan(plan);
        return const CareResponseOutcome(status: CareResponseStatus.outcome);
      case CareResponseKind.restOnly:
        final int seconds = response.restSeconds ?? _config.defaultRestSeconds;
        _startRest(plan, nowMs, seconds, 'rest');
        return const CareResponseOutcome(status: CareResponseStatus.outcome);
      case CareResponseKind.remindAfter:
        final int seconds =
            response.remindAfterSeconds ?? _config.defaultRemindAfterSeconds;
        _startRest(plan, nowMs, seconds, 'remind_after');
        return _scheduleAlarm(plan, null, response, seconds, nowMs);
      case CareResponseKind.thisResourceIsCourse:
        final String topic = topicKeyOf(response.resourceTopicKey);
        final String goal = goalKeyOf(plan);
        _recordCorrection(goal, topic, '', nowMs);
        _ledgerFor(occurrenceId).clear();
        _withdrawPending(plan, 'corrected', nowMs);
        plan.floorMs = nowMs;
        plan.spentEpisodeStartMs = null;
        _savePlan(plan);
        return CareResponseOutcome(
          status: CareResponseStatus.outcome,
          correctedGoalKey: goal,
          correctedTopicKey: topic,
        );
      case CareResponseKind.dismissIgnore:
        _ledgerFor(occurrenceId).clear();
        _withdrawPending(plan, 'ignored', nowMs);
        plan.floorMs = nowMs;
        _savePlan(plan);
        return const CareResponseOutcome(status: CareResponseStatus.outcome);
    }
  }

  CareResponseOutcome _scheduleAlarm(
    CarePlanState plan,
    CareEpisodeRecord? record,
    CareResponse response,
    int seconds,
    int nowMs,
  ) {
    final String actionId =
        response.actionId ??
        (record != null
            ? 'remind_after:${record.decisionId}'
            : 'remind_after:${plan.occurrenceId}');
    for (final CareScheduledAlarm existing in plan.alarms) {
      if (existing.actionId == actionId) {
        return CareResponseOutcome(
          status: CareResponseStatus.outcome,
          episode: record,
          alarm: existing,
          alarmCreated: false,
        );
      }
    }
    final CareScheduledAlarm alarm = CareScheduledAlarm(
      alarmId: 'alarm-${plan.occurrenceId}-${plan.alarms.length + 1}',
      actionId: actionId,
      occurrenceId: plan.occurrenceId,
      decisionId: record?.decisionId ?? '',
      triggerAtMs: nowMs + seconds * 1000,
      createdAtMs: nowMs,
      seconds: seconds,
    );
    plan.alarms.add(alarm);
    _savePlan(plan);
    return CareResponseOutcome(
      status: CareResponseStatus.outcome,
      episode: record,
      alarm: alarm,
      alarmCreated: true,
    );
  }

  void _startRest(
    CarePlanState plan,
    int nowMs,
    int seconds,
    String reason, {
    String? except,
  }) {
    final int untilMs = nowMs + seconds * 1000;
    plan.pausedUntilMs = untilMs;
    plan.pauseReason = reason;
    plan.floorMs = untilMs;
    _ledgerFor(plan.occurrenceId).clear();
    _withdrawPending(plan, 'rest', nowMs, except: except);
    _savePlan(plan);
  }

  CareResponseOutcome _superseded(String reason) => CareResponseOutcome(
    status: CareResponseStatus.superseded,
    reason: reason,
  );
}
