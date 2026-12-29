package com.dshpartner.dshpartner.sleep

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.provider.CallLog
import android.telephony.TelephonyManager

/**
 * 本机安睡事件入口：到时结束、开机重排、家人未接核对与稍后提醒。
 *
 * 全部判断只读应用私有存储；电脑关机、断网或 Flutter 引擎不在时照常成立。
 */
class NightMissedCallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            NightSleepAlarm.ACTION_EXPIRE -> expire(context)
            NightSleepAlarm.ACTION_SNOOZE -> snooze(context)
            NightSleepAlarm.ACTION_CONFIRM -> confirmMissed(context)
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            -> reschedule(context)
            TelephonyManager.ACTION_PHONE_STATE_CHANGED -> {
                if (NightSleepRuntime.store(context).readPendingCall() == null) return
                if (intent.getStringExtra(TelephonyManager.EXTRA_STATE) ==
                    TelephonyManager.EXTRA_STATE_IDLE
                ) {
                    // 通话记录可能晚于挂断广播写入，稍后再核对；排不上时立即核对一次。
                    if (!NightSleepAlarm.scheduleConfirm(context)) confirmMissed(context)
                }
            }
        }
    }

    private fun expire(context: Context) {
        val plan = NightSleepRuntime.plan(context) ?: return
        if (plan.activeAt(System.currentTimeMillis())) return
        NightSleepRuntime.store(context).finishPlan(plan.revision)
        NightSleepRuntime.onPlanChanged()
        NightSleepRuntime.clearPendingCall(context)
        NightSleepNotifications.cancel(context)
    }

    private fun snooze(context: Context) {
        val plan = NightSleepRuntime.plan(context) ?: return
        if (!plan.activeAt(System.currentTimeMillis())) return
        NightSleepNotifications.postMissed(context, snoozed = true)
    }

    private fun reschedule(context: Context) {
        val plan = NightSleepRuntime.plan(context) ?: return
        if (!plan.activeAt(System.currentTimeMillis())) {
            NightSleepRuntime.store(context).finishPlan(plan.revision)
            NightSleepRuntime.onPlanChanged()
            return
        }
        NightSleepAlarm.scheduleExpiry(context, plan.restoreAtMillis)
        NightSleepAlarm.cancelSnooze(context)
    }

    /** 空闲时按通话记录核对这一通是否真的未接，已接与拒接都不算。 */
    private fun confirmMissed(context: Context) {
        val store = NightSleepRuntime.store(context)
        val pending = store.readPendingCall() ?: return
        val plan = NightSleepRuntime.plan(context) ?: return
        if (context.checkSelfPermission(Manifest.permission.READ_CALL_LOG) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            store.clearPendingCall()
            return
        }
        val entries = ArrayList<NightCallLogEntry>(4)
        try {
            context.contentResolver.query(
                CallLog.Calls.CONTENT_URI,
                arrayOf(
                    CallLog.Calls._ID,
                    CallLog.Calls.NUMBER,
                    CallLog.Calls.TYPE,
                    CallLog.Calls.DATE,
                ),
                CallLog.Calls.DATE + ">=?",
                arrayOf((pending.startedAtMillis - 60_000L).toString()),
                CallLog.Calls.DATE + " DESC",
            )?.use { cursor ->
                while (cursor.moveToNext() && entries.size < 4) {
                    entries.add(
                        NightCallLogEntry(
                            id = cursor.getLong(0),
                            number = cursor.getString(1),
                            type = cursor.getInt(2),
                            dateMillis = cursor.getLong(3),
                        ),
                    )
                }
            }
        } catch (_: Throwable) {
            return
        }
        store.clearPendingCall()
        val match = entries.firstOrNull {
            NightMissedCallMatcher.matches(pending, plan, it)
        } ?: return
        val decision = NightSleepRuntime.missed(
            context,
            match.number,
            match.id.toString(),
            match.dateMillis,
        ) ?: return
        if (!decision.remind) return
        val callKey = decision.callKey ?: return
        val numberId = plan.idFor(match.number) ?: return
        val record = NightMissedRecord(
            revision = plan.revision,
            callKey = callKey,
            numberId = numberId,
            occurredAtMillis = match.dateMillis,
            reminderNote = null,
        )
        if (!store.recordMissed(plan.revision, record)) {
            store.releaseReminder(plan.revision, callKey)
            return
        }
        if (!NightSleepNotifications.postMissed(context)) {
            store.recordMissed(
                plan.revision,
                record.copy(reminderNote = "系统没有接受提醒，请检查通知权限。"),
            )
        }
    }
}
