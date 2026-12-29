package com.dshpartner.dshpartner.sleep

/**
 * 安睡期间对单通来电的本地请求。
 *
 * 本规则只有放行和请求静音两种结果，永不拒接、挂断或改变网络。
 */
internal enum class NightCallDisposition {
    RING,
    SILENCE,
}

internal enum class NightCallReason {
    FAMILY,
    ORDINARY,
    REPEATED_ORDINARY,
    UNKNOWN,
}

internal data class NightCallDecision(
    val disposition: NightCallDisposition,
    val reason: NightCallReason,
    val repeated: Boolean,
) {
    /** 规则从不请求挂断，留给系统正常振铃和用户接听。 */
    val hangUpRequested: Boolean get() = false

    val ringAllowed: Boolean get() = disposition == NightCallDisposition.RING

    val silenceRequested: Boolean get() = disposition == NightCallDisposition.SILENCE

    companion object {
        /** 没有生效计划时完全交回系统默认策略。 */
        val allowOutsidePlan = NightCallDecision(
            disposition = NightCallDisposition.RING,
            reason = NightCallReason.UNKNOWN,
            repeated = false,
        )
    }
}

/**
 * 一晚的本地来电规则。
 *
 * 名单按号码归一化后的完整数字精确匹配，不按尾号或联系人名字猜测。
 * 重复来电例外固定关闭：普通号码再次来电仍只请求静音，不会借此放行响铃。
 */
internal class NightCallRules(
    allowlist: Collection<String?>,
    val repeatWindowMillis: Long = DEFAULT_REPEAT_WINDOW_MILLIS,
) {
    init {
        require(repeatWindowMillis > 0) { "repeat window must be positive" }
    }

    private val family: Set<String> = allowlist.mapNotNull(::canonicalNightNumber)
        .map(::nightNumberIdentity)
        .toSet()

    fun isFamily(number: String?): Boolean {
        val canonical = canonicalNightNumber(number) ?: return false
        return family.contains(nightNumberIdentity(canonical))
    }

    fun familyDigits(): Set<String> = family.toSet()

    companion object {
        const val DEFAULT_REPEAT_WINDOW_MILLIS: Long = 5 * 60 * 1000L
    }
}

internal class NightCallRuleEngine(
    private val rules: NightCallRules,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val lastSeen = HashMap<String, Long>()

    fun decide(number: String?, nowMillis: Long = clock()): NightCallDecision {
        val canonical = canonicalNightNumber(number)
            ?: return NightCallDecision(
                disposition = NightCallDisposition.SILENCE,
                reason = NightCallReason.UNKNOWN,
                repeated = false,
            )

        val identity = nightNumberIdentity(canonical)
        val previous = lastSeen[identity]
        val repeated = previous != null &&
            nowMillis >= previous &&
            nowMillis - previous <= rules.repeatWindowMillis
        lastSeen[identity] = nowMillis
        prune(nowMillis)

        if (rules.isFamily(canonical)) {
            return NightCallDecision(
                disposition = NightCallDisposition.RING,
                reason = NightCallReason.FAMILY,
                repeated = repeated,
            )
        }
        return NightCallDecision(
            disposition = NightCallDisposition.SILENCE,
            reason = if (repeated) NightCallReason.REPEATED_ORDINARY else NightCallReason.ORDINARY,
            repeated = repeated,
        )
    }

    fun reset() {
        lastSeen.clear()
    }

    private fun prune(nowMillis: Long) {
        val cutoff = nowMillis - rules.repeatWindowMillis
        val iterator = lastSeen.entries.iterator()
        while (iterator.hasNext()) {
            if (iterator.next().value < cutoff) iterator.remove()
        }
    }
}

internal enum class NightReminderStatus {
    REMIND,
    NOT_FAMILY,
    DISABLED,
    DUPLICATE,
    INVALID,
}

internal data class NightReminderDecision(
    val remind: Boolean,
    val status: NightReminderStatus,
    val callKey: String? = null,
)

/** 未接提醒的去重台账，接入时可由持久化实现替换。 */
internal interface NightReminderLedger {
    /** 首次占用返回 true，同一通再次请求返回 false。 */
    fun claim(callKey: String): Boolean
}

internal class InMemoryNightReminderLedger : NightReminderLedger {
    private val claimedKeys = HashSet<String>()

    override fun claim(callKey: String): Boolean = claimedKeys.add(callKey)

    fun clear() {
        claimedKeys.clear()
    }
}

/**
 * 家人未接只提醒一次。
 *
 * 只接受已归一化的家人号码，普通号码不占用提醒台账。
 * 同一通以 callId 去重，缺少 callId 时用号码加发生时间生成稳定键。
 */
internal class NightMissedReminderRules(
    allowlist: Collection<String?>,
    private val enabled: Boolean = true,
    private val ledger: NightReminderLedger = InMemoryNightReminderLedger(),
) {
    private val family: Set<String> = allowlist.mapNotNull(::canonicalNightNumber)
        .map(::nightNumberIdentity)
        .toSet()

    fun onMissed(
        number: String?,
        callId: String?,
        occurredAtMillis: Long,
    ): NightReminderDecision {
        if (!enabled) return NightReminderDecision(false, NightReminderStatus.DISABLED)
        val canonical = canonicalNightNumber(number)
            ?: return NightReminderDecision(false, NightReminderStatus.INVALID)
        val identity = nightNumberIdentity(canonical)
        if (!family.contains(identity)) {
            return NightReminderDecision(false, NightReminderStatus.NOT_FAMILY)
        }
        val key = reminderKey(callId, identity, occurredAtMillis)
            ?: return NightReminderDecision(false, NightReminderStatus.INVALID)
        val first = ledger.claim(key)
        return NightReminderDecision(
            remind = first,
            status = if (first) NightReminderStatus.REMIND else NightReminderStatus.DUPLICATE,
            callKey = key,
        )
    }

    private fun reminderKey(callId: String?, number: String, occurredAtMillis: Long): String? {
        val id = callId?.trim().orEmpty()
        if (id.isNotEmpty()) return "call:" + id
        if (occurredAtMillis <= 0L) return null
        return "missed:" + number + ":" + occurredAtMillis
    }
}

/** 带不带国际区号 86 都视为同一个号码，用于名单匹配、重复判断和未接去重。 */
internal fun nightNumberIdentity(canonical: String): String =
    if (canonical.length == 13 && canonical.startsWith("86")) canonical.substring(2) else canonical

/**
 * 号码只保留数字，允许常见分隔符和开头的加号。
 *
 * 含字母、星号或井号等无法确认身份的号码返回 null，由调用方按未知号码静音。
 */
internal fun canonicalNightNumber(raw: String?): String? {
    val text = raw?.trim().orEmpty()
    if (text.isEmpty()) return null
    val digits = StringBuilder(text.length)
    for (index in text.indices) {
        val ch = text[index]
        when {
            ch.isDigit() -> digits.append(ch)
            ch == '+' && index == 0 -> Unit
            ch == ' ' || ch == '-' || ch == '(' || ch == ')' || ch == '/' || ch == '.' -> Unit
            else -> return null
        }
    }
    return digits.toString().takeIf { it.length >= 3 }
}
