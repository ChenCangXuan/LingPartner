package com.dshpartner.dshpartner.storage

import com.dshpartner.dshpartner.EditionPolicy
import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Process
import android.provider.Settings
import android.util.Log
import java.io.File

/**
 * 公共目录可达性与全盘文件访问权限（`MANAGE_EXTERNAL_STORAGE`）。
 *
 * 在 Android 11+（`SDK_INT >= 30`）上统一收敛至单一「所有文件访问权限」：
 * - 状态探测唯一真源为 `Environment.isExternalStorageManager()`；
 * - 授权跳转优先 `Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION`（带 `package:`），
 *   依次兜底 `ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION` 与 `ACTION_APPLICATION_DETAILS_SETTINGS`。
 */
object StorageAccess {

    private const val TAG = "StorageAccess"

    /**
     * 公共日志目录设备路径，供 `adb pull` 直接提取。
     */
    const val PUBLIC_LOG_DIR = "/storage/emulated/0/dshpartner/logs"

    const val REQUEST_CODE_STORAGE = 26001

    private const val RELATIVE_LOG_PATH = "dshpartner/logs"

    /**
     * 能建能写才返回 File，否则返回 null。
     */
    fun ensurePublicLogDir(context: Context): File? {
        if (!EditionPolicy.SHARED_LOGS) return null
        val candidates = ArrayList<File>(2)
        candidates.add(File(PUBLIC_LOG_DIR))
        try {
            val primary = Environment.getExternalStorageDirectory()
            if (primary != null) {
                val alt = File(primary, RELATIVE_LOG_PATH)
                if (alt.absolutePath != PUBLIC_LOG_DIR) candidates.add(alt)
            }
        } catch (e: Throwable) {
            Log.i(TAG, "ensurePublicLogDir primaryStorageUnavailable ex=${e.javaClass.simpleName}")
        }
        for (dir in candidates) {
            if (isWritableDir(dir)) return dir
        }
        Log.w(TAG, "ensurePublicLogDir unreachable code=E_PUBLIC_LOG_DIR_UNREACHABLE")
        return null
    }

    private fun isWritableDir(dir: File): Boolean {
        return try {
            if (!dir.isDirectory && !dir.mkdirs()) return false
            val probe = File(dir, ".write-probe")
            probe.writeText("1")
            probe.delete()
            true
        } catch (_: Throwable) {
            false
        }
    }

    /**
     * 是否已开启「所有文件访问权限（全盘读写）」。
     *
     * Android 11+（API 30+）唯一真实判据为 `Environment.isExternalStorageManager()`；
     * Android 10 及以下无该独立开关，回退外部存储运行时权限。
     */
    fun isAllFilesAccessGranted(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return try {
                Environment.isExternalStorageManager()
            } catch (e: Throwable) {
                Log.i(TAG, "isExternalStorageManager unavailable ex=${e.javaClass.simpleName}")
                false
            }
        }
        return hasWriteExternalStorage(context)
    }

    /**
     * 兼容旧调用方（公共日志目录判据）：在 Android 11+ 优先检查全盘文件权限，
     * 其次检查旧版存储权限。
     */
    fun isLegacyStorageGranted(context: Context): Boolean {
        if (isAllFilesAccessGranted(context)) return true
        return hasWriteExternalStorage(context)
    }

    private fun hasWriteExternalStorage(context: Context): Boolean = try {
        val pid = Process.myPid()
        val uid = Process.myUid()
        context.checkPermission(
            Manifest.permission.WRITE_EXTERNAL_STORAGE,
            pid,
            uid,
        ) == PackageManager.PERMISSION_GRANTED
    } catch (_: Throwable) {
        false
    }

    /**
     * 显式发起「所有文件访问权限」系统设置跳转（Android 11+ 直达本包全文件访问页，
     * 兜底总列表页；Android 10 及以下走运行时权限或应用详情页）。
     */
    fun requestAllFilesAccess(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return openAllFilesAccessSettings(context)
        }
        if (hasWriteExternalStorage(context)) {
            return openAllFilesAccessSettings(context)
        }
        if (context is Activity && !context.isFinishing) {
            return try {
                context.requestPermissions(
                    arrayOf(
                        Manifest.permission.WRITE_EXTERNAL_STORAGE,
                        Manifest.permission.READ_EXTERNAL_STORAGE,
                    ),
                    REQUEST_CODE_STORAGE,
                )
                true
            } catch (e: Throwable) {
                Log.w(TAG, "requestAllFilesAccess runtime failed ex=${e.javaClass.simpleName}")
                openAllFilesAccessSettings(context)
            }
        }
        return openAllFilesAccessSettings(context)
    }

    /**
     * 发起存储授权动作。Android 11+（`SDK_INT >= 30`）上直接打开全盘文件访问设置页，
     * 不再误调无法解锁全盘读写的旧运行时权限框。
     */
    fun requestLegacyStorage(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            if (isAllFilesAccessGranted(context)) {
                Log.i(TAG, "requestLegacyStorage allFilesAlreadyGranted")
                return false
            }
            return openAllFilesAccessSettings(context)
        }
        if (isLegacyStorageGranted(context)) {
            Log.i(TAG, "requestLegacyStorage alreadyGranted")
            return false
        }
        if (context is Activity && !context.isFinishing) {
            return try {
                context.requestPermissions(
                    arrayOf(
                        Manifest.permission.WRITE_EXTERNAL_STORAGE,
                        Manifest.permission.READ_EXTERNAL_STORAGE,
                    ),
                    REQUEST_CODE_STORAGE,
                )
                Log.i(TAG, "requestLegacyStorage dialogDispatched")
                true
            } catch (e: Throwable) {
                Log.w(TAG, "requestLegacyStorage dialog failed ex=${e.javaClass.simpleName}")
                openAllFilesAccessSettings(context)
            }
        }
        return openAllFilesAccessSettings(context)
    }

    fun openAllFilesAccessSettings(context: Context): Boolean {
        val packageUri = Uri.parse("package:${context.packageName}")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                context.startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                        packageUri,
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                Log.i(TAG, "openAllFilesAccessSettings perAppDispatched")
                return true
            } catch (e: Throwable) {
                Log.i(TAG, "perAppAllFilesUnavailable ex=${e.javaClass.simpleName}")
                try {
                    context.startActivity(
                        Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    )
                    Log.i(TAG, "openAllFilesAccessSettings fallbackDispatched")
                    return true
                } catch (e2: Throwable) {
                    Log.w(TAG, "openAllFilesAccessSettings fallbackFailed ex=${e2.javaClass.simpleName}")
                }
            }
        }
        return try {
            context.startActivity(
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            Log.i(TAG, "openAllFilesAccessSettings appDetailsDispatched")
            true
        } catch (e: Throwable) {
            Log.w(TAG, "openAllFilesAccessSettings failed ex=${e.javaClass.simpleName}")
            false
        }
    }
}
