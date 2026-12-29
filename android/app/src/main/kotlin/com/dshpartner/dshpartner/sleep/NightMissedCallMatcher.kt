package com.dshpartner.dshpartner.sleep

/** 系统通话记录的一条最小读数，避免把游标或原始行带进规则层。 */
internal data class NightCallLogEntry(
    val id: Long,
    val number: String?,
    val type: Int,
    val dateMillis: Long,
)

/**
 * 只把本次安睡计划期间、名单内家人的真实未接认定为可提醒事件。
 *
 * 已接、主动拒接、忙线、其他号码和计划之外的通话都不匹配。
 * 匹配不按尾号或姓名猜测，号码必须完整一致。
 */
internal object NightMissedCallMatcher {
    const val TYPE_MISSED = 3
    private const val BEFORE_START_MILLIS = 60_000L
    private const val AFTER_START_MILLIS = 2 * 60 * 60_000L

    fun matches(
        pending: PendingNightCall,
        plan: NightSleepPlan,
        entry: NightCallLogEntry,
    ): Boolean {
        if (entry.type != TYPE_MISSED) return false
        if (entry.id <= 0L || entry.dateMillis <= 0L) return false
        if (pending.revision != plan.revision) return false
        if (!plan.activeAt(entry.dateMillis)) return false
        if (entry.dateMillis < pending.startedAtMillis - BEFORE_START_MILLIS) return false
        if (entry.dateMillis > pending.startedAtMillis + AFTER_START_MILLIS) return false
        val canonical = canonicalNightNumber(entry.number) ?: return false
        return nightNumberIdentity(canonical) == pending.number && plan.isFamily(canonical)
    }
}
