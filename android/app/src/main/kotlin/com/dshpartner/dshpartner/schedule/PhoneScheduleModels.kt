package com.dshpartner.dshpartner.schedule

import java.time.ZoneId

internal object PhoneScheduleProtocol {
    const val CHANNEL = "dshpartner/phone_schedule"
    const val LIST = "list"
    const val SAVE = "save"
    const val REMOVE = "remove"

    const val ID = "id"
    const val REVISION = "revision"
    const val TITLE = "title"
    const val MESSAGE = "message"
    const val MINUTE_OF_DAY = "minuteOfDay"
    const val WEEKDAYS = "weekdays"
    const val ENABLED = "enabled"
    const val NEXT_MILLIS = "nextMillis"
    const val LAST_OUTCOME = "lastOutcome"
}

internal object PhoneScheduleLimit {
    const val TITLE_CODE_POINTS = 24
    const val MESSAGE_CODE_POINTS = 120
    const val MINUTE_OF_DAY_MAX = 24 * 60 - 1
    const val GRACE_MILLIS = 60_000L
}

internal enum class PhoneScheduleError(val wire: String) {
    INVALID("invalid"),
    CONFLICT("conflict"),
    NOTIFICATIONS("notifications"),
    ALARMS("alarms"),
    UNAVAILABLE("unavailable"),
}

internal sealed class PhoneScheduleResult<out T> {
    data class Success<T>(val value: T) : PhoneScheduleResult<T>()
    data class Failure(val error: PhoneScheduleError) : PhoneScheduleResult<Nothing>()
}

internal object PhoneScheduleOutcome {
    const val SUBMITTED = "submitted"
    const val MISSED = "missed"
    const val BLOCKED = "blocked"
    const val FAILED = "failed"
    const val UNCONFIRMED = "unconfirmed"

    val all: Set<String> = setOf(SUBMITTED, MISSED, BLOCKED, FAILED, UNCONFIRMED)
}

internal object PhoneSchedulePolicy {
    const val PRODUCTION_PERSONAL_PACKAGE = "com.dshpartner.dshpartner"

    fun isProductionPersonal(packageName: String?): Boolean =
        packageName == PRODUCTION_PERSONAL_PACKAGE
}

internal object PhoneScheduleIds {
    private const val PREFIX = "schedule-"
    private const val NOTIFICATION_BASE = 710_000
    private const val NOTIFICATION_SPAN = 90_000

    fun allocate(sequence: Long): String = "$PREFIX$sequence"

    fun notificationId(scheduleId: String): Int {
        val sequence = scheduleId.removePrefix(PREFIX).toLongOrNull() ?: 0L
        return NOTIFICATION_BASE + Math.floorMod(sequence, NOTIFICATION_SPAN.toLong()).toInt()
    }
}

internal data class PhoneScheduleRow(
    val id: String,
    val revision: Int,
    val title: String,
    val message: String,
    val minuteOfDay: Int,
    val weekdays: List<Int>,
    val enabled: Boolean,
    val nextMillis: Long?,
    val lastOutcome: String?,
    val blockedBy: String? = null,
) {
    fun toMap(): Map<String, Any?> = linkedMapOf(
        PhoneScheduleProtocol.ID to id,
        PhoneScheduleProtocol.REVISION to revision,
        PhoneScheduleProtocol.TITLE to title,
        PhoneScheduleProtocol.MESSAGE to message,
        PhoneScheduleProtocol.MINUTE_OF_DAY to minuteOfDay,
        PhoneScheduleProtocol.WEEKDAYS to weekdays.toList(),
        PhoneScheduleProtocol.ENABLED to enabled,
        PhoneScheduleProtocol.NEXT_MILLIS to nextMillis,
        PhoneScheduleProtocol.LAST_OUTCOME to lastOutcome,
    ).apply {
        if (blockedBy != null) put("blockedBy", blockedBy)
    }
}

internal data class StoredSchedule(
    val id: String,
    val revision: Int,
    val title: String,
    val message: String,
    val minuteOfDay: Int,
    val weekdays: List<Int>,
    val enabled: Boolean,
    val nextMillis: Long?,
    val lastOutcome: String?,
) {
    fun toRow(): PhoneScheduleRow = PhoneScheduleRow(
        id = id,
        revision = revision,
        title = title,
        message = message,
        minuteOfDay = minuteOfDay,
        weekdays = weekdays,
        enabled = enabled,
        nextMillis = nextMillis,
        lastOutcome = lastOutcome,
    )
}

internal data class PendingAlarm(
    val scheduleId: String,
    val revision: Int,
    val triggerAtMillis: Long,
    val token: String,
)

internal data class PhoneScheduleStoreState(
    val schedules: List<StoredSchedule> = emptyList(),
    val pendingAlarm: PendingAlarm? = null,
    val nextSequence: Long = 1L,
)

internal data class SaveScheduleRequest(
    val id: String,
    val revision: Int,
    val title: String,
    val message: String,
    val minuteOfDay: Int,
    val weekdays: List<Int>,
    val enabled: Boolean,
)

internal data class RemoveScheduleRequest(
    val id: String,
    val revision: Int,
)

internal data class PhoneScheduleTrigger(
    val scheduleId: String,
    val revision: Int,
    val triggerAtMillis: Long,
    val token: String,
)

internal enum class PhoneScheduleTriggerOutcome {
    IGNORED,
    EARLY,
    MISSED,
    SUBMITTED,
    BLOCKED,
    FAILED,
    UNAVAILABLE,
}

internal enum class ReconcileReason {
    APP_START,
    RESUME,
    BOOT,
    TIME_CHANGED,
    TIMEZONE_CHANGED,
    PACKAGE_REPLACED,
    MANUAL,
}

internal enum class AlarmReadiness {
    READY,
    ALARMS,
    UNAVAILABLE,
}

internal enum class AlarmWriteResult {
    OK,
    ALARMS,
    UNAVAILABLE,
}

internal enum class NotificationReadiness {
    READY,
    NOTIFICATIONS,
    UNAVAILABLE,
}

internal enum class NotificationSubmission {
    SUBMITTED,
    BLOCKED,
    FAILED,
}

internal sealed class PhoneScheduleStoreRead {
    data class Present(val state: PhoneScheduleStoreState) : PhoneScheduleStoreRead()
    object Corrupt : PhoneScheduleStoreRead()
    object Unavailable : PhoneScheduleStoreRead()
}

internal interface PhoneScheduleStore {
    fun read(): PhoneScheduleStoreRead
    fun write(state: PhoneScheduleStoreState): Boolean
}

internal interface PhoneScheduleAlarmPort {
    fun readiness(): AlarmReadiness
    fun schedule(pending: PendingAlarm): AlarmWriteResult
    fun cancel()
}

internal interface PhoneScheduleNotificationPort {
    fun readiness(): NotificationReadiness
    fun submit(
        schedule: StoredSchedule,
        trigger: PhoneScheduleTrigger,
    ): NotificationSubmission
}

internal interface PhoneScheduleClock {
    fun nowMillis(): Long
    fun zoneId(): ZoneId
}

internal object PhoneScheduleValidation {
    fun codePointLength(value: String): Int = value.codePointCount(0, value.length)

    fun validTitle(value: String): Boolean =
        value.isNotBlank() && codePointLength(value) <= PhoneScheduleLimit.TITLE_CODE_POINTS

    fun validMessage(value: String): Boolean =
        codePointLength(value) <= PhoneScheduleLimit.MESSAGE_CODE_POINTS

    fun validMinuteOfDay(value: Int): Boolean = value in 0..PhoneScheduleLimit.MINUTE_OF_DAY_MAX

    fun validWeekdays(value: List<Int>): Boolean =
        value.isNotEmpty() &&
            value.size <= 7 &&
            value.all { it in 1..7 } &&
            value.distinct().size == value.size

    fun canonicalWeekdays(value: List<Int>): List<Int> = value.sorted()
}

internal object PhoneScheduleIntent {
    const val ACTION_FIRE = "com.dshpartner.dshpartner.schedule.action.FIRE"
    const val EXTRA_SCHEDULE_ID = "phone_schedule_id"
    const val EXTRA_REVISION = "phone_schedule_revision"
    const val EXTRA_TRIGGER_AT = "phone_schedule_trigger_at"
    const val EXTRA_TRIGGER_TOKEN = "phone_schedule_trigger_token"
    const val RECEIVER_CLASS = "com.dshpartner.dshpartner.schedule.PhoneScheduleAlarmReceiver"
}

internal object PhoneScheduleTriggerPolicy {
    fun acceptsExplicitOwnIntent(
        packageName: String,
        componentPackage: String?,
        componentClass: String?,
        action: String?,
    ): Boolean =
        PhoneSchedulePolicy.isProductionPersonal(packageName) &&
            componentPackage == packageName &&
            componentClass == PhoneScheduleIntent.RECEIVER_CLASS &&
            action == PhoneScheduleIntent.ACTION_FIRE
}

internal object PhoneScheduleRequestParser {
    fun parseSave(raw: Map<*, *>?): SaveScheduleRequest? {
        if (raw == null) return null
        val id = raw[PhoneScheduleProtocol.ID] as? String ?: return null
        val revision = exactInt(raw[PhoneScheduleProtocol.REVISION]) ?: return null
        val title = raw[PhoneScheduleProtocol.TITLE] as? String ?: return null
        val message = raw[PhoneScheduleProtocol.MESSAGE] as? String ?: return null
        val minuteOfDay = exactInt(raw[PhoneScheduleProtocol.MINUTE_OF_DAY]) ?: return null
        val rawWeekdays = raw[PhoneScheduleProtocol.WEEKDAYS] as? List<*> ?: return null
        val enabled = raw[PhoneScheduleProtocol.ENABLED] as? Boolean ?: return null

        if (revision < 0) return null
        if (!PhoneScheduleValidation.validTitle(title)) return null
        if (!PhoneScheduleValidation.validMessage(message)) return null
        if (!PhoneScheduleValidation.validMinuteOfDay(minuteOfDay)) return null

        val weekdays = rawWeekdays.map { exactInt(it) ?: return null }
        if (!PhoneScheduleValidation.validWeekdays(weekdays)) return null

        return SaveScheduleRequest(
            id = id,
            revision = revision,
            title = title,
            message = message,
            minuteOfDay = minuteOfDay,
            weekdays = PhoneScheduleValidation.canonicalWeekdays(weekdays),
            enabled = enabled,
        )
    }

    fun parseRemove(raw: Map<*, *>?): RemoveScheduleRequest? {
        if (raw == null) return null
        val id = raw[PhoneScheduleProtocol.ID] as? String ?: return null
        val revision = exactInt(raw[PhoneScheduleProtocol.REVISION]) ?: return null
        if (id.isBlank() || revision < 0) return null
        return RemoveScheduleRequest(id = id, revision = revision)
    }

    private fun exactInt(value: Any?): Int? = when (value) {
        is Byte -> value.toInt()
        is Short -> value.toInt()
        is Int -> value
        is Long -> if (value in Int.MIN_VALUE..Int.MAX_VALUE) value.toInt() else null
        else -> null
    }
}
