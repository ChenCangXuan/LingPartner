package com.dshpartner.dshpartner.secure

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.phone.NotificationAccessService
import com.dshpartner.dshpartner.phone.PhoneCapability
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 系统权限的**事实与跳转**通道（`dshpartner/permissions`）。
 *
 * ## 为什么必须有这一条
 *
 * 「设置 › 权限总览」原先有四项读不到状态：通知、精确闹钟、通知监听在 Dart
 * 侧没有任何查询入口，悬浮窗只有 `PartnerWakeActivity` 里的私有方法。
 * 页面于是显示「未检测」——用户的原话是「未检测？那倒是检测呀」。
 *
 * 本通道把「**查**」「**请**」「**跳**」三件事都补齐：每一项既有 `*.enabled/granted`
 * 的确定性读数，也有运行时授权弹窗（`runtime.request`）、按手机厂商定制的直达权限页
 * （`permissionSettings.open`，参照 `C:\Projects\dsh-go` 的 `VendorSettings` +
 * ColorOS 权限高亮与多级兜底）以及 Android 13+ 受限设置检测（`device.permissionEnv`）。
 *
 * ## 方法表
 *
 * | 方法 | 返回 | 系统 API |
 * |---|---|---|
 * | `notifications.enabled` | Boolean | `NotificationManagerCompat.areNotificationsEnabled()` |
 * | `notifications.open` | Boolean | `Settings.ACTION_APP_NOTIFICATION_SETTINGS` |
 * | `accessibility.enabled` | Boolean | `Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES` |
 * | `overlay.granted` | Boolean | `Settings.canDrawOverlays()` |
 * | `overlay.open` | Boolean | `Settings.ACTION_MANAGE_OVERLAY_PERMISSION`（带 `package:`） |
 * | `exactAlarm.granted` | Boolean | `AlarmManager.canScheduleExactAlarms()`（API 31+） |
 * | `exactAlarm.open` | Boolean | `Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM` |
 * | `listener.enabled` | Boolean | `Settings.Secure.ENABLED_NOTIFICATION_LISTENERS` |
 * | `listener.open` | Boolean | `Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS`（带定位高亮） |
 * | `battery.exempt` | Boolean | `PowerManager.isIgnoringBatteryOptimizations()` |
 * | `battery.request` | Boolean | 三段 Intent 兜底（见 `requestBatteryExempt`） |
 * | `appDetails.open` | Boolean | `Settings.ACTION_APPLICATION_DETAILS_SETTINGS`（带 `package:`） |
 * | `permissionSettings.open` | Boolean | 厂商权限管理页 → ColorOS 权限高亮 → 应用详情兜底链 |
 * | `runtime.request` | String | 运行时弹窗授权，返回 `granted` / `denied` / `blocked` / `unknown` |
 * | `device.permissionEnv` | Map? | `{vendor, sdkInt, sideloaded, restricted}` |
 *
 * 无障碍的**跳转**不在这里：`dshpartner/observe.openAccessibilitySettings` 已有
 * 实现且被观察到真实拉起，重复造一条只会让两个入口漂移。
 *
 * ## 纪律
 *
 * 1. **不抛异常**：任何方法都 `try/catch (Throwable)`，查询失败回 `null`
 *    （Dart 折成「读不到」，界面按未开启 + 去设置呈现），跳转失败回 `false`。
 *    抛出去会变成 `PlatformException`，被误读成「权限被拒」。
 * 2. **只记异常类型**（`error.javaClass.simpleName`），不记异常文本——
 *    契约 `07` §证据纪律：日志里不得出现用户正文、路径与异常字符串。
 * 3. **不持有 Activity**：只用 `applicationContext` 或按需读取瞬时 `MainActivity.current`，
 *    悬浮伙伴跨 App 存在，持有 Activity 会让它泄漏。
 */
object PermissionBridge {
    const val CHANNEL = "dshpartner/permissions"

    private const val TAG = "PermissionBridge"
    private const val REQUEST_CODE_RUNTIME = 26002

    /** 由 `PartnerEngineHolder.registerShellChannels` 注入的应用上下文。 */
    private var appContext: Context? = null

    @Volatile
    private var pendingRuntimeResult: MethodChannel.Result? = null

    @Volatile
    private var pendingRuntimeCapability: String? = null

    @Volatile
    private var pendingRuntimePerms: List<String> = emptyList()

    fun register(messenger: BinaryMessenger, context: Context) {
        appContext = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "notifications.enabled" -> result.success(
                    query { notificationsEnabled(it) },
                )
                "notifications.open" -> result.success(
                    open { openNotificationSettings(it) },
                )
                "accessibility.enabled" -> result.success(
                    query { accessibilityEnabled(it) },
                )
                "overlay.granted" -> result.success(
                    query { overlayGranted(it) },
                )
                "overlay.open" -> result.success(
                    open { openOverlaySettings(it) },
                )
                "exactAlarm.granted" -> result.success(
                    query { exactAlarmGranted(it) },
                )
                "exactAlarm.open" -> result.success(
                    open { openExactAlarmSettings(it) },
                )
                "listener.enabled" -> result.success(
                    query { listenerEnabled(it) },
                )
                "listener.open" -> result.success(
                    open { openListenerSettings(it) },
                )
                // **M0 迁移**：电池白名单原走内核运行时通道，那条通道随内核
                // 控制器一起删除（契约 01 §1.6.1）。它本就是「权限事实读取 +
                // 跳转」，与通知/悬浮窗同类，归到这里语义才对。
                "battery.exempt" -> result.success(
                    query { batteryExempt(it) },
                )
                "battery.request" -> result.success(
                    open { requestBatteryExempt(it) },
                )
                "allFiles.granted" -> result.success(
                    query { com.dshpartner.dshpartner.storage.StorageAccess.isAllFilesAccessGranted(it) },
                )
                "allFiles.open" -> result.success(
                    open { com.dshpartner.dshpartner.storage.StorageAccess.openAllFilesAccessSettings(it) },
                )
                "allFiles.request" -> result.success(
                    open { com.dshpartner.dshpartner.storage.StorageAccess.requestAllFilesAccess(it) },
                )
                "appDetails.open" -> result.success(
                    open { openAppDetails(it) },
                )
                "permissionSettings.open" -> result.success(
                    open { openPermissionSettings(it, call.argument<String>("capability")) },
                )
                "runtime.request" -> requestRuntimePermission(
                    call.argument<String>("permission"),
                    result,
                )
                "device.permissionEnv" -> result.success(readPermissionEnv())
                else -> result.notImplemented()
            }
        }
    }

    /** `MainActivity.onRequestPermissionsResult` 转发入口。 */
    fun onRequestPermissionsResult(
        requestCode: Int,
        @Suppress("UNUSED_PARAMETER") permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQUEST_CODE_RUNTIME) return false
        val reply = pendingRuntimeResult ?: return true
        val capability = pendingRuntimeCapability
        val requested = pendingRuntimePerms
        pendingRuntimeResult = null
        pendingRuntimeCapability = null
        pendingRuntimePerms = emptyList()

        val context = appContext
        val granted = (context != null && capability != null && PhoneCapability.granted(context, capability)) ||
            (grantResults.isNotEmpty() && grantResults.any { it == PackageManager.PERMISSION_GRANTED })
        if (granted) {
            reply.success("granted")
            return true
        }
        val host = MainActivity.current?.takeIf { !it.isFinishing && !it.isDestroyed }
        val canAskAgain = host != null && requested.any { host.shouldShowRequestPermissionRationale(it) }
        reply.success(if (canAskAgain) "denied" else "blocked")
        return true
    }

    // -------------------------------------------------------------------------
    // 查询 / 跳转的统一收口
    // -------------------------------------------------------------------------

    /**
     * 读一项事实。失败回 `null`（= 读不到），**不回 false**——两者语义不同：
     * `false` 是「用户没开」，`null` 是「这台机器没告诉我」。界面按三态呈现
     * （未开启 / 读不到），通道层不能把区别抹掉，否则接线错误永远查不出。
     */
    private fun query(block: (Context) -> Boolean): Boolean? {
        val context = appContext ?: return null
        return try {
            block(context)
        } catch (error: Throwable) {
            Log.w(TAG, "query failed type=${error.javaClass.simpleName}")
            null
        }
    }

    /** 发起一次跳转。失败回 `false`，`true` 只表示「设置页已拉起」。 */
    private fun open(block: (Context) -> Boolean): Boolean {
        val context = appContext ?: return false
        return try {
            block(context)
        } catch (error: Throwable) {
            Log.w(TAG, "open failed type=${error.javaClass.simpleName}")
            false
        }
    }

    // -------------------------------------------------------------------------
    // 通知
    // -------------------------------------------------------------------------

    private fun notificationsEnabled(context: Context): Boolean =
        NotificationManagerCompat.from(context).areNotificationsEnabled()

    private fun openNotificationSettings(context: Context): Boolean {
        val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return true
    }

    // -------------------------------------------------------------------------
    // 无障碍
    // -------------------------------------------------------------------------

    /**
     * 无障碍服务是否在系统的「已启用服务」列表里。
     *
     * 判据是 **`Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES` 里有没有本应用
     * 的这个组件**，不是「服务连上了没有」。后者会在开机后、被系统回收后、
     * 刚从设置页返回的瞬间给出 false，让用户看到「已开启的服务显示未开启」。
     *
     * 列表格式是 `包名/完整类名`，多个用 `:` 分隔；`包名/.短类名` 与
     * `包名/短类名` 两种简写也见过，所以三种写法都参与比较。
     */
    private fun accessibilityEnabled(context: Context): Boolean {
        val fullClass = com.dshpartner.dshpartner.observe.PartnerAccessibilityService::class.java.name
        val shortClass = fullClass.removePrefix("${context.packageName}.")
        // 系统三种写法都见过：`包名/完整类名`、`包名/.短类名`、`包名/短类名`。
        val candidates = setOf(
            "${context.packageName}/$fullClass",
            "${context.packageName}/.$shortClass",
            "${context.packageName}/$shortClass",
        )
        val raw = Settings.Secure.getString(
            context.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
        ) ?: return false
        return raw.split(':').any { entry ->
            candidates.any { it.equals(entry.trim(), ignoreCase = true) }
        }
    }

    // -------------------------------------------------------------------------
    // 悬浮窗
    // -------------------------------------------------------------------------

    private fun overlayGranted(context: Context): Boolean =
        Settings.canDrawOverlays(context)

    private fun openOverlaySettings(context: Context): Boolean {
        val intent = Intent(
            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
            Uri.parse("package:${context.packageName}"),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return true
    }

    // -------------------------------------------------------------------------
    // 精确闹钟
    // -------------------------------------------------------------------------

    private fun exactAlarmGranted(context: Context): Boolean =
        // **复用** `TaskAlarmChannel.canScheduleExactAlarms`，不在这里重写一份
        // 版本分支：两处各写一份时，API 判定一旦漂移，仲裁与设置页会各说各话。
        // 它内部 `getSystemService(...) as AlarmManager` 强制转换可能抛异常，
        // 由外层 [query] 的 `catch (Throwable)` 收口成「读不到」。
        com.dshpartner.dshpartner.present.TaskAlarmChannel.canScheduleExactAlarms(context)

    private fun openExactAlarmSettings(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            // 没有这个设置页：回 false，不假装跳成功。
            return false
        }
        val intent = Intent(
            Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
            Uri.parse("package:${context.packageName}"),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return true
    }

    // -------------------------------------------------------------------------
    // 通知监听
    // -------------------------------------------------------------------------

    private fun listenerEnabled(context: Context): Boolean {
        // **必须写字面量**：`Settings.Secure.ENABLED_NOTIFICATION_LISTENERS`
        // 在 SDK 里是 `@hide`（`javap` 查 android-37 的公开成员无此常量），
        // 引用它编译不过。`ENABLED_ACCESSIBILITY_SERVICES` 则是公开的，故上
        // 一条用常量。
        val raw = Settings.Secure.getString(
            context.contentResolver,
            "enabled_notification_listeners",
        ) ?: return false
        // 列表项的格式是 `包名/组件全名`，多个用 `:` 分隔。**只比斜杠前的包名**，
        // 不用 `startsWith("包名/")`：那样 `com.dshpartner.dshpartner2` 会被误判成本应用。
        return raw.split(':').any { entry ->
            val pkg = entry.trim().substringBefore('/')
            pkg.equals(context.packageName, ignoreCase = true)
        }
    }

    private fun openListenerSettings(context: Context): Boolean {
        val activity = MainActivity.current
        val component = ComponentName(context, NotificationAccessService::class.java)
        val highlighted = VendorPermissionPages.highlightIntent(
            Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS,
            component,
        )
        return VendorPermissionPages.launchIntent(context, activity, highlighted) ||
            VendorPermissionPages.launchIntent(
                context,
                activity,
                Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS),
            ) ||
            VendorPermissionPages.openAppDetails(context, activity)
    }

    // -------------------------------------------------------------------------
    // 电池优化白名单
    // -------------------------------------------------------------------------

    /**
     * 是否已加入电池优化白名单。
     *
     * 判据是系统自己的答案（`isIgnoringBatteryOptimizations`），不是「我们请求过」。
     * 强转可能抛（个别 ROM 的 PowerManager 实现异常），由 [query] 收口成 null。
     */
    private fun batteryExempt(context: Context): Boolean {
        val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(context.packageName)
    }

    /**
     * 发起「忽略电池优化」授权。
     *
     * **三段兜底**（顺序有意义）：先请求直达本应用的弹窗；厂商 ROM 常把该弹窗
     * 阉掉，于是退到「电池优化」列表页；再不行退到应用详情页——那里一定存在，
     * 用户至少能自己找到入口。三段都失败才回 false。
     *
     * 回 `true` 只表示**已发起**，不是「已授予」：系统弹窗是异步的。
     */
    private fun requestBatteryExempt(context: Context): Boolean {
        val packageUri = Uri.parse("package:${context.packageName}")
        val intents = listOf(
            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, packageUri),
            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri),
        )
        for (intent in intents) {
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                context.startActivity(intent)
                return true
            } catch (error: Throwable) {
                // 这一类 ROM 没有那个页面：换下一个，不中断。
                Log.w(TAG, "battery request fallback type=${error.javaClass.simpleName}")
            }
        }
        return false
    }

    // -------------------------------------------------------------------------
    // 应用详情页、厂商权限页、运行时权限请求与受限环境读数
    // -------------------------------------------------------------------------

    /** 打开本应用的系统「应用信息」页（含通用兜底链）。 */
    private fun openAppDetails(context: Context): Boolean =
        VendorPermissionPages.openAppDetails(context, MainActivity.current)

    /** 按厂商直达本应用权限管理页，不支持的机型自动回落应用信息与系统设置。 */
    private fun openPermissionSettings(context: Context, capability: String?): Boolean {
        if (capability == PhoneCapability.ALL_FILES || capability == "all_files" || capability == "storage") {
            return com.dshpartner.dshpartner.storage.StorageAccess.openAllFilesAccessSettings(context)
        }
        val perms = runtimePermissionsFor(capability)
        return VendorPermissionPages.openPermissionSettings(
            context,
            MainActivity.current,
            perms,
        )
    }

    /** 发起一次运行时权限系统弹窗；已在前台授予回 `granted`，需进设置回 `blocked`。 */
    private fun requestRuntimePermission(
        capability: String?,
        result: MethodChannel.Result,
    ) {
        val context = appContext
        val perms = runtimePermissionsFor(capability)
        if (context == null || capability == null || perms.isEmpty()) {
            result.success("unknown")
            return
        }
        if (PhoneCapability.granted(context, capability)) {
            result.success("granted")
            return
        }
        val host = MainActivity.current?.takeIf { !it.isFinishing && !it.isDestroyed }
        if (host == null) {
            result.success("blocked")
            return
        }
        pendingRuntimeResult?.let { stale ->
            runCatching { stale.success("denied") }
        }
        pendingRuntimeResult = result
        pendingRuntimeCapability = capability
        pendingRuntimePerms = perms
        try {
            host.requestPermissions(perms.toTypedArray(), REQUEST_CODE_RUNTIME)
        } catch (error: Throwable) {
            Log.w(TAG, "runtime request failed type=${error.javaClass.simpleName}")
            val reply = pendingRuntimeResult
            pendingRuntimeResult = null
            pendingRuntimeCapability = null
            pendingRuntimePerms = emptyList()
            reply?.success("blocked")
        }
    }

    /** 读当前设备厂商、系统 API 级、是否侧载及 Android 13+ 受限设置状态。 */
    private fun readPermissionEnv(): Map<String, Any?>? {
        val context = appContext ?: return null
        return try {
            mapOf(
                "vendor" to VendorPermissionPages.vendorOf(Build.MANUFACTURER, Build.BRAND),
                "sdkInt" to Build.VERSION.SDK_INT,
                "sideloaded" to VendorPermissionPages.isSideloaded(context),
                "restricted" to RestrictedSettings.read(context),
            )
        } catch (error: Throwable) {
            Log.w(TAG, "readPermissionEnv failed type=${error.javaClass.simpleName}")
            null
        }
    }

    private fun runtimePermissionsFor(capability: String?): List<String> = when (capability) {
        PhoneCapability.SMS -> listOf(Manifest.permission.READ_SMS)
        PhoneCapability.MEDIA -> when {
            Build.VERSION.SDK_INT >= 34 -> listOf(
                Manifest.permission.READ_EXTERNAL_STORAGE,
                Manifest.permission.READ_MEDIA_IMAGES,
                Manifest.permission.READ_MEDIA_VIDEO,
                "android.permission.READ_MEDIA_VISUAL_USER_SELECTED",
            )
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> listOf(
                Manifest.permission.READ_EXTERNAL_STORAGE,
                Manifest.permission.READ_MEDIA_IMAGES,
                Manifest.permission.READ_MEDIA_VIDEO,
            )
            else -> listOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        else -> emptyList()
    }
}
