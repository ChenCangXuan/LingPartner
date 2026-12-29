package com.dshpartner.dshpartner.present

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 任务提醒闹钟通道（契约 `12` §12.4.2「投递通道」段；验收 T4）。
 *
 * ## 为什么必须有这一条通道
 *
 * Dart 侧的 `ReminderCoordinator` 能算出「哪个任务在哪个时刻该响」，
 * 但**算出来的槽没有消费者**——那就等于提醒功能不存在：
 * 账本里有行、界面上什么都没有。本通道把槽变成真正的 `setAlarmClock`，
 * 并且在触发后走已实测过的唤醒链
 * （`AlarmReceiver` → `PartnerWakeActivity`，`07` §7.8.2A）。
 *
 * ## 为什么元数据也要落 SharedPreferences
 *
 * `AlarmManager` 的闹钟**在设备重启后全部丢失**。`BootReceiver` 是唯一能在
 * 没有任何进程存活时把闹钟重排回来的地方，而它跑在广播里、拿不到 Drift 库
 * （数据库在 App 私有目录，但广播进程没有 Flutter 引擎，无法执行 SQL）。
 * 所以排程时同步写一份元数据（`TaskAlarmPrefs`），这是重启后能恢复的唯一依据。
 *
 * ## 三条纪律
 *
 * 1. **失败返回稳定码，不抛**：调用方是提醒重算，抛出去会让整轮重算失败，
 *    而「一个闹钟排不上」不该让别的任务也不响。
 * 2. **`setAlarmClock` 优先，`setExactAndAllowWhileIdle` 兜底**：
 *    前者享有 DND 穿透与状态栏图标（用户可感知的「这是闹钟」）；
 *    后者是 Android 14 收紧精确闹钟权限后的可用路径。
 * 3. **取消不依赖排程是否成功**：先取消再排是幂等的要求（§12.4.1
 *    「调用方先取消旧排程」），取消一个不存在的闹钟必须是无害的。
 */
object TaskAlarmChannel {
    const val CHANNEL = "dshpartner/task_alarm"

    private const val TAG = "TaskAlarmChannel"

    @Volatile
    private var channel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    fun register(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, CHANNEL)
        channel = ch
        ch.setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            when (call.method) {
                "schedule" -> result.success(schedule(call))
                "cancel" -> result.success(cancel(call))
                "cancelAll" -> result.success(cancelAll(call))
                "wakePreview", "setWakePreview" -> {
                    val context = PartnerHostService.appContext
                    if (context == null) {
                        result.error("unavailable", "App context unavailable", null)
                        return@setMethodCallHandler
                    }
                    try {
                        if (call.method == "setWakePreview") {
                            val enabled = requireNotNull(call.argument<Boolean>("show"))
                            check(WakePreviewSettings.save(context, enabled))
                        }
                        result.success(WakePreviewSettings.state(context))
                    } catch (_: Exception) {
                        result.error("wake-preview-unavailable", "Cannot read or save preference", null)
                    }
                }
                "isPresented" -> {
                    val ctx = PartnerHostService.appContext
                    val key = call.argument<String>("occurrenceId").orEmpty()
                    result.success(ctx != null && key.isNotEmpty() && TaskAlarmPrefs.isPresented(ctx, key))
                }
                "isScheduled" -> {
                    val ctx = PartnerHostService.appContext
                    val occurrenceId = call.argument<String>("occurrenceId").orEmpty()
                    val triggerAtMillis = call.argument<Long>("triggerAtMillis")
                    val alarmKey = call.argument<Int>("alarmKey")
                    if (ctx == null ||
                        occurrenceId.isEmpty() ||
                        triggerAtMillis == null ||
                        alarmKey == null
                    ) {
                        result.success(null)
                    } else {
                        result.success(
                            when (scheduledState(
                                ctx,
                                occurrenceId,
                                triggerAtMillis,
                                alarmKey,
                            )) {
                                ScheduledState.PRESENT -> true
                                ScheduledState.MISSING -> false
                                ScheduledState.UNKNOWN -> null
                            },
                        )
                    }
                }
                // **精确闹钟查询**（2026-11-08 补，链 5 报告第 4.3 项）。
                //
                // 修前 `canScheduleExactAlarms` 有实现但**没挂进这个 when**，
                // 且带着 `@Suppress("unused")`——于是 Dart 侧永远读不到真实
                // 能力。这不是显示问题，是**功能性 bug**：
                // `arbitration_context_builder.dart` 的 `exactAlarmAvailable`
                // 默认 true，仲裁以为能精确唤醒，锁屏卡排不上也判通过
                // （`OutreachArbiter`）。
                "canScheduleExactAlarms" -> {
                    // **拿不到 context 时返回 false，不是 true**：本方法的调用方
                    // （`arbitration_context_builder` 的 `exactAlarmAvailable`）
                    // 默认值是 true，所以这里一旦回 true，仲裁就会以为能精确唤醒
                    // ——那正是这条改动要修的「假通过」。失败方向必须是 false。
                    val ctx = PartnerHostService.appContext
                    result.success(ctx != null && canScheduleExactAlarms(ctx))
                }
                "requestExactAlarmPermission" -> {
                    val ctx = PartnerHostService.appContext
                    result.success(ctx != null && requestExactAlarmPermission(ctx))
                }
                else -> result.notImplemented()
            }
        }
    }

    /** 由任务 id 派生稳定的闹钟 id（同一任务永远同一个 id，取消才可能命中）。 */
    fun alarmIdFor(taskId: Int): Int = AlarmSlots.alarmIdFor(taskId)

    /**
     * 全天批量槽的合成 id。
     *
     * 真实任务 id 由 SQLite `AUTOINCREMENT` 从 1 起，0 空着；批量槽本身就是
     * 「一条通知聚合当天全部全天任务」，它的 `taskId` 在契约里是 null
     * （`12` §12.4.1 槽模型）。物理排程需要一个稳定 id，故用 0 表示它。
     */
    private const val BATCH_SLOT_ID = 0

    private fun schedule(call: MethodCall): Map<String, Any?> {
        val context = PartnerHostService.appContext
            ?: return failure("context-unavailable")
        // `alarmKey`：单任务槽 = taskId；全天批量槽 = 0。
        val taskId = call.argument<Int>("alarmKey") ?: return failure("alarm-key-missing")
        val triggerAtMillis = call.argument<Long>("triggerAtMillis")
            ?: return failure("trigger-at-missing")
        // 已经过去的触发点不该排：系统会立刻投递，用户看到一条「刚刚」的
        // 提醒，而他并没有在等这个。由 Dart 侧判「该不该补投」，
        // 本通道只做物理排程——这里拒掉是为了不让调用方的笔误变成骚扰。
        if (triggerAtMillis <= System.currentTimeMillis()) {
            return failure("trigger-at-past")
        }

        val title = call.argument<String>("title") ?: ""
        val content = call.argument<String>("content") ?: ""
        val occlusionId = call.argument<String>("occurrenceId") ?: ""
        val previewTier = if (call.hasArgument("privacyTier")) {
            WakePreview.restriction(call.argument<String>("privacyTier") ?: WakePreview.HIDE, null)
        } else null
        // 唤醒类别（[AlarmKinds] 三值）。**缺省按任务提醒**：旧调用方（只发
        // alarmKey/triggerAtMillis/title/content）一个字段都不用改，行为不变。
        // 给了就必须是三个已知值之一——写错一个字母的后果是静默退化成打扰，
        // 所以这里与 triggerAtMillis 同风格，用稳定失败码拒掉，不猜。
        val alarmKind = call.argument<String>("alarmKind") ?: AlarmKinds.TASK_REMINDER
        if (!AlarmKinds.isKnown(alarmKind)) {
            return failure("alarm-kind-invalid")
        }

        val alarmId = alarmIdFor(taskId)
        // **撞槽不抢占**：任务号超出物理槽数量时会与别的任务共用一个槽
        // （7 与 100007、批量 0 与 100000）。此时排程会把别人的闹钟顶掉，系统
        // 不报错，用户那边表现为「另一条提醒凭空消失」。整次作废并如实报失败，
        // 由调用方决定怎么处理，绝不静默覆盖。
        if (AlarmSlots.foreign(TaskAlarmPrefs.getPendingAlarms(context), alarmId, taskId)
                .isNotEmpty()
        ) {
            Log.w(TAG, "alarm slot conflict alarmId=$alarmId taskId=$taskId")
            return failure(AlarmSlots.CONFLICT)
        }
        val intent = Intent(context, AlarmReceiver::class.java).apply {
            putExtra("alarmId", alarmId)
            putExtra("taskId", taskId)
            putExtra("title", title)
            putExtra("content", content)
            // 锁屏卡只认 occurrence 稳定 ID（§7.8.6：不带正文）。
            putExtra("occurrenceId", occlusionId)
            previewTier?.let { putExtra(PartnerWakeActivity.EXTRA_PRIVACY_TIER, it) }
            // 到点后的表现由它决定（见 [AlarmReceiver]）：任务提醒起唤醒卡，
            // 例行与承诺只发通知。
            putExtra("alarmKind", alarmKind)
        }
        // 先复用已有闹钟的身份。若系统拒绝新时刻，旧广播仍必须带旧的触发键和隐私限制。
        val pendingIntent = PendingIntent.getBroadcast(
            context, alarmId, intent, PendingIntent.FLAG_IMMUTABLE,
        )

        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val scheduled = try {
            alarmManager.setAlarmClock(
                AlarmManager.AlarmClockInfo(triggerAtMillis, pendingIntent),
                pendingIntent,
            )
            true
        } catch (error: SecurityException) {
            // Android 14+ 没有 SCHEDULE_EXACT_ALARM 时会走到这里。
            Log.w(TAG, "setAlarmClock rejected, falling back (${error.javaClass.simpleName})")
            try {
                alarmManager.setExactAndAllowWhileIdle(
                    AlarmManager.RTC_WAKEUP,
                    triggerAtMillis,
                    pendingIntent,
                )
                true
            } catch (error2: SecurityException) {
                Log.w(TAG, "exact alarm denied (${error2.javaClass.simpleName})")
                false
            }
        }

        if (!scheduled) return failure("alarm-permission-denied")

        // 排入成功后才更新同一 PendingIntent，接收与登记均在主线程执行。
        PendingIntent.getBroadcast(
            context, alarmId, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        // 元数据落盘：这是设备重启后 BootReceiver 唯一能读到的事实。
        TaskAlarmPrefs.saveAlarm(
            context,
            TaskAlarmPrefs.AlarmMetadata(
                alarmId = alarmId,
                taskId = taskId,
                triggerAtMillis = triggerAtMillis,
                title = title,
                content = content,
                // 重启重排要靠这两个字段把「类别」与「稳定 ID」带回来，
                // 否则重启后例行唤醒会退化成全屏打扰、通知点开也找不到条目。
                alarmKind = alarmKind,
                occurrenceId = occlusionId,
                previewTier = previewTier,
            ),
        )
        Log.i(TAG, "alarm scheduled taskId=$taskId kind=$alarmKind at=$triggerAtMillis")
        return success(alarmId)
    }

    private enum class ScheduledState { PRESENT, MISSING, UNKNOWN }

    /** 这个槽上系统里还挂着的登记（没有就是 null；**只读，绝不创建**）。 */
    private fun slotPendingIntent(context: Context, alarmId: Int): PendingIntent? =
        PendingIntent.getBroadcast(
            context,
            alarmId,
            Intent(context, AlarmReceiver::class.java),
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
        )

    private fun scheduledState(
        context: Context,
        occurrenceId: String,
        triggerAtMillis: Long,
        alarmKey: Int,
    ): ScheduledState {
        val alarmId = alarmIdFor(alarmKey)
        val alarms = TaskAlarmPrefs.getPendingAlarms(context)
        val slotEntries = AlarmSlots.at(alarms, alarmId)
        val stored = AlarmSlots.owned(alarms, alarmId, alarmKey).firstOrNull {
            it.alarmKind == AlarmKinds.TASK_REMINDER &&
                it.occurrenceId == occurrenceId &&
                it.triggerAtMillis == triggerAtMillis
        }
        val ours = slotPendingIntent(context, alarmId)
        val next = try {
            (context.getSystemService(Context.ALARM_SERVICE) as AlarmManager).nextAlarmClock
        } catch (error: RuntimeException) {
            Log.w(TAG, "nextAlarmClock unavailable (${error.javaClass.simpleName})")
            null
        }
        // **showIntent 必须就是这个槽的登记**：只比触发时刻会把另一个应用同刻的
        // 闹钟当成自己的计划有效，冷启动因此不补排，用户那条提醒静默消失。
        val showIsOurs: Boolean? = when {
            next == null -> null
            next.showIntent == null -> null
            ours == null -> null
            else -> next.showIntent == ours
        }
        return when (
            AlarmScheduleProbe.decide(
                stored = stored,
                alarmId = alarmId,
                taskId = alarmKey,
                occurrenceWire = occurrenceId,
                triggerAtMillis = triggerAtMillis,
                slotEntries = slotEntries,
                systemRegistered = ours != null,
                nextTriggerAt = next?.triggerTime,
                nextShowIntentIsOurs = showIsOurs,
            )
        ) {
            AlarmScheduleProbe.State.PRESENT -> ScheduledState.PRESENT
            AlarmScheduleProbe.State.MISSING -> ScheduledState.MISSING
            AlarmScheduleProbe.State.UNKNOWN -> ScheduledState.UNKNOWN
        }
    }

    private fun cancel(call: MethodCall): Map<String, Any?> {
        val context = PartnerHostService.appContext
            ?: return failure("context-unavailable")
        val taskId = call.argument<Int>("alarmKey") ?: return failure("alarm-key-missing")
        val alarmId = alarmIdFor(taskId)
        val occurrenceWire = call.argument<String>("occurrenceId")
        val alarms = TaskAlarmPrefs.getPendingAlarms(context)
        // 槽上有别人的登记时一律不动：撤 A 会把 B 一起撤掉。
        if (AlarmSlots.foreign(alarms, alarmId, taskId).isNotEmpty()) {
            Log.w(TAG, "cancel refused, slot holds another task alarmId=$alarmId")
            return failure(AlarmSlots.CONFLICT)
        }
        // **只取已有登记，绝不用 UPDATE_CURRENT 现造一个**：现造会把槽上的 extras
        // 改写掉，撤不干净时反而污染还在生效的那条计划。
        val pendingIntent = slotPendingIntent(context, alarmId)
        val target = AlarmSlots.cancelTarget(alarms, alarmId, taskId, occurrenceWire)
        if (target == null) {
            // 撤不动就如实报：槽上本任务没有这条登记（迟到的旧撤销、身份对不上）。
            // 槽上与系统里都空着时按「无事可做」的无害结果返回。
            return if (alarms.none { it.alarmId == alarmId } && pendingIntent == null) {
                mapOf("ok" to true, "alarmId" to alarmId, "cancelled" to false)
            } else {
                failure(AlarmSlots.IDENTITY_MISMATCH)
            }
        }
        if (pendingIntent != null) {
            val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            alarmManager.cancel(pendingIntent)
            pendingIntent.cancel()
        }
        // 只删这一条身份，别把同一任务的其他版本一起抹掉。
        TaskAlarmPrefs.removeIdentity(context, alarmId, taskId, target.occurrenceId)
        return mapOf("ok" to true, "alarmId" to alarmId, "cancelled" to true)
    }

    /** 全部取消（用户关掉任务提醒 / 清空任务时）。 */
    private fun cancelAll(call: MethodCall): Map<String, Any?> {
        val context = PartnerHostService.appContext
            ?: return failure("context-unavailable")
        val alarms = TaskAlarmPrefs.getPendingAlarms(context)
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        // 只撤本应用登记过的槽，且只取系统里已有的登记（不现造、不改写 extras）。
        val seen = mutableSetOf<Int>()
        var cancelled = 0
        for (metadata in alarms) {
            if (!seen.add(metadata.alarmId)) continue
            val pendingIntent = slotPendingIntent(context, metadata.alarmId) ?: continue
            alarmManager.cancel(pendingIntent)
            pendingIntent.cancel()
            cancelled++
        }
        TaskAlarmPrefs.clearAllAlarms(context)
        return mapOf("ok" to true, "cancelled" to cancelled)
    }

    private fun success(alarmId: Int): Map<String, Any?> =
        mapOf("ok" to true, "alarmId" to alarmId)

    private fun failure(code: String): Map<String, Any?> =
        mapOf("ok" to false, "code" to code)

    fun isChannelReady(): Boolean = channel != null

    /**
     * 闹钟到点上行直通 Dart（`AlarmReceiver` -> `TaskAlarmChannel` -> `ReminderService`）。
     *
     * 所有 `invokeMethod` 必须直接位于 `mainHandler.post { ... }` 块内。
     */
    fun notifyTaskAlarmFired(
        taskId: Int,
        alarmId: Int,
        occurrenceId: String,
        title: String,
        content: String = "",
        alarmKind: String = AlarmKinds.TASK_REMINDER,
        isLockScreen: Boolean = false,
    ): Boolean {
        if (channel == null) return false
        val payload = mapOf(
            "taskId" to taskId,
            "alarmId" to alarmId,
            "occurrenceId" to occurrenceId,
            "title" to title,
            "content" to content,
            "alarmKind" to alarmKind,
            "isLockScreen" to isLockScreen,
            "firedAt" to java.time.Instant.now().toString(),
        )
        mainHandler.post {
            channel?.invokeMethod("onTaskAlarmFired", payload)
        }
        return true
    }

    /**
     * 当前 SDK 是否具备精确闹钟能力（供设置页如实显示）。
     *
     * **2026-11-08 去掉 `@Suppress("unused")`**：它已挂进 `register` 的 when，
     * 不再是死代码。链 5 报告第 4.3 项指出这是功能性 bug 而非显示问题——
     * 修前 Dart 侧读不到，仲裁的 `exactAlarmAvailable` 默认 true，
     * 锁屏卡排不上也判通过。
     */
    fun canScheduleExactAlarms(context: Context): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            am.canScheduleExactAlarms()
        } else {
            true
        }

    /**
     * 跳转到「闹钟和提醒」授权页（API 31+ 才有这个权限）。
     *
     * 返回 `true` = 已发起跳转（**不代表已授予**，与 APK 安装权限同语义：
     * 跳转即全部动作，用户是否授予要看回来后的查询）。
     *
     * `ACTION_REQUEST_SCHEDULE_EXACT_ALARM` 需要以 `package:` URI 打开本应用
     * 的设置页——不带 URI 会落到列表页，用户还得自己找。
     */
    fun requestExactAlarmPermission(context: Context): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                val intent = Intent(
                    Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                    Uri.parse("package:${context.packageName}"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                context.startActivity(intent)
                true
            } catch (error: Throwable) {
                // 部分 ROM 没有这个 Activity。**返回 false 不抛**：
                // 抛异常会让 Dart 侧收到 PlatformException，那会被误读成
                // 「权限被拒」而不是「这台机器没有这个设置页」。
                android.util.Log.w(
                    TAG,
                    "requestExactAlarmPermission failed: ${error.javaClass.simpleName}",
                )
                false
            }
        } else {
            // API 31 以下精确闹钟是默认能力，不需要授权。
            true
        }
}
