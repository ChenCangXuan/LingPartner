package com.dshpartner.dshpartner.schedule

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.dshpartner.dshpartner.PartnerEngineHolder
import com.dshpartner.dshpartner.present.PartnerHostService
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

/**
 * 多步流程的原生准点唤醒。
 *
 * 原生只保存下一次触发时刻和一个随机令牌，不保存计划号或流程正文。
 * 到点后先把该次触发记为待投递，再拉起持有 Flutter 引擎的宿主服务。
 * Dart 订阅完成后调用 `ready`，原生只投递一次 `wake`；投递成功才清除待投递状态。
 */
object PhoneFlowAlarmChannel {
    const val CHANNEL = PhoneFlowAlarmProtocol.CHANNEL

    @JvmStatic
    fun register(messenger: BinaryMessenger, context: Context) {
        PhoneFlowAlarmCoordinator.attach(messenger, context.applicationContext)
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(
            PhoneFlowAlarmCallHandler(context.applicationContext),
        )
    }
}

internal object PhoneFlowAlarmProtocol {
    const val CHANNEL = "dshpartner/phone_flow_alarm"
    const val METHOD_SET_NEXT = "setNext"
    const val METHOD_READY = "ready"
    const val METHOD_WAKE = "wake"
    const val ARG_AT_MILLIS = "atMillis"
    const val ARG_FIRED_AT_MILLIS = "firedAtMillis"
    const val ERROR_INVALID = "invalid"
    const val ERROR_ALARMS = "alarms"
    const val ERROR_UNAVAILABLE = "unavailable"
}

internal object PhoneFlowAlarmIntent {
    const val ACTION_FIRE = "com.dshpartner.dshpartner.schedule.action.FLOW_FIRE"
    const val EXTRA_AT_MILLIS = "phone_flow_at_millis"
    const val EXTRA_TOKEN = "phone_flow_token"
    const val REQUEST_CODE = 0x5046
    const val RECEIVER_CLASS = "com.dshpartner.dshpartner.schedule.PhoneFlowAlarmReceiver"
}

internal data class PhoneFlowAlarmState(
    val scheduledAtMillis: Long = 0L,
    val scheduledToken: String? = null,
    val pendingWakeAtMillis: Long = 0L,
    val pendingWakeToken: String? = null,
    val deliveredToken: String? = null,
)

internal data class PhoneFlowAlarmPending(
    val atMillis: Long,
    val token: String,
)

internal class PhoneFlowAlarmStore(context: Context) {
    private val preferences = context.applicationContext.getSharedPreferences(
        PREFERENCES_NAME,
        Context.MODE_PRIVATE,
    )

    fun read(): PhoneFlowAlarmState = try {
        PhoneFlowAlarmState(
            scheduledAtMillis = preferences.getLong(KEY_SCHEDULED_AT, 0L),
            scheduledToken = preferences.getString(KEY_SCHEDULED_TOKEN, null),
            pendingWakeAtMillis = preferences.getLong(KEY_PENDING_AT, 0L),
            pendingWakeToken = preferences.getString(KEY_PENDING_TOKEN, null),
            deliveredToken = preferences.getString(KEY_DELIVERED_TOKEN, null),
        )
    } catch (_: Exception) {
        PhoneFlowAlarmState()
    }

    fun write(state: PhoneFlowAlarmState): Boolean = try {
        preferences.edit()
            .putLong(KEY_SCHEDULED_AT, state.scheduledAtMillis)
            .putString(KEY_SCHEDULED_TOKEN, state.scheduledToken)
            .putLong(KEY_PENDING_AT, state.pendingWakeAtMillis)
            .putString(KEY_PENDING_TOKEN, state.pendingWakeToken)
            .putString(KEY_DELIVERED_TOKEN, state.deliveredToken)
            .commit()
    } catch (_: Exception) {
        false
    }

    private companion object {
        const val PREFERENCES_NAME = "phone_flow_alarm_native"
        const val KEY_SCHEDULED_AT = "scheduled_at"
        const val KEY_SCHEDULED_TOKEN = "scheduled_token"
        const val KEY_PENDING_AT = "pending_at"
        const val KEY_PENDING_TOKEN = "pending_token"
        const val KEY_DELIVERED_TOKEN = "delivered_token"
    }
}

internal class PhoneFlowAlarmEngine(
    context: Context,
    private val nowMillis: () -> Long = System::currentTimeMillis,
    private val newToken: () -> String = { UUID.randomUUID().toString() },
) {
    private val appContext = context.applicationContext
    private val store = PhoneFlowAlarmStore(appContext)
    private val lock = Any()

    fun setNext(atMillis: Long?): String? = synchronized(lock) {
        val state = store.read()
        if (atMillis == null) {
            return@synchronized cancelLocked(state)
        }
        if (atMillis <= 0L) {
            return@synchronized PhoneFlowAlarmProtocol.ERROR_INVALID
        }
        alarmError()?.let { return@synchronized it }

        val token = newToken().ifBlank { UUID.randomUUID().toString() }
        val sameMoment = state.pendingWakeAtMillis == atMillis
        val candidate = state.copy(
            scheduledAtMillis = atMillis,
            scheduledToken = token,
            pendingWakeAtMillis = if (sameMoment) 0L else state.pendingWakeAtMillis,
            pendingWakeToken = if (sameMoment) null else state.pendingWakeToken,
        )
        if (!store.write(candidate)) {
            return@synchronized PhoneFlowAlarmProtocol.ERROR_UNAVAILABLE
        }
        if (!arm(atMillis, token)) {
            store.write(state)
            return@synchronized PhoneFlowAlarmProtocol.ERROR_UNAVAILABLE
        }
        null
    }

    /** 到点只认当前登记的时刻与令牌，并先落待投递，避免进程随后被杀时丢唤醒。 */
    fun onAlarmFired(atMillis: Long, token: String): Boolean = synchronized(lock) {
        if (atMillis <= 0L || token.isBlank()) return@synchronized false
        val state = store.read()
        if (state.scheduledAtMillis != atMillis || state.scheduledToken != token) {
            return@synchronized false
        }
        val cleared = state.copy(scheduledAtMillis = 0L, scheduledToken = null)
        if (state.deliveredToken == token || state.pendingWakeToken == token) {
            store.write(cleared)
            return@synchronized false
        }
        store.write(
            cleared.copy(
                pendingWakeAtMillis = atMillis,
                pendingWakeToken = token,
            ),
        )
    }

    /** 启动、开机或系统时间变化后对账：未来重排，已过期转一次待投递。 */
    fun reconcileAfterStart(): Boolean = synchronized(lock) {
        val state = store.read()
        val atMillis = state.scheduledAtMillis
        val token = state.scheduledToken
        if (atMillis <= 0L || token.isNullOrBlank()) return@synchronized false
        if (atMillis > nowMillis()) {
            if (alarmError() != null) return@synchronized false
            return@synchronized arm(atMillis, token)
        }
        val cleared = state.copy(scheduledAtMillis = 0L, scheduledToken = null)
        if (state.deliveredToken == token || state.pendingWakeToken == token) {
            store.write(cleared)
            return@synchronized false
        }
        store.write(
            cleared.copy(
                pendingWakeAtMillis = atMillis,
                pendingWakeToken = token,
            ),
        )
    }

    fun hasPendingWake(): Boolean = synchronized(lock) {
        val state = store.read()
        state.pendingWakeAtMillis > 0L && !state.pendingWakeToken.isNullOrBlank()
    }

    fun pendingWake(): PhoneFlowAlarmPending? = synchronized(lock) {
        val state = store.read()
        val atMillis = state.pendingWakeAtMillis
        val token = state.pendingWakeToken
        if (atMillis <= 0L || token.isNullOrBlank()) null
        else PhoneFlowAlarmPending(atMillis = atMillis, token = token)
    }

    fun markDelivered(pending: PhoneFlowAlarmPending): Boolean = synchronized(lock) {
        val state = store.read()
        if (state.pendingWakeToken != pending.token) return@synchronized false
        store.write(
            state.copy(
                pendingWakeAtMillis = 0L,
                pendingWakeToken = null,
                deliveredToken = pending.token,
            ),
        )
    }

    private fun cancelLocked(state: PhoneFlowAlarmState): String? {
        cancelAlarm()
        val cleared = state.copy(
            scheduledAtMillis = 0L,
            scheduledToken = null,
            pendingWakeAtMillis = 0L,
            pendingWakeToken = null,
        )
        return if (store.write(cleared)) null else PhoneFlowAlarmProtocol.ERROR_UNAVAILABLE
    }

    private fun alarmError(): String? {
        val manager = appContext.getSystemService(Context.ALARM_SERVICE) as? AlarmManager
            ?: return PhoneFlowAlarmProtocol.ERROR_UNAVAILABLE
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
        return try {
            if (manager.canScheduleExactAlarms()) null else PhoneFlowAlarmProtocol.ERROR_ALARMS
        } catch (_: SecurityException) {
            PhoneFlowAlarmProtocol.ERROR_ALARMS
        } catch (_: Exception) {
            PhoneFlowAlarmProtocol.ERROR_ALARMS
        }
    }

    private fun arm(atMillis: Long, token: String): Boolean {
        val manager = appContext.getSystemService(Context.ALARM_SERVICE) as? AlarmManager
            ?: return false
        if (alarmError() != null) return false
        return try {
            val operation = operation(
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                atMillis,
                token,
            ) ?: return false
            manager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMillis, operation)
            true
        } catch (_: SecurityException) {
            false
        } catch (_: Exception) {
            false
        }
    }

    private fun cancelAlarm() {
        try {
            val operation = operation(
                PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
            ) ?: return
            (appContext.getSystemService(Context.ALARM_SERVICE) as? AlarmManager)?.cancel(operation)
            operation.cancel()
        } catch (_: Exception) {
            Unit
        }
    }

    private fun operation(
        flags: Int,
        atMillis: Long = 0L,
        token: String? = null,
    ): PendingIntent? {
        val intent = Intent(appContext, PhoneFlowAlarmReceiver::class.java).apply {
            action = PhoneFlowAlarmIntent.ACTION_FIRE
            if (atMillis > 0L && token != null) {
                putExtra(PhoneFlowAlarmIntent.EXTRA_AT_MILLIS, atMillis)
                putExtra(PhoneFlowAlarmIntent.EXTRA_TOKEN, token)
            }
        }
        return PendingIntent.getBroadcast(
            appContext,
            PhoneFlowAlarmIntent.REQUEST_CODE,
            intent,
            flags,
        )
    }
}

internal object PhoneFlowAlarmCoordinator {
    private const val TAG = "PhoneFlowAlarm"
    private val lock = Any()
    private val mainHandler = Handler(Looper.getMainLooper())

    private var engineInstance: PhoneFlowAlarmEngine? = null
    private var messenger: BinaryMessenger? = null
    private var ready = false
    private var delivering = false

    fun obtain(context: Context): PhoneFlowAlarmEngine {
        engineInstance?.let { return it }
        synchronized(lock) {
            engineInstance?.let { return it }
            val created = PhoneFlowAlarmEngine(context.applicationContext)
            engineInstance = created
            return created
        }
    }

    /** 引擎创建时调用。新引擎的 Dart 侧尚未订阅，先按本机状态做一次对账。 */
    fun attach(binaryMessenger: BinaryMessenger, context: Context) {
        synchronized(lock) {
            messenger = binaryMessenger
            ready = false
            delivering = false
        }
        try {
            obtain(context).reconcileAfterStart()
        } catch (_: Throwable) {
            Unit
        }
    }

    fun onReady(context: Context) {
        synchronized(lock) {
            ready = true
        }
        deliver(context.applicationContext)
    }

    fun onAlarm(context: Context, atMillis: Long, token: String) {
        val recorded = try {
            obtain(context).onAlarmFired(atMillis, token)
        } catch (_: Throwable) {
            false
        }
        if (!recorded) return
        ensureDartProcess(context)
        deliver(context.applicationContext)
    }

    fun deliver(context: Context) {
        var channel: MethodChannel? = null
        var pending: PhoneFlowAlarmPending? = null
        synchronized(lock) {
            if (!ready || delivering) return
            val activeMessenger = messenger ?: return
            val activeEngine = obtain(context)
            pending = activeEngine.pendingWake() ?: return
            delivering = true
            channel = MethodChannel(activeMessenger, PhoneFlowAlarmProtocol.CHANNEL)
        }
        val readyChannel = channel ?: return
        val readyPending = pending ?: return
        mainHandler.post {
            try {
                readyChannel.invokeMethod(
                    PhoneFlowAlarmProtocol.METHOD_WAKE,
                    mapOf(
                        PhoneFlowAlarmProtocol.ARG_AT_MILLIS to readyPending.atMillis,
                        PhoneFlowAlarmProtocol.ARG_FIRED_AT_MILLIS to System.currentTimeMillis(),
                    ),
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            completeDelivery(context, readyPending, true)
                        }

                        override fun error(
                            errorCode: String,
                            errorMessage: String?,
                            errorDetails: Any?,
                        ) {
                            completeDelivery(context, readyPending, false)
                        }

                        override fun notImplemented() {
                            completeDelivery(context, readyPending, false)
                        }
                    },
                )
            } catch (_: Throwable) {
                completeDelivery(context, readyPending, false)
            }
        }
    }

    /** 进程被杀时由到点广播拉起持有引擎的前台服务；起不来才同步兜底建引擎。 */
    internal fun ensureDartProcess(context: Context) {
        val appContext = context.applicationContext
        try {
            val intent = Intent(appContext, PartnerHostService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                appContext.startForegroundService(intent)
            } else {
                appContext.startService(intent)
            }
            return
        } catch (_: Throwable) {
            Unit
        }
        if (PartnerEngineHolder.peek() == null) {
            try {
                PartnerEngineHolder.ensure(appContext)
            } catch (_: Throwable) {
                Unit
            }
        }
    }

    private fun completeDelivery(
        context: Context,
        pending: PhoneFlowAlarmPending,
        delivered: Boolean,
    ) {
        if (delivered) {
            try {
                obtain(context).markDelivered(pending)
            } catch (_: Throwable) {
                Unit
            }
            Log.i(TAG, "wake_delivered")
        } else {
            Log.w(TAG, "wake_not_delivered")
        }
        synchronized(lock) {
            delivering = false
        }
    }
}

private sealed class SetNextRequest {
    object Cancel : SetNextRequest()
    object Invalid : SetNextRequest()
    data class At(val atMillis: Long) : SetNextRequest()
}

private fun parseSetNext(raw: Any?): SetNextRequest {
    if (raw == null) return SetNextRequest.Cancel
    val map = raw as? Map<*, *> ?: return SetNextRequest.Invalid
    if (!map.containsKey(PhoneFlowAlarmProtocol.ARG_AT_MILLIS)) return SetNextRequest.Invalid
    val value = map[PhoneFlowAlarmProtocol.ARG_AT_MILLIS] ?: return SetNextRequest.Cancel
    val atMillis = exactLong(value) ?: return SetNextRequest.Invalid
    return SetNextRequest.At(atMillis)
}

private fun exactLong(value: Any?): Long? = when (value) {
    is Byte -> value.toLong()
    is Short -> value.toLong()
    is Int -> value.toLong()
    is Long -> value
    else -> null
}

private class PhoneFlowAlarmCallHandler(
    private val context: Context,
) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                PhoneFlowAlarmProtocol.METHOD_SET_NEXT -> {
                    val engine = PhoneFlowAlarmCoordinator.obtain(context)
                    when (val request = parseSetNext(call.arguments)) {
                        SetNextRequest.Invalid ->
                            result.error(PhoneFlowAlarmProtocol.ERROR_INVALID, null, null)
                        SetNextRequest.Cancel ->
                            respond(result, engine.setNext(null))
                        is SetNextRequest.At ->
                            respond(result, engine.setNext(request.atMillis))
                    }
                }
                PhoneFlowAlarmProtocol.METHOD_READY -> {
                    PhoneFlowAlarmCoordinator.onReady(context)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        } catch (_: Throwable) {
            result.error(PhoneFlowAlarmProtocol.ERROR_UNAVAILABLE, null, null)
        }
    }

    private fun respond(result: MethodChannel.Result, error: String?) {
        if (error == null) result.success(true) else result.error(error, null, null)
    }
}

class PhoneFlowAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val component = intent.component ?: return
        if (component.packageName != context.packageName) return
        if (component.className != PhoneFlowAlarmIntent.RECEIVER_CLASS) return
        if (intent.action != PhoneFlowAlarmIntent.ACTION_FIRE) return
        val atMillis = intent.getLongExtra(PhoneFlowAlarmIntent.EXTRA_AT_MILLIS, 0L)
        val token = intent.getStringExtra(PhoneFlowAlarmIntent.EXTRA_TOKEN)
        if (atMillis <= 0L || token.isNullOrBlank()) return
        PhoneFlowAlarmCoordinator.onAlarm(context.applicationContext, atMillis, token)
    }
}

class PhoneFlowAlarmSystemReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            ACTION_QUICKBOOT_POWERON,
            ACTION_HTC_QUICKBOOT_POWERON,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED,
            ACTION_EXACT_ALARM_PERMISSION_CHANGED,
            -> Unit
            else -> return
        }
        val engine = PhoneFlowAlarmCoordinator.obtain(context.applicationContext)
        try {
            engine.reconcileAfterStart()
        } catch (_: Throwable) {
            return
        }
        if (engine.hasPendingWake()) {
            PhoneFlowAlarmCoordinator.ensureDartProcess(context)
            PhoneFlowAlarmCoordinator.deliver(context.applicationContext)
        }
    }

    private companion object {
        const val ACTION_QUICKBOOT_POWERON = "android.intent.action.QUICKBOOT_POWERON"
        const val ACTION_HTC_QUICKBOOT_POWERON = "com.htc.intent.action.QUICKBOOT_POWERON"
        const val ACTION_EXACT_ALARM_PERMISSION_CHANGED =
            "android.app.action.SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED"
    }
}
