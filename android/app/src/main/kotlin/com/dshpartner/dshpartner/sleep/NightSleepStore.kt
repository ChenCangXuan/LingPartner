package com.dshpartner.dshpartner.sleep

import android.content.Context
import java.util.Base64

/**
 * 安睡计划、待核对来电、未接记录与提醒去重的本机存储。
 *
 * 只写应用私有目录。号码不进入日志、通知或远端，Flutter 引擎不在时也能读回。
 */
internal class NightSleepStore(context: Context) {
    private val preferences = context.applicationContext.getSharedPreferences(
        PREFERENCES_NAME,
        Context.MODE_PRIVATE,
    )

    fun readPlan(): NightSleepPlan? = try {
        NightSleepPlanCodec.decode(preferences.getString(KEY_PLAN, null))
    } catch (_: Exception) {
        null
    }

    fun writePlan(plan: NightSleepPlan): Boolean = synchronized(LOCK) {
        try {
            preferences.edit()
                .putString(KEY_PLAN, NightSleepPlanCodec.encode(plan))
                .remove(KEY_CLAIMS)
                .remove(KEY_RECORDS)
                .remove(KEY_PENDING_CALL)
                .remove(KEY_LAST_ENDED)
                .commit()
        } catch (_: Exception) {
            false
        }
    }

    /** 只结束指定版本；旧计划不能清掉后来开始的新安排。 */
    fun finishPlan(revision: String): Boolean = synchronized(LOCK) {
        try {
            val current = NightSleepPlanCodec.decode(preferences.getString(KEY_PLAN, null))
            if (current != null && current.revision != revision) return@synchronized false
            val restoreAt = current?.restoreAtMillis ?: 0L
            preferences.edit()
                .remove(KEY_PLAN)
                .remove(KEY_CLAIMS)
                .remove(KEY_PENDING_CALL)
                .putString(KEY_LAST_ENDED, encodeEnded(revision, restoreAt))
                .commit()
        } catch (_: Exception) {
            false
        }
    }

    fun readEnded(): NightSleepEnded? = try {
        decodeEnded(preferences.getString(KEY_LAST_ENDED, null))
    } catch (_: Exception) {
        null
    }

    fun readPendingCall(): PendingNightCall? = try {
        PendingNightCall.decode(preferences.getString(KEY_PENDING_CALL, null))
    } catch (_: Exception) {
        null
    }

    fun writePendingCall(call: PendingNightCall): Boolean = try {
        preferences.edit().putString(KEY_PENDING_CALL, call.encode()).commit()
    } catch (_: Exception) {
        false
    }

    fun clearPendingCall() {
        try {
            preferences.edit().remove(KEY_PENDING_CALL).commit()
        } catch (_: Exception) {
            Unit
        }
    }

    /** 首次占用返回 true，同一通再次请求返回 false。 */
    fun claimReminder(revision: String, callKey: String): Boolean = synchronized(LOCK) {
        try {
            val key = revision + "\u0000" + callKey
            val current = preferences.getStringSet(KEY_CLAIMS, emptySet()).orEmpty()
            if (current.contains(key)) return@synchronized false
            val next = current.toMutableSet().apply { add(key) }
            next.removeAll { !it.startsWith(revision + "\u0000") }
            preferences.edit().putStringSet(KEY_CLAIMS, next).commit()
        } catch (_: Exception) {
            false
        }
    }

    fun releaseReminder(revision: String, callKey: String) {
        try {
            val key = revision + "\u0000" + callKey
            val next = preferences.getStringSet(KEY_CLAIMS, emptySet()).orEmpty()
                .filterNot { it == key }.toSet()
            preferences.edit().putStringSet(KEY_CLAIMS, next).commit()
        } catch (_: Exception) {
            Unit
        }
    }

    fun readRecords(revision: String): List<NightMissedRecord> = synchronized(LOCK) {
        try {
            preferences.getStringSet(KEY_RECORDS, emptySet()).orEmpty()
                .mapNotNull(NightMissedRecord::decode)
                .filter { it.revision == revision }
                .sortedByDescending { it.occurredAtMillis }
                .take(MAX_RECORDS)
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun recordMissed(revision: String, record: NightMissedRecord): Boolean = synchronized(LOCK) {
        try {
            val current = preferences.getStringSet(KEY_RECORDS, emptySet()).orEmpty()
                .mapNotNull(NightMissedRecord::decode)
                .filter { it.revision == revision && it.callKey != record.callKey }
            val next = (current + record)
                .sortedByDescending { it.occurredAtMillis }
                .take(MAX_RECORDS)
                .map { it.encode() }
                .toSet()
            preferences.edit().putStringSet(KEY_RECORDS, next).commit()
        } catch (_: Exception) {
            false
        }
    }

    private fun encodeEnded(revision: String, restoreAtMillis: Long): String =
        listOf(base64(revision), restoreAtMillis.toString()).joinToString("|")

    private fun decodeEnded(raw: String?): NightSleepEnded? {
        if (raw.isNullOrBlank()) return null
        val parts = raw.split('|')
        if (parts.size != 2) return null
        val revision = unbase64(parts[0])?.takeIf { it.isNotBlank() } ?: return null
        val restoreAt = parts[1].toLongOrNull() ?: return null
        return NightSleepEnded(revision, restoreAt)
    }

    private companion object {
        const val PREFERENCES_NAME = "night_sleep_native"
        const val KEY_PLAN = "plan_v2"
        const val KEY_CLAIMS = "claims_v2"
        const val KEY_RECORDS = "records_v2"
        const val KEY_PENDING_CALL = "pending_call_v2"
        const val KEY_LAST_ENDED = "last_ended_v2"
        const val MAX_RECORDS = 20
        val LOCK = Any()
    }
}

internal data class NightSleepEnded(
    val revision: String,
    val restoreAtMillis: Long,
)

/** 正在振铃、等待通话结束后核对是否未接的一通家人来电。 */
internal data class PendingNightCall(
    val revision: String,
    val number: String,
    val startedAtMillis: Long,
) {
    fun encode(): String = listOf(
        base64(revision),
        startedAtMillis.toString(),
        base64(number),
    ).joinToString("|")

    companion object {
        fun decode(raw: String?): PendingNightCall? {
            if (raw.isNullOrBlank()) return null
            val parts = raw.split('|')
            if (parts.size != 3) return null
            val revision = unbase64(parts[0])?.takeIf { it.isNotBlank() } ?: return null
            val started = parts[1].toLongOrNull() ?: return null
            if (started <= 0L) return null
            val number = unbase64(parts[2])?.takeIf { it.isNotBlank() } ?: return null
            return PendingNightCall(revision, number, started)
        }
    }
}

/** 供本人查看的一通已确认家人未接，不含原始号码。 */
internal data class NightMissedRecord(
    val revision: String,
    val callKey: String,
    val numberId: String,
    val occurredAtMillis: Long,
    val reminderNote: String?,
) {
    fun encode(): String = listOf(
        base64(revision),
        base64(callKey),
        base64(numberId),
        occurredAtMillis.toString(),
        base64(reminderNote.orEmpty()),
    ).joinToString("|")

    companion object {
        fun decode(raw: String?): NightMissedRecord? {
            if (raw.isNullOrBlank()) return null
            val parts = raw.split('|')
            if (parts.size != 5) return null
            val revision = unbase64(parts[0])?.takeIf { it.isNotBlank() } ?: return null
            val callKey = unbase64(parts[1])?.takeIf { it.isNotBlank() } ?: return null
            val numberId = unbase64(parts[2])?.takeIf { it.isNotBlank() } ?: return null
            val occurred = parts[3].toLongOrNull() ?: return null
            if (occurred <= 0L) return null
            return NightMissedRecord(
                revision = revision,
                callKey = callKey,
                numberId = numberId,
                occurredAtMillis = occurred,
                reminderNote = unbase64(parts[4])?.takeIf { it.isNotBlank() },
            )
        }
    }
}

private fun base64(value: String): String =
    Base64.getUrlEncoder().withoutPadding().encodeToString(value.toByteArray(Charsets.UTF_8))

private fun unbase64(value: String): String? = try {
    String(Base64.getUrlDecoder().decode(value), Charsets.UTF_8)
} catch (_: IllegalArgumentException) {
    null
}
