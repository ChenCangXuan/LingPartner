package com.dshpartner.dshpartner.sleep

import android.content.Context

/**
 * 原生侧读取当前计划的唯一入口，来电筛选、未接事件和控制通道共用。
 *
 * 每次从应用私有存储读取计划，Flutter 引擎是否存活不影响判断。
 */
internal object NightSleepRuntime {
    const val MISSED_GRACE_MILLIS = 10 * 60_000L

    @Volatile
    private var cached: NightSleepStore? = null

    @Volatile
    private var engine: NightCallRuleEngine? = null

    @Volatile
    private var engineRevision: String? = null

    fun store(context: Context): NightSleepStore {
        cached?.let { return it }
        return synchronized(this) {
            cached ?: NightSleepStore(context.applicationContext).also { cached = it }
        }
    }

    fun plan(context: Context): NightSleepPlan? = store(context).readPlan()

    /**
     * 本次来电的处理决定。
     *
     * 没有生效计划时放行，完全交回系统默认策略。
     * 生效时名单内家人放行，普通、隐藏与无法核实号码只请求静音。
     */
    fun decision(
        context: Context,
        number: String?,
        nowMillis: Long = System.currentTimeMillis(),
    ): NightCallDecision {
        val plan = plan(context) ?: return NightCallDecision.allowOutsidePlan
        if (!plan.activeAt(nowMillis)) return NightCallDecision.allowOutsidePlan
        return engineFor(plan).decide(number, nowMillis)
    }

    private fun engineFor(plan: NightSleepPlan): NightCallRuleEngine {
        engine?.let { if (engineRevision == plan.revision) return it }
        return synchronized(this) {
            val existing = engine
            if (existing != null && engineRevision == plan.revision) {
                existing
            } else {
                NightCallRuleEngine(NightCallRules(plan.numbers)).also {
                    engine = it
                    engineRevision = plan.revision
                }
            }
        }
    }

    fun onPlanChanged() {
        synchronized(this) {
            engine = null
            engineRevision = null
        }
    }

    /** 记录一通正在振铃、且属于本次名单的家人来电，供挂断后核对是否未接。 */
    fun rememberRingingFamilyCall(context: Context, number: String?) {
        val canonical = canonicalNightNumber(number) ?: return
        val plan = plan(context) ?: return
        val now = System.currentTimeMillis()
        if (!plan.activeAt(now) || !plan.isFamily(canonical)) return
        store(context).writePendingCall(
            PendingNightCall(plan.revision, nightNumberIdentity(canonical), now),
        )
    }

    fun clearPendingCall(context: Context) {
        store(context).clearPendingCall()
    }

    /**
     * 处理一通已核实的未接来电。
     *
     * 通话须发生在计划有效期内，计划到期后只留短时处理窗口，避免早晨补发。
     * 返回 null 表示没有生效计划、已过处理窗口或今晚不追加提醒。
     */
    fun missed(
        context: Context,
        number: String?,
        callId: String?,
        occurredAtMillis: Long,
    ): NightReminderDecision? {
        val plan = plan(context) ?: return null
        if (!plan.activeAt(occurredAtMillis)) return null
        if (System.currentTimeMillis() > plan.restoreAtMillis + MISSED_GRACE_MILLIS) return null
        if (!plan.remindMissed) return null
        val local = store(context)
        val rules = NightMissedReminderRules(
            allowlist = plan.numbers,
            ledger = object : NightReminderLedger {
                override fun claim(callKey: String): Boolean =
                    local.claimReminder(plan.revision, callKey)
            },
        )
        return rules.onMissed(number, callId, occurredAtMillis)
    }
}
