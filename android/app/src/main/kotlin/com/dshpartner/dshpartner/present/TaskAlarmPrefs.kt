package com.dshpartner.dshpartner.present

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject

/// 唤醒类别（12 §12.4.1 的槽模型在原生侧的第三维）。
///
/// ## 为什么要有它
///
/// 三类唤醒共用同一条闹钟通道（同一个 AlarmReceiver、同一套 SharedPreferences），
/// 但到点之后的表现必须不同：
///
/// - [TASK_REMINDER]：任务提醒。起全屏唤醒卡（PartnerWakeActivity），这是旧行为。
/// - [ROUTINE_WAKE]：例行的定时唤醒。用户没在等这一刻，弹全屏卡就是打扰，
///   只发一条通知；要不要干活由 Dart 侧收到上行动作后再决定。
/// - [PROMISE_WAKE]：「稍后叫你」这类承诺。同例行，只发通知。
///
/// ## 为什么是闭集而不是自由字符串
///
/// 类别决定「会不会占满用户的屏幕」，写错一个字母的后果是静默退化成打扰。
/// 因此 Dart 侧发上来就要校验（非法值抛 bad_argument），读盘时未知值一律按
/// [TASK_REMINDER] 处理——那是改动前的唯一行为。
object AlarmKinds {
    const val TASK_REMINDER = "task_reminder"
    const val ROUTINE_WAKE = "routine_wake"
    const val PROMISE_WAKE = "promise_wake"

    val all: List<String> = listOf(TASK_REMINDER, ROUTINE_WAKE, PROMISE_WAKE)

    /// 是否是已知类别。null 与未知值都返回 false（调用方自行决定回落到哪一档）。
    fun isKnown(value: String?): Boolean = value != null && all.contains(value)
}

/// 任务闹钟 SharedPreferences 管理器
///
/// 存储两类数据：
/// 1. 闹钟元数据（供 BootReceiver 设备重启后重调度，无需 Flutter Engine）
/// 2. 用户设置（开关/铃声/振动/贪睡时长，供 AlarmActivity 直接读取）
///
/// Flutter 端通过 shared_preferences 包写入同文件（FlutterSharedPreferences），
/// 键名加 "flutter." 前缀。原生端读写时需带前缀。
object TaskAlarmPrefs {
    private const val PREFS_NAME = "FlutterSharedPreferences"

    // 闹钟元数据键（JSON 数组）
    private const val KEY_PENDING_ALARMS = "flutter.task_alarm_pending"
    private const val KEY_PRESENTED = "dshpartner.task_alarm_presented"
    // 用户设置键
    private const val KEY_ENABLED = "flutter.task_alarm_enabled"
    private const val KEY_RINGTONE_URI = "flutter.task_alarm_ringtone_uri"
    private const val KEY_VIBRATION_ENABLED = "flutter.task_alarm_vibration_enabled"
    private const val KEY_SNOOZE_MINUTES = "flutter.task_alarm_snooze_minutes"
    private const val KEY_SOUND_ENABLED = "flutter.task_alarm_sound_enabled"
    // 闹钟类型预设（ring/vibrate/silent），Flutter 端 shared_preferences 写入，原生端直接读取
    private const val KEY_ALARM_TYPE = "flutter.alarm_type"

    // 默认值
    const val DEFAULT_SNOOZE_MINUTES = 5 // 9 -> 5
    const val DEFAULT_ENABLED = true
    const val DEFAULT_VIBRATION = true
    const val DEFAULT_SOUND = true
    const val DEFAULT_ALARM_TYPE = "ring"

    /// 闹钟元数据（供 BootReceiver 重启后重调度，无需 Flutter Engine）。
    ///
    /// R5 改造：`reminderTime` 字段已删除——提醒时刻不再是任务的列，
    /// 求值由 Dart 侧 ReminderOrchestrator 承担，原生只持有**已求值的
    /// 触发时刻** `triggerAtMillis`。贪睡重排因此以 `triggerAtMillis`
    /// 为唯一时间事实，不再从 HH:mm 字符串反推（旧实现删列后会读到空串）。
    data class AlarmMetadata(
        val alarmId: Int,
        val taskId: Int,
        val triggerAtMillis: Long,
        val title: String,
        val content: String,
        // 展示用扩展字段（优先级 / 计划开始日期 / 计划起止时刻）
        val priority: String = "medium",
        val dueDate: Long = -1L,
        val startTime: String = "",
        val endTime: String = "",
        // 唤醒类别（[AlarmKinds] 三值）。**默认值必须就是旧行为**：写成空串会让
        // 旧路径落到「未知类别」分支，与改动前不一致。
        val alarmKind: String = AlarmKinds.TASK_REMINDER,
        // occurrence 稳定 ID（07 §7.8.6）。任务提醒的唤醒卡靠它；例行唤醒与
        // 承诺唤醒发通知时拿它当 itemId。缺省为空串（旧数据没有这个键）。
        val occurrenceId: String = "",
        // 仅事件自身收紧的上限。用户偏好与系统许可在展示时重新读。
        val previewTier: String? = null,
    )

    data class AlarmSettings(
        val enabled: Boolean,
        val ringtoneUri: String?, // null = 系统默认闹钟铃声
        val vibrationEnabled: Boolean,
        val soundEnabled: Boolean, // 响铃开关（独立于振动）
        val snoozeMinutes: Int,
        // 闹钟类型预设：ring=响铃+振动 / vibrate=仅振动 / silent=静音
        // AlarmActivity 触发时与 soundEnabled/vibrationEnabled 取交集（类型限定上限，开关精细控制）
        val alarmType: String
    )

    private fun getPrefs(context: Context): SharedPreferences {
        return context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    }

    // ===== 闹钟元数据 =====

    /// 保存闹钟元数据（调度时调用）
    fun saveAlarm(context: Context, metadata: AlarmMetadata) {
        val prefs = getPrefs(context)
        val alarms = getPendingAlarms(context)
        val updated = AlarmLedger.upsert(alarms, metadata)
        val editor = prefs.edit().putString(KEY_PENDING_ALARMS, encodeAlarms(updated))
        if (metadata.alarmKind == AlarmKinds.TASK_REMINDER) {
            // 合法重排至同一分钟时，原回执不能压住新安排。
            editor.putStringSet(KEY_PRESENTED, AlarmReceipts.retained(
                receipts(prefs), System.currentTimeMillis(), rearmed = metadata.occurrenceId,
            ))
        }
        editor.apply()
    }

    private fun receipts(prefs: SharedPreferences) =
        prefs.getStringSet(KEY_PRESENTED, null).orEmpty()

    fun isPresented(context: Context, key: String): Boolean {
        val prefs = getPrefs(context)
        val saved = receipts(prefs)
        val active = AlarmReceipts.retained(saved, System.currentTimeMillis())
        if (active != saved) prefs.edit().putStringSet(KEY_PRESENTED, active).apply()
        return active.any { it.substringAfter('|') == key }
    }

    /** 同一笔写入移除已触发的槽并记录确认，失败时不产生回执。 */
    fun finishTask(context: Context, current: AlarmMetadata, nativePresented: Boolean) {
        val alarms = getPendingAlarms(context).toMutableList()
        if (!alarms.remove(current)) return
        val prefs = getPrefs(context)
        val editor = prefs.edit().putString(KEY_PENDING_ALARMS, encodeAlarms(alarms))
        if (nativePresented) {
            editor.putStringSet(KEY_PRESENTED, AlarmReceipts.retained(
                receipts(prefs), System.currentTimeMillis(), presented = current.occurrenceId,
            ))
        }
        editor.apply()
    }

    /// 按闹钟 id 找一条元数据（找不到返回 null）。
    ///
    /// 给 [AlarmReceiver] 兜底用：广播缺少字段或来自旧排程时，按 alarmId 回查
    /// 落盘元数据，避免例行与承诺唤醒退化成全屏打扰。
    fun findAlarm(context: Context, alarmId: Int): AlarmMetadata? =
        getPendingAlarms(context).firstOrNull { it.alarmId == alarmId }

    /// 移除闹钟元数据（按任务号整体清空，**只在确认槽归属本任务时用**）
    fun removeAlarm(context: Context, taskId: Int) {
        val prefs = getPrefs(context)
        val alarms = getPendingAlarms(context)
        prefs.edit()
            .putString(KEY_PENDING_ALARMS, encodeAlarms(AlarmLedger.removeTask(alarms, taskId)))
            .apply()
    }

    /**
     * 只移除**这一条身份**的登记（槽 + 任务号 + 线路键）。
     *
     * 旧版的 [removeAlarm] 按任务号整体清空：同一任务的旧版本或同槽的别的登记会
     * 被一起抹掉，迟到的撤销因此能删掉当前计划。这里逐字比对线路键，对不上就不删。
     */
    fun removeIdentity(context: Context, alarmId: Int, taskId: Int, occurrenceId: String) {
        val prefs = getPrefs(context)
        val alarms = getPendingAlarms(context)
        prefs.edit()
            .putString(
                KEY_PENDING_ALARMS,
                encodeAlarms(AlarmLedger.removeIdentity(alarms, alarmId, taskId, occurrenceId)),
            )
            .apply()
    }

    /// 获取所有 pending 闹钟（BootReceiver 调用）
    fun getPendingAlarms(context: Context): List<AlarmMetadata> {
        val prefs = getPrefs(context)
        val json = prefs.getString(KEY_PENDING_ALARMS, null) ?: return emptyList()
        return decodeAlarms(json)
    }

    // 开机接收器与闹钟通道均在主线程。只合并同一物理槽内已证实过期的本任务登记。
    internal fun saveRecovered(context: Context, alarms: List<AlarmMetadata>) {
        getPrefs(context).edit().putString(KEY_PENDING_ALARMS, encodeAlarms(alarms)).apply()
    }

    /// 清除所有闹钟元数据
    fun clearAllAlarms(context: Context) {
        getPrefs(context).edit().remove(KEY_PENDING_ALARMS).apply()
    }

    // ===== 用户设置 =====

    fun getSettings(context: Context): AlarmSettings {
        val prefs = getPrefs(context)
        return AlarmSettings(
            enabled = prefs.getBoolean(KEY_ENABLED, DEFAULT_ENABLED),
            ringtoneUri = prefs.getString(KEY_RINGTONE_URI, null),
            vibrationEnabled = prefs.getBoolean(KEY_VIBRATION_ENABLED, DEFAULT_VIBRATION),
            soundEnabled = prefs.getBoolean(KEY_SOUND_ENABLED, DEFAULT_SOUND),
            snoozeMinutes = prefs.getInt(KEY_SNOOZE_MINUTES, DEFAULT_SNOOZE_MINUTES),
            alarmType = prefs.getString(KEY_ALARM_TYPE, DEFAULT_ALARM_TYPE) ?: DEFAULT_ALARM_TYPE
        )
    }

    // ===== JSON 编解码 =====
    //
    // 字段映射在 [AlarmCodec]（纯 Kotlin，不碰 org.json），这里只留
    // JSONArray/JSONObject 的搬运。理由见 [AlarmCodec] 的文档：org.json 在
    // JVM 单测里一律「not mocked」，把映射写在编解码函数里就等于把它锁死在
    // 设备上，而「旧数据读回 task_reminder」恰恰是最需要回归的那一条。

    private fun encodeAlarms(alarms: List<AlarmMetadata>): String {
        val arr = JSONArray()
        for (a in alarms) {
            val row = AlarmCodec.toRow(a)
            arr.put(JSONObject().apply {
                // 键序与旧实现逐字一致：JSONObject 保留插入顺序，落盘字节不变。
                for ((key, value) in row) put(key, value)
            })
        }
        return arr.toString()
    }

    private fun decodeAlarms(json: String): List<AlarmMetadata> {
        val rows = mutableListOf<Map<*, *>>()
        try {
            val arr = JSONArray(json)
            for (i in 0 until arr.length()) {
                val row = try {
                    val obj = arr.getJSONObject(i)
                    val values = mutableMapOf<String, Any?>()
                    for (key in obj.keys()) values[key] = obj.get(key)
                    values
                } catch (_: Exception) {
                    emptyMap<String, Any?>()
                }
                rows.add(row)
            }
        } catch (_: Exception) {
            return emptyList()
        }
        return AlarmCodec.decodeRows(rows)
    }
}

/**
 * 闹钟元数据的字段映射（纯 Kotlin，可在 JVM 单测里直接跑）。
 *
 * ## 为什么单独抽出来
 *
 * `org.json` 是 Android 框架的一部分，`JSONArray`/`JSONObject` 在 JVM 单测里
 * 一律「not mocked」。字段映射留在 [TaskAlarmPrefs] 里，就意味着
 * 「旧数据没有 alarmKind 时读回 task_reminder」这条**只能在设备上验**——
 * 而那正是这次改动最容易出错、也最不该出错的一条（读错的后果是例行唤醒
 * 变成全屏打扰）。先例是 [com.dshpartner.dshpartner.phone.SafTreeLedger]：
 * 同样的理由把 parse/encode 从 SharedPreferences 访问器里剥了出来。
 *
 * ## 与旧实现的逐字对齐
 *
 * - 键名与**顺序**：alarmId → taskId → triggerAtMillis → title → content →
 *   priority → dueDate → startTime → endTime → alarmKind → occurrenceId。
 *   顺序不是风格问题：落盘字节变了，设备上已经存在的记录就得再解析一遍。
 * - 前五个是必填（旧实现用 getInt/getLong/getString，缺了会抛），缺一个
 *   就返回 null；其余用 opt* 语义，缺失回落默认值。
 * - [TaskAlarmPrefs.AlarmMetadata.alarmKind] 缺失时回落到 [AlarmKinds.TASK_REMINDER]：
 *   那是改动前的唯一行为。
 */
internal object AlarmCodec {

    /** 逐行解码；坏行只丢自己，不能让后面仍有效的登记一起消失。 */
    fun decodeRows(rows: List<Map<*, *>>): List<TaskAlarmPrefs.AlarmMetadata> =
        rows.mapNotNull { row -> fromRow(row) }.distinct()

    /** 一条元数据 → 落盘用的一行（键序即落盘顺序）。 */
    fun toRow(alarm: TaskAlarmPrefs.AlarmMetadata): Map<String, Any> = linkedMapOf(
        "alarmId" to alarm.alarmId,
        "taskId" to alarm.taskId,
        "triggerAtMillis" to alarm.triggerAtMillis,
        "title" to alarm.title,
        "content" to alarm.content,
        "priority" to alarm.priority,
        "dueDate" to alarm.dueDate,
        "startTime" to alarm.startTime,
        "endTime" to alarm.endTime,
        "alarmKind" to alarm.alarmKind,
        "occurrenceId" to alarm.occurrenceId,
    ).apply {
        WakePreview.restriction(alarm.previewTier, null)?.let { put("privacyTier", it) }
    }

    /**
     * 落盘的一行 → 一条元数据。
     *
     * 必填字段缺失或类型不对返回 null（调用方只跳过这一行）；可选字段缺失
     * 回落默认值。**不抛异常**：记账坏了不该把整条闹钟通道带崩。
     */
    fun fromRow(row: Map<*, *>): TaskAlarmPrefs.AlarmMetadata? {
        val alarmId = row["alarmId"] as? Number ?: return null
        val taskId = row["taskId"] as? Number ?: return null
        val triggerAtMillis = row["triggerAtMillis"] as? Number ?: return null
        val title = row["title"] as? String ?: return null
        val content = row["content"] as? String ?: return null
        return TaskAlarmPrefs.AlarmMetadata(
            alarmId = alarmId.toInt(),
            taskId = taskId.toInt(),
            triggerAtMillis = triggerAtMillis.toLong(),
            title = title,
            content = content,
            // 扩展字段用 opt* 语义，兼容旧版未写入这些字段的元数据
            priority = row["priority"] as? String ?: "medium",
            dueDate = (row["dueDate"] as? Number)?.toLong() ?: -1L,
            startTime = row["startTime"] as? String ?: "",
            endTime = row["endTime"] as? String ?: "",
            // 这两个键此前不存在，旧元数据里没有。
            // 旧数据一律读回「任务提醒 + 空 occurrence」，也就是旧行为。
            alarmKind = row["alarmKind"] as? String ?: AlarmKinds.TASK_REMINDER,
            occurrenceId = row["occurrenceId"] as? String ?: "",
            previewTier = if (row.containsKey("privacyTier")) {
                WakePreview.restriction(row["privacyTier"] as? String ?: WakePreview.HIDE, null)
            } else null,
        )
    }
}

/** 闹钟账本的纯列表变换，供原生读写与 JVM 回归共用。 */
internal object AlarmLedger {
    fun restricted(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        next: TaskAlarmPrefs.AlarmMetadata,
    ): TaskAlarmPrefs.AlarmMetadata {
        val tier = AlarmSlots.owned(alarms, next.alarmId, next.taskId)
            .fold(next.previewTier) { prior, row -> WakePreview.restriction(prior, row.previewTier) }
        return next.copy(previewTier = tier)
    }

    /** 同一物理槽只替换本任务自己的登记，同槽其他任务的记录原样保留。 */
    fun upsert(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        metadata: TaskAlarmPrefs.AlarmMetadata,
    ): List<TaskAlarmPrefs.AlarmMetadata> =
        alarms.filterNot {
            it.alarmId == metadata.alarmId && it.taskId == metadata.taskId
        } + restricted(alarms, metadata)

    fun removeTask(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        taskId: Int,
    ): List<TaskAlarmPrefs.AlarmMetadata> = alarms.filterNot { it.taskId == taskId }

    fun removeIdentity(
        alarms: List<TaskAlarmPrefs.AlarmMetadata>,
        alarmId: Int,
        taskId: Int,
        occurrenceId: String,
    ): List<TaskAlarmPrefs.AlarmMetadata> =
        alarms.filterNot {
            it.alarmId == alarmId && it.taskId == taskId &&
                it.occurrenceId == occurrenceId
        }
}

/** 原生交付与 Flutter 补投的短期交接。只保留账本键和交付时间，不存提醒内容。 */
internal object AlarmReceipts {
    const val LIMIT = 256
    const val TTL_MS = 48L * 60 * 60 * 1000
    private val keyPattern = Regex("""(?:task-[1-9]\d{0,18}|batch)@\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?:#v=g[1-9]\d{0,18}_[0-9a-f]{64})?""")

    /** 同时到点的独立提醒共用一扇悬浮窗。后到的改走按提醒键分开的通知。 */
    fun needsSeparateSurface(current: String?, incoming: String?, bubbleId: String): Boolean =
        current != null && incoming != null && incoming != current &&
            bubbleId == "alarm-$incoming" && keyPattern.matches(current) && keyPattern.matches(incoming)

    fun retained(
        entries: Set<String>,
        now: Long,
        presented: String? = null,
        rearmed: String? = null,
    ): Set<String> {
        val times = mutableMapOf<String, Long>()
        for (entry in entries) {
            val key = entry.substringAfter('|', "")
            val at = entry.substringBefore('|').toLongOrNull() ?: continue
            if (key != rearmed && keyPattern.matches(key) && at in (now - TTL_MS)..now) {
                times[key] = maxOf(times[key] ?: at, at)
            }
        }
        if (presented != null && keyPattern.matches(presented)) times[presented] = now
        return times.entries.sortedByDescending { it.value }.take(LIMIT)
            .mapTo(linkedSetOf()) { "${it.value}|${it.key}" }
    }
}
