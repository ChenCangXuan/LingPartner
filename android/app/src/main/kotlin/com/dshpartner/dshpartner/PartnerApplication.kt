package com.dshpartner.dshpartner

import android.app.ActivityManager
import android.app.Application
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.Debug
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import com.dshpartner.dshpartner.logging.NativeFileLogger
import java.io.BufferedReader
import java.io.InputStreamReader
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * 进程级崩溃、ANR 实时看门狗与系统退出原因观测。
 *
 * 只做安全脱敏记录，绝不采集异常正文、用户内容或文件路径；不接管系统既有异常链。
 */
class PartnerApplication : Application() {

    private val exitCollectorExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "partner-exit-collector").apply { isDaemon = true }
    }

    @Volatile
    private var anrWatchdogStarted = false

    override fun onCreate() {
        super.onCreate()
        try {
            AppIconChannel.reconcileFromPrefs(this)
        } catch (_: Throwable) {
        }
        NativeFileLogger.init(this)
        try {
            installCrashLogger()
        } catch (error: Throwable) {
            Log.w("PartnerApplication", "crash logger install failed type=${error.javaClass.name}")
        }
        try {
            startAnrWatchdog()
        } catch (error: Throwable) {
            Log.w("PartnerApplication", "anr watchdog start failed type=${error.javaClass.name}")
        }
        try {
            collectHistoricalExitReasonsAsync()
        } catch (error: Throwable) {
            Log.w("PartnerApplication", "exit collector start failed type=${error.javaClass.name}")
        }
    }

    private fun installCrashLogger() {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            try {
                writeCrashLog(thread, throwable)
            } catch (_: Throwable) {
                // 记录失败既不覆盖原异常，也不阻断既有 handler。
            }
            if (previous != null) {
                try {
                    previous.uncaughtException(thread, throwable)
                } catch (_: Throwable) {
                    // 上一个 handler 抛错也不在这里扩散。
                }
            } else {
                Log.w("PartnerApplication", "no previous uncaught exception handler")
            }
        }
    }

    private fun writeCrashLog(thread: Thread, throwable: Throwable) {
        val timestamp = NativeFileLogger.formatTimestamp()
        val stack = throwable.stackTrace
        val frame = stack.firstOrNull()
        val at = if (frame == null) {
            "unknown"
        } else {
            "${frame.className}.${frame.methodName}(${frame.fileName}:${frame.lineNumber})"
        }
        val frames = NativeFileLogger.formatStackFrames(stack, maxFrames = 8)
        val line = "$timestamp | ERROR | tag=crash | type=${throwable.javaClass.name} " +
            "thread=${thread.name.replace('\n', ' ')} | at=$at | frames=$frames"

        NativeFileLogger.logCrash(this, line)
        Log.e("PartnerApplication", line)
    }

    /**
     * 主线程 Looper 实时卡顿看门狗：每 1000ms 向主线程投递一次心跳；
     * 主线程阻塞 >=2500ms 时在进程仍存活期间同步抓出主线程 Java 调用栈与内存占用落盘。
     */
    private fun startAnrWatchdog() {
        if (anrWatchdogStarted) return
        anrWatchdogStarted = true
        val mainHandler = Handler(Looper.getMainLooper())
        val mainThread = Looper.getMainLooper().thread
        val pending = AtomicBoolean(false)
        val pingSentAtMs = AtomicLong(0L)
        val reportedThresholdIdx = intArrayOf(-1)
        val thresholdsMs = longArrayOf(2500L, 6000L, 12000L, 25000L)

        val tick = Runnable {
            val sent = pingSentAtMs.get()
            val stalledMs = SystemClock.uptimeMillis() - sent
            pending.set(false)
            if (reportedThresholdIdx[0] >= 0) {
                val line = "${NativeFileLogger.formatTimestamp()} | INFO | tag=ANR | " +
                    "ANR_RECOVERED totalStallMs=$stalledMs"
                NativeFileLogger.logAnr(this@PartnerApplication, line)
                reportedThresholdIdx[0] = -1
            }
        }

        val watchdog = Thread({
            while (true) {
                try {
                    Thread.sleep(1000L)
                } catch (_: InterruptedException) {
                    return@Thread
                }
                if (!pending.get()) {
                    reportedThresholdIdx[0] = -1
                    pingSentAtMs.set(SystemClock.uptimeMillis())
                    pending.set(true)
                    mainHandler.post(tick)
                    continue
                }
                val stalledMs = SystemClock.uptimeMillis() - pingSentAtMs.get()
                val nextIdx = reportedThresholdIdx[0] + 1
                if (nextIdx < thresholdsMs.size && stalledMs >= thresholdsMs[nextIdx]) {
                    reportedThresholdIdx[0] = nextIdx
                    val frames = try {
                        NativeFileLogger.formatStackFrames(mainThread.stackTrace, maxFrames = 16)
                    } catch (_: Throwable) {
                        "unavailable"
                    }
                    val rt = Runtime.getRuntime()
                    val heapUsedMb = (rt.totalMemory() - rt.freeMemory()) / (1024L * 1024L)
                    val heapMaxMb = rt.maxMemory() / (1024L * 1024L)
                    val nativeAllocMb = Debug.getNativeHeapAllocatedSize() / (1024L * 1024L)
                    val line = "${NativeFileLogger.formatTimestamp()} | ERROR | tag=ANR | " +
                        "ANR_STALL stalledMs=$stalledMs mainState=${mainThread.state.name} " +
                        "heapMb=$heapUsedMb/$heapMaxMb nativeMb=$nativeAllocMb frames=$frames"
                    NativeFileLogger.logAnr(this@PartnerApplication, line)
                    Log.w("PartnerApplication", line)
                }
            }
        }, "partner-anr-watchdog")
        watchdog.isDaemon = true
        watchdog.start()
    }

    /**
     * API 30+ 系统级进程退出历史采集（ANR / Native Crash / LMK / 异常杀进程），
     * 仅提取原因枚举、PSS/RSS 与脱敏后的 `"main"` / backtrace 帧坐标。
     */
    private fun collectHistoricalExitReasonsAsync() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        exitCollectorExecutor.execute {
            try {
                val am = getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return@execute
                val infos = am.getHistoricalProcessExitReasons(packageName, 0, 10)
                if (infos.isEmpty()) return@execute
                val prefs = getSharedPreferences("dshpartner_exit_seen", Context.MODE_PRIVATE)
                val seen = HashSet<String>(prefs.getStringSet("keys", emptySet()) ?: emptySet())
                var changed = false
                for (info in infos) {
                    val key = "${info.pid}@${info.timestamp}"
                    if (seen.contains(key)) continue
                    seen.add(key)
                    changed = true
                    val reasonName = exitReasonName(info.reason)
                    val importanceName = info.importance
                    val traceSummary = extractSanitizedTrace(info)
                    val header = "${NativeFileLogger.formatTimestamp()} | INFO | tag=Exit | " +
                        "EXIT_INFO reason=$reasonName(${info.reason}) status=${info.status} " +
                        "importance=$importanceName pssKb=${info.pss} rssKb=${info.rss} " +
                        "pid=${info.pid} atMs=${info.timestamp} trace=[$traceSummary]"
                    NativeFileLogger.logExit(this@PartnerApplication, header)
                }
                if (changed) {
                    val trimmed = seen.toList().takeLast(32).toSet()
                    prefs.edit().putStringSet("keys", trimmed).apply()
                }
            } catch (error: Throwable) {
                Log.w("PartnerApplication", "collect exit info failed type=${error.javaClass.simpleName}")
            }
        }
    }

    private fun extractSanitizedTrace(info: ApplicationExitInfo): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return ""
        val stream = try {
            info.traceInputStream
        } catch (_: Throwable) {
            null
        } ?: return ""
        return try {
            val out = ArrayList<String>(24)
            BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { reader ->
                var inMain = false
                var count = 0
                while (count < 24) {
                    val raw = reader.readLine() ?: break
                    val line = raw.trim()
                    if (line.startsWith("\"main\"")) {
                        inMain = true
                        out.add("main")
                        count++
                        continue
                    }
                    if (inMain && line.isEmpty()) {
                        inMain = false
                        continue
                    }
                    val keep = (inMain && (line.startsWith("at ") || line.startsWith("native:") || line.startsWith("| state="))) ||
                        line.startsWith("#0") ||
                        line.startsWith("#1") ||
                        line.startsWith("Cmdline:")
                    if (keep) {
                        out.add(NativeFileLogger.sanitizeSingleLine(line.take(140)))
                        count++
                    }
                }
            }
            out.joinToString(" | ")
        } catch (_: Throwable) {
            "trace-read-failed"
        }
    }

    private fun exitReasonName(reason: Int): String = when (reason) {
        ApplicationExitInfo.REASON_EXIT_SELF -> "EXIT_SELF"
        ApplicationExitInfo.REASON_SIGNALED -> "SIGNALED"
        ApplicationExitInfo.REASON_LOW_MEMORY -> "LOW_MEMORY"
        ApplicationExitInfo.REASON_CRASH -> "CRASH"
        ApplicationExitInfo.REASON_CRASH_NATIVE -> "CRASH_NATIVE"
        ApplicationExitInfo.REASON_ANR -> "ANR"
        ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "INIT_FAIL"
        ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "PERM_CHANGE"
        ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "EXCESSIVE_RESOURCE"
        ApplicationExitInfo.REASON_USER_REQUESTED -> "USER_REQUESTED"
        ApplicationExitInfo.REASON_USER_STOPPED -> "USER_STOPPED"
        ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "DEPENDENCY_DIED"
        ApplicationExitInfo.REASON_OTHER -> "OTHER"
        else -> "UNKNOWN"
    }
}
