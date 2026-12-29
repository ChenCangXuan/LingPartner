package com.dshpartner.dshpartner.automation

import android.bluetooth.BluetoothA2dp
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothHeadset
import android.bluetooth.BluetoothProfile
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.NetworkInfo
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 原生 7 类本机自动化事件监听桥（`com.dshpartner.dshpartner/automation_events`）。
 *
 * 动态注册系统广播监听：
 * 1. 蓝牙设备连接/断开（ACL + A2DP + Headset，设备名 + MAC）；
 * 2. Wi-Fi 连接变化（SSID）；
 * 3. 充断电与电量变化；
 * 4. 屏幕解锁 / 息屏（`ACTION_USER_PRESENT` / `ACTION_SCREEN_OFF`）；
 * 5. 有线音频耳机插拔（`ACTION_HEADSET_PLUG`）；
 * 并暴露供无障碍 / 通知 / 短信组件复用的静态入口：
 * 6. [emitAppForeground]；
 * 7. [emitNotification] / [emitSms]。
 *
 * 所有上行投递严格在主线程 `Handler(Looper.getMainLooper()).post { ... }` 内调用
 * `MethodChannel.invokeMethod("onAutomationEvent", payload)`；所有广播接收器与入口均完整
 * `try/catch(Throwable)` 兜底，不向系统线程抛出异常。
 */
object AutomationEventBridge : MethodChannel.MethodCallHandler {

    const val CHANNEL = "com.dshpartner.dshpartner/automation_events"
    const val METHOD_ON_EVENT = "onAutomationEvent"

    private const val TAG = "AutomationEventBridge"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val tracker = AutomationEventStateTracker()

    @Volatile
    private var appContext: Context? = null

    @Volatile
    private var channel: MethodChannel? = null

    @Volatile
    private var receiverRegistered: Boolean = false

    private val systemReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            try {
                if (context == null || intent == null) return
                handleBroadcast(context, intent, isInitialStickyBroadcast)
            } catch (error: Throwable) {
                Log.w(TAG, "broadcast receive failed type=${error.javaClass.simpleName}")
            }
        }
    }

    @Synchronized
    fun register(messenger: BinaryMessenger, context: Context) {
        try {
            val app = context.applicationContext
            appContext = app
            val created = MethodChannel(messenger, CHANNEL)
            created.setMethodCallHandler(this)
            channel = created
            registerReceiverLocked(app)
        } catch (error: Throwable) {
            Log.w(TAG, "register failed type=${error.javaClass.simpleName}")
        }
    }

    @Synchronized
    fun unregister() {
        try {
            channel?.setMethodCallHandler(null)
            channel = null
            unregisterReceiverLocked()
            tracker.reset()
            appContext = null
        } catch (error: Throwable) {
            Log.w(TAG, "unregister failed type=${error.javaClass.simpleName}")
        }
    }

    val isRegistered: Boolean
        get() = channel != null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "status", "ping" -> result.success(
                    mapOf(
                        "ok" to true,
                        "channel" to CHANNEL,
                        "receiverRegistered" to receiverRegistered,
                        "batteryPct" to tracker.currentBatteryPct(),
                        "charging" to tracker.currentCharging(),
                    ),
                )
                else -> result.notImplemented()
            }
        } catch (error: Throwable) {
            Log.w(TAG, "onMethodCall failed type=${error.javaClass.simpleName}")
            result.success(mapOf("ok" to false, "code" to error.javaClass.simpleName))
        }
    }

    /**
     * 供无障碍服务（`A11yDriver` / `PartnerAccessibilityService`）上报前台包名切换。
     * 自动维护前一个包名并在切换时依次上报 `exited` 与 `entered`。
     */
    fun emitAppForeground(
        packageName: String?,
        timestampMs: Long = System.currentTimeMillis(),
    ) {
        try {
            val events = tracker.onForegroundPackage(packageName, timestampMs)
            for (payload in events) {
                dispatchEvent(payload)
            }
        } catch (error: Throwable) {
            Log.w(TAG, "emitAppForeground failed type=${error.javaClass.simpleName}")
        }
    }

    /**
     * 显式按 `entered` / `exited` 上报前台包名事件。
     */
    fun emitAppForeground(
        packageName: String,
        entered: Boolean,
        timestampMs: Long = System.currentTimeMillis(),
    ) {
        try {
            if (packageName.isBlank()) return
            val payload = AutomationEventNormalizer.appForeground(
                packageName = packageName,
                entered = entered,
                timestampMs = timestampMs,
            )
            dispatchEvent(payload)
        } catch (error: Throwable) {
            Log.w(TAG, "emitAppForeground explicit failed type=${error.javaClass.simpleName}")
        }
    }

    /**
     * 供通知监听服务（`NotificationAccessService`）上报收到的通知事件。
     */
    fun emitNotification(
        packageName: String?,
        title: String?,
        text: String?,
        timestampMs: Long = System.currentTimeMillis(),
    ) {
        try {
            val payload = AutomationEventNormalizer.notificationReceived(
                packageName = packageName,
                title = title,
                text = text,
                timestampMs = timestampMs,
            )
            dispatchEvent(payload)
        } catch (error: Throwable) {
            Log.w(TAG, "emitNotification failed type=${error.javaClass.simpleName}")
        }
    }

    /**
     * 供短信监听/检测路径上报收到的短信事件。
     */
    fun emitSms(
        sender: String?,
        body: String?,
        timestampMs: Long = System.currentTimeMillis(),
    ) {
        try {
            val payload = AutomationEventNormalizer.smsReceived(
                sender = sender,
                body = body,
                timestampMs = timestampMs,
            )
            dispatchEvent(payload)
        } catch (error: Throwable) {
            Log.w(TAG, "emitSms failed type=${error.javaClass.simpleName}")
        }
    }

    private fun handleBroadcast(context: Context, intent: Intent, isInitialSticky: Boolean) {
        val now = System.currentTimeMillis()
        when (intent.action) {
            BluetoothDevice.ACTION_ACL_CONNECTED -> {
                val (name, addr) = extractBluetoothDevice(intent)
                tracker.onBluetoothEvent(true, name, addr, now)?.let { dispatchEvent(it) }
            }
            BluetoothDevice.ACTION_ACL_DISCONNECTED -> {
                val (name, addr) = extractBluetoothDevice(intent)
                tracker.onBluetoothEvent(false, name, addr, now)?.let { dispatchEvent(it) }
            }
            BluetoothA2dp.ACTION_CONNECTION_STATE_CHANGED,
            BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED,
            -> {
                val state = intent.getIntExtra(BluetoothProfile.EXTRA_STATE, -1)
                if (state == BluetoothProfile.STATE_CONNECTED || state == BluetoothProfile.STATE_DISCONNECTED) {
                    val (name, addr) = extractBluetoothDevice(intent)
                    val connected = state == BluetoothProfile.STATE_CONNECTED
                    tracker.onBluetoothEvent(connected, name, addr, now)?.let { dispatchEvent(it) }
                }
            }
            WifiManager.NETWORK_STATE_CHANGED_ACTION -> {
                handleWifiBroadcast(context, intent, now)
            }
            Intent.ACTION_POWER_CONNECTED -> {
                val pct = readCurrentBatteryPct(context)
                dispatchEvent(tracker.onPowerChanged(connected = true, batteryPct = pct, timestampMs = now))
            }
            Intent.ACTION_POWER_DISCONNECTED -> {
                val pct = readCurrentBatteryPct(context)
                dispatchEvent(tracker.onPowerChanged(connected = false, batteryPct = pct, timestampMs = now))
            }
            Intent.ACTION_BATTERY_CHANGED -> {
                val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
                val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
                val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
                val plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0)
                val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                    status == BatteryManager.BATTERY_STATUS_FULL ||
                    plugged > 0
                val payload = tracker.onBatterySnapshot(level, scale, charging, now)
                if (!isInitialSticky && payload != null) {
                    dispatchEvent(payload)
                }
            }
            Intent.ACTION_USER_PRESENT -> {
                dispatchEvent(AutomationEventNormalizer.screenUnlocked(now))
            }
            Intent.ACTION_SCREEN_OFF -> {
                dispatchEvent(AutomationEventNormalizer.screenOff(now))
            }
            AudioManager.ACTION_HEADSET_PLUG -> {
                if (isInitialSticky) return
                val state = intent.getIntExtra("state", -1)
                if (state == 0 || state == 1) {
                    val name = intent.getStringExtra("name")
                    dispatchEvent(
                        AutomationEventNormalizer.audioHeadset(
                            connected = state == 1,
                            deviceName = name,
                            timestampMs = now,
                        ),
                    )
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun extractBluetoothDevice(intent: Intent): Pair<String?, String?> {
        val device: BluetoothDevice? = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
            } else {
                intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
            }
        } catch (_: Throwable) {
            null
        }
        val name = try {
            device?.name?.takeIf { it.isNotBlank() }
                ?: if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) device?.alias else null
        } catch (_: Throwable) {
            null
        }
        val addr = try {
            device?.address
        } catch (_: Throwable) {
            null
        }
        return name to addr
    }

    @Suppress("DEPRECATION")
    private fun handleWifiBroadcast(context: Context, intent: Intent, now: Long) {
        val info: NetworkInfo? = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(WifiManager.EXTRA_NETWORK_INFO, NetworkInfo::class.java)
            } else {
                intent.getParcelableExtra(WifiManager.EXTRA_NETWORK_INFO)
            }
        } catch (_: Throwable) {
            null
        }
        val connected = info?.isConnected == true || isWifiTransportConnected(context)
        val rawSsid = if (connected) readCurrentWifiSsid(context) else null
        val events = tracker.onWifiState(connected = connected, rawSsid = rawSsid, timestampMs = now)
        for (payload in events) {
            dispatchEvent(payload)
        }
    }

    private fun isWifiTransportConnected(context: Context): Boolean = try {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val active = cm?.activeNetwork
        val caps = if (active != null) cm.getNetworkCapabilities(active) else null
        caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
    } catch (_: Throwable) {
        false
    }

    @Suppress("DEPRECATION")
    private fun readCurrentWifiSsid(context: Context): String? = try {
        val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        wm?.connectionInfo?.ssid
    } catch (_: Throwable) {
        null
    }

    private fun readCurrentBatteryPct(context: Context): Int? = try {
        val bm = context.getSystemService(Context.BATTERY_SERVICE) as? BatteryManager
        val cap = bm?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        if (cap != null && cap in 0..100) cap else tracker.currentBatteryPct()
    } catch (_: Throwable) {
        tracker.currentBatteryPct()
    }

    private fun dispatchEvent(payload: Map<String, Any?>) {
        val target = channel ?: return
        mainHandler.post {
            try {
                target.invokeMethod(METHOD_ON_EVENT, payload)
            } catch (error: Throwable) {
                Log.w(TAG, "invokeMethod failed type=${error.javaClass.simpleName}")
            }
        }
    }

    private fun registerReceiverLocked(context: Context) {
        if (receiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(BluetoothDevice.ACTION_ACL_CONNECTED)
            addAction(BluetoothDevice.ACTION_ACL_DISCONNECTED)
            addAction(BluetoothA2dp.ACTION_CONNECTION_STATE_CHANGED)
            addAction(BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED)
            addAction(WifiManager.NETWORK_STATE_CHANGED_ACTION)
            addAction(Intent.ACTION_POWER_CONNECTED)
            addAction(Intent.ACTION_POWER_DISCONNECTED)
            addAction(Intent.ACTION_BATTERY_CHANGED)
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(AudioManager.ACTION_HEADSET_PLUG)
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                context.registerReceiver(systemReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                context.registerReceiver(systemReceiver, filter)
            }
            receiverRegistered = true
        } catch (error: Throwable) {
            Log.w(TAG, "registerReceiver failed type=${error.javaClass.simpleName}")
        }
    }

    private fun unregisterReceiverLocked() {
        if (!receiverRegistered) return
        try {
            appContext?.unregisterReceiver(systemReceiver)
        } catch (error: Throwable) {
            Log.w(TAG, "unregisterReceiver failed type=${error.javaClass.simpleName}")
        }
        receiverRegistered = false
    }
}
