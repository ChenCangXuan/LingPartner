package com.dshpartner.dshpartner.present

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.util.Log

/** 纯 JVM 可测的闹钟唤醒路由判据：仅在 任务提醒 + (息屏或锁屏) 时起锁屏卡片。 */
internal object AlarmWakeBranch {
    private val ledgerPattern = Regex(
        """^(?:task-([1-9]\d{0,18})|batch)@\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?:#v=g[1-9]\d{0,18}_[0-9a-f]{64})?${'$'}""",
    )

    fun isLedgerOccurrence(occurrenceId: String, taskId: Int): Boolean {
        val match = ledgerPattern.matchEntire(occurrenceId) ?: return false
        val task = match.groupValues[1]
        return if (taskId == 0) task.isEmpty() else task == taskId.toString()
    }

    // alarmId 只保留任务号的后五位，不能单独作为任务身份。0 是全天批量槽。
    // 按身份查询旧记录时保留这一入口；实际接收和回执必须使用 triggerable。
    fun registration(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        alarmId: Int,
        taskId: Int,
    ) = AlarmSlots.owned(alarms, alarmId, taskId).distinct().singleOrNull()

    /**
     * 实际触发和回执只认严格归属的登记：槽号由任务号派生，槽上没有另一个有效任务，
     * 同一任务也没有多条不同版本。损坏行不参与有效槽归属判断。
     */
    fun triggerable(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        alarmId: Int,
        taskId: Int,
    ): TaskAlarmPrefs.AlarmMetadata? {
        if (alarmId != AlarmSlots.alarmIdFor(taskId)) return null
        val validSlot = AlarmSlots.at(alarms, alarmId)
            .filter { it.alarmId == AlarmSlots.alarmIdFor(it.taskId) }
        if (AlarmSlots.foreign(validSlot, alarmId, taskId).isNotEmpty()) return null
        return AlarmSlots.owned(validSlot, alarmId, taskId).distinct().singleOrNull()
    }

    fun acceptsTask(
        stored: TaskAlarmPrefs.AlarmMetadata?,
        occurrenceId: String,
        now: Long,
    ): Boolean {
        // 有账本键却没有排程：已撤销或已消费。无键的旧版、手动闹钟仍可用。
        if (stored == null) {
            return !occurrenceId.startsWith("task-") && !occurrenceId.startsWith("batch@")
        }
        // UPDATE_CURRENT 可能已把旧 Intent 的内容换成了新槽，时间未到不能提前弹。
        return stored.alarmKind == AlarmKinds.TASK_REMINDER &&
            stored.occurrenceId == occurrenceId &&
            stored.triggerAtMillis <= now
    }

    fun matchesReceipt(
        stored: TaskAlarmPrefs.AlarmMetadata?,
        occurrenceId: String,
        triggerAt: Long,
    ): Boolean = stored != null && stored.alarmKind == AlarmKinds.TASK_REMINDER &&
        stored.triggerAtMillis == triggerAt &&
        (stored.occurrenceId == occurrenceId ||
            (stored.occurrenceId.isBlank() && occurrenceId == "task:${stored.taskId}"))

    fun shouldShowLockScreenCard(
        alarmKind: String,
        isInteractive: Boolean,
        isKeyguardLocked: Boolean,
    ): Boolean = alarmKind == AlarmKinds.TASK_REMINDER && (!isInteractive || isKeyguardLocked)
}

/// 接收 AlarmManager 闹钟广播，按唤醒类别决定「打扰到什么程度」。
///
/// 三类唤醒共用这一条通道（见 [AlarmKinds]），区别只在到点后的表现：
///
/// - 任务提醒（[AlarmKinds.TASK_REMINDER]，含缺失与未知类别）：起全屏唤醒卡。
///   **这是改动前唯一的行为，一个字未改**——旧排程只写了 alarmKey/triggerAtMillis/
///   title/content，它们必须继续得到和以前完全一样的结果。
/// - 例行唤醒 / 承诺唤醒：用户没在等这一刻，弹全屏卡就是打扰，只发一条触达通知。
class AlarmReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "AlarmReceiver"
        internal const val EXTRA_TRIGGER_AT = "taskAlarmTriggerAt"

        /** 已亮屏前退出或回复时的独立兜底。只在系统真实接收后登记通知，不伪造锁屏回执。 */
        internal fun offerFallback(context: Context, request: Intent): Boolean {
            val alarmId = request.getIntExtra("alarmId", -1)
            val taskId = request.getIntExtra("taskId", -1)
            val occurrence = request.getStringExtra(PartnerWakeActivity.EXTRA_OCCURRENCE_ID).orEmpty()
            val trigger = request.getLongExtra(EXTRA_TRIGGER_AT, -1L)
            val alarms = TaskAlarmPrefs.getPendingAlarms(context)
            if (alarmId != AlarmSlots.alarmIdFor(taskId)) return true
            val slot = AlarmWakeBranch.triggerable(alarms, alarmId, taskId)
            if (slot == null && AlarmSlots.at(alarms, alarmId).isNotEmpty()) return true
            if (trigger >= 0 && !AlarmWakeBranch.matchesReceipt(slot, occurrence, trigger)) return true
            // 关掉预览时这条卡连标题都不该出现；档位从落盘元数据读回。
            val posted = AlarmReceiver().postUnlockedFallbackNotification(
                context, occurrence, alarmId, "待办提醒",
                if (request.getBooleanExtra(PartnerWakeActivity.EXTRA_SAFE_SLOT, false)) {
                    WakePreview.restriction(slot?.previewTier, request.getStringExtra(PartnerWakeActivity.EXTRA_PRIVACY_TIER))
                } else WakePreview.HIDE,
            )
            if (posted && slot != null) finishTask(context, alarmId, taskId, occurrence, trigger, true)
            return posted
        }

        internal fun stillCurrent(context: Context, request: Intent): Boolean {
            if (!request.hasExtra(EXTRA_TRIGGER_AT)) return true
            val slot = AlarmWakeBranch.triggerable(
                TaskAlarmPrefs.getPendingAlarms(context), request.getIntExtra("alarmId", -1),
                request.getIntExtra("taskId", -1),
            )
            return AlarmWakeBranch.matchesReceipt(
                slot, request.getStringExtra(PartnerWakeActivity.EXTRA_OCCURRENCE_ID).orEmpty(),
                request.getLongExtra(EXTRA_TRIGGER_AT, -1L),
            )
        }

        // Activity 完成渲染后才确认。startActivity 正常返回不代表锁屏卡已显示。
        fun confirmLockScreenDelivery(context: Context, intent: Intent?) {
            if (intent == null || !intent.hasExtra(EXTRA_TRIGGER_AT)) return
            finishTask(
                context,
                intent.getIntExtra("alarmId", -1),
                intent.getIntExtra("taskId", -1),
                intent.getStringExtra(PartnerWakeActivity.EXTRA_OCCURRENCE_ID).orEmpty(),
                intent.getLongExtra(EXTRA_TRIGGER_AT, -1L),
                nativePresented = true,
                lockScreen = true,
            )
        }

        private fun finishTask(
            context: Context,
            alarmId: Int,
            taskId: Int,
            occurrenceId: String,
            triggerAt: Long,
            nativePresented: Boolean,
            lockScreen: Boolean = false,
        ) {
            // 注册和确认都在 Android 主线程；迟到的回执不得清掉刚改期或延后的新槽。
            val current = AlarmWakeBranch.triggerable(
                TaskAlarmPrefs.getPendingAlarms(context), alarmId, taskId,
            )
            if (current != null && AlarmWakeBranch.matchesReceipt(current, occurrenceId, triggerAt)) {
                TaskAlarmPrefs.finishTask(context, current, nativePresented)
                if (lockScreen) {
                    TaskAlarmChannel.notifyTaskAlarmFired(
                        taskId = taskId,
                        alarmId = alarmId,
                        occurrenceId = current.occurrenceId,
                        title = "待办提醒",
                        isLockScreen = true,
                    )
                }
            }
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        val taskId = intent.getIntExtra("taskId", -1)
        val alarmId = intent.getIntExtra("alarmId", -1)
        val title = intent.getStringExtra("title") ?: "任务提醒"
        val content = intent.getStringExtra("content") ?: "任务提醒"
        // 透传闹钟元数据扩展字段（供 AlarmActivity 显示）
        val priority = intent.getStringExtra("priority") ?: "medium"
        val dueDate = intent.getLongExtra("dueDate", -1L)
        val startTime = intent.getStringExtra("startTime") ?: ""
        val endTime = intent.getStringExtra("endTime") ?: ""
        // 唤醒类别与 occurrence 稳定 ID 优先读 Intent extra（排程时写入）。
        // **读不到就回查落盘的元数据**：BootReceiver 重启重排只搬部分 extra，
        // 而「重启之后例行唤醒变成全屏打扰」正是这条改动要避免的那类退化。
        // 两处都没有时按任务提醒 + 空 ID 处理，也就是改动前的行为。
        val registrations = TaskAlarmPrefs.getPendingAlarms(context)
        if (alarmId != AlarmSlots.alarmIdFor(taskId)) {
            Log.i(TAG, "ignored alarm with mismatched slot")
            return
        }
        val stored = AlarmWakeBranch.triggerable(registrations, alarmId, taskId)
        // 损坏任务或撞槽不能按无记录的手动闹钟处理，也不能放宽锁屏预览。
        if (stored == null && AlarmSlots.at(registrations, alarmId).isNotEmpty()) {
            Log.i(TAG, "ignored conflicting alarm slot")
            return
        }
        val occurrenceId = intent.getStringExtra("occurrenceId").orEmpty()
            .ifBlank { stored?.occurrenceId.orEmpty() }
        // 唤醒类别：缺失与未知都按任务提醒处理（那是旧行为）。
        val alarmKind = intent.getStringExtra("alarmKind")
            ?: stored?.alarmKind
            ?: AlarmKinds.TASK_REMINDER

        Log.i(TAG, "Alarm received: taskId=$taskId, alarmId=$alarmId, kind=$alarmKind")

        val requested = if (intent.hasExtra(PartnerWakeActivity.EXTRA_PRIVACY_TIER)) {
            intent.getStringExtra(PartnerWakeActivity.EXTRA_PRIVACY_TIER) ?: WakePreview.HIDE
        } else null
        val restriction = WakePreview.restriction(stored?.previewTier, requested)
        // ---- 静默类别：只发通知，不起 Activity ----
        //
        // 判据是「用户有没有在等这一刻」。任务提醒是他自己设的时刻，全屏卡是
        // 服务；例行与承诺是伙伴自己的节奏，全屏卡是打断。
        if (alarmKind == AlarmKinds.ROUTINE_WAKE || alarmKind == AlarmKinds.PROMISE_WAKE) {
            postQuietWake(
                context, alarmKind, occurrenceId, alarmId, title, content,
                restriction,
            )
            return
        }

        // 在 Dart、系统通知、锁屏三条出口分叉前核对同一次触发。
        if (!AlarmWakeBranch.acceptsTask(stored, occurrenceId, System.currentTimeMillis())) {
            Log.i(TAG, "ignored superseded task alarm")
            return
        }

        val powerManager = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val keyguardManager = context.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        val isInteractive = powerManager?.isInteractive ?: true
        val isKeyguardLocked = keyguardManager?.isKeyguardLocked ?: false

        // 只信任已匹配的应用私有账本。广播 extra 不是已脱敏凭证。
        val knownSlot = stored != null &&
            AlarmWakeBranch.isLedgerOccurrence(occurrenceId, taskId)
        val tier = if (knownSlot) restriction else WakePreview.HIDE

        if (!AlarmWakeBranch.shouldShowLockScreenCard(alarmKind, isInteractive, isKeyguardLocked)) {
            val delivered = TaskAlarmChannel.notifyTaskAlarmFired(
                taskId = taskId,
                alarmId = alarmId,
                occurrenceId = occurrenceId,
                title = title,
                content = content,
                alarmKind = alarmKind,
                isLockScreen = false,
            )
            Log.i(TAG, "interactive unlocked wake: dartDelivered=$delivered")
            val posted = !delivered &&
                postUnlockedFallbackNotification(
                    context, occurrenceId, alarmId, stored?.title ?: "待办提醒", tier,
                )
            // 桥接成功仅表示已入队，不能用它把 Flutter 的冷启补投挡掉。
            if ((delivered || posted) && stored != null) {
                finishTask(context, alarmId, taskId, occurrenceId, stored.triggerAtMillis, posted)
            }
            return
        }

        // 禁用时不亮屏，不让“已触发”伪装成“锁屏卡已上屏”。保留通知栏的系统回落。
        if (WakePreviewSettings.surface(context) == WakeSurface.BLOCKED) {
            val delivered = postUnlockedFallbackNotification(
                context, occurrenceId, alarmId, "待办提醒", tier,
            )
            if (stored != null && delivered) finishTask(context, alarmId, taskId, occurrenceId, stored.triggerAtMillis, true)
            return
        }

        // 锁屏展示交由 Activity 成功渲染后的回执确认；不能先通知 Dart 已显示。
        val alarmIntent = Intent(context, PartnerWakeActivity::class.java).apply {
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
            )
            putExtra("taskId", taskId)
            putExtra("alarmId", alarmId)
            putExtra(PartnerWakeActivity.EXTRA_SAFE_SLOT, knownSlot)
            putExtra(PartnerWakeActivity.EXTRA_CONTENT, stored?.content ?: content)
            tier?.let { putExtra(PartnerWakeActivity.EXTRA_PRIVACY_TIER, it) }
            putExtra("priority", priority)
            putExtra("dueDate", dueDate)
            if (!knownSlot) putExtra("startTime", startTime)
            putExtra("endTime", endTime)
            // 唤醒卡的两个必读 extra（`PartnerWakeActivity.EXTRA_*`）。
            // **`EXTRA_TITLE` 必须是已脱敏的标题**（§7.8.5 PR2：redaction 前置），
            // 脱敏在 Dart 侧排程时做，本处只做透传。
            // 旧版未写 occurrenceId 时，锁屏「稍后」仍需知道真实任务号。
            val wakeId = occurrenceId.ifBlank { if (taskId >= 0) "task:$taskId" else "" }
            putExtra(PartnerWakeActivity.EXTRA_OCCURRENCE_ID, wakeId)
            if (stored != null) putExtra(EXTRA_TRIGGER_AT, stored.triggerAtMillis)
            putExtra(PartnerWakeActivity.EXTRA_TITLE, stored?.title ?: title)
        }
        try {
            context.startActivity(alarmIntent)
        } catch (error: RuntimeException) {
            Log.w(TAG, "wake launch failed: ${error.javaClass.simpleName}")
            if (stored != null &&
                postUnlockedFallbackNotification(
                    context, occurrenceId, alarmId, "待办提醒", tier,
                )
            ) {
                finishTask(context, alarmId, taskId, occurrenceId, stored.triggerAtMillis, true)
            }
        }
    }

    /**
     * 静默唤醒：发一条触达通知，不起任何 Activity。
     *
     * 复用 [PartnerNotificationCenter] 的触达通道（07 §7.9 第 2 行），**不新建渠道**：
     * 渠道是用户能关的东西，多一个渠道等于多一处「关不掉 / 找不到」的困扰。
     *
     * [occurrenceId] 当 itemId 用：同一 occurrence 重发会替换而不是堆叠
     * （tag 就是它）。旧数据没有它时用闹钟 id 兜底，保证「一条闹钟 = 一条可替换的通知」。
     *
     * 发完补一次上行：通知点开走的是 MainActivity，而 Dart 侧此刻可能已经
     * 在跑——Activity 起来之前，onWakeActionRequest 是唯一能让 Dart 知道
     * 「这一轮该展开」的路。桥不在（引擎没起）就只记日志，不抛。
     */
    private fun postQuietWake(
        context: Context,
        alarmKind: String,
        occurrenceId: String,
        alarmId: Int,
        title: String,
        content: String,
        privacyTier: String? = null,
    ) {
        val itemId = occurrenceId.ifEmpty { "alarm_$alarmId" }
        try {
            val notification = PartnerNotificationCenter.outreachNotification(
                context = context,
                title = title,
                body = content,
                itemId = itemId,
                surfaceHint = PartnerNotificationCenter.SURFACE_APP,
                privacyTier = privacyTier,
            )
            val posted = PartnerNotificationCenter.postOutreach(context, itemId, notification)
            Log.i(TAG, "quiet wake posted=$posted kind=$alarmKind")
        } catch (error: Throwable) {
            // 通知发不出去（渠道被系统禁、权限被收）不该让广播抛：广播里抛异常
            // 会被记成应用崩溃，而「这次没提醒到」是可恢复的。
            Log.w(TAG, "quiet wake post failed: ${error.javaClass.simpleName}")
        }

        val bridge = PresentBridge.shared
        if (bridge == null) {
            Log.i(TAG, "quiet wake: bridge absent, upstream skipped")
            return
        }
        bridge.onWakeActionRequest(
            occurrenceId = occurrenceId,
            action = "expand_full",
            payload = "",
        )
    }

    /**
     * 亮屏未解锁且 Flutter 引擎冷态时：发一条脱敏回落提醒通知。
     *
     * [privacyTier] 必须传**这一条**的档位：它是唤醒卡的同一个事实，两个出口
     * 守不同的档，用户设成「不显示内容」之后重新锁屏仍能从通知栏读到标题。
     */
    private fun postUnlockedFallbackNotification(
        context: Context,
        occurrenceId: String,
        alarmId: Int,
        title: String,
        privacyTier: String? = null,
    ): Boolean {
        val itemId = occurrenceId.ifEmpty { "alarm_$alarmId" }
        try {
            val notification = PartnerNotificationCenter.outreachNotification(
                context = context,
                title = "待办提醒",
                body = title,
                itemId = itemId,
                surfaceHint = PartnerNotificationCenter.SURFACE_OVERLAY,
                redactedSummary = title,
                privacyTier = privacyTier,
            )
            return PartnerNotificationCenter.postOutreach(context, itemId, notification)
        } catch (error: Throwable) {
            Log.w(TAG, "unlocked fallback notify failed: ${error.javaClass.simpleName}")
            return false
        }
    }
}
