package com.dshpartner.dshpartner.sleep

import android.Manifest
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioManager
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.telephony.TelephonyManager
import com.dshpartner.dshpartner.present.TaskAlarmChannel
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 今晚安睡的只读设备预检协议。
 *
 * `inspect` 无参数，返回固定八个布尔读数。系统服务缺失、读数抛错或原始值无法解释时，
 * 对应字段保留为 `null`，由调用方按证据不完整处理；不得用 `false` 顶替未知状态。
 */
internal object SleepPreflightProtocol {
    const val CHANNEL = "dshpartner/night_sleep"
    const val INSPECT = "inspect"
    const val UNLOCKED = "unlocked"
    const val VOICE_CAPABLE = "voiceCapable"
    const val AIRPLANE_MODE = "airplaneMode"
    const val NOTIFICATION_POLICY_ACCESS = "notificationPolicyAccess"
    const val NOTIFICATIONS_ENABLED = "notificationsEnabled"
    const val CAN_SCHEDULE_EXACT_ALARMS = "canScheduleExactAlarms"
    const val RING_AUDIBLE = "ringAudible"
    const val CALL_LOG_ACCESS = "callLogAccess"

    val fields: List<String> = listOf(
        UNLOCKED,
        VOICE_CAPABLE,
        AIRPLANE_MODE,
        NOTIFICATION_POLICY_ACCESS,
        NOTIFICATIONS_ENABLED,
        CAN_SCHEDULE_EXACT_ALARMS,
        RING_AUDIBLE,
        CALL_LOG_ACCESS,
    )
}

internal interface SleepPreflightProbes {
    fun unlocked(): Boolean?
    fun voiceCapable(): Boolean?
    fun airplaneMode(): Boolean?
    fun notificationPolicyAccess(): Boolean?
    fun notificationsEnabled(): Boolean?
    fun canScheduleExactAlarms(): Boolean?
    fun ringAudible(): Boolean?
    fun callLogAccess(): Boolean?
}

internal class SleepPreflightSampler(
    private val probes: SleepPreflightProbes,
) {
    fun sample(): Map<String, Boolean?> = linkedMapOf(
        SleepPreflightProtocol.UNLOCKED to read(probes::unlocked),
        SleepPreflightProtocol.VOICE_CAPABLE to read(probes::voiceCapable),
        SleepPreflightProtocol.AIRPLANE_MODE to read(probes::airplaneMode),
        SleepPreflightProtocol.NOTIFICATION_POLICY_ACCESS to read(probes::notificationPolicyAccess),
        SleepPreflightProtocol.NOTIFICATIONS_ENABLED to read(probes::notificationsEnabled),
        SleepPreflightProtocol.CAN_SCHEDULE_EXACT_ALARMS to read(probes::canScheduleExactAlarms),
        SleepPreflightProtocol.RING_AUDIBLE to read(probes::ringAudible),
        SleepPreflightProtocol.CALL_LOG_ACCESS to read(probes::callLogAccess),
    )

    private fun read(probe: () -> Boolean?): Boolean? =
        try {
            probe()
        } catch (_: Throwable) {
            null
        }
}

internal class SleepPreflightCallHandler(
    private val sampler: SleepPreflightSampler,
) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != SleepPreflightProtocol.INSPECT) {
            result.notImplemented()
            return
        }
        result.success(sampler.sample())
    }
}

internal object SleepPreflightChannel {
    fun register(messenger: BinaryMessenger, context: Context) {
        val probes = AndroidSleepPreflightProbes(context)
        val handler = SleepPreflightCallHandler(SleepPreflightSampler(probes))
        MethodChannel(messenger, SleepPreflightProtocol.CHANNEL).setMethodCallHandler(handler)
    }
}

internal class AndroidSleepPreflightProbes(
    context: Context,
) : SleepPreflightProbes {
    private val appContext = context.applicationContext

    override fun unlocked(): Boolean? {
        val power = appContext.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return null
        val keyguard = appContext.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager ?: return null
        return unlockedFrom(
            interactive = power.isInteractive,
            keyguardLocked = keyguard.isKeyguardLocked,
            deviceLocked = keyguard.isDeviceLocked,
        )
    }

    override fun voiceCapable(): Boolean? {
        val telephony = appContext.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager ?: return null
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
            telephony.isDeviceVoiceCapable
        } else {
            legacyVoiceCapable(telephony)
        }
    }

    override fun airplaneMode(): Boolean? {
        val raw = Settings.Global.getInt(
            appContext.contentResolver,
            Settings.Global.AIRPLANE_MODE_ON,
        )
        return airplaneModeFrom(raw)
    }

    override fun notificationPolicyAccess(): Boolean? {
        val manager = notificationManager() ?: return null
        return manager.isNotificationPolicyAccessGranted
    }

    override fun notificationsEnabled(): Boolean? {
        val manager = notificationManager() ?: return null
        return manager.areNotificationsEnabled()
    }

    override fun canScheduleExactAlarms(): Boolean? =
        TaskAlarmChannel.canScheduleExactAlarms(appContext)

    override fun ringAudible(): Boolean? {
        val audio = appContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return null
        val ringerMode = audio.ringerMode
        if (ringerMode == AudioManager.RINGER_MODE_NORMAL) {
            return ringAudibleFrom(
                ringerMode = ringerMode,
                streamMuted = audio.isStreamMute(AudioManager.STREAM_RING),
                ringVolume = audio.getStreamVolume(AudioManager.STREAM_RING),
            )
        }
        return ringAudibleFrom(
            ringerMode = ringerMode,
            streamMuted = null,
            ringVolume = null,
        )
    }

    override fun callLogAccess(): Boolean? =
        appContext.checkSelfPermission(Manifest.permission.READ_CALL_LOG) == PackageManager.PERMISSION_GRANTED

    private fun notificationManager(): NotificationManager? =
        appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager

    @Suppress("DEPRECATION")
    private fun legacyVoiceCapable(telephony: TelephonyManager): Boolean = telephony.isVoiceCapable
}

internal fun unlockedFrom(
    interactive: Boolean?,
    keyguardLocked: Boolean?,
    deviceLocked: Boolean?,
): Boolean? {
    if (interactive == null || keyguardLocked == null || deviceLocked == null) return null
    return interactive && !keyguardLocked && !deviceLocked
}

internal fun airplaneModeFrom(raw: Int?): Boolean? = when (raw) {
    0 -> false
    1 -> true
    else -> null
}

/**
 * 只描述铃声通路当前是否具备可听条件。
 *
 * 返回 `true` 不代表来电一定会响铃，勿扰规则、免打扰名单与系统来电策略仍可能在后续环节拦截。
 */
internal fun ringAudibleFrom(
    ringerMode: Int?,
    streamMuted: Boolean?,
    ringVolume: Int?,
): Boolean? = when (ringerMode) {
    AudioManager.RINGER_MODE_NORMAL -> {
        if (streamMuted == null || ringVolume == null) {
            null
        } else {
            !streamMuted && ringVolume > 0
        }
    }
    AudioManager.RINGER_MODE_SILENT,
    AudioManager.RINGER_MODE_VIBRATE -> false
    else -> null
}
