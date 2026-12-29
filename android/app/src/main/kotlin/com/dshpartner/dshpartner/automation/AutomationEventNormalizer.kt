package com.dshpartner.dshpartner.automation

/**
 * 纯 JVM 可测的本机 7 类自动化事件归一化器与去抖状态机（方案 A 原生事件源）。
 *
 * 统一产出跨语言约定 Map 形状：
 * - `triggerKind`: `bluetooth` | `wifi` | `charging` | `battery` | `screen` | `audio` | `app_foreground` | `notification` | `sms`
 * - `event`: `connected` | `disconnected` | `entered` | `exited` | `changed` | `unlocked` | `off` | `received`
 * - `deviceName`, `deviceAddress`, `ssid`, `charging`, `batteryPct`, `packageName`, `title`, `text`, `timestampMs`
 */
object AutomationEventNormalizer {

    const val KIND_BLUETOOTH = "bluetooth"
    const val KIND_WIFI = "wifi"
    const val KIND_CHARGING = "charging"
    const val KIND_BATTERY = "battery"
    const val KIND_SCREEN = "screen"
    const val KIND_AUDIO = "audio"
    const val KIND_APP_FOREGROUND = "app_foreground"
    const val KIND_NOTIFICATION = "notification"
    const val KIND_SMS = "sms"

    const val EVENT_CONNECTED = "connected"
    const val EVENT_DISCONNECTED = "disconnected"
    const val EVENT_ENTERED = "entered"
    const val EVENT_EXITED = "exited"
    const val EVENT_CHANGED = "changed"
    const val EVENT_UNLOCKED = "unlocked"
    const val EVENT_OFF = "off"
    const val EVENT_RECEIVED = "received"

    val VALID_TRIGGER_KINDS: Set<String> = setOf(
        KIND_BLUETOOTH,
        KIND_WIFI,
        KIND_CHARGING,
        KIND_BATTERY,
        KIND_SCREEN,
        KIND_AUDIO,
        KIND_APP_FOREGROUND,
        KIND_NOTIFICATION,
        KIND_SMS,
    )

    val VALID_EVENTS: Set<String> = setOf(
        EVENT_CONNECTED,
        EVENT_DISCONNECTED,
        EVENT_ENTERED,
        EVENT_EXITED,
        EVENT_CHANGED,
        EVENT_UNLOCKED,
        EVENT_OFF,
        EVENT_RECEIVED,
    )

    val PAYLOAD_KEYS: List<String> = listOf(
        "triggerKind",
        "event",
        "deviceName",
        "deviceAddress",
        "ssid",
        "charging",
        "batteryPct",
        "packageName",
        "title",
        "text",
        "timestampMs",
    )

    fun buildPayload(
        triggerKind: String,
        event: String,
        deviceName: String? = null,
        deviceAddress: String? = null,
        ssid: String? = null,
        charging: Boolean? = null,
        batteryPct: Int? = null,
        packageName: String? = null,
        title: String? = null,
        text: String? = null,
        timestampMs: Long,
    ): Map<String, Any?> {
        val kind = triggerKind.trim().lowercase()
        val ev = event.trim().lowercase()
        val clampedBattery = batteryPct?.coerceIn(0, 100)
        return linkedMapOf(
            "triggerKind" to kind,
            "event" to ev,
            "deviceName" to cleanOptional(deviceName),
            "deviceAddress" to cleanOptional(deviceAddress),
            "ssid" to normalizeSsid(ssid),
            "charging" to charging,
            "batteryPct" to clampedBattery,
            "packageName" to cleanOptional(packageName),
            "title" to cleanOptional(title),
            "text" to cleanOptional(text),
            "timestampMs" to timestampMs,
        )
    }

    fun bluetooth(
        connected: Boolean,
        deviceName: String?,
        deviceAddress: String?,
        timestampMs: Long,
    ): Map<String, Any?> = buildPayload(
        triggerKind = KIND_BLUETOOTH,
        event = if (connected) EVENT_CONNECTED else EVENT_DISCONNECTED,
        deviceName = deviceName,
        deviceAddress = normalizeMacAddress(deviceAddress),
        timestampMs = timestampMs,
    )

    fun wifi(
        connected: Boolean,
        ssid: String?,
        timestampMs: Long,
    ): Map<String, Any?> = buildPayload(
        triggerKind = KIND_WIFI,
        event = if (connected) EVENT_CONNECTED else EVENT_DISCONNECTED,
        ssid = ssid,
        timestampMs = timestampMs,
    )

    fun charging(
        connected: Boolean,
        batteryPct: Int?,
        timestampMs: Long,
    ): Map<String, Any?> = buildPayload(
        triggerKind = KIND_CHARGING,
        event = if (connected) EVENT_CONNECTED else EVENT_DISCONNECTED,
        charging = connected,
        batteryPct = batteryPct,
        timestampMs = timestampMs,
    )

    fun batteryChanged(
        batteryPct: Int,
        charging: Boolean,
        timestampMs: Long,
    ): Map<String, Any?> = buildPayload(
        triggerKind = KIND_BATTERY,
        event = EVENT_CHANGED,
        charging = charging,
        batteryPct = batteryPct,
        timestampMs = timestampMs,
    )

    fun screenUnlocked(timestampMs: Long): Map<String, Any?> = buildPayload(
        triggerKind = KIND_SCREEN,
        event = EVENT_UNLOCKED,
        timestampMs = timestampMs,
    )

    fun screenOff(timestampMs: Long): Map<String, Any?> = buildPayload(
        triggerKind = KIND_SCREEN,
        event = EVENT_OFF,
        timestampMs = timestampMs,
    )

    fun audioHeadset(
        connected: Boolean,
        deviceName: String?,
        timestampMs: Long,
    ): Map<String, Any?> = buildPayload(
        triggerKind = KIND_AUDIO,
        event = if (connected) EVENT_CONNECTED else EVENT_DISCONNECTED,
        deviceName = cleanOptional(deviceName) ?: "wired_headset",
        timestampMs = timestampMs,
    )

    fun appForeground(
        packageName: String,
        entered: Boolean,
        timestampMs: Long,
    ): Map<String, Any?> = buildPayload(
        triggerKind = KIND_APP_FOREGROUND,
        event = if (entered) EVENT_ENTERED else EVENT_EXITED,
        packageName = packageName,
        timestampMs = timestampMs,
    )

    fun notificationReceived(
        packageName: String?,
        title: String?,
        text: String?,
        timestampMs: Long,
    ): Map<String, Any?> = buildPayload(
        triggerKind = KIND_NOTIFICATION,
        event = EVENT_RECEIVED,
        packageName = packageName,
        title = title,
        text = text,
        timestampMs = timestampMs,
    )

    fun smsReceived(
        sender: String?,
        body: String?,
        timestampMs: Long,
    ): Map<String, Any?> = buildPayload(
        triggerKind = KIND_SMS,
        event = EVENT_RECEIVED,
        title = sender,
        text = body,
        timestampMs = timestampMs,
    )

    /**
     * 规范化 Android Wi-Fi SSID：去除包裹双引号，剔除 `<unknown ssid>` 与 `0x` 占位。
     */
    fun normalizeSsid(raw: String?): String? {
        val trimmed = raw?.trim().orEmpty()
        if (trimmed.isEmpty()) return null
        val unquoted = if (trimmed.length >= 2 && trimmed.startsWith("\"") && trimmed.endsWith("\"")) {
            trimmed.substring(1, trimmed.length - 1).trim()
        } else {
            trimmed
        }
        if (unquoted.isEmpty()) return null
        if (unquoted.equals("<unknown ssid>", ignoreCase = true) || unquoted.equals("0x", ignoreCase = true)) {
            return null
        }
        return unquoted
    }

    /**
     * 规范化蓝牙 MAC 地址（大写去空白；无效占位返回 null）。
     */
    fun normalizeMacAddress(raw: String?): String? {
        val trimmed = raw?.trim().orEmpty()
        if (trimmed.isEmpty()) return null
        if (trimmed == "00:00:00:00:00:00" || trimmed == "02:00:00:00:00:00") return null
        return trimmed.uppercase()
    }

    /**
     * 根据系统 `EXTRA_LEVEL` / `EXTRA_SCALE` 计算百分比（`0..100`）；非法值返回 null。
     */
    fun computeBatteryPct(level: Int, scale: Int): Int? {
        if (level < 0 || scale <= 0) return null
        return ((level * 100L) / scale).toInt().coerceIn(0, 100)
    }

    private fun cleanOptional(raw: String?): String? =
        raw?.trim()?.takeIf { it.isNotEmpty() }
}

/**
 * 纯 JVM 可测的状态转换与去重跟踪器：
 * - Wi-Fi：仅在连接态或 SSID 实际变更时产出事件，避免多广播重复触发；
 * - 电量：仅在百分比变化时产出 `battery/changed`；
 * - 前台应用：切换包名时按先 `exited` 后 `entered` 顺序产出；
 * - 蓝牙：同一设备与事件在短窗口内去重（防止 ACL + A2DP 双重上报）。
 */
class AutomationEventStateTracker(
    private val bluetoothDedupeWindowMs: Long = 1_500L,
) {
    private var lastWifiConnected: Boolean? = null
    private var lastWifiSsid: String? = null
    private var lastBatteryPct: Int? = null
    private var lastCharging: Boolean? = null
    private var lastForegroundPkg: String? = null
    private var lastBluetoothKey: String? = null
    private var lastBluetoothAtMs: Long = 0L

    @Synchronized
    fun onWifiState(connected: Boolean, rawSsid: String?, timestampMs: Long): List<Map<String, Any?>> {
        val ssid = AutomationEventNormalizer.normalizeSsid(rawSsid)
        val prevConnected = lastWifiConnected
        val prevSsid = lastWifiSsid
        if (connected) {
            if (prevConnected == true && prevSsid == ssid) {
                return emptyList()
            }
            val out = mutableListOf<Map<String, Any?>>()
            if (prevConnected == true && prevSsid != null && prevSsid != ssid) {
                out.add(AutomationEventNormalizer.wifi(connected = false, ssid = prevSsid, timestampMs = timestampMs))
            }
            lastWifiConnected = true
            lastWifiSsid = ssid
            out.add(AutomationEventNormalizer.wifi(connected = true, ssid = ssid, timestampMs = timestampMs))
            return out
        } else {
            if (prevConnected != true) {
                lastWifiConnected = false
                lastWifiSsid = null
                return emptyList()
            }
            val leavingSsid = ssid ?: prevSsid
            lastWifiConnected = false
            lastWifiSsid = null
            return listOf(
                AutomationEventNormalizer.wifi(connected = false, ssid = leavingSsid, timestampMs = timestampMs),
            )
        }
    }

    @Synchronized
    fun onPowerChanged(connected: Boolean, batteryPct: Int?, timestampMs: Long): Map<String, Any?> {
        lastCharging = connected
        if (batteryPct != null) {
            lastBatteryPct = batteryPct.coerceIn(0, 100)
        }
        return AutomationEventNormalizer.charging(
            connected = connected,
            batteryPct = lastBatteryPct,
            timestampMs = timestampMs,
        )
    }

    @Synchronized
    fun onBatterySnapshot(level: Int, scale: Int, charging: Boolean, timestampMs: Long): Map<String, Any?>? {
        val pct = AutomationEventNormalizer.computeBatteryPct(level, scale) ?: return null
        val prevPct = lastBatteryPct
        lastBatteryPct = pct
        lastCharging = charging
        if (prevPct == pct) return null
        return AutomationEventNormalizer.batteryChanged(
            batteryPct = pct,
            charging = charging,
            timestampMs = timestampMs,
        )
    }

    @Synchronized
    fun onBluetoothEvent(
        connected: Boolean,
        deviceName: String?,
        deviceAddress: String?,
        timestampMs: Long,
    ): Map<String, Any?>? {
        val normAddr = AutomationEventNormalizer.normalizeMacAddress(deviceAddress)
        val normName = deviceName?.trim()?.takeIf { it.isNotEmpty() }
        val key = "${if (connected) "1" else "0"}|${normAddr ?: ""}|${normName ?: ""}"
        if (key == lastBluetoothKey && (timestampMs - lastBluetoothAtMs) in 0..bluetoothDedupeWindowMs) {
            return null
        }
        lastBluetoothKey = key
        lastBluetoothAtMs = timestampMs
        return AutomationEventNormalizer.bluetooth(
            connected = connected,
            deviceName = normName,
            deviceAddress = normAddr,
            timestampMs = timestampMs,
        )
    }

    @Synchronized
    fun onForegroundPackage(packageName: String?, timestampMs: Long): List<Map<String, Any?>> {
        val pkg = packageName?.trim()?.takeIf { it.isNotEmpty() } ?: return emptyList()
        val prev = lastForegroundPkg
        if (prev == pkg) return emptyList()
        lastForegroundPkg = pkg
        val out = mutableListOf<Map<String, Any?>>()
        if (prev != null) {
            out.add(AutomationEventNormalizer.appForeground(packageName = prev, entered = false, timestampMs = timestampMs))
        }
        out.add(AutomationEventNormalizer.appForeground(packageName = pkg, entered = true, timestampMs = timestampMs))
        return out
    }

    @Synchronized
    fun currentBatteryPct(): Int? = lastBatteryPct

    @Synchronized
    fun currentCharging(): Boolean? = lastCharging

    @Synchronized
    fun reset() {
        lastWifiConnected = null
        lastWifiSsid = null
        lastBatteryPct = null
        lastCharging = null
        lastForegroundPkg = null
        lastBluetoothKey = null
        lastBluetoothAtMs = 0L
    }
}
