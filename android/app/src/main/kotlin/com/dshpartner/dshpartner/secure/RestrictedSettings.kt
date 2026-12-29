package com.dshpartner.dshpartner.secure

import android.app.AppOpsManager
import android.content.Context
import android.os.Build
import android.os.Process

/**
 * Android 13+「受限制的设置」状态读取（直接移植自 `C:\Projects\dsh-go` `RestrictedSettings`）。
 *
 * 非应用商店侧载安装的 APK 在 Android 13+ 会被限制「无障碍」「通知使用权」，
 * 在 Android 15+ 还会进一步限制「读取短信」运行时权限。
 * 系统把该限制存在 `android:access_restricted_settings` AppOp 里：
 * - `clear`: 从未受限（商店安装）或用户已在应用信息里允许；
 * - `guarded`: 受限且应用信息菜单里尚未出现「允许受限制的设置」，需先尝试点一次或弹出受限提示；
 * - `acknowledged`: 受限且应用信息右上角/高级设置里已出现「允许受限制的设置」，可直接去解除。
 *
 * ROM 拒绝读取或未给出明确答案时回 `null`，由上层按「可能受限」稳妥提示。
 */
object RestrictedSettings {
    const val GUARDED = "guarded"
    const val ACKNOWLEDGED = "acknowledged"
    const val CLEAR = "clear"

    private const val OP = "android:access_restricted_settings"

    // PackageInstaller.PACKAGE_SOURCE_*（API 33+）
    private const val SOURCE_OTHER = 1
    private const val SOURCE_STORE = 2
    private const val SOURCE_LOCAL_FILE = 3
    private const val SOURCE_DOWNLOADED_FILE = 4

    /** 把 AppOp 模式与安装来源折算成统一三值状态；不可判定时回 `null`。 */
    fun state(sdk: Int, mode: Int?, packageSource: Int?): String? {
        if (sdk < 33) return CLEAR
        return when (mode) {
            AppOpsManager.MODE_ALLOWED -> CLEAR
            AppOpsManager.MODE_ERRORED -> GUARDED
            AppOpsManager.MODE_IGNORED -> ACKNOWLEDGED
            AppOpsManager.MODE_DEFAULT -> when (packageSource) {
                SOURCE_LOCAL_FILE, SOURCE_DOWNLOADED_FILE -> GUARDED
                SOURCE_STORE, SOURCE_OTHER -> CLEAR
                else -> null
            }
            else -> null
        }
    }

    /** 读取本应用当前的受限设置状态；不支持或被拒时回 `null`。 */
    fun read(context: Context): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return CLEAR
        val mode = try {
            val ops = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
            @Suppress("DEPRECATION")
            ops.unsafeCheckOpRawNoThrow(OP, Process.myUid(), context.packageName)
        } catch (_: Throwable) {
            return null
        }
        val source = try {
            context.packageManager.getInstallSourceInfo(context.packageName).packageSource
        } catch (_: Throwable) {
            null
        }
        return state(Build.VERSION.SDK_INT, mode, source)
    }
}
