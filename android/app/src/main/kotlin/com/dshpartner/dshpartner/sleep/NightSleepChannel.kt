package com.dshpartner.dshpartner.sleep

import android.Manifest
import android.app.AlarmManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import com.dshpartner.dshpartner.MainActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** 与预检通道分开，避免覆盖同名的只读检查处理器。 */
internal object NightSleepProtocol {
    const val CHANNEL = "dshpartner/night_sleep_control"
    const val STATUS = "status"
    const val START = "start"
    const val END = "end"
    const val RECORDS = "records"
    const val SNOOZE = "snooze"
    const val ROLE = "role"
    const val OPEN_SETTINGS = "openSettings"
    const val REQUEST_CALL_LOG = "requestCallLog"
}

/**
 * 今晚安睡的本机控制入口。
 *
 * 所有动作只改应用私有存储和本机闹钟；是否真正接到来电取决于系统是否把
 * 来电筛选角色交给本应用。每种拒绝都返回可展示原因，不把未知当成功。
 */
internal class NightSleepControlHandler(
    context: Context,
    private val now: () -> Long = System::currentTimeMillis,
) : MethodChannel.MethodCallHandler {
    private val appContext = context.applicationContext

    private val family = NightFamily(appContext)

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method in setOf("status", "start", "end", "records", "snooze")) {
            io.execute { handle(call, result) }
        } else {
            handle(call, result)
        }
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        val reply = try {
            when (call.method) {
                "contacts" -> {
                    val host = MainActivity.current
                    if (!family.hasAccess()) host?.requestPermissions(arrayOf(Manifest.permission.READ_CONTACTS), 8205)
                    linkedMapOf("ok" to (host != null))
                }
                "timer" -> linkedMapOf("ok" to openSettings(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM))
                "sound" -> linkedMapOf("ok" to openSettings(Settings.ACTION_SOUND_SETTINGS))
                NightSleepProtocol.STATUS -> status()
                NightSleepProtocol.START -> start(call.arguments)
                NightSleepProtocol.END -> end(call.arguments)
                NightSleepProtocol.RECORDS -> records(call.arguments)
                NightSleepProtocol.SNOOZE -> snooze()
                NightSleepProtocol.ROLE -> linkedMapOf("ok" to NightScreeningRole.request(appContext))
                NightSleepProtocol.OPEN_SETTINGS -> linkedMapOf("ok" to openSettings())
                NightSleepProtocol.REQUEST_CALL_LOG -> linkedMapOf(
                    "granted" to callLogAccess(),
                    "requested" to requestCallLog(),
                )
                else -> null
            }
        } catch (_: Throwable) {
            linkedMapOf("ok" to false, "problem" to "手机暂时无法处理这个请求。")
        }
        if (reply == null) result.notImplemented() else result.success(reply)
    }

    fun status(): Map<String, Any?> {
        val plan = NightSleepRuntime.plan(appContext)
        val current = now()
        if (family.probes.unlocked() != true) return linkedMapOf("ok" to false, "locked" to true)
        val ended = NightSleepRuntime.store(appContext).readEnded()
        return linkedMapOf(
            "contacts" to family.hasAccess(),
            "unfiltered" to family.unfiltered(),
            "choices" to family.choices(),
            "ids" to plan?.entries?.map { it.id },
            "ok" to true,
            "active" to (plan?.activeAt(current) == true),
            "revision" to plan?.revision,
            "restoreAtMillis" to plan?.restoreAtMillis,
            "remindMissed" to plan?.remindMissed,
            "familyCount" to (plan?.entries?.size ?: 0),
            "role" to NightScreeningRole.status(appContext),
            "notifications" to NightSleepNotifications.available(appContext),
            "callLogAccess" to callLogAccess(),
            "phoneStateAccess" to phoneStateAccess(),
            "exactAlarms" to exactAlarms(),
            "records" to ((plan?.revision ?: ended?.revision)?.let { recordMaps(it) } ?: emptyList<Map<String, Any?>>()),
            "lastEnded" to NightSleepRuntime.store(appContext).readEnded()?.let { ended ->
                linkedMapOf("revision" to ended.revision, "restoreAtMillis" to ended.restoreAtMillis)
            },
        )
    }

    private fun start(raw: Any?): Map<String, Any?> {
        if (NightSleepRuntime.plan(appContext)?.activeAt(now()) == true) {
            return mapOf("ok" to false,"problem" to "已有一晚的安排在执行，请先结束。")
        }
        val parsed = NightSleepStartParser.parse(family.resolve(raw), now())
        if (parsed is NightSleepStartParseResult.Invalid) {
            return linkedMapOf("ok" to false, "started" to false, "problem" to parsed.problem)
        }
        val accepted = parsed as NightSleepStartParseResult.Accepted
        val request = accepted.request
        val probes = family.probes
        if (probes.unlocked() != true || probes.voiceCapable() != true || probes.airplaneMode() != false ||
            !family.unfiltered() || probes.ringAudible() != true) {
            return mapOf("ok" to false,"problem" to "请核对解锁、通话、勿扰和手机铃声，原设置已保留。")
        }
        if (request.remindMissed && (!phoneStateAccess() || !callLogAccess() || !NightSleepNotifications.available(appContext))) {
            return mapOf("ok" to false,"problem" to "没能确认未接和通知权限，可关闭未接提醒再开启。")
        }
        val role = NightScreeningRole.status(appContext)
        val available = role["available"] == true
        val held = role["held"] == true
        if (!available || !held) {
            return linkedMapOf(
                "ok" to true,
                "started" to false,
                "needsRole" to available,
                "role" to role,
                "problem" to if (available) {
                    "系统还没把来电筛选交给灵伙伴。请先允许，才能只让家人的来电响铃。"
                } else {
                    "这台手机的系统版本不能把来电筛选交给灵伙伴，现在不能开启今晚安睡。"
                },
            )
        }
        if (exactAlarms() != true) {
            return linkedMapOf(
                "ok" to true,
                "started" to false,
                "needsExactAlarm" to true,
                "problem" to "还不能可靠安排早上恢复。请先允许精确定时，再开启今晚安睡。",
            )
        }
        val plan = NightSleepPlan(
            revision = request.revision,
            entries = request.entries,
            startedAtMillis = accepted.startedAtMillis,
            restoreAtMillis = request.restoreAtMillis,
            remindMissed = request.remindMissed,
        )
        val store = NightSleepRuntime.store(appContext)
        if (!store.writePlan(plan)) {
            return linkedMapOf("ok" to false, "started" to false, "problem" to "没能保存今晚的安排，请重试。")
        }
        NightSleepRuntime.onPlanChanged()
        NightSleepNotifications.cancel(appContext)
        if (!NightSleepAlarm.scheduleExpiry(appContext, plan.restoreAtMillis)) {
            store.finishPlan(plan.revision)
            NightSleepRuntime.onPlanChanged()
            return linkedMapOf(
                "ok" to false,
                "started" to false,
                "problem" to "不能可靠安排早上恢复，已保留原来的设置。请检查精确定时权限。",
            )
        }
        return linkedMapOf(
            "ok" to true,
            "started" to true,
            "revision" to plan.revision,
            "restoreAtMillis" to plan.restoreAtMillis,
            "remindMissed" to plan.remindMissed,
            "familyCount" to plan.entries.size,
            "missedReady" to (!plan.remindMissed || (callLogAccess() && NightSleepNotifications.available(appContext))),
            "role" to role,
        )
    }

    private fun end(raw: Any?): Map<String, Any?> {
        val requested = (raw as? Map<*, *>)?.get("revision") as? String
        val plan = NightSleepRuntime.plan(appContext)
        if (plan == null) {
            cancelAll()
            return linkedMapOf(
                "ok" to true,
                "ended" to true,
                "revision" to requested,
                "alreadyEnded" to true,
            )
        }
        if (requested != plan.revision) {
            return linkedMapOf(
                "ok" to false,
                "ended" to false,
                "problem" to "安排已经变化，请重新核对后再结束。",
            )
        }
        if (!NightSleepRuntime.store(appContext).finishPlan(plan.revision)) {
            return mapOf("ok" to false,"problem" to "未能确认提前结束，请重试。")
        }
        NightSleepRuntime.onPlanChanged()
        cancelAll()
        return linkedMapOf(
            "ok" to true,
            "ended" to true,
            "revision" to plan.revision,
            "records" to recordMaps(plan.revision),
        )
    }

    private fun records(raw: Any?): Map<String, Any?> {
        val requested = (raw as? Map<*, *>)?.get("revision") as? String
        val revision = requested
            ?: NightSleepRuntime.plan(appContext)?.revision
            ?: NightSleepRuntime.store(appContext).readEnded()?.revision
            ?: return linkedMapOf("ok" to true, "records" to emptyList<Map<String, Any?>>())
        return linkedMapOf("ok" to true, "revision" to revision, "records" to recordMaps(revision))
    }

    private fun snooze(): Map<String, Any?> {
        val plan = NightSleepRuntime.plan(appContext)
        if (plan == null || !plan.activeAt(now())) {
            return linkedMapOf("ok" to false, "scheduled" to false, "problem" to "今晚的安睡已经结束。")
        }
        val scheduled = NightSleepAlarm.scheduleSnooze(appContext)
        return linkedMapOf(
            "ok" to scheduled,
            "scheduled" to scheduled,
            "delayMillis" to NightSleepAlarm.SNOOZE_DELAY_MILLIS,
            "problem" to if (scheduled) null else "不能安排这次提醒，请检查定时和通知权限。",
        )
    }

    private fun recordMaps(revision: String): List<Map<String, Any?>> =
        NightSleepRuntime.store(appContext).readRecords(revision).map { record ->
            linkedMapOf(
                "id" to record.callKey,
                "numberId" to record.numberId,
                "occurredAtMillis" to record.occurredAtMillis,
                "note" to record.reminderNote,
            )
        }

    private fun cancelAll() {
        NightSleepAlarm.cancelExpiry(appContext)
        NightSleepAlarm.cancelConfirm(appContext)
        NightSleepAlarm.cancelSnooze(appContext)
        NightSleepNotifications.cancel(appContext)
    }

    private val io = java.util.concurrent.ThreadPoolExecutor(
        0, 1, 15, java.util.concurrent.TimeUnit.SECONDS, java.util.concurrent.LinkedBlockingQueue<Runnable>(),
    )

    private fun openSettings(action: String = Settings.ACTION_APPLICATION_DETAILS_SETTINGS): Boolean {
        val intent = Intent(action)
            .apply { if (action != Settings.ACTION_SOUND_SETTINGS) data = Uri.parse("package:" + appContext.packageName) }
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            (MainActivity.current ?: appContext).startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    /** 只发起系统运行时授权，结果以再次读取 status 为准。 */
    private fun requestCallLog(): Boolean {
        if (callLogAccess() && phoneStateAccess()) return false
        val host = MainActivity.current?.takeIf { !it.isFinishing && !it.isDestroyed } ?: return false
        return try {
            host.requestPermissions(
                arrayOf(
                    Manifest.permission.READ_CALL_LOG,
                    Manifest.permission.READ_PHONE_STATE,
                ),
                8206,
            )
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun callLogAccess(): Boolean =
        appContext.checkSelfPermission(Manifest.permission.READ_CALL_LOG) ==
            PackageManager.PERMISSION_GRANTED

    private fun phoneStateAccess(): Boolean =
        appContext.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) ==
            PackageManager.PERMISSION_GRANTED

    private fun exactAlarms(): Boolean? {
        val manager = appContext.getSystemService(Context.ALARM_SERVICE) as? AlarmManager
            ?: return null
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        return try {
            manager.canScheduleExactAlarms()
        } catch (_: Throwable) {
            null
        }
    }
}

internal object NightSleepChannel {
    fun register(messenger: BinaryMessenger, context: Context) {
        MethodChannel(messenger, NightSleepProtocol.CHANNEL)
            .setMethodCallHandler(NightSleepControlHandler(context))
    }
}
