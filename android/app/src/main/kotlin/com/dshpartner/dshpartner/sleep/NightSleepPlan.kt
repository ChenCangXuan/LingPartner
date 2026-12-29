package com.dshpartner.dshpartner.sleep

import java.security.MessageDigest
import java.util.Base64

/** 名单里的一项：界面用的本地标识加归一化后的完整号码。号码只留在应用私有存储。 */
internal data class NightFamilyEntry(
    val id: String,
    val number: String,
)

/** 一晚的本地执行计划。 */
internal data class NightSleepPlan(
    val revision: String,
    val entries: List<NightFamilyEntry>,
    val startedAtMillis: Long,
    val restoreAtMillis: Long,
    val remindMissed: Boolean,
) {
    val numbers: Set<String> get() = entries.map { it.number }.toSet()

    fun activeAt(nowMillis: Long): Boolean =
        revision.isNotBlank() &&
            entries.isNotEmpty() &&
            startedAtMillis > 0L &&
            nowMillis >= startedAtMillis &&
            nowMillis < restoreAtMillis

    fun isFamily(raw: String?): Boolean = idFor(raw) != null

    /** 只有完整号码一致才返回本地标识，不按尾号或姓名猜测。 */
    fun idFor(raw: String?): String? {
        val canonical = canonicalNightNumber(raw) ?: return null
        val identity = nightNumberIdentity(canonical)
        return entries.firstOrNull { it.number == identity }?.id
    }
}

internal object NightSleepPlanCodec {
    private const val VERSION = "v2"
    private val encoder = Base64.getUrlEncoder().withoutPadding()
    private val decoder = Base64.getUrlDecoder()

    fun encode(plan: NightSleepPlan): String {
        val revision = encoder.encodeToString(plan.revision.toByteArray(Charsets.UTF_8))
        val entries = plan.entries.joinToString(",") { entry ->
            encoder.encodeToString(entry.id.toByteArray(Charsets.UTF_8)) + ":" + entry.number
        }
        return listOf(
            VERSION,
            plan.startedAtMillis.toString(),
            plan.restoreAtMillis.toString(),
            if (plan.remindMissed) "1" else "0",
            revision,
            entries,
        ).joinToString("|")
    }

    fun decode(raw: String?): NightSleepPlan? {
        if (raw.isNullOrBlank()) return null
        val parts = raw.split('|')
        if (parts.size != 6 || parts[0] != VERSION) return null
        val started = parts[1].toLongOrNull() ?: return null
        val restore = parts[2].toLongOrNull() ?: return null
        if (started < 0L || restore <= 0L || restore <= started) return null
        val remind = when (parts[3]) {
            "1" -> true
            "0" -> false
            else -> return null
        }
        val revision = runCatching {
            String(decoder.decode(parts[4]), Charsets.UTF_8)
        }.getOrNull()?.takeIf { it.isNotBlank() } ?: return null
        val entries = parts[5].split(',').mapNotNull { value ->
            val split = value.indexOf(':')
            if (split <= 0) return@mapNotNull null
            val id = runCatching {
                String(decoder.decode(value.substring(0, split)), Charsets.UTF_8)
            }.getOrNull()?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
            val number = canonicalNightNumber(value.substring(split + 1))
                ?.let(::nightNumberIdentity) ?: return@mapNotNull null
            NightFamilyEntry(id, number)
        }
        if (entries.isEmpty() || entries.map { it.id }.toSet().size != entries.size) return null
        return NightSleepPlan(revision, entries, started, restore, remind)
    }
}

/** 界面用这个不含原号码的稳定键关联号码。 */
internal fun nightNumberKey(canonical: String): String =
    MessageDigest.getInstance("SHA-256")
        .digest(canonical.toByteArray(Charsets.UTF_8))
        .take(8)
        .joinToString("") { "%02x".format(it) }
