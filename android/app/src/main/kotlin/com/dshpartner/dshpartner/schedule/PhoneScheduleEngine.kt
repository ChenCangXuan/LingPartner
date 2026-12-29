package com.dshpartner.dshpartner.schedule

import java.time.ZoneId

internal class PhoneScheduleEngine(
    private val store: PhoneScheduleStore,
    private val clock: PhoneScheduleClock,
    private val alarmPort: PhoneScheduleAlarmPort,
    private val notificationPort: PhoneScheduleNotificationPort,
    private val newToken: () -> String,
) {
    private val lock = Any()

    fun list(): PhoneScheduleResult<List<PhoneScheduleRow>> = synchronized(lock) {
        when (val outcome = reconcileLocked(keepImminent = true)) {
            is ArmOutcome.Failed -> PhoneScheduleResult.Failure(outcome.error)
            is ArmOutcome.Ready -> {
                val schedules = outcome.state.schedules
                val blocked = when {
                    schedules.none { it.enabled } -> null
                    outcome.state.pendingAlarm == null -> PhoneScheduleError.ALARMS
                    notificationPort.readiness() != NotificationReadiness.READY ->
                        PhoneScheduleError.NOTIFICATIONS
                    else -> null
                }
                PhoneScheduleResult.Success(schedules.map {
                    if (it.enabled && blocked != null) it.toRow().copy(blockedBy = blocked.wire)
                    else it.toRow()
                })
            }
        }
    }

    fun reconcile(
        reason: ReconcileReason,
    ): PhoneScheduleResult<Unit> = synchronized(lock) {
        when (val outcome = reconcileLocked(keepImminent = reason == ReconcileReason.APP_START)) {
            is ArmOutcome.Failed -> PhoneScheduleResult.Failure(outcome.error)
            is ArmOutcome.Ready -> PhoneScheduleResult.Success(Unit)
        }
    }

    fun save(raw: Map<*, *>?): PhoneScheduleResult<PhoneScheduleRow> = synchronized(lock) {
        val request = PhoneScheduleRequestParser.parseSave(raw)
            ?: return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.INVALID)
        val before = loadState()
            ?: return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.UNAVAILABLE)

        val existingIndex: Int
        val previous: StoredSchedule?
        val allocatedId: String
        val nextRevision: Int
        val nextSequence: Long

        if (request.id.isEmpty()) {
            if (request.revision != 0) {
                return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.INVALID)
            }
            if (before.nextSequence == Long.MAX_VALUE) {
                return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.UNAVAILABLE)
            }
            existingIndex = -1
            previous = null
            allocatedId = PhoneScheduleIds.allocate(before.nextSequence)
            nextRevision = 1
            nextSequence = before.nextSequence + 1L
        } else {
            existingIndex = before.schedules.indexOfFirst { it.id == request.id }
            if (existingIndex < 0) {
                return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.CONFLICT)
            }
            previous = before.schedules[existingIndex]
            if (previous.revision != request.revision) {
                return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.CONFLICT)
            }
            if (previous.revision == Int.MAX_VALUE) {
                return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.CONFLICT)
            }
            allocatedId = previous.id
            nextRevision = previous.revision + 1
            nextSequence = before.nextSequence
        }

        if (request.enabled) {
            when (notificationPort.readiness()) {
                NotificationReadiness.READY -> Unit
                NotificationReadiness.NOTIFICATIONS ->
                    return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.NOTIFICATIONS)
                NotificationReadiness.UNAVAILABLE ->
                    return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.UNAVAILABLE)
            }
            when (alarmPort.readiness()) {
                AlarmReadiness.READY -> Unit
                AlarmReadiness.ALARMS ->
                    return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.ALARMS)
                AlarmReadiness.UNAVAILABLE ->
                    return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.UNAVAILABLE)
            }
        }

        val saved = StoredSchedule(
            id = allocatedId,
            revision = nextRevision,
            title = request.title,
            message = request.message,
            minuteOfDay = request.minuteOfDay,
            weekdays = request.weekdays,
            enabled = request.enabled,
            nextMillis = null,
            lastOutcome = previous?.lastOutcome,
        )
        val updatedSchedules = if (existingIndex < 0) {
            before.schedules + saved
        } else {
            before.schedules.mapIndexed { index, row ->
                if (index == existingIndex) saved else row
            }
        }
        val draft = before.copy(
            schedules = updatedSchedules,
            nextSequence = nextSequence,
        )
        val now = clock.nowMillis()
        val outcome = recomputeAndArm(
            base = draft,
            nowMillis = now,
            zoneId = clock.zoneId(),
            strict = request.enabled,
            reusable = null,
            forcePersist = true,
        )
        if (outcome is ArmOutcome.Failed) {
            if (request.enabled) {
                val restored = store.write(before)
                if (!restored) {
                    return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.UNAVAILABLE)
                }
                val previousPending = before.pendingAlarm
                if (previousPending != null && alarmPort.readiness() == AlarmReadiness.READY) {
                    alarmPort.schedule(previousPending)
                }
            }
            return@synchronized PhoneScheduleResult.Failure(outcome.error)
        }
        val finalState = (outcome as ArmOutcome.Ready).state
        val savedRow = finalState.schedules.firstOrNull { it.id == saved.id }
            ?: return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.UNAVAILABLE)
        PhoneScheduleResult.Success(savedRow.toRow())
    }

    fun remove(raw: Map<*, *>?): PhoneScheduleResult<Boolean> = synchronized(lock) {
        val request = PhoneScheduleRequestParser.parseRemove(raw)
            ?: return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.INVALID)
        val before = loadState()
            ?: return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.UNAVAILABLE)
        val existing = before.schedules.firstOrNull { it.id == request.id }
            ?: return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.CONFLICT)
        if (existing.revision != request.revision) {
            return@synchronized PhoneScheduleResult.Failure(PhoneScheduleError.CONFLICT)
        }

        val draft = before.copy(
            schedules = before.schedules.filterNot { it.id == request.id },
        )
        val outcome = recomputeAndArm(
            base = draft,
            nowMillis = clock.nowMillis(),
            zoneId = clock.zoneId(),
            strict = false,
            reusable = null,
            forcePersist = true,
        )
        when (outcome) {
            is ArmOutcome.Failed -> PhoneScheduleResult.Failure(outcome.error)
            is ArmOutcome.Ready -> PhoneScheduleResult.Success(true)
        }
    }

    fun handleTrigger(trigger: PhoneScheduleTrigger): PhoneScheduleTriggerOutcome =
        synchronized(lock) {
            val state = loadState() ?: return@synchronized PhoneScheduleTriggerOutcome.UNAVAILABLE
            val pending = state.pendingAlarm
            val schedule = state.schedules.firstOrNull { it.id == trigger.scheduleId }
            if (pending == null ||
                schedule == null ||
                !schedule.enabled ||
                schedule.revision != trigger.revision ||
                schedule.nextMillis != trigger.triggerAtMillis ||
                pending.scheduleId != trigger.scheduleId ||
                pending.revision != trigger.revision ||
                pending.triggerAtMillis != trigger.triggerAtMillis ||
                pending.token != trigger.token
            ) {
                rearmPendingIfStillFuture(state, clock.nowMillis())
                return@synchronized PhoneScheduleTriggerOutcome.IGNORED
            }

            val now = clock.nowMillis()
            if (now < trigger.triggerAtMillis) {
                if (alarmPort.readiness() == AlarmReadiness.READY) {
                    try {
                        alarmPort.schedule(pending)
                    } catch (_: Exception) {
                        Unit
                    }
                }
                return@synchronized PhoneScheduleTriggerOutcome.EARLY
            }

            if (now - trigger.triggerAtMillis > PhoneScheduleLimit.GRACE_MILLIS) {
                val missed = state.copy(
                    schedules = state.schedules.map { row ->
                        if (row.enabled &&
                            row.nextMillis != null &&
                            row.nextMillis <= now
                        ) {
                            row.copy(
                                lastOutcome = PhoneScheduleOutcome.MISSED,
                                nextMillis = null,
                            )
                        } else {
                            row
                        }
                    },
                    pendingAlarm = null,
                )
                if (!store.write(missed)) return@synchronized PhoneScheduleTriggerOutcome.UNAVAILABLE
                alarmPort.cancel()
                recomputeAndArm(
                    base = missed,
                    nowMillis = now,
                    zoneId = clock.zoneId(),
                    strict = false,
                    reusable = null,
                )
                return@synchronized PhoneScheduleTriggerOutcome.MISSED
            }

            val claimed = state.copy(
                schedules = state.schedules.map { row ->
                    if (row.id == schedule.id) {
                        row.copy(
                            lastOutcome = PhoneScheduleOutcome.UNCONFIRMED,
                            nextMillis = null,
                        )
                    } else {
                        row
                    }
                },
                pendingAlarm = null,
            )
            if (!store.write(claimed)) return@synchronized PhoneScheduleTriggerOutcome.UNAVAILABLE
            alarmPort.cancel()

            val submission = try {
                notificationPort.submit(schedule, trigger)
            } catch (_: Exception) {
                NotificationSubmission.FAILED
            }
            val receipt = when (submission) {
                NotificationSubmission.SUBMITTED -> PhoneScheduleOutcome.SUBMITTED
                NotificationSubmission.BLOCKED -> PhoneScheduleOutcome.BLOCKED
                NotificationSubmission.FAILED -> PhoneScheduleOutcome.FAILED
            }
            val finalized = claimed.copy(
                schedules = claimed.schedules.map { row ->
                    if (row.id == schedule.id) row.copy(lastOutcome = receipt) else row
                },
            )
            recomputeAndArm(
                base = finalized,
                nowMillis = clock.nowMillis(),
                zoneId = clock.zoneId(),
                strict = false,
                reusable = null,
                preserveDueAtMillis = trigger.triggerAtMillis,
                claimedScheduleId = schedule.id,
            )
            when (submission) {
                NotificationSubmission.SUBMITTED -> PhoneScheduleTriggerOutcome.SUBMITTED
                NotificationSubmission.BLOCKED -> PhoneScheduleTriggerOutcome.BLOCKED
                NotificationSubmission.FAILED -> PhoneScheduleTriggerOutcome.FAILED
            }
        }

    // A single wake drains the entire minute. Waiting for a separate wake
    // for each item can leave the rest behind during idle throttling.
    fun deliverMinute(trigger: PhoneScheduleTrigger): PhoneScheduleTriggerOutcome =
        synchronized(lock) {
            var current = trigger
            var outcome = handleTrigger(current)
            val first = outcome
            while (outcome == PhoneScheduleTriggerOutcome.SUBMITTED ||
                outcome == PhoneScheduleTriggerOutcome.BLOCKED ||
                outcome == PhoneScheduleTriggerOutcome.FAILED
            ) {
                val next = loadState()?.pendingAlarm ?: break
                if (next.triggerAtMillis != trigger.triggerAtMillis ||
                    next.scheduleId == current.scheduleId
                ) break
                current = PhoneScheduleTrigger(
                    scheduleId = next.scheduleId,
                    revision = next.revision,
                    triggerAtMillis = next.triggerAtMillis,
                    token = next.token,
                )
                outcome = handleTrigger(current)
            }
            first
        }

    private fun reconcileLocked(keepImminent: Boolean): ArmOutcome {
        val state = when (val read = store.read()) {
            is PhoneScheduleStoreRead.Present -> read.state
            PhoneScheduleStoreRead.Corrupt -> return ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
            PhoneScheduleStoreRead.Unavailable -> return ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
        }
        val now = clock.nowMillis()
        val pending = state.pendingAlarm
        var adjusted = state
        var reusable: PendingAlarm? = null
        if (pending != null) {
            val owner = state.schedules.firstOrNull { it.id == pending.scheduleId }
            val valid = owner != null &&
                owner.enabled &&
                owner.revision == pending.revision &&
                owner.nextMillis == pending.triggerAtMillis &&
                pending.token.isNotBlank()
            if (valid) {
                // Opening the list while the broadcast is in flight must not
                // cancel it or advance the occurrence to tomorrow.
                val age = now - pending.triggerAtMillis
                if (keepImminent && age in 0L..PhoneScheduleLimit.GRACE_MILLIS) {
                    return ArmOutcome.Ready(state)
                }
                if (pending.triggerAtMillis > now) reusable = pending
            }
        }
        if (state.schedules.any {
                it.enabled && it.nextMillis != null && it.nextMillis <= now
            }
        ) {
            adjusted = state.copy(
                schedules = state.schedules.map { row ->
                    if (row.enabled && row.nextMillis != null && row.nextMillis <= now) {
                        row.copy(
                            lastOutcome = PhoneScheduleOutcome.MISSED,
                            nextMillis = null,
                        )
                    } else {
                        row
                    }
                },
            )
        }
        return recomputeAndArm(
            base = adjusted,
            nowMillis = now,
            zoneId = clock.zoneId(),
            strict = false,
            reusable = reusable,
        )
    }

    private fun recomputeAndArm(
        base: PhoneScheduleStoreState,
        nowMillis: Long,
        zoneId: ZoneId,
        strict: Boolean,
        reusable: PendingAlarm?,
        preserveDueAtMillis: Long? = null,
        claimedScheduleId: String? = null,
        forcePersist: Boolean = false,
    ): ArmOutcome {
        val recomputed = base.schedules.map { schedule ->
            val preserveDue = preserveDueAtMillis != null &&
                schedule.id != claimedScheduleId &&
                schedule.enabled &&
                schedule.nextMillis == preserveDueAtMillis
            val next = if (!schedule.enabled) {
                null
            } else if (preserveDue) {
                schedule.nextMillis
            } else {
                PhoneSchedulePlanner.nextAfter(
                    minuteOfDay = schedule.minuteOfDay,
                    weekdays = schedule.weekdays,
                    afterEpochMillis = nowMillis,
                    zoneId = zoneId,
                )
            }
            if (next == schedule.nextMillis) schedule else schedule.copy(nextMillis = next)
        }
        val earliest = recomputed
            .asSequence()
            .filter { it.enabled && it.nextMillis != null }
            .minWithOrNull(
                compareBy<StoredSchedule> { it.nextMillis ?: Long.MAX_VALUE }
                    .thenBy { it.id },
            )
        val unarmed = base.copy(
            schedules = recomputed,
            pendingAlarm = null,
        )
        if (earliest == null) {
            if (!persistIfChanged(base, unarmed, forcePersist)) {
                return ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
            }
            if (base.pendingAlarm != null) alarmPort.cancel()
            return ArmOutcome.Ready(unarmed)
        }

        when (alarmPort.readiness()) {
            AlarmReadiness.UNAVAILABLE -> {
                if (strict) return ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
                return persistUnarmedDueTo(
                    base = base,
                    unarmed = unarmed,
                    forcePersist = forcePersist,
                )
            }
            AlarmReadiness.ALARMS -> {
                if (strict) return ArmOutcome.Failed(PhoneScheduleError.ALARMS)
                return persistUnarmedDueTo(
                    base = base,
                    unarmed = unarmed,
                    forcePersist = forcePersist,
                )
            }
            AlarmReadiness.READY -> Unit
        }

        val triggerAtMillis = earliest.nextMillis
            ?: return ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
        val reused = reusable?.takeIf {
            it.scheduleId == earliest.id &&
                it.revision == earliest.revision &&
                it.triggerAtMillis == triggerAtMillis &&
                it.token.isNotBlank()
        }
        val pending = reused ?: run {
            val token = newToken()
            if (token.isBlank()) return ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
            PendingAlarm(
                scheduleId = earliest.id,
                revision = earliest.revision,
                triggerAtMillis = triggerAtMillis,
                token = token,
            )
        }
        val candidate = unarmed.copy(pendingAlarm = pending)
        if (!persistIfChanged(base, candidate, forcePersist)) {
            return ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
        }
        val written = try {
            alarmPort.schedule(pending)
        } catch (_: Exception) {
            AlarmWriteResult.UNAVAILABLE
        }
        if (written != AlarmWriteResult.OK) {
            val error = if (written == AlarmWriteResult.ALARMS) {
                PhoneScheduleError.ALARMS
            } else {
                PhoneScheduleError.UNAVAILABLE
            }
            val cleared = candidate.copy(
                schedules = candidate.schedules.map { it.copy(nextMillis = null) },
                pendingAlarm = null,
            )
            val clearPersisted = store.write(cleared)
            alarmPort.cancel()
            return if (clearPersisted) {
                if (strict) ArmOutcome.Failed(error) else ArmOutcome.Ready(cleared)
            } else {
                ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
            }
        }
        return ArmOutcome.Ready(candidate)
    }

    private fun persistUnarmedDueTo(
        base: PhoneScheduleStoreState,
        unarmed: PhoneScheduleStoreState,
        forcePersist: Boolean,
    ): ArmOutcome {
        val cleared = unarmed.copy(
            schedules = unarmed.schedules.map { it.copy(nextMillis = null) },
            pendingAlarm = null,
        )
        if (!persistIfChanged(base, cleared, forcePersist)) {
            return ArmOutcome.Failed(PhoneScheduleError.UNAVAILABLE)
        }
        if (base.pendingAlarm != null) alarmPort.cancel()
        return ArmOutcome.Ready(cleared)
    }

    private fun rearmPendingIfStillFuture(
        state: PhoneScheduleStoreState,
        nowMillis: Long,
    ) {
        val pending = state.pendingAlarm ?: return
        val owner = state.schedules.firstOrNull { it.id == pending.scheduleId } ?: return
        if (!owner.enabled ||
            owner.revision != pending.revision ||
            owner.nextMillis != pending.triggerAtMillis ||
            pending.triggerAtMillis <= nowMillis ||
            pending.token.isBlank() ||
            alarmPort.readiness() != AlarmReadiness.READY
        ) {
            return
        }
        try {
            alarmPort.schedule(pending)
        } catch (_: Exception) {
            Unit
        }
    }

    private fun persistIfChanged(
        before: PhoneScheduleStoreState,
        after: PhoneScheduleStoreState,
        force: Boolean = false,
    ): Boolean = (!force && before == after) || store.write(after)

    private fun loadState(): PhoneScheduleStoreState? = when (val read = store.read()) {
        is PhoneScheduleStoreRead.Present -> read.state
        PhoneScheduleStoreRead.Corrupt -> null
        PhoneScheduleStoreRead.Unavailable -> null
    }

    private sealed class ArmOutcome {
        data class Ready(val state: PhoneScheduleStoreState) : ArmOutcome()
        data class Failed(val error: PhoneScheduleError) : ArmOutcome()
    }
}
