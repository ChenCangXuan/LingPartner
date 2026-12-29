package com.dshpartner.dshpartner.schedule

import android.content.Context

internal class PhoneScheduleCoordinator private constructor(
    private val engine: PhoneScheduleEngine,
) {
    fun list(): PhoneScheduleResult<List<Map<String, Any?>>> =
        when (val result = engine.list()) {
            is PhoneScheduleResult.Success ->
                PhoneScheduleResult.Success(result.value.map(PhoneScheduleRow::toMap))
            is PhoneScheduleResult.Failure -> result
        }

    fun save(arguments: Any?): PhoneScheduleResult<Map<String, Any?>> {
        val raw = arguments as? Map<*, *>
            ?: return PhoneScheduleResult.Failure(PhoneScheduleError.INVALID)
        return when (val result = engine.save(raw)) {
            is PhoneScheduleResult.Success -> PhoneScheduleResult.Success(result.value.toMap())
            is PhoneScheduleResult.Failure -> result
        }
    }

    fun remove(arguments: Any?): PhoneScheduleResult<Boolean> {
        val raw = arguments as? Map<*, *>
            ?: return PhoneScheduleResult.Failure(PhoneScheduleError.INVALID)
        return engine.remove(raw)
    }

    fun reconcile(reason: ReconcileReason): PhoneScheduleResult<Unit> =
        engine.reconcile(reason)

    fun onAlarm(trigger: PhoneScheduleTrigger): PhoneScheduleTriggerOutcome =
        engine.deliverMinute(trigger)

    companion object {
        @Volatile
        private var instance: PhoneScheduleCoordinator? = null

        fun get(context: Context): PhoneScheduleCoordinator {
            instance?.let { return it }
            synchronized(this) {
                instance?.let { return it }
                val appContext = context.applicationContext
                val created = PhoneScheduleCoordinator(
                    PhoneScheduleEngine(
                        store = SharedPreferencesPhoneScheduleStore(appContext),
                        clock = AndroidPhoneScheduleClock(),
                        alarmPort = AndroidPhoneScheduleAlarmPort(appContext),
                        notificationPort = AndroidPhoneScheduleNotificationPort(appContext),
                        newToken = { java.util.UUID.randomUUID().toString() },
                    ),
                )
                instance = created
                return created
            }
        }
    }
}
