package com.dshpartner.dshpartner.phone

import android.content.Context
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import rikka.shizuku.Shizuku
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * 纯 JVM 可测的无障碍保活计划与退避计算（V1.6-W6）。
 *
 * 严禁任何无线 ADB 自配对或 Root `su` 路径；仅基于 Shizuku/Sui 授予的
 * `WRITE_SECURE_SETTINGS` 维护本应用两个无障碍服务的启用列表。
 */
object A11yKeeperPlan {

    const val BASE_BACKOFF_MS: Long = 5_000L
    const val MAX_BACKOFF_MS: Long = 600_000L

    val targetServices: List<String> = listOf(
        "${com.dshpartner.dshpartner.BuildConfig.APPLICATION_ID}/com.dshpartner.dshpartner.observe.PartnerAccessibilityService",
        "${com.dshpartner.dshpartner.BuildConfig.APPLICATION_ID}/com.dshpartner.dshpartner.phone.A11yDriver",
    )

    /**
     * 计算写入 `ENABLED_ACCESSIBILITY_SERVICES` 的新字符串。
     *
     * 保留用户已启用的其他应用无障碍服务，幂等补齐本应用缺失的无障碍组件；
     * 若本应用组件均已在列表中（无论完整类名或短类名写法），返回 null 表示无需写回。
     */
    fun computeUpdatedServices(
        currentRaw: String?,
        packageName: String = com.dshpartner.dshpartner.BuildConfig.APPLICATION_ID,
        classNames: List<String> = PhoneCapability.accessibilityClassNames,
    ): String? {
        val existing = currentRaw
            ?.split(':')
            ?.map { it.trim() }
            ?.filter { it.isNotEmpty() }
            ?.toMutableList()
            ?: mutableListOf()

        var changed = false
        for (className in classNames) {
            val alreadyPresent = accessibilityEnabledIn(
                raw = existing.joinToString(":"),
                packageName = packageName,
                classNames = listOf(className),
            )
            if (!alreadyPresent) {
                existing.add("$packageName/$className")
                changed = true
            }
        }
        return if (changed) existing.joinToString(":") else null
    }

    /** 指数退避：5s, 10s, 20s, ... 上限 10 分钟。 */
    fun nextBackoffMs(attempt: Int): Long {
        val clamped = attempt.coerceIn(0, 12)
        val raw = BASE_BACKOFF_MS shl clamped
        return raw.coerceAtMost(MAX_BACKOFF_MS)
    }
}

/**
 * Shizuku / Sui 专属特权通道桥接（V1.6-W6）。
 *
 * 硬红线：
 * - 仅依赖系统已安装的 Shizuku 或 Sui（`dev.rikka.shizuku:api:13.1.5`）；
 * - 严禁无线调试自配对、mDNS 扫描与 Root `su`。
 */
object ShizukuBridge {

    private const val TAG = "ShizukuBridge"
    private const val SHIZUKU_MANAGER_PKG = "moe.shizuku.privileged.api"
    private const val REQUEST_CODE = 16061

    private val initialized = AtomicBoolean(false)
    private val binderAlive = AtomicBoolean(false)
    private val pendingCallbacks = CopyOnWriteArrayList<(Boolean) -> Unit>()

    private val binderReceivedListener = Shizuku.OnBinderReceivedListener {
        binderAlive.set(true)
        Log.i(TAG, "shizuku binder received")
    }

    private val binderDeadListener = Shizuku.OnBinderDeadListener {
        binderAlive.set(false)
        PrivilegedDisplayClient.onBinderDead()
        Log.i(TAG, "shizuku binder dead")
    }

    private val permissionResultListener =
        Shizuku.OnRequestPermissionResultListener { requestCode, grantResult ->
            if (requestCode != REQUEST_CODE) return@OnRequestPermissionResultListener
            val granted = grantResult == PackageManager.PERMISSION_GRANTED
            Log.i(TAG, "shizuku permission result granted=$granted")
            val callbacks = pendingCallbacks.toList()
            pendingCallbacks.clear()
            for (callback in callbacks) {
                runCatching { callback(granted) }
            }
        }

    fun init(context: Context) {
        if (!initialized.compareAndSet(false, true)) return
        runCatching {
            Shizuku.addBinderReceivedListenerSticky(binderReceivedListener)
            Shizuku.addBinderDeadListener(binderDeadListener)
            Shizuku.addRequestPermissionResultListener(permissionResultListener)
            binderAlive.set(pingBinderSafe())
        }.onFailure { error ->
            Log.w(TAG, "shizuku init failed type=${error.javaClass.simpleName}")
        }
        A11yKeeper.scheduleIfPermitted(context.applicationContext)
    }

    fun isBinderAlive(): Boolean {
        val alive = pingBinderSafe()
        binderAlive.set(alive)
        return alive
    }

    fun hasPermission(): Boolean {
        if (!isBinderAlive()) return false
        return runCatching {
            if (Shizuku.isPreV11()) {
                false
            } else {
                Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
            }
        }.getOrDefault(false)
    }

    fun isSui(): Boolean {
        return runCatching {
            val suiClass = Class.forName("rikka.sui.Sui")
            val method = suiClass.getMethod("isSui")
            (method.invoke(null) as? Boolean) == true
        }.getOrDefault(false)
    }

    fun isShizukuInstalled(context: Context): Boolean {
        if (isSui()) return true
        return runCatching {
            context.packageManager.getPackageInfo(SHIZUKU_MANAGER_PKG, 0)
            true
        }.getOrDefault(false)
    }

    fun hasWriteSecureSettings(context: Context): Boolean =
        context.checkSelfPermission(android.Manifest.permission.WRITE_SECURE_SETTINGS) ==
            PackageManager.PERMISSION_GRANTED

    fun requestPermission(context: Context, onResult: (Boolean) -> Unit) {
        init(context.applicationContext)
        if (!isBinderAlive()) {
            openShizukuApp(context)
            onResult(false)
            return
        }
        if (hasPermission()) {
            onResult(true)
            return
        }
        if (runCatching { Shizuku.isPreV11() }.getOrDefault(true)) {
            onResult(false)
            return
        }
        pendingCallbacks.add(onResult)
        runCatching {
            Shizuku.requestPermission(REQUEST_CODE)
        }.onFailure { error ->
            Log.w(TAG, "requestPermission failed type=${error.javaClass.simpleName}")
            pendingCallbacks.remove(onResult)
            onResult(false)
        }
    }

    fun openShizukuApp(context: Context): Boolean {
        val launch = context.packageManager.getLaunchIntentForPackage(SHIZUKU_MANAGER_PKG)
            ?: return false
        return runCatching {
            launch.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(launch)
            true
        }.getOrDefault(false)
    }

    /**
     * 通过已授权的 Shizuku 通道为本应用授予 `WRITE_SECURE_SETTINGS` 并立即尝试保活无障碍。
     */
    fun grantWriteSecureSettings(context: Context): Boolean {
        val appContext = context.applicationContext
        if (hasWriteSecureSettings(appContext)) {
            A11yKeeper.ensureEnabled(appContext)
            return true
        }
        if (!hasPermission()) return false
        val ok = PrivilegedDisplayClient.grantWriteSecureSettings(appContext)
        val granted = ok && hasWriteSecureSettings(appContext)
        if (granted) {
            A11yKeeper.ensureEnabled(appContext)
        }
        return granted
    }

    private fun pingBinderSafe(): Boolean = runCatching {
        Shizuku.pingBinder()
    }.getOrDefault(false)
}

/**
 * 基于 `WRITE_SECURE_SETTINGS` 的无障碍自动恢复与保活器（V1.6-W6）。
 */
object A11yKeeper {

    private const val TAG = "A11yKeeper"
    private val mainHandler = Handler(Looper.getMainLooper())
    private val failures = AtomicInteger(0)
    private val scheduled = AtomicBoolean(false)

    fun scheduleIfPermitted(context: Context) {
        val appContext = context.applicationContext
        if (!ShizukuBridge.hasWriteSecureSettings(appContext)) return
        if (!scheduled.compareAndSet(false, true)) return
        mainHandler.postDelayed({
            scheduled.set(false)
            val ok = ensureEnabled(appContext)
            if (!ok) {
                val delay = A11yKeeperPlan.nextBackoffMs(failures.getAndIncrement())
                mainHandler.postDelayed({ scheduleIfPermitted(appContext) }, delay)
            } else {
                failures.set(0)
            }
        }, A11yKeeperPlan.BASE_BACKOFF_MS)
    }

    fun ensureEnabled(context: Context): Boolean {
        val appContext = context.applicationContext
        if (!ShizukuBridge.hasWriteSecureSettings(appContext)) return false
        return runCatching {
            val resolver = appContext.contentResolver
            val current = Settings.Secure.getString(
                resolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            )
            val updated = A11yKeeperPlan.computeUpdatedServices(
                currentRaw = current,
                packageName = appContext.packageName,
            )
            if (updated != null) {
                Settings.Secure.putString(
                    resolver,
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                    updated,
                )
            }
            Settings.Secure.putInt(resolver, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
            true
        }.onFailure { error ->
            Log.w(TAG, "ensureEnabled failed type=${error.javaClass.simpleName}")
        }.getOrDefault(false)
    }
}
