package com.dshpartner.dshpartner.pdf

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileNotFoundException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.max
import kotlin.math.roundToInt

private const val MIN_RENDER_WIDTH = 64
private const val MAX_RENDER_WIDTH = 2400
private const val MAX_RENDER_HEIGHT = 4800

/**
 * 计算 PDF 单页位图渲染尺寸：
 * - 宽度夹紧在 [64, 2400] 像素内；
 * - 高度超过 4800 像素（如超长小票/竖版长图 PDF）时等比回缩宽高，绝不压扁纵横比。
 */
internal fun pdfPageBitmapSize(
    pageWidth: Int,
    pageHeight: Int,
    requestedWidth: Int,
): Pair<Int, Int> {
    val safePageW = max(1, pageWidth)
    val safePageH = max(1, pageHeight)
    val clampedW = requestedWidth.coerceIn(MIN_RENDER_WIDTH, MAX_RENDER_WIDTH)
    val rawH = max(1, ((clampedW.toDouble() * safePageH) / safePageW).roundToInt())
    if (rawH <= MAX_RENDER_HEIGHT) {
        return Pair(clampedW, rawH)
    }
    val scaledW = max(1, ((MAX_RENDER_HEIGHT.toDouble() * safePageW) / safePageH).roundToInt())
    return Pair(scaledW.coerceAtMost(MAX_RENDER_WIDTH), MAX_RENDER_HEIGHT)
}

/**
 * 文档代际令牌追踪器（纯 JVM 可测，防退栈 `pdfClose` 竞态关闭新打开的文档）。
 */
internal class PdfDocSessionTracker {
    private val seq = AtomicLong(0L)
    var currentPath: String? = null
        private set
    var currentToken: String? = null
        private set

    /** 打开指定路径（若与当前路径相同则沿用当前令牌，否则换发新令牌并要求先关闭旧文档）。 */
    fun openOrReuse(canonicalPath: String): Pair<String, Boolean> {
        val existingPath = currentPath
        val existingToken = currentToken
        if (existingPath == canonicalPath && existingToken != null) {
            return Pair(existingToken, false)
        }
        val nextToken = "pdf-doc-${seq.incrementAndGet()}"
        currentPath = canonicalPath
        currentToken = nextToken
        return Pair(nextToken, true)
    }

    /** 检查调用方携带的令牌是否仍匹配当前打开文档（不传令牌视为无条件放行）。 */
    fun matchesOrUnscoped(docToken: String?): Boolean {
        if (docToken.isNullOrBlank()) return true
        return docToken == currentToken
    }

    /**
     * 尝试按令牌关闭当前文档。
     * 若 [docToken] 非空且与当前打开文档令牌不一致，返回 `false`（忽略过期关闭）。
     */
    fun closeIfMatching(docToken: String?): Boolean {
        if (currentToken == null) return false
        if (!docToken.isNullOrBlank() && docToken != currentToken) {
            return false
        }
        currentPath = null
        currentToken = null
        return true
    }
}

internal data class PdfDocumentSnapshot(
    val docToken: String,
    val pages: List<Map<String, Int>>,
)

/**
 * Android 原生 `PdfRenderer` 单线程后台渲染引擎。
 *
 * 所有 `PdfRenderer` 生命周期与页渲染均在单线程 daemon 执行器内串行完成，
 * 并以 `docToken` 隔离文档代际，杜绝连续开两份 PDF 时前一份延迟 `dispose` 误关后一份。
 */
internal class PdfPages {
    private val tracker = PdfDocSessionTracker()
    private var pfd: ParcelFileDescriptor? = null
    private var renderer: PdfRenderer? = null

    fun info(path: String): PdfDocumentSnapshot {
        val file = requireReadableFile(path)
        val canonical = file.canonicalPath
        val token = ensureOpen(file, canonical)
        val active = renderer ?: throw IllegalStateException("pdf_renderer_unavailable")
        val pages = ArrayList<Map<String, Int>>(active.pageCount)
        for (i in 0 until active.pageCount) {
            active.openPage(i).use { page ->
                pages.add(mapOf("width" to page.width, "height" to page.height))
            }
        }
        return PdfDocumentSnapshot(docToken = token, pages = pages)
    }

    fun renderPage(
        path: String,
        pageIndex: Int,
        requestedWidth: Int,
        docToken: String?,
    ): ByteArray {
        val file = requireReadableFile(path)
        val canonical = file.canonicalPath
        if (docToken != null && tracker.currentToken != null && tracker.currentPath == canonical) {
            if (!tracker.matchesOrUnscoped(docToken)) {
                throw IllegalStateException("pdf_stale_doc_token")
            }
        }
        ensureOpen(file, canonical)
        val active = renderer ?: throw IllegalStateException("pdf_renderer_unavailable")
        if (pageIndex < 0 || pageIndex >= active.pageCount) {
            throw IndexOutOfBoundsException("pdf_page_out_of_range:$pageIndex/${active.pageCount}")
        }
        active.openPage(pageIndex).use { page ->
            val (bmpW, bmpH) = pdfPageBitmapSize(page.width, page.height, requestedWidth)
            val bitmap = Bitmap.createBitmap(bmpW, bmpH, Bitmap.Config.ARGB_8888)
            try {
                Canvas(bitmap).drawColor(Color.WHITE)
                page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                val out = ByteArrayOutputStream()
                if (!bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)) {
                    throw IllegalStateException("pdf_png_encode_failed")
                }
                return out.toByteArray()
            } finally {
                bitmap.recycle()
            }
        }
    }

    fun close(docToken: String? = null): Boolean {
        if (!tracker.closeIfMatching(docToken)) {
            return false
        }
        releaseNativeHandles()
        return true
    }

    private fun ensureOpen(file: File, canonicalPath: String): String {
        val (token, reopened) = tracker.openOrReuse(canonicalPath)
        if (!reopened && renderer != null) {
            return token
        }
        releaseNativeHandles()
        val openedPfd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        try {
            val openedRenderer = PdfRenderer(openedPfd)
            pfd = openedPfd
            renderer = openedRenderer
            return token
        } catch (error: Throwable) {
            try {
                openedPfd.close()
            } catch (_: Throwable) {
            }
            tracker.closeIfMatching(token)
            throw error
        }
    }

    private fun releaseNativeHandles() {
        val oldRenderer = renderer
        renderer = null
        try {
            oldRenderer?.close()
        } catch (_: Throwable) {
        }
        val oldPfd = pfd
        pfd = null
        try {
            oldPfd?.close()
        } catch (_: Throwable) {
        }
    }

    private fun requireReadableFile(path: String): File {
        val trimmed = path.trim()
        if (trimmed.isEmpty()) {
            throw IllegalArgumentException("pdf_empty_path")
        }
        val file = File(trimmed)
        if (!file.exists() || !file.isFile) {
            throw FileNotFoundException("pdf_file_not_found")
        }
        return file
    }
}

/**
 * 原生 PDF 逐页渲染 MethodChannel 插件（通道名 `dshpartner/pdf_pages`）。
 *
 * 方法：
 * - `pdfInfo`: `{"path": String}` -> `{"docToken": String, "pages": [{"width": Int, "height": Int}, ...]}`
 * - `pdfPage`: `{"path": String, "page"|"index": Int, "width": Int, "docToken"?: String}` -> `ByteArray` (PNG)
 * - `pdfClose`: `{"docToken"?: String}` -> `null`
 */
class PdfPagesPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {

    private var channel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val pdfPages = PdfPages()
    @Volatile
    private var worker: ExecutorService? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        worker = newPdfExecutor()
        val created = MethodChannel(binding.binaryMessenger, CHANNEL)
        created.setMethodCallHandler(this)
        channel = created
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        val exec = worker
        worker = null
        if (exec != null) {
            try {
                exec.execute { pdfPages.close(null) }
            } catch (_: Throwable) {
            }
            exec.shutdown()
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val exec = worker
        if (exec == null || exec.isShutdown) {
            mainHandler.post {
                result.error("pdf_detached", "PDF 渲染通道已卸载", null)
            }
            return
        }
        when (call.method) {
            "pdfInfo" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrBlank()) {
                    mainHandler.post {
                        result.error("pdf_invalid_args", "缺少 PDF 文件路径", null)
                    }
                    return
                }
                exec.execute {
                    try {
                        val snap = pdfPages.info(path)
                        val payload = mapOf<String, Any>(
                            "docToken" to snap.docToken,
                            "pages" to snap.pages,
                        )
                        mainHandler.post { result.success(payload) }
                    } catch (error: Throwable) {
                        mainHandler.post {
                            result.error(
                                "pdf_info_failed",
                                error.javaClass.simpleName,
                                null,
                            )
                        }
                    }
                }
            }

            "pdfPage" -> {
                val path = call.argument<String>("path")
                val page = call.argument<Int>("page") ?: call.argument<Int>("index")
                val width = call.argument<Int>("width") ?: 1080
                val docToken = call.argument<String>("docToken")
                if (path.isNullOrBlank() || page == null) {
                    mainHandler.post {
                        result.error("pdf_invalid_args", "缺少路径或页码参数", null)
                    }
                    return
                }
                exec.execute {
                    try {
                        val bytes = pdfPages.renderPage(
                            path = path,
                            pageIndex = page,
                            requestedWidth = width,
                            docToken = docToken,
                        )
                        mainHandler.post { result.success(bytes) }
                    } catch (error: Throwable) {
                        mainHandler.post {
                            result.error(
                                "pdf_render_failed",
                                error.javaClass.simpleName,
                                null,
                            )
                        }
                    }
                }
            }

            "pdfClose" -> {
                val docToken = call.argument<String>("docToken")
                exec.execute {
                    try {
                        pdfPages.close(docToken)
                        mainHandler.post { result.success(null) }
                    } catch (error: Throwable) {
                        mainHandler.post {
                            result.error(
                                "pdf_close_failed",
                                error.javaClass.simpleName,
                                null,
                            )
                        }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    companion object {
        const val CHANNEL = "dshpartner/pdf_pages"

        fun register(engine: FlutterEngine) {
            engine.plugins.add(PdfPagesPlugin())
        }

        private fun newPdfExecutor(): ExecutorService =
            Executors.newSingleThreadExecutor { runnable ->
                Thread(runnable, "dsh-pdf").apply { isDaemon = true }
            }
    }
}
