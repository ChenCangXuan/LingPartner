package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Bitmap
import android.util.Log
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.WindowManager
import java.io.File
import kotlin.math.roundToInt

/**
 * 边缘躲藏与静态探头状态控制器（对应 [OverlayPeekPolicy]）。
 *
 * 负责拖拽贴边预览动画、进入与退出 tucked 探头态、静态探头位图解码及透明边缘裁切缓存。
 */
internal class OverlayPeekController(
    private val context: Context,
    private val windowManager: WindowManager,
    private val layout: OverlayLayoutHelper,
) {
    /** 当前是否处于跨应用持久边缘静态探头态。 */
    var isTucked: Boolean = false
        private set

    /** 拖拽过程中当前正在预览藏边的侧边（null = 未触发预览）。 */
    var dragPeekPreviewSide: Dock.Side? = null
        private set

    private data class PeekArt(
        val bitmap: Bitmap, val framing: PeekFraming = PeekFraming.FULL, val isLetter: Boolean = false,
    )
    private data class Key(
        val persona: String?, val pack: String?, val avatar: String?, val rev: String?, val side: Dock.Side,
        val theme: Map<String, String>, val fallbackName: String?,
    )
    private var cachedKey: Key? = null
    private var cachedPeekArt: PeekArt? = null

    fun invalidateCache() {
        cachedKey = null
        cachedPeekArt = null
    }

    fun clearDragPreviewSide() {
        dragPeekPreviewSide = null
    }

    fun resetOnHide() {
        isTucked = false
        dragPeekPreviewSide = null
    }

    fun destroy() {
        invalidateCache()
    }

    fun updateDragPeekPreview(
        nextPreview: Dock.Side?,
        pet: android.widget.ImageView?,
        rootView: View?,
    ) {
        if (nextPreview == dragPeekPreviewSide) return
        val entered = dragPeekPreviewSide == null && nextPreview != null
        dragPeekPreviewSide = nextPreview
        val petView = pet ?: return
        if (entered) {
            rootView?.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
        }
        val targetScale = if (nextPreview != null) 0.84f else 1f
        val targetAlpha = if (nextPreview != null) 0.86f else 1f
        petView.animate()
            .scaleX(targetScale)
            .scaleY(targetScale)
            .alpha(targetAlpha)
            .setDuration(110L)
            .start()
    }

    fun clearDragPeekPreviewVisual(pet: android.widget.ImageView?) {
        dragPeekPreviewSide = null
        val petView = pet ?: return
        petView.animate().cancel()
        if (!isTucked) {
            petView.scaleX = 1f
            petView.scaleY = 1f
            petView.alpha = 1f
        }
    }

    fun enterTuckedMode(
        dock: Dock,
        geom: OverlayGeometry,
        pet: android.widget.ImageView?,
        rootView: View?,
        params: WindowManager.LayoutParams?,
        snapshot: PresentSnapshot?,
        onPrepareTuck: () -> Unit,
        onMoved: (Int, Int) -> Unit,
    ): Boolean {
        val petView = pet ?: return false
        val view = rootView ?: return false
        val layoutParams = params ?: return false
        val art = loadStaticPeekBitmap(snapshot, dock.side)
        val bitmap = art.bitmap
        // 收边图与展开图可独立缺失，按本次实际显示的图确定尺寸。
        val frame = layout.windowLayout(snapshot, art.isLetter)
        val handle = frame.handleColor != null
        val placement = OverlayPeekPolicy.computePlacement(
            side = dock.side,
            yFraction = dock.yFraction,
            screenWidthPx = geom.widthPx,
            screenHeightPx = geom.heightPx,
            topInsetPx = geom.topPx,
            bottomInsetPx = geom.bottomPx,
            // 手动收边仍保留系统返回手势之外的触区，仅把首字的画面换成短条。
            fullPetHeightPx = frame.heightPx(geom.density).toFloat(),
            bboxWidth = if (handle) frame.widthPx(geom.density) else bitmap.width,
            bboxHeight = if (handle) frame.heightPx(geom.density) else bitmap.height,
            leftInsetPx = geom.leftPx.roundToInt(),
            rightInsetPx = geom.rightPx.roundToInt(),
            touchLeftInsetPx = geom.touchLeftPx.roundToInt(),
            touchRightInsetPx = geom.touchRightPx.roundToInt(),
            density = geom.density,
            framing = art.framing,
        )

        // Commit WindowManager placement before detaching the existing drawable or saving dock.
        val next = WindowManager.LayoutParams().apply {
            copyFrom(layoutParams)
            width = placement.visibleWidthPx
            height = placement.windowHeightPx
            x = placement.windowXPx
            y = placement.windowYPx
        }
        try {
            windowManager.updateViewLayout(view, next)
        } catch (error: Throwable) {
            Log.w(TAG, "enterTuckedMode failed: " + error.javaClass.simpleName)
            return false
        }
        layoutParams.copyFrom(next)
        onPrepareTuck()
        petView.animate().cancel()
        layout.currentLayout = frame
        if (art.isLetter) petView.setImageDrawable(OverlayPortrait.LetterDrawable(context, bitmap))
        else petView.setImageBitmap(bitmap)
        petView.scaleType = android.widget.ImageView.ScaleType.FIT_XY
        petView.pivotX = placement.scaledWidthPx / 2f
        petView.pivotY = placement.scaledHeightPx / 2f
        petView.scaleX = if (placement.mirrorHorizontal) -1f else 1f
        petView.scaleY = 1f
        petView.alpha = placement.alpha
        petView.translationX = 0f
        petView.layoutParams = android.widget.FrameLayout.LayoutParams(
            placement.scaledWidthPx, placement.scaledHeightPx, Gravity.TOP or Gravity.LEFT,
        ).apply {
            leftMargin = placement.bitmapOffsetXPx
            topMargin = placement.bitmapOffsetYPx
        }
        isTucked = true
        onMoved(layoutParams.x, layoutParams.y)
        return true
    }

    fun exitTuckedMode(
        persist: Boolean,
        pet: android.widget.ImageView?,
        rootView: View?,
        params: WindowManager.LayoutParams?,
        isDragging: Boolean,
        geom: OverlayGeometry,
        loadDock: () -> Dock,
        saveDock: (Dock) -> Unit,
        onRestoreSlot: (android.widget.ImageView) -> Unit,
    ) {
        val petView = pet ?: return
        val view = rootView ?: return
        val layoutParams = params ?: return
        if (!isTucked) {
            if (persist) {
                val cur = loadDock()
                if (cur.tucked) saveDock(cur.copy(tucked = false))
            }
            return
        }

        val next = WindowManager.LayoutParams().apply {
            copyFrom(layoutParams)
            width = WindowManager.LayoutParams.WRAP_CONTENT
            height = WindowManager.LayoutParams.WRAP_CONTENT
            if (!isDragging) {
                val target = OverlayDock.position(
                    dock = loadDock().copy(tucked = false),
                    W = geom.widthPx, H = geom.heightPx,
                    h = geom.petHeightPx, w = geom.petWidthPx,
                    top = geom.topPx, bottom = geom.bottomPx,
                    left = geom.leftPx, right = geom.rightPx,
                )
                x = target.x.roundToInt()
                y = target.y.roundToInt()
            }
        }
        try {
            windowManager.updateViewLayout(view, next)
        } catch (error: Throwable) {
            Log.w(TAG, "exitTuckedMode failed: " + error.javaClass.simpleName)
            return
        }
        layoutParams.copyFrom(next)
        isTucked = false
        petView.animate().cancel()
        petView.scaleType = android.widget.ImageView.ScaleType.FIT_CENTER
        petView.scaleX = 1f
        petView.scaleY = 1f
        petView.alpha = 1f
        petView.translationX = 0f
        layout.applyExpandedSize(petView, geom.density)
        petView.requestLayout()
        view.requestLayout()
        onRestoreSlot(petView)
        if (persist) {
            val cur = loadDock()
            if (cur.tucked) saveDock(cur.copy(tucked = false))
        }
    }

    private fun loadStaticPeekBitmap(snapshot: PresentSnapshot?, side: Dock.Side): PeekArt {
        val key = Key(snapshot?.personaKey, snapshot?.packId, snapshot?.avatarAsset, snapshot?.packRevision, side, snapshot?.themeColors.orEmpty(),
            snapshot?.displayName)
        if (cachedKey == key) cachedPeekArt?.let { return it }
        val packId = snapshot?.packId
        val trustedPack = packId?.takeIf {
            it != "_placeholder" && it.matches(Regex("[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}"))
        }
        var chosen: PeekArt? = null
        if (trustedPack != null) {
            val packRoot = File(context.filesDir, "pets/$trustedPack")
            val local = File(packRoot, "static")
            val exact = readCropped { File(local, "peek-" + side.wire + ".png").inputStream() }
            val profile = if (exact == null) {
                GeminiPeekFrame.read(packRoot, snapshot, side)?.let { bytes -> readCropped { bytes.inputStream() } }
            } else null
            val generic = if (exact == null && profile == null) {
                readCropped { File(local, "peek.png").inputStream() }
            } else null
            val builtin = if (exact == null && profile == null && generic == null) {
                readCropped { context.assets.open("flutter_assets/assets/pets/_peek/$trustedPack.png") }
            } else null
            chosen = when {
                exact != null -> PeekArt(exact)
                profile != null -> PeekArt(profile, PeekFraming.CAT_PROFILE)
                generic != null -> PeekArt(generic)
                builtin != null && trustedPack == "dafeiyu-core" -> PeekArt(builtin, PeekFraming.FISH_DESK)
                builtin != null -> PeekArt(builtin)
                else -> {
                    val avatar = snapshot?.avatarAsset?.takeIf { !it.contains("/_placeholder/") }
                    val still = readCropped { File(local, "idle.png").inputStream() }
                        ?: avatar?.let { readCropped { PartnerPackFiles.open(context, it) } }
                    still?.let { PeekArt(it) }
                }
            }
        }
        return (chosen ?: PeekArt(OverlayPortrait.letterBitmap(context, snapshot), isLetter = true)).also {
            cachedKey = key
            cachedPeekArt = it
        }
    }

    private fun readCropped(open: () -> java.io.InputStream): Bitmap? {
        val decoded = OverlayPortrait.decodeBitmap(open) ?: return null
        val cropped = cropOpaqueBounds(decoded)
        if (cropped !== decoded) decoded.recycle()
        return cropped
    }

    private fun cropOpaqueBounds(source: Bitmap): Bitmap? {
        val w = source.width
        val h = source.height
        if (w <= 1 || h <= 1) return source
        val pixels = IntArray(w * h)
        source.getPixels(pixels, 0, w, 0, 0, w, h)
        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1
        for (y in 0 until h) {
            val rowOffset = y * w
            for (x in 0 until w) {
                val alpha = (pixels[rowOffset + x] ushr 24) and 0xFF
                if (alpha > 16) {
                    if (x < minX) minX = x
                    if (x > maxX) maxX = x
                    if (y < minY) minY = y
                    if (y > maxY) maxY = y
                }
            }
        }
        if (maxX < minX || maxY < minY) return null
        val cropW = (maxX - minX + 1).coerceAtLeast(1)
        val cropH = (maxY - minY + 1).coerceAtLeast(1)
        if (minX == 0 && minY == 0 && cropW == w && cropH == h) return source
        return Bitmap.createBitmap(source, minX, minY, cropW, cropH)
    }

    companion object {
        private const val TAG = "PartnerOverlay"
    }
}
