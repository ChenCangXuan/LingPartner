package com.dshpartner.dshpartner.schedule

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class PhoneScheduleAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val component = intent.component
        val packageName = context.packageName
        if (!PhoneScheduleTriggerPolicy.acceptsExplicitOwnIntent(
                packageName = packageName,
                componentPackage = component?.packageName,
                componentClass = component?.className,
                action = intent.action,
            )
        ) {
            return
        }
        if (!intent.hasExtra(PhoneScheduleIntent.EXTRA_SCHEDULE_ID) ||
            !intent.hasExtra(PhoneScheduleIntent.EXTRA_REVISION) ||
            !intent.hasExtra(PhoneScheduleIntent.EXTRA_TRIGGER_AT) ||
            !intent.hasExtra(PhoneScheduleIntent.EXTRA_TRIGGER_TOKEN)
        ) {
            return
        }
        val scheduleId = intent.getStringExtra(PhoneScheduleIntent.EXTRA_SCHEDULE_ID)
        val revision = intent.getIntExtra(PhoneScheduleIntent.EXTRA_REVISION, -1)
        val triggerAtMillis = intent.getLongExtra(
            PhoneScheduleIntent.EXTRA_TRIGGER_AT,
            Long.MIN_VALUE,
        )
        val token = intent.getStringExtra(PhoneScheduleIntent.EXTRA_TRIGGER_TOKEN)
        if (scheduleId.isNullOrBlank() ||
            revision < 1 ||
            triggerAtMillis <= 0L ||
            token.isNullOrBlank()
        ) {
            return
        }
        PhoneScheduleCoordinator.get(context.applicationContext).onAlarm(
            PhoneScheduleTrigger(
                scheduleId = scheduleId,
                revision = revision,
                triggerAtMillis = triggerAtMillis,
                token = token,
            ),
        )
    }
}

class PhoneScheduleSystemReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val reason = when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            ACTION_QUICKBOOT_POWERON,
            ACTION_HTC_QUICKBOOT_POWERON,
            -> ReconcileReason.BOOT

            "android.app.action.SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED" ->
                ReconcileReason.RESUME
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_DATE_CHANGED,
            -> ReconcileReason.TIME_CHANGED

            Intent.ACTION_TIMEZONE_CHANGED -> ReconcileReason.TIMEZONE_CHANGED
            Intent.ACTION_MY_PACKAGE_REPLACED -> ReconcileReason.PACKAGE_REPLACED
            else -> return
        }
        if (!PhoneSchedulePolicy.isProductionPersonal(context.packageName)) return
        PhoneScheduleCoordinator.get(context.applicationContext).reconcile(reason)
    }

    private companion object {
        const val ACTION_QUICKBOOT_POWERON = "android.intent.action.QUICKBOOT_POWERON"
        const val ACTION_HTC_QUICKBOOT_POWERON = "com.htc.intent.action.QUICKBOOT_POWERON"
    }
}
