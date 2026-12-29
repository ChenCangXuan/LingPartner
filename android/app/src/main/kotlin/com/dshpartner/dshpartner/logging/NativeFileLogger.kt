package com.dshpartner.dshpartner.logging

import android.content.Context
import android.util.Log
import com.dshpartner.dshpartner.storage.StorageAccess
import java.io.File
import java.io.FileOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * 原生侧结构化日志落盘器（无 PII / 无异常正文 / 按日分类持久化）。
 *
 * 与 Dart 侧 [AppLogger] 共存同一日志目录（公共 `/storage/emulated/0/dshpartner/logs/`
 * 优先，回落应用私有 `filesDir/logs/`），按职责独立写进：
 * - `app-<day>-crash.log`：未捕获崩溃及精简调用栈
 * - `app-<day>-anr.log`：主线程 Looper 看门狗实时卡顿与主线程栈
 * - `app-<day>-exit.log`：API 30+ 系统进程退出历史与脱敏 ANR/Native trace
 * - `app-<day>-native.log`：前台服务、浮窗、无障碍与通知桥生命周期/异常事件
 *
 * 独立于普通 `app-<day>.log` 命名后缀，确保普通滚动轮转不会冲掉关键现场。
 */
object NativeFileLogger {

    private const val TAG = "PartnerNativeLog"
    private const val MAX_FILE_BYTES = 2L * 1024L * 1024L
    private const val MAX_FILES_PER_KIND = 8
    private val lock = Any()

    @Volatile
    private var cachedAppContext: Context? = null

    fun init(context: Context) {
        cachedAppContext = context.applicationContext
    }

    fun logCrash(context: Context?, line: String) {
        appendLine(context, suffix = "crash", line = line, syncDisk = true)
    }

    fun logAnr(context: Context?, line: String) {
        appendLine(context, suffix = "anr", line = line, syncDisk = true)
    }

    fun logExit(context: Context?, line: String) {
        appendLine(context, suffix = "exit", line = line, syncDisk = false)
    }

    fun logNative(
        context: Context?,
        tag: String,
        level: String,
        detail: String,
    ) {
        val now = Date()
        val clean = sanitizeSingleLine(detail)
        val line = "${formatTimestamp(now)} | $level | tag=$tag | $clean"
        appendLine(context, suffix = "native", line = line, syncDisk = level == "ERROR")
    }

    fun formatTimestamp(now: Date = Date()): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssZZZZZ", Locale.US).apply {
            timeZone = TimeZone.getDefault()
        }.format(now)

    fun dayStamp(now: Date = Date()): String =
        SimpleDateFormat("yyyyMMdd", Locale.US).format(now)

    /** 抽取前 [maxFrames] 帧纯代码坐标（仅类名.方法名(文件名:行号)，不含任何变量或路径）。 */
    fun formatStackFrames(stackTrace: Array<StackTraceElement>, maxFrames: Int = 12): String {
        if (stackTrace.isEmpty()) return "unknown"
        return stackTrace
            .take(maxFrames)
            .joinToString(" <- ") { f ->
                val file = f.fileName ?: "?"
                "${f.className}.${f.methodName}($file:${f.lineNumber})"
            }
    }

    fun sanitizeSingleLine(raw: String): String =
        raw.replace('\r', ' ').replace('\n', ' ').trim()

    private fun resolveLogDir(context: Context?): File? {
        val ctx = context ?: cachedAppContext ?: return null
        val pub = try {
            StorageAccess.ensurePublicLogDir(ctx)
        } catch (_: Throwable) {
            null
        }
        return pub ?: File(ctx.filesDir, "logs").apply {
            try {
                mkdirs()
            } catch (_: Throwable) {
            }
        }
    }

    private fun appendLine(
        context: Context?,
        suffix: String,
        line: String,
        syncDisk: Boolean,
    ) {
        synchronized(lock) {
            val dir = resolveLogDir(context) ?: return
            val day = dayStamp()
            val file = resolveWritableFile(dir, day, suffix) ?: return
            try {
                FileOutputStream(file, true).use { out ->
                    out.write((sanitizeSingleLine(line) + "\n").toByteArray(Charsets.UTF_8))
                    if (syncDisk) {
                        try {
                            out.fd.sync()
                        } catch (_: Throwable) {
                        }
                    }
                }
            } catch (error: Throwable) {
                Log.w(TAG, "write failed suffix=$suffix type=${error.javaClass.simpleName}")
            }
        }
    }

    private fun resolveWritableFile(dir: File, day: String, suffix: String): File? {
        val base = File(dir, "app-$day-$suffix.log")
        if (!base.exists() || base.length() < MAX_FILE_BYTES) {
            pruneOldKindFiles(dir, suffix)
            return base
        }
        var n = 2
        while (n < 50) {
            val rolled = File(dir, "app-$day-$n-$suffix.log")
            if (!rolled.exists() || rolled.length() < MAX_FILE_BYTES) {
                pruneOldKindFiles(dir, suffix)
                return rolled
            }
            n++
        }
        return base
    }

    private fun pruneOldKindFiles(dir: File, suffix: String) {
        try {
            val tag = "-$suffix.log"
            val matched = dir.listFiles { f ->
                f.isFile && f.name.startsWith("app-") && f.name.endsWith(tag)
            } ?: return
            if (matched.size <= MAX_FILES_PER_KIND) return
            matched.sortBy { it.lastModified() }
            val excess = matched.size - MAX_FILES_PER_KIND
            for (i in 0 until excess) {
                try {
                    matched[i].delete()
                } catch (_: Throwable) {
                }
            }
        } catch (_: Throwable) {
        }
    }
}
