package com.dshpartner.dshpartner.sleep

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
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.R

/**
 * 安睡本机闹钟：只用于到点结束计划和家人未接的一次提醒。
 *
 * 不修改系统音量、铃声、振动或网络；结束只撤销本应用自己的计划。
 */
internal object NightSleepAlarm {
    const val ACTION_EXPIRE = "com.dshpartner.dshpartner.night_sleep.EXPIRE"
    const val ACTION_SNOOZE = "com.dshpartner.dshpartner.night_sleep.SNOOZE"
    const val ACTION_CONFIRM = "com.dshpartner.dshpartner.night_sleep.CONFIRM_MISSED"
    const val SNOOZE_DELAY_MILLIS = 10 * 60_000L
    private const val CONFIRM_DELAY_MILLIS = 8_000L
    private const val REQUEST_EXPIRE = 820_041
    private const val REQUEST_SNOOZE = 820_042
    private const val REQUEST_CONFIRM = 820_043

    fun scheduleExpiry(context: Context, restoreAtMillis: Long): Boolean =
        schedule(context, ACTION_EXPIRE, REQUEST_EXPIRE, restoreAtMillis)

    fun cancelExpiry(context: Context) = cancel(context, ACTION_EXPIRE, REQUEST_EXPIRE)

    fun scheduleSnooze(context: Context): Boolean = schedule(
        context,
        ACTION_SNOOZE,
        REQUEST_SNOOZE,
        System.currentTimeMillis() + SNOOZE_DELAY_MILLIS,
    )

    fun cancelSnooze(context: Context) = cancel(context, ACTION_SNOOZE, REQUEST_SNOOZE)

    /** 通话刚结束时通话记录可能还没写好，短延迟再核对一次。 */
    fun scheduleConfirm(context: Context): Boolean = schedule(
        context,
        ACTION_CONFIRM,
        REQUEST_CONFIRM,
        System.currentTimeMillis() + CONFIRM_DELAY_MILLIS,
    )

    fun cancelConfirm(context: Context) = cancel(context, ACTION_CONFIRM, REQUEST_CONFIRM)

    private fun schedule(
        context: Context,
        action: String,
        request: Int,
        triggerAtMillis: Long,
    ): Boolean {
        if (triggerAtMillis <= System.currentTimeMillis()) return false
        val manager = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return false
        val operation = operation(context, action, request)
        return try {
            if (canExact(manager)) {
                manager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMillis, operation)
            } else {
                manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMillis, operation)
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun canExact(manager: AlarmManager): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            try {
                manager.canScheduleExactAlarms()
            } catch (_: Throwable) {
                false
            }

    private fun operation(context: Context, action: String, request: Int): PendingIntent =
        PendingIntent.getBroadcast(
            context,
            request,
            Intent(context, NightMissedCallReceiver::class.java).setAction(action),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

    private fun cancel(context: Context, action: String, request: Int) {
        val manager = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val operation = PendingIntent.getBroadcast(
            context,
            request,
            Intent(context, NightMissedCallReceiver::class.java).setAction(action),
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
        ) ?: return
        try {
            manager.cancel(operation)
            operation.cancel()
        } catch (_: Throwable) {
            Unit
        }
    }
}

/** 家人未接只发一条本机通知；锁屏隐藏身份，点开由本人决定是否回拨。 */
internal object NightSleepNotifications {
    private const val CHANNEL_ID = "night_sleep_missed"
    private const val NOTIFICATION_ID = 820_031
    private const val OPEN_APP_REQUEST = 820_051

    fun postMissed(context: Context, snoozed: Boolean = false): Boolean {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return false
        if (!available(context)) return false
        return try {
            val channel = manager.getNotificationChannel(CHANNEL_ID) ?: NotificationChannel(
                CHANNEL_ID,
                "家人未接提醒",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "安睡期间家人未接只提醒一次，锁屏隐藏身份"
                lockscreenVisibility = Notification.VISIBILITY_SECRET
                enableVibration(true)
                manager.createNotificationChannel(this)
            }
            if (channel.importance == NotificationManager.IMPORTANCE_NONE) return false
            val public = Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_dsh)
                .setContentTitle("家人来电未接")
                .setContentText("解锁后查看")
                .setVisibility(Notification.VISIBILITY_SECRET)
                .build()
            val builder = Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_dsh)
                .setContentTitle("家人来电未接")
                .setContentText(if (snoozed) "你约的提醒" else "解锁后查看，是否回拨由你决定")
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setPublicVersion(public)
                .setCategory(Notification.CATEGORY_MISSED_CALL)
                .setAutoCancel(true)
                .setContentIntent(openApp(context))
            manager.notify(NOTIFICATION_ID, builder.build())
            true
        } catch (_: Throwable) {
            false
        }
    }

    fun cancel(context: Context) {
        try {
            (context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager)
                ?.cancel(NOTIFICATION_ID)
        } catch (_: Throwable) {
            Unit
        }
    }

    /** 未接提醒能否送达，用于界面如实显示受限原因。 */
    fun available(context: Context): Boolean {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        return try {
            manager.areNotificationsEnabled()
        } catch (_: Throwable) {
            false
        }
    }

    private fun openApp(context: Context): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        return PendingIntent.getActivity(
            context,
            OPEN_APP_REQUEST,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}
