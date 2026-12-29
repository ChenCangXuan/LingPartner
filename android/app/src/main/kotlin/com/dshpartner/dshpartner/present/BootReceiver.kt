package com.dshpartner.dshpartner.present

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/// 设备重启接收器
///
/// 设备重启后所有 AlarmManager 闹钟会丢失。
/// 此接收器从 SharedPreferences 读取闹钟元数据，重新调度所有 pending 闹钟。
///
/// 注意：此接收器不在 Flutter Engine 上下文中，无法访问 Dart/Drift DB。
/// 闹钟元数据由 TaskAlarmService 通过 MethodChannel 写入 SharedPreferences。
class BootReceiver : BroadcastReceiver() {
    private val TAG = "BootReceiver"

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED &&
            intent.action != "android.intent.action.QUICKBOOT_POWERON" &&
            intent.action != "com.htc.intent.action.QUICKBOOT_POWERON" &&
            intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) {
            return
        }

        Log.i(TAG, "Boot completed")

        // ---- 第 1 步：重建伙伴宿主服务（K5，§7.11）----
        //
        // **必须放在所有 `return` 之前，且无条件执行。**
        // 闹钟重排（下面）是「任务提醒」能力，伙伴在场是产品前提——
        // 用户关掉任务提醒不代表他不想看见伙伴。两者绑在一起的话，
        // 「关一次提醒 → 重启后伙伴消失」，而用户不会把这两件事联系起来。
        //
        // 已实测（emulator-5630）：不重建时重启后 `PartnerHostService` 记录为 0、
        // 悬浮窗为 0；重建后恢复为 1。
        restorePartnerHostService(context)

        // 重排仍可核实的未来闹钟。
        Log.i(TAG, "Rescheduling task alarms")

        val settings = TaskAlarmPrefs.getSettings(context)
        if (!settings.enabled) {
            Log.i(TAG, "Task alarm disabled, skipping reschedule")
            return
        }

        val alarms = TaskAlarmPrefs.getPendingAlarms(context)
        if (alarms.isEmpty()) {
            Log.i(TAG, "No pending alarms to reschedule")
            return
        }

        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val recovery = AlarmBootRecovery.plan(alarms, System.currentTimeMillis())
        if (recovery.registrations != alarms) {
            TaskAlarmPrefs.saveRecovered(context, recovery.registrations)
        }
        var rescheduled = 0

        if (recovery.rejected.isNotEmpty()) {
            Log.w(TAG, "Skipping invalid alarm entries: ${recovery.rejected.size}")
        }
        if (recovery.ambiguousAlarmIds.isNotEmpty()) {
            Log.w(TAG, "Skipping ambiguous alarm slots: ${recovery.ambiguousAlarmIds.joinToString()}")
        }
        if (recovery.expired.isNotEmpty()) {
            Log.d(TAG, "Skipping expired alarms: ${recovery.expired.size}")
        }

        // 归属不清或已过期的槽不补排，只恢复仍由原身份持有的未来登记。
        for (metadata in recovery.restore) {
            val alarmIntent = Intent(context, AlarmReceiver::class.java).apply {
                putExtra("alarmId", metadata.alarmId)
                putExtra("taskId", metadata.taskId)
                putExtra("title", metadata.title)
                putExtra("content", metadata.content)
                // 透传扩展字段（供 AlarmReceiver → PartnerWakeActivity 显示）
                putExtra("priority", metadata.priority)
                putExtra("dueDate", metadata.dueDate)
                putExtra("startTime", metadata.startTime)
                putExtra("endTime", metadata.endTime)
                putExtra("occurrenceId", metadata.occurrenceId)
                putExtra("alarmKind", metadata.alarmKind)
                metadata.previewTier?.let { putExtra(PartnerWakeActivity.EXTRA_PRIVACY_TIER, it) }
            }
            val pendingIntent = PendingIntent.getBroadcast(
                context,
                metadata.alarmId,
                alarmIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )

            try {
                val info = AlarmManager.AlarmClockInfo(metadata.triggerAtMillis, pendingIntent)
                alarmManager.setAlarmClock(info, pendingIntent)
                rescheduled++
            } catch (e: SecurityException) {
                Log.w(TAG, "setAlarmClock failed, trying setExactAndAllowWhileIdle: ${e.javaClass.simpleName}")
                try {
                    alarmManager.setExactAndAllowWhileIdle(
                        AlarmManager.RTC_WAKEUP, metadata.triggerAtMillis, pendingIntent
                    )
                    rescheduled++
                } catch (e2: SecurityException) {
                    Log.e(TAG, "Failed to reschedule alarm taskId=${metadata.taskId}: ${e2.javaClass.simpleName}")
                }
            }
        }

        Log.i(TAG, "Rescheduled $rescheduled/$alarms.size alarm(s)")
    }

    /**
     * 重建伙伴宿主服务（S7 的 K5）。
     *
     * **失败不抛**：开机广播里抛异常会被系统记成应用崩溃，
     * 而「伙伴没起来」本来就是个可恢复的状态（用户打开 App 就会重建）。
     * 记 warn 足够。
     *
     * 用 `startForegroundService`（API 26+）：`PartnerHostService` 是
     * specialUse FGS，必须在 5 秒内 `startForeground`——它在 `onCreate`
     * 第一行就做了。
     */
    private fun restorePartnerHostService(context: Context) {
        try {
            val intent = Intent(context, PartnerHostService::class.java)
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            Log.i(TAG, "PartnerHostService restore requested")
        } catch (error: Throwable) {
            // 典型原因：开机广播里后台启动受限（部分 ROM）。
            // 这在 K5 上是可恢复的——用户打开 App 会重建。
            Log.w(TAG, "PartnerHostService restore failed: ${error.javaClass.simpleName}")
        }
    }
}
