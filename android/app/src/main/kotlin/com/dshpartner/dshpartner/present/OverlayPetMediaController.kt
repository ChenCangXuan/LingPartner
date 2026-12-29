package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.drawable.Drawable
import android.os.Handler
import android.util.Log

/**
 * 浮窗形象媒体与动画播放协作者。
 *
 * 统一持有唯一的 [PartnerSlotPlayer]、槽位去重记录、拖拽悬空动画状态、
 * 动作池短演出状态及回槽定时器，避免多个播放器并发解码导致后台空转。
 */
internal class OverlayPetMediaController(
    private val context: Context,
    private val mainHandler: Handler,
) {
    sealed class SlotApplyOutcome {
        data object Skip : SlotApplyOutcome()
        data class Animated(val slotWire: String, val assetPath: String, val drawable: Drawable) : SlotApplyOutcome()
        data class Static(
            val slotWire: String, val cacheKey: String, val drawable: Drawable, val isDecodedSlotStill: Boolean,
        ) : SlotApplyOutcome()
    }

    sealed class ExtraPlayOutcome {
        data class Animated(val drawable: Drawable) : ExtraPlayOutcome()
        data class Static(val drawable: Drawable, val reason: String) : ExtraPlayOutcome()
        data class Failed(val reason: String) : ExtraPlayOutcome()
    }

    sealed class SlotLoopOutcome {
        data class LoopAnimated(val slotWire: String, val loopPath: String, val drawable: Drawable) : SlotLoopOutcome()
        data class StaticFrame(val slotWire: String, val reason: String, val drawable: Drawable) : SlotLoopOutcome()
        data class KeepLastFrame(val slotWire: String, val reason: String) : SlotLoopOutcome()
    }

    private val slotPlayer = PartnerSlotPlayer { assetPath ->
        PartnerPackFiles.open(context, assetPath)
    }

    /** 上一次真正挂到 petView 上的槽位与资源路径，用于拦截同槽同路径重复重播。 */
    private var lastAppliedSlotWire: String? = null
    private var lastAppliedAssetPath: String? = null
    private var lastWasLetter = false

    /** 正在进行的动作池短演出名称（null = 没有）。 */
    var playingExtra: String? = null

    /** 当前是否正在播放拖拽悬空扑腾动画。 */
    var playingDrag: Boolean = false
        private set

    /** 演出结束回槽定时器（同一时刻最多一个）。 */
    private var extraRestoreRunnable: Runnable? = null

    /** 解析并启动快照对应的槽位动画；同槽同路径返回 [SlotApplyOutcome.Skip]。 */
    fun resolveSlotPlayback(
        snapshot: PresentSnapshot?, animate: Boolean, sizePx: Int, keepFrameWithoutStaticArt: Boolean = false,
    ): SlotApplyOutcome {
        val slot = snapshot?.slotFor()
        val wire = slot?.wire ?: "still"
        val pack = snapshot?.packId?.takeIf {
            it != "_placeholder" && it.matches(Regex("[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}"))
        }
        val anim = if (pack == null) null else snapshot?.slotAssetPath()
        val fallbackName = snapshot?.displayName?.takeIf { pack == null || snapshot.avatarAsset == null || lastWasLetter }
        val key = listOf(snapshot?.personaKey, pack, snapshot?.avatarAsset, anim,
            snapshot?.themeColors, snapshot?.packRevision, fallbackName, animate, sizePx).joinToString("|")
        if (wire == lastAppliedSlotWire && key == lastAppliedAssetPath) return SlotApplyOutcome.Skip
        val attempted = animate && slot != null && anim != null
        val animated = if (attempted && anim != null) {
            slotPlayer.play(wire, anim, sizePx, if (slot == ArtSlot.IDLE) 0 else null, snapshot?.packRevision)
        } else false
        if (animated) {
            val drawable = (slotPlayer.lastResult
                as? PartnerAnimatedImage.AnimatedPlayback.Animated)?.drawable
            if (drawable != null) {
                lastWasLetter = false
                return SlotApplyOutcome.Animated(wire, key, drawable)
            }
        }
        val decoded = if (attempted) {
            (slotPlayer.lastResult as? PartnerAnimatedImage.AnimatedPlayback.Static)?.drawable
        } else null
        slotPlayer.stopCurrent()
        val still = if (slot != null && pack != null) {
            val file = java.io.File(context.filesDir, "pets/$pack/static/$wire.png")
            OverlayPortrait.decodeBitmap({ file.inputStream() }, sizePx, trim = !GeminiPeekFrame.matches(snapshot))?.let {
                android.graphics.drawable.BitmapDrawable(context.resources, it)
            }
        } else null
        val avatar = if (pack == null) null else snapshot?.avatarAsset
        val fallback = still ?: decoded ?: avatar?.let { path ->
            OverlayPortrait.decodeBitmap({ PartnerPackFiles.open(context, path) }, sizePx, trim = true)?.let {
                android.graphics.drawable.BitmapDrawable(context.resources, it)
            }
        }
        if (fallback == null && keepFrameWithoutStaticArt) return SlotApplyOutcome.Skip
        lastWasLetter = fallback == null
        return SlotApplyOutcome.Static(
            wire, key, fallback ?: OverlayPortrait.letterDrawable(context, snapshot),
            isDecodedSlotStill = still != null,
        )
    }

    fun activePadding(drawable: Drawable?): RailPadding? =
        (slotPlayer.lastResult as? PartnerAnimatedImage.AnimatedPlayback.Animated)
            ?.takeIf { it.drawable === drawable }?.railPadding()

    fun markSlotApplied(slotWire: String, assetPath: String) {
        lastAppliedSlotWire = slotWire
        lastAppliedAssetPath = assetPath
    }

    /** 清空槽位去重记录；任何绕过常规槽位切换直接换图或摘窗时必须调用。 */
    fun clearAppliedSlotRecord() {
        lastAppliedSlotWire = null
        lastAppliedAssetPath = null
    }

    fun startDragAnimation(
        snapshot: PresentSnapshot?,
        pet: android.widget.ImageView?,
        onFallbackApplySlot: (PresentSnapshot?, android.widget.ImageView) -> Unit,
    ) {
        if (playingDrag) return
        val action = snapshot?.dragAction?.takeIf { it.isNotBlank() } ?: return
        val spec = snapshot.extraAnimations[action] ?: return
        val petView = pet ?: return
        cancelExtraRestore()
        playingExtra = null
        playingDrag = true
        val target = maxOf(1, petView.layoutParams?.width ?: petView.width)
        val isAnimated = slotPlayer.play("drag:$action", spec.assetPath, target, cacheRevision = snapshot.packRevision)
        if (isAnimated) {
            val drawable = (slotPlayer.lastResult
                as? PartnerAnimatedImage.AnimatedPlayback.Animated)?.drawable
            if (drawable != null) {
                petView.scaleType = android.widget.ImageView.ScaleType.FIT_CENTER
                petView.setImageDrawable(drawable)
                clearAppliedSlotRecord()
                Log.i(TAG, "drag anim playing: action=$action")
                return
            }
        }
        playingDrag = false
        clearAppliedSlotRecord()
        onFallbackApplySlot(snapshot, petView)
    }

    fun stopDragAnimation(
        snapshot: PresentSnapshot?,
        pet: android.widget.ImageView?,
        onRestoreSlot: (PresentSnapshot?, android.widget.ImageView) -> Unit,
    ) {
        if (!playingDrag) return
        playingDrag = false
        val petView = pet ?: return
        clearAppliedSlotRecord()
        onRestoreSlot(snapshot, petView)
        Log.i(TAG, "drag anim stopped -> restore slot")
    }

    fun presentExtraResult(
        action: String, spec: ExtraAnimationSpec, roundMs: Int, fadeMs: Int, tag: String,
        onDrawable: (Drawable) -> Unit, onSchedule: (Int) -> Unit, onRestore: () -> Unit,
    ): Boolean {
        return when (val outcome = playExtraMedia(action, spec)) {
            is OverlayPetMediaController.ExtraPlayOutcome.Animated -> {
                val drawable = outcome.drawable
                onDrawable(drawable)
                clearAppliedSlotRecord()
                Log.i(
                    tag,
                    "extra anim playing: action=$action path=${spec.assetPath} " +
                        "loop=${spec.loop} roundMs=$roundMs fadeMs=$fadeMs",
                )
                onSchedule(roundMs)
                true
            }
            is OverlayPetMediaController.ExtraPlayOutcome.Static -> {
                onDrawable(outcome.drawable)
                clearAppliedSlotRecord()
                Log.i(tag, "extra anim unavailable action=$action reason=${outcome.reason} -> static frame")
                onSchedule(roundMs)
                false
            }
            is OverlayPetMediaController.ExtraPlayOutcome.Failed -> {
                Log.w(tag, "extra anim unavailable action=$action reason=${outcome.reason} -> keep slot")
                playingExtra = null
                onRestore()
                false
            }
        }
    }

    fun presentSlotLoopResult(
        slotWire: String, animPath: String?, stillPath: String?, tag: String,
        onDrawable: (Drawable) -> Unit,
    ): Boolean {
        return when (val outcome = playSlotLoopMedia(slotWire, animPath, stillPath)) {
            is OverlayPetMediaController.SlotLoopOutcome.LoopAnimated -> {
                val drawable = outcome.drawable
                onDrawable(drawable)
                markSlotApplied(outcome.slotWire, outcome.loopPath)
                Log.i(tag, "${SlotLoopPolicy.LOG_LOOP_SHOWN}: slot=${outcome.slotWire} path=${outcome.loopPath}")
                true
            }
            is OverlayPetMediaController.SlotLoopOutcome.StaticFrame -> {
                onDrawable(outcome.drawable)
                clearAppliedSlotRecord()
                Log.i(tag, "${SlotLoopPolicy.LOG_UNAVAILABLE} slot=${outcome.slotWire} reason=${outcome.reason} -> static frame")
                true
            }
            is OverlayPetMediaController.SlotLoopOutcome.KeepLastFrame -> {
                clearAppliedSlotRecord()
                Log.i(tag, "${SlotLoopPolicy.LOG_UNAVAILABLE} slot=${outcome.slotWire} reason=${outcome.reason} -> keep last frame")
                false
            }
        }
    }

    fun playExtraMedia(action: String, spec: ExtraAnimationSpec): ExtraPlayOutcome {
        val animated = slotPlayer.play(action, spec.assetPath)
        if (animated) {
            val drawable = (slotPlayer.lastResult
                as? PartnerAnimatedImage.AnimatedPlayback.Animated)?.drawable
            if (drawable != null) {
                return ExtraPlayOutcome.Animated(drawable)
            }
        }
        val reason = lastPlaybackReason()
        val staticDrawable = (slotPlayer.lastResult
            as? PartnerAnimatedImage.AnimatedPlayback.Static)?.drawable
        return if (staticDrawable != null) {
            ExtraPlayOutcome.Static(staticDrawable, reason)
        } else {
            ExtraPlayOutcome.Failed(reason)
        }
    }

    fun playSlotLoopMedia(
        slotWire: String,
        animPath: String?,
        stillPath: String?,
    ): SlotLoopOutcome {
        val loopPath = animPath?.takeIf { it.isNotBlank() }
        if (loopPath != null) {
            val animated = slotPlayer.play(slotWire, loopPath)
            val drawable = (slotPlayer.lastResult
                as? PartnerAnimatedImage.AnimatedPlayback.Animated)?.drawable
            if (animated && drawable != null) {
                return SlotLoopOutcome.LoopAnimated(slotWire, loopPath, drawable)
            }
        }
        val reason = if (!SlotLoopPolicy.attemptsLoop(loopPath)) {
            "no-path"
        } else {
            lastPlaybackReason()
        }
        val staticPath = stillPath?.takeIf { it.isNotBlank() }
        val staticDrawable = if (staticPath == null) null else decodeStillDrawable(staticPath)
        if (staticPath != null &&
            SlotLoopPolicy.showsStaticFrame(staticPath, staticDrawable != null) &&
            staticDrawable != null
        ) {
            return SlotLoopOutcome.StaticFrame(slotWire, reason, staticDrawable)
        }
        return SlotLoopOutcome.KeepLastFrame(slotWire, reason)
    }

    /** 解码静态降级帧；失败只记录异常类名，不记录路径。 */
    fun decodeStillDrawable(assetPath: String): Drawable? =
        try {
            PartnerPackFiles.open(context, assetPath).use { stream ->
                Drawable.createFromStream(stream, assetPath)
            }
        } catch (error: Throwable) {
            Log.w(TAG, "still decode failed: ${error.javaClass.simpleName}")
            null
        }

    fun scheduleExtraRestore(roundMs: Int, onRestore: () -> Unit) {
        val runnable = Runnable { onRestore() }
        extraRestoreRunnable = runnable
        mainHandler.postDelayed(runnable, roundMs.toLong())
    }

    fun cancelExtraRestore() {
        extraRestoreRunnable?.let { mainHandler.removeCallbacks(it) }
        extraRestoreRunnable = null
    }

    fun clearExtraRestoreRef() {
        extraRestoreRunnable = null
    }

    fun stopCurrent() {
        slotPlayer.stopCurrent()
    }

    fun suppressForBubble() {
        cancelExtraRestore()
        playingExtra = null
        playingDrag = false
        slotPlayer.stopCurrent()
        clearAppliedSlotRecord()
    }

    fun resetOnHide() {
        slotPlayer.stopCurrent()
        cancelExtraRestore()
        playingExtra = null
        playingDrag = false
    }

    private fun lastPlaybackReason(): String = when (val r = slotPlayer.lastResult) {
        is PartnerAnimatedImage.AnimatedPlayback.Unsupported -> "api<28"
        is PartnerAnimatedImage.AnimatedPlayback.Failed -> r.reason
        is PartnerAnimatedImage.AnimatedPlayback.Static -> "static-asset"
        else -> "unknown"
    }

    companion object {
        private const val TAG = "PartnerOverlay"
    }
}

// Android 可能已经向主线程投递了下一次 start。在 end 里移除最后一个
// 回调会清空系统稍后要遍历的列表。只释放闭包，后续事件直接忽略。
internal class OverlayIdleEnd(private var action: (() -> Unit)?) :
    android.graphics.drawable.Animatable2.AnimationCallback() {
    override fun onAnimationEnd(ended: Drawable?) {
        val once = action ?: return
        action = null
        once()
    }
}
