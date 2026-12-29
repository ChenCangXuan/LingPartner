package com.dshpartner.dshpartner.schedule

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import com.dshpartner.dshpartner.R
import java.time.ZoneId

internal class AndroidPhoneScheduleClock : PhoneScheduleClock {
    override fun nowMillis(): Long = System.currentTimeMillis()

    override fun zoneId(): ZoneId = ZoneId.systemDefault()
}

internal class SharedPreferencesPhoneScheduleStore(
    context: Context,
) : PhoneScheduleStore {
    private val preferences = context.applicationContext.getSharedPreferences(
        PREFERENCES_NAME,
        Context.MODE_PRIVATE,
    )

    override fun read(): PhoneScheduleStoreRead = try {
        val encoded = preferences.getString(KEY_STATE, null)
        if (encoded == null) {
            PhoneScheduleStoreRead.Present(PhoneScheduleStoreState())
        } else {
            PhoneScheduleCodec.decode(encoded)?.let(PhoneScheduleStoreRead::Present)
                ?: PhoneScheduleStoreRead.Corrupt
        }
    } catch (_: ClassCastException) {
        PhoneScheduleStoreRead.Corrupt
    } catch (_: Exception) {
        PhoneScheduleStoreRead.Unavailable
    }

    override fun write(state: PhoneScheduleStoreState): Boolean = try {
        val encoded = PhoneScheduleCodec.encode(state)
        preferences.edit().putString(KEY_STATE, encoded).commit()
    } catch (_: Exception) {
        false
    }

    private companion object {
        const val PREFERENCES_NAME = "phone_schedule_native"
        const val KEY_STATE = "state_v1"
    }
}

internal class AndroidPhoneScheduleAlarmPort(
    context: Context,
) : PhoneScheduleAlarmPort {
    private val appContext = context.applicationContext
    private val alarmManager: AlarmManager?
        get() = appContext.getSystemService(Context.ALARM_SERVICE) as? AlarmManager

    override fun readiness(): AlarmReadiness {
        val manager = alarmManager ?: return AlarmReadiness.UNAVAILABLE
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return AlarmReadiness.READY
        return try {
            if (manager.canScheduleExactAlarms()) {
                AlarmReadiness.READY
            } else {
                AlarmReadiness.ALARMS
            }
        } catch (_: SecurityException) {
            AlarmReadiness.ALARMS
        } catch (_: Exception) {
            AlarmReadiness.UNAVAILABLE
        }
    }

    override fun schedule(pending: PendingAlarm): AlarmWriteResult {
        val manager = alarmManager ?: return AlarmWriteResult.UNAVAILABLE
        if (readiness() != AlarmReadiness.READY) return AlarmWriteResult.ALARMS
        return try {
            val operation = PendingIntent.getBroadcast(
                appContext,
                ALARM_REQUEST_CODE,
                triggerIntent(pending),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            manager.setExactAndAllowWhileIdle(
                AlarmManager.RTC_WAKEUP,
                pending.triggerAtMillis,
                operation,
            )
            AlarmWriteResult.OK
        } catch (_: SecurityException) {
            AlarmWriteResult.ALARMS
        } catch (_: Exception) {
            AlarmWriteResult.UNAVAILABLE
        }
    }

    override fun cancel() {
        val manager = alarmManager ?: return
        try {
            val operation = PendingIntent.getBroadcast(
                appContext,
                ALARM_REQUEST_CODE,
                triggerIntent(null),
                PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
            ) ?: return
            manager.cancel(operation)
            operation.cancel()
        } catch (_: Exception) {
            Unit
        }
    }

    private fun triggerIntent(pending: PendingAlarm?): Intent =
        Intent(appContext, PhoneScheduleAlarmReceiver::class.java).apply {
            action = PhoneScheduleIntent.ACTION_FIRE
            if (pending != null) {
                putExtra(PhoneScheduleIntent.EXTRA_SCHEDULE_ID, pending.scheduleId)
                putExtra(PhoneScheduleIntent.EXTRA_REVISION, pending.revision)
                putExtra(PhoneScheduleIntent.EXTRA_TRIGGER_AT, pending.triggerAtMillis)
                putExtra(PhoneScheduleIntent.EXTRA_TRIGGER_TOKEN, pending.token)
            }
        }

    private companion object {
        const val ALARM_REQUEST_CODE = 0x4853
    }
}

internal class AndroidPhoneScheduleNotificationPort(
    context: Context,
) : PhoneScheduleNotificationPort {
    private val appContext = context.applicationContext
    private val notificationManager: NotificationManager?
        get() = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager

    override fun readiness(): NotificationReadiness = checkReadiness(createChannel = true)

    private fun checkReadiness(createChannel: Boolean): NotificationReadiness {
        val manager = notificationManager ?: return NotificationReadiness.UNAVAILABLE
        return try {
            if (!notificationsEnabled(manager)) return NotificationReadiness.NOTIFICATIONS
            val existing = manager.getNotificationChannel(CHANNEL_ID)
            val channel = if (existing != null || !createChannel) {
                existing
            } else {
                manager.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_ID,
                        CHANNEL_NAME,
                        NotificationManager.IMPORTANCE_DEFAULT,
                    ).apply {
                        description = CHANNEL_DESCRIPTION
                        lockscreenVisibility = Notification.VISIBILITY_SECRET
                        enableVibration(true)
                    },
                )
                manager.getNotificationChannel(CHANNEL_ID)
            }
            when {
                channel == null -> NotificationReadiness.NOTIFICATIONS
                channel.importance == NotificationManager.IMPORTANCE_NONE ->
                    NotificationReadiness.NOTIFICATIONS
                else -> NotificationReadiness.READY
            }
        } catch (_: SecurityException) {
            NotificationReadiness.NOTIFICATIONS
        } catch (_: Exception) {
            NotificationReadiness.UNAVAILABLE
        }
    }

    override fun submit(
        schedule: StoredSchedule,
        @Suppress("UNUSED_PARAMETER") trigger: PhoneScheduleTrigger,
    ): NotificationSubmission {
        val manager = notificationManager ?: return NotificationSubmission.BLOCKED
        if (checkReadiness(createChannel = false) != NotificationReadiness.READY) {
            return NotificationSubmission.BLOCKED
        }
        return try {
            manager.notify(
                schedule.id,
                PhoneScheduleIds.notificationId(schedule.id),
                buildNotification(schedule),
            )
            NotificationSubmission.SUBMITTED
        } catch (_: SecurityException) {
            NotificationSubmission.BLOCKED
        } catch (_: Exception) {
            NotificationSubmission.FAILED
        }
    }

    private fun notificationsEnabled(manager: NotificationManager): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            appContext.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        if (!manager.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && manager.areNotificationsPaused()) {
            return false
        }
        return true
    }

    private fun buildNotification(schedule: StoredSchedule): Notification {
        val publicVersion = Notification.Builder(appContext, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentTitle(PUBLIC_TITLE)
            .setContentText(PUBLIC_TEXT)
            .setVisibility(Notification.VISIBILITY_SECRET)
            .build()
        val builder = Notification.Builder(appContext, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentTitle(schedule.title)
            .setVisibility(Notification.VISIBILITY_SECRET)
            .setPublicVersion(publicVersion)
            .setCategory(Notification.CATEGORY_REMINDER)
            .setAutoCancel(true)
            .setOnlyAlertOnce(false)
            .setShowWhen(true)
            .setWhen(System.currentTimeMillis())
            .setContentIntent(openAppIntent())
        if (schedule.message.isNotBlank()) {
            builder.setContentText(schedule.message)
        }
        return builder.build()
    }

    private fun openAppIntent(): PendingIntent {
        val intent = Intent().apply {
            setClassName(appContext.packageName, MAIN_ACTIVITY_CLASS)
            addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        return PendingIntent.getActivity(
            appContext,
            OPEN_APP_REQUEST_CODE,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    internal companion object {
        const val CHANNEL_ID = "phone_schedule_reminders"
        private const val CHANNEL_NAME = "固定安排提醒"
        private const val CHANNEL_DESCRIPTION = "仅在设定的本机时间显示通知，锁屏隐藏内容"
        private const val PUBLIC_TITLE = "固定安排"
        private const val PUBLIC_TEXT = "解锁后查看"
        private const val MAIN_ACTIVITY_CLASS = "com.dshpartner.dshpartner.MainActivity"
        private const val OPEN_APP_REQUEST_CODE = 810_001
    }
}
