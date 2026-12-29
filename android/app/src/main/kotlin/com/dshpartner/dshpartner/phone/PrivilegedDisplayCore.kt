package com.dshpartner.dshpartner.phone

import android.content.ComponentName
import android.content.Context
import android.content.ServiceConnection
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.os.Binder
import android.os.Build
import android.os.IBinder
import android.os.Parcel
import android.os.Process
import android.util.Base64
import android.util.Log
import androidx.annotation.Keep
import rikka.shizuku.Shizuku
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * 纯 JVM 可测的量产零售版 Android 14/15 后台虚拟屏幕能力判据与标志位策略。
 *
 * 硬约束：
 * 1. 严禁在 Android 14（API 34）以下虚报虚拟桌面可用，也严禁静默回退抢占用户主屏；
 * 2. 严禁携带系统签名专属的 `VIRTUAL_DISPLAY_FLAG_TRUSTED` (`1 shl 10`)，
 *    量产零售 ROM 统一使用 `VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY | VIRTUAL_DISPLAY_FLAG_PUBLIC`。
 */
sealed class VirtualDisplayAvailability {
    object Ready : VirtualDisplayAvailability()

    data class Unavailable(
        val code: String,
        val hint: String,
    ) : VirtualDisplayAvailability()
}

data class VirtualDisplayFrame(
    val displayId: Int,
    val filePath: String,
    val pngBase64: String,
    val width: Int,
    val height: Int,
)

object VirtualDisplayPolicy {
    const val MIN_SDK: Int = 34
    const val DEFAULT_WIDTH: Int = 1080
    const val DEFAULT_HEIGHT: Int = 2400
    const val DEFAULT_DPI: Int = 420

    // 与 DisplayManager 常量位值严格一致（纯常量供 JVM 单测直接校验）
    const val FLAG_PUBLIC: Int = 1 shl 0
    const val FLAG_OWN_CONTENT_ONLY: Int = 1 shl 3
    const val FLAG_TRUSTED_FORBIDDEN: Int = 1 shl 10

    fun isSdkSupported(sdkInt: Int): Boolean = sdkInt >= MIN_SDK

    /**
     * 量产零售机 Android 14/15 兼容虚拟屏标志组合：仅 `OWN_CONTENT_ONLY | PUBLIC`，不含 `TRUSTED`。
     */
    fun retailVirtualDisplayFlags(): Int = FLAG_OWN_CONTENT_ONLY or FLAG_PUBLIC

    fun hasForbiddenTrustedFlag(flags: Int): Boolean =
        (flags and FLAG_TRUSTED_FORBIDDEN) != 0

    fun checkAvailability(sdkInt: Int, shizukuGranted: Boolean): VirtualDisplayAvailability {
        if (!shizukuGranted) {
            return VirtualDisplayAvailability.Unavailable(
                code = "${PhoneFailure.PERMISSION_REVOKED}:shizuku",
                hint = "后台虚拟桌面需要先授权 Shizuku/Sui 通道，已拒绝回退到主屏。",
            )
        }
        if (!isSdkSupported(sdkInt)) {
            return VirtualDisplayAvailability.Unavailable(
                code = "${PhoneFailure.CAPABILITY_LOST}:virtual_display",
                hint = "后台虚拟桌面仅支持 Android 14 及以上系统（当前 API $sdkInt），已拒绝回退到主屏。",
            )
        }
        return VirtualDisplayAvailability.Ready
    }

    fun isSafePackageName(pkg: String): Boolean =
        pkg.length in 3..120 && pkg.all { it.isLetterOrDigit() || it == '.' || it == '_' }

    fun isSafeComponentSuffix(comp: String): Boolean =
        comp.length in 1..180 && comp.all { it.isLetterOrDigit() || it == '.' || it == '_' || it == '$' }

    /**
     * 构造 Shizuku `am start --display <displayId>` 参数列表（纯 JVM 可测）。
     */
    fun buildLaunchAppArgs(displayId: Int, packageName: String, activity: String? = null): List<String> {
        if (displayId <= 0) {
            throw PhoneFailure.badArgument("displayId 必须为正整数")
        }
        val pkg = packageName.trim()
        if (!isSafePackageName(pkg)) {
            throw PhoneFailure.badArgument("非法包名")
        }
        val act = activity?.trim().orEmpty()
        return if (act.isNotEmpty() && isSafeComponentSuffix(act)) {
            listOf("am", "start", "--display", displayId.toString(), "-n", "$pkg/$act")
        } else {
            listOf(
                "am",
                "start",
                "--display",
                displayId.toString(),
                "-a",
                "android.intent.action.MAIN",
                "-c",
                "android.intent.category.LAUNCHER",
                pkg,
            )
        }
    }
}

/**
 * 运行在 Shizuku UserService（UID 2000 shell 进程）内的离屏虚拟屏与定向执行内核。
 *
 * 零售版 Android 14/15 兼容设计：
 * - 创建虚拟屏仅传 `VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY | VIRTUAL_DISPLAY_FLAG_PUBLIC`，
 *   彻底去除会触发 `SecurityException` 的 `TRUSTED` 标志；
 * - 绑定 `ImageReader` 实时缓存最新有效帧，为 `screen_read(background: true)` 导出 PNG；
 * - 通过 `am start --display <displayId>` 与 `input -d <displayId> tap/swipe/keyevent/text`
 *   实现无抢焦后台操作。
 */
@Keep
class PrivilegedDisplayUserService @Keep constructor() : Binder() {

    private var virtualDisplay: VirtualDisplay? = null
    private var imageReader: ImageReader? = null
    private var lastCapturedPng: ByteArray? = null

    @Keep
    fun destroy() {
        releaseDisplay()
    }

    override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
        if (code == INTERFACE_TRANSACTION) {
            reply?.writeString(DESCRIPTOR)
            return true
        }
        return when (code) {
            TX_PING -> {
                data.enforceInterface(DESCRIPTOR)
                reply?.writeNoException()
                reply?.writeInt(Process.myUid())
                true
            }
            TX_ENSURE_DISPLAY -> {
                data.enforceInterface(DESCRIPTOR)
                val width = data.readInt().coerceIn(540, 2160)
                val height = data.readInt().coerceIn(960, 3840)
                val dpi = data.readInt().coerceIn(160, 640)
                val result = ensureDisplayLocked(width, height, dpi)
                reply?.writeNoException()
                reply?.writeInt(result)
                true
            }
            TX_LAUNCH_APP -> {
                data.enforceInterface(DESCRIPTOR)
                val displayId = data.readInt()
                val packageName = data.readString().orEmpty()
                val activity = data.readString().orEmpty()
                val res = launchAppOnDisplay(displayId, packageName, activity)
                reply?.writeNoException()
                reply?.writeInt(res.exitCode)
                reply?.writeString(res.stdout)
                reply?.writeString(res.stderr)
                true
            }
            TX_CAPTURE_DISPLAY -> {
                data.enforceInterface(DESCRIPTOR)
                val png = captureDisplayPng()
                reply?.writeNoException()
                reply?.writeByteArray(png)
                true
            }
            TX_INJECT_TAP -> {
                data.enforceInterface(DESCRIPTOR)
                val displayId = data.readInt()
                val x = data.readInt()
                val y = data.readInt()
                val longPress = data.readInt() != 0
                val cmd = DisplayInputCommandBuilder.buildTapCommand(displayId, x, y, longPress)
                val res = runShellProcess(cmd, 5_000L)
                reply?.writeNoException()
                reply?.writeInt(res.exitCode)
                true
            }
            TX_INJECT_SWIPE -> {
                data.enforceInterface(DESCRIPTOR)
                val displayId = data.readInt()
                val x1 = data.readInt()
                val y1 = data.readInt()
                val x2 = data.readInt()
                val y2 = data.readInt()
                val durationMs = data.readInt().coerceIn(50, 2000)
                val cmd = DisplayInputCommandBuilder.buildSwipeCommand(displayId, x1, y1, x2, y2, durationMs)
                val res = runShellProcess(cmd, 5_000L)
                reply?.writeNoException()
                reply?.writeInt(res.exitCode)
                true
            }
            TX_INJECT_KEY -> {
                data.enforceInterface(DESCRIPTOR)
                val displayId = data.readInt()
                val keyCode = data.readInt()
                val cmd = DisplayInputCommandBuilder.buildKeyEventCommand(displayId, keyCode)
                val res = runShellProcess(cmd, 5_000L)
                reply?.writeNoException()
                reply?.writeInt(res.exitCode)
                true
            }
            TX_INJECT_TEXT -> {
                data.enforceInterface(DESCRIPTOR)
                val displayId = data.readInt()
                val text = data.readString().orEmpty()
                val res = runCatching {
                    val cmd = DisplayInputCommandBuilder.buildTextCommand(displayId, text)
                    runShellProcess(cmd, 5_000L)
                }.getOrElse { ShellExecResult(-1, "", it.javaClass.simpleName, false) }
                reply?.writeNoException()
                reply?.writeInt(res.exitCode)
                true
            }
            TX_GRANT_WRITE_SECURE -> {
                data.enforceInterface(DESCRIPTOR)
                val pkg = data.readString().orEmpty()
                val ok = if (VirtualDisplayPolicy.isSafePackageName(pkg)) {
                    runShellProcess("pm grant $pkg android.permission.WRITE_SECURE_SETTINGS", 8_000L).exitCode == 0
                } else {
                    false
                }
                reply?.writeNoException()
                reply?.writeInt(if (ok) 1 else 0)
                true
            }
            TX_EXEC_SHELL -> {
                data.enforceInterface(DESCRIPTOR)
                val command = data.readString().orEmpty()
                val timeoutMs = data.readLong().coerceIn(1_000L, 30_000L)
                val res = runShellProcess(command, timeoutMs)
                reply?.writeNoException()
                reply?.writeInt(res.exitCode)
                reply?.writeString(res.stdout)
                reply?.writeString(res.stderr)
                reply?.writeInt(if (res.timedOut) 1 else 0)
                reply?.writeInt(Process.myUid())
                true
            }
            TX_INSTALL_APK -> {
                data.enforceInterface(DESCRIPTOR)
                val apkPath = data.readString().orEmpty()
                val res = runProcessArgs(listOf("pm", "install", "-r", apkPath), 60_000L)
                reply?.writeNoException()
                reply?.writeInt(res.exitCode)
                reply?.writeString(res.stdout)
                reply?.writeString(res.stderr)
                true
            }
            TX_DESTROY_DISPLAY -> {
                data.enforceInterface(DESCRIPTOR)
                releaseDisplay()
                reply?.writeNoException()
                true
            }
            else -> super.onTransact(code, data, reply, flags)
        }
    }

    @Synchronized
    private fun ensureDisplayLocked(width: Int, height: Int, dpi: Int): Int {
        if (Build.VERSION.SDK_INT < VirtualDisplayPolicy.MIN_SDK) return -1
        virtualDisplay?.display?.displayId?.let { existingId ->
            if (existingId > 0) return existingId
        }
        var createdReader: ImageReader? = null
        return try {
            val dm = resolveDisplayManager() ?: return -1
            val reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
            createdReader = reader
            // 量产零售机兼容标志：仅 OWN_CONTENT_ONLY | PUBLIC，不携带系统签名专属 TRUSTED 标志
            val flags = DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY or
                DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC
            val created = dm.createVirtualDisplay(
                "DSHPartnerVirtualDesktop",
                width,
                height,
                dpi,
                reader.surface,
                flags,
            )
            if (created == null) {
                runCatching { reader.close() }
                -1
            } else {
                imageReader = reader
                virtualDisplay = created
                lastCapturedPng = null
                created.display?.displayId ?: -1
            }
        } catch (_: Throwable) {
            runCatching { createdReader?.close() }
            -1
        }
    }

    @Synchronized
    private fun captureDisplayPng(): ByteArray {
        val reader = imageReader ?: return ByteArray(0)
        var image = runCatching { reader.acquireLatestImage() }.getOrNull()
        if (image == null && lastCapturedPng == null) {
            // 刚启动应用时等待首个渲染帧就绪（有界短等，最多 180ms）
            for (attempt in 0 until 3) {
                runCatching { Thread.sleep(60L) }
                image = runCatching { reader.acquireLatestImage() }.getOrNull()
                if (image != null) break
            }
        }
        if (image == null) {
            return lastCapturedPng ?: ByteArray(0)
        }
        return try {
            val plane = image.planes[0]
            val buffer: ByteBuffer = plane.buffer
            val pixelStride = plane.pixelStride
            val rowStride = plane.rowStride
            val rowPadding = rowStride - pixelStride * image.width
            val bitmap = Bitmap.createBitmap(
                image.width + rowPadding / pixelStride,
                image.height,
                Bitmap.Config.ARGB_8888,
            )
            bitmap.copyPixelsFromBuffer(buffer)
            val cropped = Bitmap.createBitmap(bitmap, 0, 0, image.width, image.height)
            bitmap.recycle()
            val encoded = encodeBoundedPng(cropped)
            cropped.recycle()
            if (encoded.isNotEmpty()) {
                lastCapturedPng = encoded
            }
            encoded
        } catch (_: Throwable) {
            lastCapturedPng ?: ByteArray(0)
        } finally {
            runCatching { image.close() }
        }
    }

    private fun encodeBoundedPng(source: Bitmap): ByteArray {
        val out = ByteArrayOutputStream()
        source.compress(Bitmap.CompressFormat.PNG, 90, out)
        val first = out.toByteArray()
        if (first.size <= MAX_BINDER_PNG_BYTES) return first
        // 超出 Binder 单次安全帧体积时等比缩放至 540px 宽，避免 TransactionTooLargeException
        val targetWidth = 540.coerceAtMost(source.width)
        val ratio = targetWidth.toFloat() / source.width.toFloat()
        val targetHeight = (source.height * ratio).toInt().coerceAtLeast(1)
        val scaled = Bitmap.createScaledBitmap(source, targetWidth, targetHeight, true)
        return try {
            val reduced = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.PNG, 85, reduced)
            reduced.toByteArray()
        } finally {
            if (scaled !== source) scaled.recycle()
        }
    }

    @Synchronized
    private fun releaseDisplay() {
        runCatching { virtualDisplay?.release() }
        runCatching { imageReader?.close() }
        virtualDisplay = null
        imageReader = null
        lastCapturedPng = null
    }

    private fun resolveDisplayManager(): DisplayManager? = runCatching {
        val activityThread = Class.forName("android.app.ActivityThread")
        val current = activityThread.getMethod("currentActivityThread").invoke(null)
        val sysContext = activityThread.getMethod("getSystemContext").invoke(current) as? Context
        sysContext?.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
    }.getOrNull()

    private fun launchAppOnDisplay(displayId: Int, packageName: String, activity: String): ShellExecResult {
        val args = runCatching {
            VirtualDisplayPolicy.buildLaunchAppArgs(displayId, packageName, activity)
        }.getOrElse {
            return ShellExecResult(-1, "", "invalid_launch_args", false)
        }
        return runProcessArgs(args, 10_000L)
    }

    private fun runShellProcess(command: String, timeoutMs: Long): ShellExecResult =
        runProcessArgs(listOf("/system/bin/sh", "-c", command), timeoutMs)

    private fun runProcessArgs(args: List<String>, timeoutMs: Long): ShellExecResult {
        return try {
            val process = ProcessBuilder(args).start()
            val stdoutBuf = StringBuilder()
            val stderrBuf = StringBuilder()
            val tOut = Thread {
                runCatching {
                    process.inputStream.bufferedReader().use { reader ->
                        val chunk = CharArray(1024)
                        while (stdoutBuf.length < MAX_OUTPUT_CHARS) {
                            val n = reader.read(chunk)
                            if (n <= 0) break
                            val take = minOf(n, MAX_OUTPUT_CHARS - stdoutBuf.length)
                            stdoutBuf.append(chunk, 0, take)
                        }
                    }
                }
            }
            val tErr = Thread {
                runCatching {
                    process.errorStream.bufferedReader().use { reader ->
                        val chunk = CharArray(1024)
                        while (stderrBuf.length < MAX_OUTPUT_CHARS) {
                            val n = reader.read(chunk)
                            if (n <= 0) break
                            val take = minOf(n, MAX_OUTPUT_CHARS - stderrBuf.length)
                            stderrBuf.append(chunk, 0, take)
                        }
                    }
                }
            }
            tOut.start()
            tErr.start()
            val finished = process.waitFor(timeoutMs, TimeUnit.MILLISECONDS)
            if (!finished) {
                process.destroyForcibly()
            }
            tOut.join(500)
            tErr.join(500)
            ShellExecResult(
                exitCode = if (finished) process.exitValue() else -1,
                stdout = stdoutBuf.toString(),
                stderr = stderrBuf.toString(),
                timedOut = !finished,
            )
        } catch (error: Throwable) {
            ShellExecResult(-1, "", error.javaClass.simpleName, false)
        }
    }

    data class ShellExecResult(
        val exitCode: Int,
        val stdout: String,
        val stderr: String,
        val timedOut: Boolean,
    )

    companion object {
        const val DESCRIPTOR = "com.dshpartner.dshpartner.phone.IPrivilegedDisplayService"
        const val TX_PING = FIRST_CALL_TRANSACTION + 1
        const val TX_ENSURE_DISPLAY = FIRST_CALL_TRANSACTION + 2
        const val TX_LAUNCH_APP = FIRST_CALL_TRANSACTION + 3
        const val TX_CAPTURE_DISPLAY = FIRST_CALL_TRANSACTION + 4
        const val TX_INJECT_TAP = FIRST_CALL_TRANSACTION + 5
        const val TX_INJECT_SWIPE = FIRST_CALL_TRANSACTION + 6
        const val TX_INJECT_KEY = FIRST_CALL_TRANSACTION + 7
        const val TX_GRANT_WRITE_SECURE = FIRST_CALL_TRANSACTION + 8
        const val TX_EXEC_SHELL = FIRST_CALL_TRANSACTION + 9
        const val TX_INSTALL_APK = FIRST_CALL_TRANSACTION + 10
        const val TX_DESTROY_DISPLAY = FIRST_CALL_TRANSACTION + 11
        const val TX_INJECT_TEXT = FIRST_CALL_TRANSACTION + 12
        private const val MAX_OUTPUT_CHARS = 16_000
        private const val MAX_BINDER_PNG_BYTES = 380_000
    }
}

/**
 * 宿主侧 Shizuku UserService 客户端。
 */
object PrivilegedDisplayClient {

    private const val TAG = "PrivilegedDisplay"
    private const val CAPTURE_CACHE_SUBDIR = "virtual_display"
    private const val MAX_CACHED_FRAMES = 6

    @Volatile
    private var remoteBinder: IBinder? = null

    @Volatile
    var activeDisplayId: Int? = null
        private set

    @Volatile
    var activePackageName: String? = null
        private set

    fun onBinderDead() {
        remoteBinder = null
        activeDisplayId = null
        activePackageName = null
    }

    private fun ensureBinder(context: Context): IBinder {
        remoteBinder?.takeIf { it.isBinderAlive }?.let { return it }
        if (!ShizukuBridge.hasPermission()) {
            throw PhoneFailure.permissionRevoked("shizuku", "需要 Shizuku/Sui 授权后才能使用此能力。")
        }
        val latch = CountDownLatch(1)
        val boundRef = AtomicReference<IBinder?>(null)
        val args = Shizuku.UserServiceArgs(
            ComponentName(context.packageName, PrivilegedDisplayUserService::class.java.name),
        )
            .daemon(false)
            .processNameSuffix("privileged")
            .debuggable(false)
            .version(2)

        val conn = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
                boundRef.set(service)
                remoteBinder = service
                latch.countDown()
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                onBinderDead()
            }
        }
        runCatching {
            Shizuku.bindUserService(args, conn)
        }.onFailure { error ->
            Log.w(TAG, "bindUserService failed type=${error.javaClass.simpleName}")
            throw PhoneFailure.capabilityLost("shizuku_service", "无法连接 Shizuku 特权服务。")
        }
        latch.await(4, TimeUnit.SECONDS)
        return boundRef.get()
            ?: throw PhoneFailure.capabilityLost("shizuku_service", "连接 Shizuku 特权服务超时。")
    }

    fun ensureVirtualDisplay(context: Context): Int {
        val availability = VirtualDisplayPolicy.checkAvailability(
            sdkInt = Build.VERSION.SDK_INT,
            shizukuGranted = ShizukuBridge.hasPermission(),
        )
        if (availability is VirtualDisplayAvailability.Unavailable) {
            throw PhoneFailure(availability.code, availability.hint)
        }
        val binder = ensureBinder(context)
        val dpi = context.resources.displayMetrics.densityDpi.coerceIn(160, 640)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            data.writeInt(VirtualDisplayPolicy.DEFAULT_WIDTH)
            data.writeInt(VirtualDisplayPolicy.DEFAULT_HEIGHT)
            data.writeInt(dpi)
            binder.transact(PrivilegedDisplayUserService.TX_ENSURE_DISPLAY, data, reply, 0)
            reply.readException()
            val displayId = reply.readInt()
            if (displayId <= 0) {
                throw PhoneFailure.capabilityLost("virtual_display", "系统未能创建后台虚拟显示器。")
            }
            activeDisplayId = displayId
            return displayId
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    fun launchOnVirtualDisplay(
        context: Context,
        packageName: String,
        activity: String?,
    ): Map<String, Any?> {
        val displayId = ensureVirtualDisplay(context)
        val binder = ensureBinder(context)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            data.writeInt(displayId)
            data.writeString(packageName)
            data.writeString(activity ?: "")
            binder.transact(PrivilegedDisplayUserService.TX_LAUNCH_APP, data, reply, 0)
            reply.readException()
            val exitCode = reply.readInt()
            reply.readString()
            reply.readString()
            if (exitCode != 0) {
                throw PhoneFailure.capabilityLost("virtual_display", "目标应用未能启动到后台虚拟屏。")
            }
            activePackageName = packageName
            runCatching {
                A11yDriver.activeOverlay()?.show(packageName, "后台虚拟屏运行中", OverlayForm.CAPSULE)
            }
            return mapOf(
                "opened" to true,
                "launched" to true,
                "packageName" to packageName,
                "background" to true,
                "displayId" to displayId,
            )
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    /**
     * 从虚拟屏绑定的 `ImageReader` 抓取最新帧，导出 PNG 到应用缓存目录并返回可读路径与 Base64。
     */
    fun captureVirtualDisplayFrame(context: Context): VirtualDisplayFrame? {
        val displayId = activeDisplayId ?: return null
        if (displayId <= 0) return null
        val binder = ensureBinder(context)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        val pngBytes = try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            binder.transact(PrivilegedDisplayUserService.TX_CAPTURE_DISPLAY, data, reply, 0)
            reply.readException()
            reply.createByteArray() ?: return null
        } finally {
            data.recycle()
            reply.recycle()
        }
        if (pngBytes.isEmpty()) return null

        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        runCatching { BitmapFactory.decodeByteArray(pngBytes, 0, pngBytes.size, bounds) }
        val width = if (bounds.outWidth > 0) bounds.outWidth else VirtualDisplayPolicy.DEFAULT_WIDTH
        val height = if (bounds.outHeight > 0) bounds.outHeight else VirtualDisplayPolicy.DEFAULT_HEIGHT

        val filePath = writeFramePngFile(context, displayId, pngBytes).orEmpty()
        val encoded = Base64.encodeToString(pngBytes, Base64.NO_WRAP)
        return VirtualDisplayFrame(
            displayId = displayId,
            filePath = filePath,
            pngBase64 = encoded,
            width = width,
            height = height,
        )
    }

    fun captureVirtualDisplayBase64(context: Context): String? =
        captureVirtualDisplayFrame(context)?.pngBase64

    /**
     * 供 `screen_read(background: true)` 直接读取虚拟屏幕视觉帧，不依赖前台无障碍节点树。
     */
    fun readVirtualDisplayScreen(
        context: Context,
        detail: String,
        maxPages: Int,
    ): Map<String, Any?> {
        val displayId = activeDisplayId
            ?: throw PhoneFailure.capabilityLost(
                "virtual_display",
                "当前没有运行中的后台虚拟屏幕，请先调用 app_open(background: true) 启动目标应用。",
            )
        if (displayId <= 0) {
            throw PhoneFailure.capabilityLost("virtual_display", "后台虚拟屏幕句柄无效。")
        }
        val frame = captureVirtualDisplayFrame(context)
        val screenId = "vscr_${displayId}_${System.currentTimeMillis()}"
        return buildMap {
            put("screenId", screenId)
            put("detail", detail)
            put("maxPages", maxPages)
            put("background", true)
            put("displayId", displayId)
            put("elements", emptyList<Map<String, Any?>>())
            put("elementCount", 0)
            put("elementLimit", 60)
            put("truncated", false)
            put("imageAvailable", frame != null)
            if (frame != null) {
                put("imageBase64", frame.pngBase64)
                if (frame.filePath.isNotEmpty()) {
                    put("imagePath", frame.filePath)
                }
                put("imageWidth", frame.width)
                put("imageHeight", frame.height)
            }
            put("packageName", activePackageName ?: "")
        }
    }

    fun injectTap(context: Context, displayId: Int, x: Int, y: Int, longPress: Boolean = false): Boolean {
        val binder = ensureBinder(context)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            data.writeInt(displayId)
            data.writeInt(x)
            data.writeInt(y)
            data.writeInt(if (longPress) 1 else 0)
            binder.transact(PrivilegedDisplayUserService.TX_INJECT_TAP, data, reply, 0)
            reply.readException()
            return reply.readInt() == 0
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    fun injectSwipe(
        context: Context,
        displayId: Int,
        x1: Int,
        y1: Int,
        x2: Int,
        y2: Int,
        durationMs: Int = 300,
    ): Boolean {
        val binder = ensureBinder(context)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            data.writeInt(displayId)
            data.writeInt(x1)
            data.writeInt(y1)
            data.writeInt(x2)
            data.writeInt(y2)
            data.writeInt(durationMs)
            binder.transact(PrivilegedDisplayUserService.TX_INJECT_SWIPE, data, reply, 0)
            reply.readException()
            return reply.readInt() == 0
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    fun injectKey(context: Context, displayId: Int, keyCode: Int): Boolean {
        val binder = ensureBinder(context)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            data.writeInt(displayId)
            data.writeInt(keyCode)
            binder.transact(PrivilegedDisplayUserService.TX_INJECT_KEY, data, reply, 0)
            reply.readException()
            return reply.readInt() == 0
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    fun injectText(context: Context, displayId: Int, text: String): Boolean {
        val binder = ensureBinder(context)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            data.writeInt(displayId)
            data.writeString(text)
            binder.transact(PrivilegedDisplayUserService.TX_INJECT_TEXT, data, reply, 0)
            reply.readException()
            return reply.readInt() == 0
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    /**
     * 立即销毁后台虚拟屏幕并释放 `ImageReader` 与 Surface，绝不向外抛异常。
     */
    fun destroyVirtualDisplay(context: Context? = null): Boolean {
        val hadDisplay = activeDisplayId != null
        activeDisplayId = null
        activePackageName = null
        return try {
            val binder = remoteBinder?.takeIf { it.isBinderAlive }
                ?: if (context != null && ShizukuBridge.hasPermission() && hadDisplay) {
                    runCatching { ensureBinder(context) }.getOrNull()
                } else {
                    null
                }
            if (binder != null) {
                val data = Parcel.obtain()
                val reply = Parcel.obtain()
                try {
                    data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
                    binder.transact(PrivilegedDisplayUserService.TX_DESTROY_DISPLAY, data, reply, 0)
                    reply.readException()
                } finally {
                    data.recycle()
                    reply.recycle()
                }
            }
            true
        } catch (error: Throwable) {
            Log.w(TAG, "destroyVirtualDisplay failed type=${error.javaClass.simpleName}")
            false
        }
    }

    fun grantWriteSecureSettings(context: Context): Boolean {
        return runCatching {
            val binder = ensureBinder(context)
            val data = Parcel.obtain()
            val reply = Parcel.obtain()
            try {
                data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
                data.writeString(context.packageName)
                binder.transact(PrivilegedDisplayUserService.TX_GRANT_WRITE_SECURE, data, reply, 0)
                reply.readException()
                reply.readInt() == 1
            } finally {
                data.recycle()
                reply.recycle()
            }
        }.getOrDefault(false)
    }

    fun execShell(context: Context, command: String, timeoutMs: Long): Map<String, Any?> {
        val started = System.currentTimeMillis()
        val binder = ensureBinder(context)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            data.writeString(command)
            data.writeLong(timeoutMs)
            binder.transact(PrivilegedDisplayUserService.TX_EXEC_SHELL, data, reply, 0)
            reply.readException()
            val exitCode = reply.readInt()
            val stdout = reply.readString().orEmpty()
            val stderr = reply.readString().orEmpty()
            val timedOut = reply.readInt() != 0
            val uid = reply.readInt()
            return mapOf(
                "exitCode" to exitCode,
                "stdout" to stdout,
                "stderr" to stderr,
                "timedOut" to timedOut,
                "uid" to uid,
                "elapsedMs" to (System.currentTimeMillis() - started),
                "durationMs" to (System.currentTimeMillis() - started),
            )
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    fun installApk(context: Context, apkPath: String): Pair<Boolean, String> {
        val binder = ensureBinder(context)
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(PrivilegedDisplayUserService.DESCRIPTOR)
            data.writeString(apkPath)
            binder.transact(PrivilegedDisplayUserService.TX_INSTALL_APK, data, reply, 0)
            reply.readException()
            val exitCode = reply.readInt()
            val stdout = reply.readString().orEmpty()
            val stderr = reply.readString().orEmpty()
            val ok = exitCode == 0 && stdout.contains("Success", ignoreCase = true)
            val code = if (ok) "OK" else if (stderr.isNotBlank()) "INSTALL_FAILED" else "INSTALL_EXIT_$exitCode"
            return ok to code
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    private fun writeFramePngFile(context: Context, displayId: Int, pngBytes: ByteArray): String? = runCatching {
        val dir = File(context.applicationContext.cacheDir, CAPTURE_CACHE_SUBDIR)
        if (!dir.exists() && !dir.mkdirs()) return@runCatching null
        val target = File(dir, "vdisplay_${displayId}_${System.currentTimeMillis()}.png")
        target.writeBytes(pngBytes)
        val existing = dir.listFiles()?.filter { it.isFile && it.name.endsWith(".png") }
            ?.sortedByDescending { it.lastModified() }
            ?: emptyList()
        for (stale in existing.drop(MAX_CACHED_FRAMES)) {
            runCatching { stale.delete() }
        }
        target.absolutePath
    }.getOrNull()
}
