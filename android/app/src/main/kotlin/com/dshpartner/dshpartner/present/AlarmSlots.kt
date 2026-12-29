package com.dshpartner.dshpartner.present

/**
 * 物理闹钟槽的归属判据（纯 Kotlin：不碰 Context / AlarmManager / org.json，
 * 可以在 JVM 单测里穷举）。
 *
 * ## 为什么必须有这一层
 *
 * 物理槽只有 [MODULO] 个，而任务 id 不设上限：`alarmIdFor(7)` 与
 * `alarmIdFor(100007)`、全天批量槽 0 与 `taskId = 100000` 落在同一个槽上。
 * 撞槽的后果不是「少响一次」，而是静默顶掉别人的提醒：排 A 会覆盖 B 的闹钟，
 * 撤 A 会把 B 一起撤掉，而系统不会报任何错。
 *
 * 所以每一条物理动作（排、撤、重启补排）都要先回答同一个问题：
 * 这个槽现在登记的是谁？答不上来就不许动。
 *
 * ## 三条纪律
 *
 * 1. 排不抢占：槽上有另一个任务的登记时，整次排程作废并如实报失败（过期也算占用）。
 * 2. 撤要对身份：只有登记身份（任务号 + 线路键）对得上才允许撤，迟到的旧撤销
 *    因此撤不掉当前计划。
 * 3. 无标识旧数据只按任务归属：旧版元数据没有线路键，无法区分版本，只按任务号
 *    认领；新排程一律带键，所以这条兼容不会放宽对新计划的保护。
 */
internal object AlarmSlots {
    /** 闹钟 id 的归属区间（与通知 id 分区间）。 */
    const val BASE = 200000

    /** 物理槽数量；任务号超出它就会与别的任务撞槽。 */
    const val MODULO = 100000

    /** 槽上登记着另一个任务：本次动作整体作废。 */
    const val CONFLICT = "alarm-id-conflict"

    /** 槽上本任务没有这条登记（迟到的旧撤销、身份对不上）：不动。 */
    const val IDENTITY_MISMATCH = "alarm-identity-mismatch"

    /** 由任务 id 派生物理槽（同一任务永远同一个槽；负数 key 落在区间之下）。 */
    fun alarmIdFor(taskId: Int): Int = BASE + (taskId % MODULO)

    /** 落在同一个物理槽上的全部登记。 */
    fun at(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        alarmId: Int,
    ): List<TaskAlarmPrefs.AlarmMetadata> = alarms.filter { it.alarmId == alarmId }

    /** 这个槽上属于本任务的登记。 */
    fun owned(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        alarmId: Int,
        taskId: Int,
    ): List<TaskAlarmPrefs.AlarmMetadata> =
        alarms.filter { it.alarmId == alarmId && it.taskId == taskId }

    /**
     * 占着这个槽的他人登记。
     *
     * **过期与否都算占用**：过期只说明它不该再响，不说明槽已经空出来——系统里
     * 那条 PendingIntent 可能还在（设备关机期间错过的时刻）。抢占它的后果是别人
     * 的提醒被静默顶掉，而系统不报错，所以一律不动。
     */
    fun foreign(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        alarmId: Int,
        taskId: Int,
    ): List<TaskAlarmPrefs.AlarmMetadata> =
        alarms.filter { it.alarmId == alarmId && it.taskId != taskId }

    /**
     * 登记的这条是不是「这次要撤的那一条」。
     *
     * 线路键逐字比对（含排程版本），所以旧版本的撤销撤不掉新计划。
     * 旧版元数据没有线路键（空串）时只能按任务归属认领。
     */
    fun isIdentity(
        stored: TaskAlarmPrefs.AlarmMetadata,
        occurrenceWire: String,
    ): Boolean = stored.occurrenceId.isEmpty() || stored.occurrenceId == occurrenceWire

    /** 本任务在该槽上、身份就是这一条的登记（没有就是 null）。 */
    fun cancelTarget(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        alarmId: Int,
        taskId: Int,
        occurrenceWire: String?,
    ): TaskAlarmPrefs.AlarmMetadata? {
        // 同一物理闹钟只能撤一次。多个版本并存时，按任一旧行撤销都可能撤掉新闹钟。
        val mine = owned(alarms, alarmId, taskId).distinct().singleOrNull() ?: return null
        return mine.takeIf { occurrenceWire == null || isIdentity(it, occurrenceWire) }
    }
}

/**
 * 开机重排的纯逻辑计划（不碰 Context / AlarmManager / org.json）。
 *
 * 物理槽只能按原登记身份恢复：槽号必须仍由任务号派生，未来才保留，完全相同的重复行
 * 只留一条。槽上有多个任务时沿用物理槽规则整槽跳过，过期登记仍算占用；同一任务若
 * 同时留下多条不同的未来登记，也无法判断哪条是当前计划，整槽跳过以免旧版本复活。
 */
internal object AlarmBootRecovery {
    data class Plan(
        val restore: List<TaskAlarmPrefs.AlarmMetadata>,
        val registrations: List<TaskAlarmPrefs.AlarmMetadata>,
        val expired: List<TaskAlarmPrefs.AlarmMetadata>,
        val ambiguousAlarmIds: Set<Int>,
        val rejected: List<TaskAlarmPrefs.AlarmMetadata>,
    )

    fun plan(alarms: List<TaskAlarmPrefs.AlarmMetadata>, now: Long): Plan {
        val rejected = mutableListOf<TaskAlarmPrefs.AlarmMetadata>()
        val valid = mutableListOf<TaskAlarmPrefs.AlarmMetadata>()
        val seen = mutableSetOf<TaskAlarmPrefs.AlarmMetadata>()

        for (alarm in alarms) {
            if (alarm.alarmId != AlarmSlots.alarmIdFor(alarm.taskId)) {
                rejected.add(alarm)
                continue
            }
            if (seen.add(alarm)) valid.add(alarm)
        }

        val foreignOccupants = valid.groupBy { it.alarmId }
            .filterValues { rows -> rows.map { it.taskId }.distinct().size > 1 }
            .keys
        val future = valid.filter { it.triggerAtMillis > now }
        val ambiguousFuture = future.groupBy { it.alarmId }
            .filterValues { rows -> rows.size > 1 }
            .keys
        val ambiguous = foreignOccupants + ambiguousFuture
        // 仅同一身份有过期旧行且唯一未来行可证实时，合并为一条有效登记。
        // 损坏行不进入恢复账本；不同任务或时间有歧义的有效行原样保留。
        val bySlot = valid.groupBy { it.alarmId }
        val restore = future.filter { it.alarmId !in ambiguous }.map {
            AlarmLedger.restricted(bySlot.getValue(it.alarmId), it)
        }
        val repaired = restore.associateBy { it.alarmId }
        val registrations = valid.map { repaired[it.alarmId] ?: it }.distinct()
        return Plan(
            restore = restore,
            registrations = registrations,
            expired = valid.filter { it.triggerAtMillis <= now },
            ambiguousAlarmIds = ambiguous,
            rejected = rejected,
        )
    }
}

/**
 * 「这条计划在系统里到底排上没有」的判据（纯 Kotlin）。
 *
 * ## 为什么不能只看存在性
 *
 * 同一个 requestCode 的 PendingIntent 存在，只能说明有人在这个槽上排过；
 * nextAlarmClock 的触发时刻相同，只能说明有人在这一刻有闹钟。两者都不说明
 * 那是本应用的这条计划。另一个应用恰好同刻有闹钟时，就会把别人的闹钟当成
 * 自己的计划有效，冷启动因此不补排，用户那条提醒静默消失。
 *
 * ## 判据
 *
 * 三个条件同时成立才算已排：
 *
 * 1. 落盘登记的身份（槽、任务号、类别、线路键、触发时刻）就是这一条；
 * 2. 系统里确实还挂着这个槽的 PendingIntent；
 * 3. 系统报的下一个闹钟时刻相同，且它携带的 PendingIntent 就是这个槽的登记
 *    （setAlarmClock 的 showIntent 与 operation 传的是同一个对象）。
 *
 * 只有「本应用在这个槽上什么都没登记、系统里也什么都没挂」才能证明缺失
 * （[State.MISSING]，可以重排）。其余取不到信息或对不上的 → [State.UNKNOWN]：
 * 宁可这一轮不补排，也不把别人的闹钟当自己的，更不因为「看起来没有」而重排
 * 覆盖别人的登记。
 */
internal object AlarmScheduleProbe {
    enum class State { PRESENT, MISSING, UNKNOWN }

    fun decide(
        stored: TaskAlarmPrefs.AlarmMetadata?,
        alarmId: Int,
        taskId: Int,
        occurrenceWire: String,
        triggerAtMillis: Long,
        slotEntries: List<TaskAlarmPrefs.AlarmMetadata>,
        systemRegistered: Boolean,
        nextTriggerAt: Long?,
        nextShowIntentIsOurs: Boolean?,
    ): State {
        if (slotEntries.any { it.taskId != taskId }) return State.UNKNOWN
        if (stored == null) {
            return if (slotEntries.isEmpty() && !systemRegistered) {
                State.MISSING
            } else {
                State.UNKNOWN
            }
        }
        val identityMatches = stored.alarmId == alarmId &&
            stored.taskId == taskId &&
            stored.alarmKind == AlarmKinds.TASK_REMINDER &&
            stored.occurrenceId == occurrenceWire &&
            stored.triggerAtMillis == triggerAtMillis
        if (!identityMatches) return State.UNKNOWN
        if (!systemRegistered) return State.MISSING
        // 系统没报闹钟（下一条走的是 setExactAndAllowWhileIdle，或整体读不到）时，
        // 精确查询覆盖不到这一路，不能由存在性推成已登记。
        if (nextTriggerAt == null || nextShowIntentIsOurs == null) return State.UNKNOWN
        if (nextTriggerAt != triggerAtMillis) return State.UNKNOWN
        // 时刻相同但那个闹钟不是本槽的登记：另一个应用同刻有闹钟。
        return if (nextShowIntentIsOurs) State.PRESENT else State.UNKNOWN
    }
}
