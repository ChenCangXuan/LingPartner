package com.dshpartner.dshpartner.present

import android.content.ComponentCallbacks2
import android.content.Context
import android.content.res.Configuration
import android.graphics.drawable.Drawable
import android.graphics.drawable.TransitionDrawable
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.View
import android.view.WindowManager
import kotlin.math.roundToInt

/**
 * 悬浮伙伴窗口协调器（契约 `07` §7.3.1、§7.5.7；S1、S7、S8）。
 *
 * 仅负责窗口生命周期、快照总调度与跨协作者接线，不保存消息正文、不做状态推导：
 * - 布局、安全区与停靠位持久化交由 [OverlayLayoutHelper]；
 * - 媒体播放器、拖拽/动作池与槽位去重交由 [OverlayPetMediaController]；
 * - 边缘躲藏与静态探头交由 [OverlayPeekController]；
 * - 触摸手势、拖拽状态机、吸附与抛掷物理交由 [OverlayGestureHandler]；
 * - 独立气泡对话框与长按三态菜单交由 [OverlayBubblePresenter]。
 */
class PartnerOverlayWindow(
    private val context: Context,
    private val onTap: () -> Unit,
    private val onLongPress: () -> Unit,
    private val onMoved: (x: Int, y: Int) -> Unit,
    private val onWindowEvent: (kind: String, visible: Boolean) -> Unit,
) {
    private val windowManager: WindowManager =
        context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val mainHandler = Handler(Looper.getMainLooper())

    private var rootView: View? = null
    private var petView: android.widget.ImageView? = null
    private var layoutParams: WindowManager.LayoutParams? = null

    /** 最近一次已应用快照（唯一状态来源）。 */
    private var snapshot: PresentSnapshot? = null
    private var attached = false

    /** 当前是否可见。 */
    var isVisible: Boolean = false
        private set

    /** 旋转后延迟复核任务，先撤旧再排新，避免菜单或气泡停在旧位置。 */
    private var recheckRunnable: Runnable? = null

    /** 配置回调登记标记，保证 show/hide 多次调用幂等。 */
    private var callbacksRegistered = false
    private var motionReceiverRegistered = false
    private val power = context.getSystemService(android.os.PowerManager::class.java)
    private val keyguard = context.getSystemService(android.app.KeyguardManager::class.java)
    private fun motionAllowed(): Boolean = isMotionAllowed(
        interactive = power?.isInteractive != false && keyguard?.isKeyguardLocked != true,
        batterySaver = power?.isPowerSaveMode == true,
        animatorEnabled = android.os.Build.VERSION.SDK_INT < 26 ||
            android.animation.ValueAnimator.areAnimatorsEnabled(),
    )
    private val motionReceiver = object : android.content.BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: android.content.Intent?) {
            if (!attached) return
            gestureHandler.interruptForContextChange()
            reapplyDock()
            resetMedia()
            if (power?.isInteractive == false || keyguard?.isKeyguardLocked == true) return
            if (!peekController.isTucked && !bubblePresenter.petHiddenForBubble) {
                petView?.let { applySlotImage(snapshot, it) }
            }
        }
    }

    private fun registerMotionReceiver() {
        if (motionReceiverRegistered) return
        val filter = android.content.IntentFilter().apply {
            addAction(android.content.Intent.ACTION_SCREEN_OFF)
            addAction(android.content.Intent.ACTION_SCREEN_ON)
            addAction(android.content.Intent.ACTION_USER_PRESENT)
            addAction(android.os.PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
        }
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(motionReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            context.registerReceiver(motionReceiver, filter)
        }
        motionReceiverRegistered = true
    }

    private fun unregisterMotionReceiver() {
        if (!motionReceiverRegistered) return
        runCatching { context.unregisterReceiver(motionReceiver) }
        motionReceiverRegistered = false
    }

    private var lastFadeMs: Int = 0
    private var fadeFinishRunnable: Runnable? = null

    private val layoutHelper = OverlayLayoutHelper(context, windowManager) {
        if (petView?.drawable is OverlayPortrait.LetterDrawable) syncOverlaySize()
    }
    private val mediaController = OverlayPetMediaController(context, mainHandler)
    private val peekController = OverlayPeekController(context, windowManager, layoutHelper)

    private val bubblePresenter: OverlayBubblePresenter = OverlayBubblePresenter(
        context = context,
        windowManager = windowManager,
        mainHandler = mainHandler,
        host = object : OverlayBubblePresenter.Host {
            override fun isAttached(): Boolean = attached
            override fun rootView(): View? = rootView
            override fun petView(): android.widget.ImageView? = petView
            override fun layoutParams(): WindowManager.LayoutParams? = layoutParams
            override fun snapshot(): PresentSnapshot? = snapshot
            override fun geometry(): OverlayGeometry = layoutHelper.geometry()
            override fun loadDock(): Dock = layoutHelper.loadDock()
            override fun saveDock(dock: Dock) = layoutHelper.saveDock(dock)
            override fun isTucked(): Boolean = peekController.isTucked
            override fun isResting(): Boolean = gestureHandler.state == OverlayState.REST
            override fun enterTuckedMode(dock: Dock, geom: OverlayGeometry) =
                this@PartnerOverlayWindow.enterTuckedMode(dock, geom)
            override fun exitTuckedMode(persist: Boolean) =
                this@PartnerOverlayWindow.exitTuckedMode(persist)
            override fun onSuppressPetForBubble() {
                gestureHandler.interruptForContextChange()
                gestureHandler.cancelLongPress()
                mediaController.suppressForBubble()
            }
            override fun onRestorePetSlot(pet: android.widget.ImageView) {
                mediaController.clearAppliedSlotRecord()
                applySlotImage(snapshot, pet)
            }
        },
    )

    /** 应用内说话卡在场期间收起贴边小宠（由服务入口转进来）。 */
    internal fun setSpeakCardOcclusion(covered: Boolean) = bubblePresenter.setSpeakCardOcclusion(covered)

    /** 只读：浮窗是否已挂上。取证用它区分「没有小宠可收」与「已收起」。 */
    internal fun isAttachedForProbe(): Boolean = attached

    /** 只读：贴边小宠当前是否因气泡或说话卡被收起（取证读数，不改任何状态）。 */
    internal fun isPetSuppressedForSpeakCard(): Boolean = bubblePresenter.petHiddenForBubble

    private val gestureHandler: OverlayGestureHandler = OverlayGestureHandler(
        context = context,
        mainHandler = mainHandler,
        host = object : OverlayGestureHandler.Host {
            override fun isTouchSuppressed(): Boolean = bubblePresenter.petHiddenForBubble
            override fun playMotion(): Boolean = motionAllowed()
            override fun onDockSettled(dock: Dock) {
                if (!dock.tucked) {
                    syncOverlaySize()
                    petView?.let { alignPortrait(it, it.drawable, dock.side) }
                }
            }
            override fun layoutParams(): WindowManager.LayoutParams? = layoutParams
            override fun geometry(): OverlayGeometry = layoutHelper.geometry()
            override fun isTucked(): Boolean = peekController.isTucked
            override fun dragPeekPreviewSide(): Dock.Side? = peekController.dragPeekPreviewSide
            override fun loadDock(): Dock = layoutHelper.loadDock()
            override fun saveDock(dock: Dock) = layoutHelper.saveDock(dock)
            override fun applyPosition(xPx: Float, yPx: Float) =
                this@PartnerOverlayWindow.applyPosition(xPx, yPx)
            override fun clearTemporarilyUntucked() {
                bubblePresenter.temporarilyUntuckedForBubble = false
            }
            override fun exitTuckedMode(persist: Boolean) =
                this@PartnerOverlayWindow.exitTuckedMode(persist)
            override fun enterTuckedMode(dock: Dock, geom: OverlayGeometry) =
                this@PartnerOverlayWindow.enterTuckedMode(dock, geom)
            override fun updateDragPeekPreview(nextPreview: Dock.Side?) =
                peekController.updateDragPeekPreview(nextPreview, petView, rootView)
            override fun clearDragPreviewSide() = peekController.clearDragPreviewSide()
            override fun clearDragPeekPreviewVisual() =
                peekController.clearDragPeekPreviewVisual(petView)
            override fun startDragAnimation() {
                if (motionAllowed()) {
                    mediaController.startDragAnimation(snapshot, petView) { snap, pet -> applySlotImage(snap, pet) }
                }
            }
            override fun stopDragAnimation() =
                mediaController.stopDragAnimation(snapshot, petView) { snap, pet -> applySlotImage(snap, pet) }
            override fun openActionMenu(geom: OverlayGeometry, params: WindowManager.LayoutParams) =
                bubblePresenter.openActionMenu(geom, params)
            override fun performHapticFeedback(feedbackConstant: Int) {
                rootView?.performHapticFeedback(feedbackConstant)
            }
            override fun onTap() = this@PartnerOverlayWindow.onTap()
            override fun onLongPress() = this@PartnerOverlayWindow.onLongPress()
            override fun onMoved(x: Int, y: Int) = this@PartnerOverlayWindow.onMoved(x, y)
        },
    )

    /** 增强气泡点击/滑走/超时上行回调，交由宿主 [PresentBridge] 上报 Dart。 */
    var onBubbleInteraction: ((
        bubbleId: String,
        event: String,
        actionId: String?,
        actionKind: String?,
        payload: Map<String, String>,
        bubbleText: String,
    ) -> Unit)?
        get() = bubblePresenter.onBubbleInteraction
        set(value) { bubblePresenter.onBubbleInteraction = value }

    /** 气泡显隐变化回调：宿主据此安排临时露面退回（§8.9.5）。 */
    var onBubbleVisibilityChanged: ((visible: Boolean) -> Unit)?
        get() = bubblePresenter.onBubbleVisibilityChanged
        set(value) { bubblePresenter.onBubbleVisibilityChanged = value }

    /** 进程级配置变化回调：旋转、分屏或密度变化后按 `(side, yFraction)` 重贴。 */
    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    private val configCallbacks = object : ComponentCallbacks2 {
        override fun onConfigurationChanged(newConfig: Configuration) = reapplyDock()
        override fun onLowMemory() = Unit
        override fun onTrimMemory(level: Int) = Unit
    }

    /** 显示窗口（幂等）；未授权或添加失败时不抛异常，如实回报。 */
    fun show(): Boolean {
        if (attached) return true
        if (!android.provider.Settings.canDrawOverlays(context)) {
            onWindowEvent("show-failed", false)
            return false
        }
        return try {
            val savedDock = layoutHelper.loadDock()
            val (container, pet) = layoutHelper.buildContentView(
                snapshot = snapshot,
                onApplyInitialSlot = { targetPet ->
                    if (!savedDock.tucked && !bubblePresenter.petHiddenForBubble) applySlotImage(snapshot, targetPet)
                },
                onTouch = { event -> gestureHandler.handleTouch(event) },
                onClick = gestureHandler::clickFromAccessibility,
                onLongClick = gestureHandler::menuFromAccessibility,
            )
            val params = layoutHelper.buildLayoutParams(savedDock, layoutHelper.geometry())
            if (bubblePresenter.petHiddenForBubble) {
                container.alpha = 0f
                container.visibility = View.GONE
            }
            // Publish the candidate to the common cleanup path even if
            // WindowManager partially attaches and then reports failure.
            container.contentDescription = overlayAccessibilityLabel(snapshot)
            rootView = container
            layoutHelper.currentOverlayRoot = container
            petView = pet
            layoutParams = params
            windowManager.addView(container, params)
            attached = true
            isVisible = true
            current = this
            if (!callbacksRegistered) {
                context.registerComponentCallbacks(configCallbacks)
                callbacksRegistered = true
            }
            registerMotionReceiver()
            onWindowEvent("shown", true)
            if (savedDock.tucked && !enterTuckedMode(savedDock, layoutHelper.geometry())) {
                layoutHelper.saveDock(savedDock.copy(tucked = false))
                if (!bubblePresenter.petHiddenForBubble) applySlotImage(snapshot, pet)
            }
            true
        } catch (error: Throwable) {
            Log.w(TAG, "overlay show failed: " + error.javaClass.simpleName)
            hideInternal(notify = false)
            onWindowEvent("show-failed", false)
            false
        }
    }

    /** 隐藏窗口（幂等）；先停位置驱动与动画再摘窗，避免回调写入已卸载视图。 */
    fun hide() = hideInternal(notify = true)

    private fun hideInternal(notify: Boolean) {
        unregisterMotionReceiver()
        peekController.resetOnHide()
        resetMedia()
        rootView?.animate()?.cancel()
        gestureHandler.interruptForContextChange()
        if (callbacksRegistered) {
            try {
                context.unregisterComponentCallbacks(configCallbacks)
            } catch (error: Throwable) {
                Log.w(TAG, "overlay unregister callbacks failed: ${error.javaClass.simpleName}")
            }
            callbacksRegistered = false
        }
        bubblePresenter.resetOnHide()
        mediaController.resetOnHide()
        if (current === this) current = null
        val view = rootView
        if (view != null && (view.parent != null || attached)) {
            try {
                windowManager.removeViewImmediate(view)
            } catch (error: Throwable) {
                Log.w(TAG, "overlay hide failed: " + error.javaClass.simpleName)
            }
        }
        rootView = null
        layoutHelper.currentOverlayRoot = null
        petView = null
        layoutParams = null
        mediaController.clearAppliedSlotRecord()
        attached = false
        isVisible = false
        if (notify) onWindowEvent("hidden", false)
    }

    /** 服务销毁或进程退出前调用，确保回收窗口与所有定时任务。 */
    fun destroy() {
        gestureHandler.cancelLongPress()
        recheckRunnable?.let { mainHandler.removeCallbacks(it) }
        recheckRunnable = null
        fadeFinishRunnable?.let { mainHandler.removeCallbacks(it) }
        fadeFinishRunnable = null
        bubblePresenter.destroy()
        peekController.destroy()
        hide()
        onWindowEvent("destroyed", false)
    }

    /** 应用新快照（旧 generation 或非法快照丢弃）；只更新展示，不反向改窗口可见性。 */
    fun apply(incoming: PresentSnapshot): Boolean {
        val prev = snapshot
        if (prev != null && incoming.generation <= prev.generation) return false
        if (!incoming.isValid) return false
        val identityChanged = incoming.packId != prev?.packId ||
            incoming.personaKey != prev?.personaKey || incoming.packRevision != prev?.packRevision
        if (identityChanged) {
            gestureHandler.cancelLongPress()
            gestureHandler.interruptForContextChange()
            peekController.clearDragPeekPreviewVisual(petView)
            peekController.invalidateCache()
            resetMedia()
        }
        snapshot = incoming
        if (identityChanged && attached) reapplyDock()
        rootView?.contentDescription = overlayAccessibilityLabel(incoming)
        bubblePresenter.updateSnapshot(incoming)
        bubblePresenter.applyTheme(incoming.themeColors)
        syncOverlaySize()

        val reason = incoming.unavailableReason
        if (incoming.state == PresentationState.UNAVAILABLE && reason != null && reason.collapsesOverlay) {
            hide()
            return true
        }
        if (bubblePresenter.petHiddenForBubble || mediaController.playingDrag) return true
        if (peekController.isTucked) {
            if (identityChanged || incoming.avatarAsset != prev?.avatarAsset ||
                incoming.themeColors != prev?.themeColors || incoming.displayName != prev?.displayName
            ) {
                if (!enterTuckedMode(layoutHelper.loadDock(), layoutHelper.geometry())) {
                    exitTuckedMode(persist = true)
                }
            }
            return true
        }

        val slotChanged = incoming.slotFor()?.wire != prev?.slotFor()?.wire
        if (slotChanged) {
            if (mediaController.playingExtra != null) {
                Log.i(TAG, "extra cancelled by slot change: action=${mediaController.playingExtra}")
                cancelExtraRestore()
                mediaController.playingExtra = null
            }
            petView?.let { pet -> applySlotImage(incoming, pet) }
        } else if (mediaController.playingExtra == null) {
            petView?.let { pet -> applySlotImage(incoming, pet) }
        } else {
            Log.i(
                TAG,
                "slot apply skipped: extra playing action=${mediaController.playingExtra} " +
                    "slot=${incoming.slotFor()?.wire}",
            )
        }
        return true
    }

    /** 当前槽位（null 表示不占动画槽）。 */
    fun currentSlot(): ArtSlot? = snapshot?.slotFor()

    /** 播放动作池里的短演出，播完按 [roundMs] 回到当时的槽位。 */
    fun playExtra(action: String, spec: ExtraAnimationSpec, roundMs: Int?, fadeMs: Int = 0): Boolean {
        val pet = petView
        if (pet == null || !attached) {
            Log.i(TAG, "playExtra skipped: action=$action attached=$attached hasPet=${pet != null}")
            return false
        }
        if (mediaController.playingDrag || peekController.isTucked || bubblePresenter.petHiddenForBubble) {
            return false
        }
        if (!motionAllowed()) return false
        if (action.isBlank()) {
            Log.i(TAG, "playExtra skipped: empty action")
            return false
        }
        if (roundMs == null || roundMs <= 0) {
            Log.i(TAG, "extraRoundMissing: action=$action roundMs=$roundMs -> not playing")
            return false
        }
        cancelExtraRestore()
        mediaController.playingExtra = action
        return mediaController.presentExtraResult(action, spec, roundMs, fadeMs, TAG,
            onDrawable = { drawable -> setPetDrawable(pet, drawable, fadeMs) },
            onSchedule = ::scheduleExtraRestore, onRestore = { applySlotImage(snapshot, pet) })
    }

    /** 回到指定槽位的循环动画，并中止进行中的短演出（不排回槽定时器）。 */
    fun showSlot(slotWire: String, animPath: String?, stillPath: String?, fadeMs: Int = 0): Boolean {
        val pet = petView
        if (pet == null || !attached) {
            Log.i(TAG, "showSlot skipped: slot=$slotWire attached=$attached hasPet=${pet != null}")
            return false
        }
        cancelExtraRestore()
        mediaController.playingExtra = null
        mediaController.stopCurrent()
        if (peekController.isTucked) {
            Log.i(TAG, "showSlot skipped: tucked static peek active")
            return false
        }
        if (bubblePresenter.petHiddenForBubble) {
            Log.i(TAG, "showSlot skipped: pet hidden for active bubble")
            return false
        }
        if (!motionAllowed()) {
            mediaController.clearAppliedSlotRecord()
            applySlotImage(snapshot, pet)
            return false
        }
        // Normal idle is one intentional movement, not a permanent decoder.
        if (slotWire == ArtSlot.IDLE.wire && animPath != null && animPath == snapshot?.slotAssetPath()) {
            applySlotImage(snapshot, pet, fadeMs)
            return true
        }
        return mediaController.presentSlotLoopResult(slotWire, animPath, stillPath, TAG,
            onDrawable = { drawable -> setPetDrawable(pet, drawable, fadeMs) })
    }

    internal fun applyOverlayScreenCompat(params: WindowManager.LayoutParams) =
        layoutHelper.applyOverlayScreenCompat(params)

    fun showBubble(text: String, emotions: List<String> = emptyList()): Boolean =
        bubblePresenter.showBubble(text, emotions)

    internal fun showEnhancedBubble(
        bubbleId: String,
        text: String,
        emotions: List<String> = emptyList(),
        category: String? = null,
        actions: List<BubbleActionSpec> = emptyList(),
        durationMs: Long? = null,
        important: Boolean = false,
        taskId: String? = null,
        occurrenceId: String? = null,
        schedule: SpeakCardSchedule? = null,
    ): Boolean = bubblePresenter.showEnhancedBubble(
        bubbleId, text, emotions, category, actions, durationMs, important, taskId, occurrenceId, schedule,
    )

    fun hideBubble() = bubblePresenter.hideBubble()

    fun setDockForTest(side: Dock.Side, yFraction: Float, tucked: Boolean) {
        val applyBlock = {
            gestureHandler.interruptForContextChange()
            peekController.clearDragPreviewSide()
            bubblePresenter.temporarilyUntuckedForBubble = false
            val dock = Dock(side, yFraction, tucked).normalized()
            layoutHelper.saveDock(dock)
            if (attached && rootView != null) {
                if (dock.tucked) {
                    if (!enterTuckedMode(dock, layoutHelper.geometry())) {
                        layoutHelper.saveDock(dock.copy(tucked = false))
                    }
                } else {
                    if (peekController.isTucked) exitTuckedMode(persist = false)
                    val target = layoutHelper.dockPosition(dock, layoutHelper.geometry())
                    applyPosition(target.x, target.y)
                    petView?.let { alignPortrait(it, it.drawable, dock.side) }
                }
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) applyBlock() else mainHandler.post(applyBlock)
    }

    fun repositionBubble(
        anchorX: Int,
        anchorY: Int,
        petWidth: Int,
        petHeight: Int,
        dockSide: Dock.Side,
        topInset: Int,
        bottomInset: Int,
    ) = bubblePresenter.repositionBubble(anchorX, anchorY, petWidth, petHeight, dockSide, topInset, bottomInset)

    private fun applySlotImage(snapshot: PresentSnapshot?, pet: android.widget.ImageView, fadeMs: Int = 0) {
        when (val outcome = mediaController.resolveSlotPlayback(snapshot, motionAllowed(), layoutHelper.fullPetSizePx(snapshot))) {
            OverlayPetMediaController.SlotApplyOutcome.Skip -> Unit
            is OverlayPetMediaController.SlotApplyOutcome.Animated -> {
                val drawable = outcome.drawable
                setPetDrawable(pet, drawable, fadeMs)
                mediaController.markSlotApplied(outcome.slotWire, outcome.assetPath)
                if (outcome.slotWire == ArtSlot.IDLE.wire) {
                    settleIdleAtRail(pet, drawable, outcome.assetPath)
                }
                Log.i(TAG, "slot anim playing: slot=${outcome.slotWire} path=${outcome.assetPath}")
            }
            is OverlayPetMediaController.SlotApplyOutcome.Static -> {
                setPetDrawable(pet, outcome.drawable, 0, decodedSlotStill = outcome.isDecodedSlotStill)
                mediaController.markSlotApplied(outcome.slotWire, outcome.cacheKey)
            }
        }
    }

    private fun syncOverlaySize(drawable: Drawable? = petView?.drawable) {
        // 拖动与吸附共用按下时的尺寸，停稳后再适配，避免窗口从手指下跳开。
        if (!attached || gestureHandler.state != OverlayState.REST) return
        layoutHelper.syncOverlaySizeIfNeeded(
            snapshot, petView, rootView, drawable is OverlayPortrait.LetterDrawable, peekController.isTucked,
            onEnterTucked = { dock, geom -> if (!enterTuckedMode(dock, geom)) exitTuckedMode(persist = true) },
            onReapplyDock = ::applyPosition,
        )
    }

    private var railStill: Drawable? = null

    private fun setPetDrawable(
        pet: android.widget.ImageView, next: Drawable, fadeMs: Int, decodedSlotStill: Boolean = false,
    ) {
        if (pet === petView) syncOverlaySize(next)
        railStill = next.takeIf { decodedSlotStill }
        fadeFinishRunnable?.let { mainHandler.removeCallbacks(it) }
        fadeFinishRunnable = null
        lastFadeMs = CrossFadePolicy.durationMs(fadeMs)
        val duration = if (motionAllowed()) lastFadeMs else 0
        alignPortrait(pet, next, layoutHelper.loadDock().side)
        val old = (pet.drawable as? TransitionDrawable)?.getDrawable(1) ?: pet.drawable
        if (!CrossFadePolicy.shouldFade(duration) || old == null || old === next) {
            pet.setImageDrawable(next)
            return
        }
        val transition = TransitionDrawable(arrayOf(old, next))
        transition.isCrossFadeEnabled = true
        pet.setImageDrawable(transition)
        transition.startTransition(duration)
        val finish = Runnable {
            fadeFinishRunnable = null
            if (pet.drawable === transition) {
                pet.setImageDrawable(next)
                alignPortrait(pet, next, layoutHelper.loadDock().side)
            }
        }
        fadeFinishRunnable = finish
        mainHandler.postDelayed(finish, duration.toLong())
        Log.i(TAG, "crossfade start: fadeMs=${duration}")
    }

    private fun settleIdleAtRail(pet: android.widget.ImageView, drawable: Drawable, playbackKey: String) {
        if (android.os.Build.VERSION.SDK_INT < 28 ||
            drawable !is android.graphics.drawable.AnimatedImageDrawable
        ) return
        drawable.registerAnimationCallback(OverlayIdleEnd {
            applyIdleStill(pet, drawable, playbackKey)
        })
    }

    private fun applyIdleStill(pet: android.widget.ImageView, drawable: Drawable, playbackKey: String) {
        val current = (pet.drawable as? TransitionDrawable)?.getDrawable(1) ?: pet.drawable
        val latest = snapshot
        if (current !== drawable || pet !== petView || latest?.slotFor() != ArtSlot.IDLE ||
            peekController.isTucked || bubblePresenter.petHiddenForBubble ||
            gestureHandler.state != OverlayState.REST
        ) return
        val still = mediaController.resolveSlotPlayback(
            latest, false, layoutHelper.fullPetSizePx(latest), keepFrameWithoutStaticArt = true,
        ) as? OverlayPetMediaController.SlotApplyOutcome.Static ?: return
        setPetDrawable(pet, still.drawable, 0, decodedSlotStill = still.isDecodedSlotStill)
        // This is the steady frame of the completed idle loop; normal
        // snapshots should not replay the same loop every refresh.
        mediaController.markSlotApplied(still.slotWire, playbackKey)
    }

    private fun alignPortrait(pet: android.widget.ImageView, next: Drawable?, side: Dock.Side) =
        layoutHelper.alignPortrait(pet, next, side, snapshot, railStill, mediaController.activePadding(next), peekController.isTucked)

    private fun scheduleExtraRestore(roundMs: Int) =
        mediaController.scheduleExtraRestore(roundMs) { restoreSlotAfterExtra() }

    private fun cancelExtraRestore() = mediaController.cancelExtraRestore()

    private fun resetMedia() {
        railStill = null
        fadeFinishRunnable?.let(mainHandler::removeCallbacks)
        fadeFinishRunnable = null
        mediaController.resetOnHide()
        mediaController.clearAppliedSlotRecord()
    }

    private fun restoreSlotAfterExtra() {
        mediaController.clearExtraRestoreRef()
        val action = mediaController.playingExtra
        mediaController.playingExtra = null
        val pet = petView ?: return
        if (peekController.isTucked) return
        Log.i(TAG, "extra anim done: action=${action ?: "?"} -> restore slot")
        applySlotImage(snapshot, pet, lastFadeMs)
    }

    private fun enterTuckedMode(dock: Dock, geom: OverlayGeometry) =
        peekController.enterTuckedMode(
            dock = dock,
            geom = geom,
            pet = petView,
            rootView = rootView,
            params = layoutParams,
            snapshot = snapshot,
            onPrepareTuck = {
                resetMedia()
            },
            onMoved = onMoved,
        )

    private fun exitTuckedMode(persist: Boolean) =
        peekController.exitTuckedMode(
            persist = persist,
            pet = petView,
            rootView = rootView,
            params = layoutParams,
            isDragging = gestureHandler.state == OverlayState.DRAG,
            geom = layoutHelper.geometry(),
            loadDock = { layoutHelper.loadDock() },
            saveDock = { layoutHelper.saveDock(it) },
            onRestoreSlot = { pet ->
                mediaController.clearAppliedSlotRecord()
                applySlotImage(snapshot, pet)
            },
        )

    /** 窗口位置唯一写入入口：拖拽、吸附与抛掷积分全部经此更新布局。 */
    private fun applyPosition(xPx: Float, yPx: Float) {
        val params = layoutParams ?: return
        val view = rootView ?: return
        params.x = xPx.roundToInt()
        params.y = yPx.roundToInt()
        try {
            windowManager.updateViewLayout(view, params)
            if (bubblePresenter.isBubbleShowing() && !peekController.isTucked) {
                val geom = layoutHelper.geometry()
                val side = if (params.x + geom.petWidthPx / 2f <= geom.widthPx / 2f) Dock.Side.LEFT else Dock.Side.RIGHT
                bubblePresenter.repositionBubbleForWindow(params, geom, side)
            }
        } catch (error: Throwable) {
            Log.w(TAG, "overlay move failed: ${error.javaClass.simpleName}")
        }
    }

    /** 配置变化后按 `(side, yFraction)` 重贴，并在下一帧复核气泡与菜单状态。 */
    private fun reapplyDock() {
        val view = rootView ?: return
        val geom = layoutHelper.geometry()
        layoutHelper.rebuildPetSizeIfDensityChanged(geom, peekController.isTucked, petView, view)
        gestureHandler.interruptForContextChange()
        val dock = layoutHelper.loadDock()
        if (!dock.tucked || !enterTuckedMode(dock, geom)) {
            if (dock.tucked) layoutHelper.saveDock(dock.copy(tucked = false))
            if (peekController.isTucked) exitTuckedMode(persist = false)
            val target = layoutHelper.dockPosition(dock, geom)
            applyPosition(target.x, target.y)
            petView?.let { alignPortrait(it, it.drawable, dock.side) }
        }
        Log.i(TAG, "dock: reconfigured side=${dock.side.wire} yFraction=${dock.yFraction} tucked=${dock.tucked}")
        recheckRunnable?.let { mainHandler.removeCallbacks(it) }
        val recheck = Runnable {
            recheckRunnable = null
            try {
                bubblePresenter.closeActionMenu()
                val currentParams = layoutParams ?: return@Runnable
                bubblePresenter.repositionBubbleForWindow(currentParams, layoutHelper.geometry(), layoutHelper.loadDock().side)
            } catch (error: Throwable) {
                Log.w(TAG, "reapplyDock recheck failed: ${error.javaClass.simpleName}")
            }
        }
        recheckRunnable = recheck
        mainHandler.post(recheck)
    }

    companion object {
        private const val TAG = "PartnerOverlay"

        /** 当前在屏的浮窗实例（null 表示未显示）。 */
        @Volatile
        var current: PartnerOverlayWindow? = null
            private set
    }
}
