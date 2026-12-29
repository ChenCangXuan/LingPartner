package com.dshpartner.dshpartner.present

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.View
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import kotlin.math.roundToInt

/**
 * 浮窗独立气泡卡与长按三态菜单协调器。
 *
 * 托管 [PartnerBubbleCardView] 与 [OverlayActionMenuView]，
 * 负责气泡展示期间隐藏独立边缘小宠、交互回传与收起后平滑恢复。
 */
internal class OverlayBubblePresenter(
    private val context: Context,
    private val windowManager: WindowManager,
    private val mainHandler: Handler,
    private val host: Host,
) {
    internal interface Host {
        fun isAttached(): Boolean
        fun rootView(): View?
        fun petView(): android.widget.ImageView?
        fun layoutParams(): WindowManager.LayoutParams?
        fun snapshot(): PresentSnapshot?
        fun geometry(): OverlayGeometry
        fun loadDock(): Dock
        fun saveDock(dock: Dock)
        fun isTucked(): Boolean
        fun isResting(): Boolean
        fun enterTuckedMode(dock: Dock, geom: OverlayGeometry): Boolean
        fun exitTuckedMode(persist: Boolean)
        fun onSuppressPetForBubble()
        fun onRestorePetSlot(pet: android.widget.ImageView)
    }

    /** 增强气泡点击、滑走或超时上行回调，交由宿主上报 Dart。 */
    var onBubbleInteraction: ((
        bubbleId: String,
        event: String,
        actionId: String?,
        actionKind: String?,
        payload: Map<String, String>,
        bubbleText: String,
    ) -> Unit)? = null

    /** 气泡显隐变化回调，宿主据此安排临时露面退回。 */
    var onBubbleVisibilityChanged: ((visible: Boolean) -> Unit)? = null

    /** 气泡在屏期间是否临时隐藏了独立贴边小宠。 */
    private val shade = OverlayOcclusion()
    val petHiddenForBubble: Boolean get() = shade.covered

    /** 气泡弹出前小宠是否处于藏边态，用于在收起时决定是否回退藏边。 */
    var temporarilyUntuckedForBubble: Boolean = false

    /** 长按三态菜单窗口；与浮窗互斥存在。 */
    private var actionMenu: OverlayActionMenuView? = null

    /** 伙伴说话卡（悬浮窗宿主）。 */
    private val bubbleCard = SpeakCardOverlayHost(
        context = context,
        windowManager = windowManager,
        onInteraction = { bubbleId, event, actionId, actionKind, payload, bubbleText ->
            handleBubbleInteraction(bubbleId, event, actionId, actionKind, payload, bubbleText)
        },
        onVisibilityChanged = { visible ->
            changePetOcclusion(shade.setBubble(visible))
            onBubbleVisibilityChanged?.invoke(visible)
        },
    )

    fun applyTheme(themeColors: Map<String, String>) {
        bubbleCard.applyTheme(themeColors)
    }

    fun isBubbleShowing(): Boolean = bubbleCard.isShowing()

    fun resetOnHide() {
        temporarilyUntuckedForBubble = false
        shade.setBubble(false)
        closeActionMenu()
        hideBubble()
    }

    fun destroy() {
        closeActionMenu()
        bubbleCard.destroy()
    }

    /** 显示简洁纯文案气泡，统一由独立气泡卡呈现。 */
    fun showBubble(
        text: String,
        emotions: List<String> = emptyList(),
    ): Boolean = showEnhancedBubble(
        bubbleId = "bubble_${System.currentTimeMillis()}",
        text = text,
        emotions = emotions,
    )

    /** 显示独立坐角破框悬浮对话框（在屏期间隐藏独立边缘小宠，收起后平滑恢复）。 */
    fun showEnhancedBubble(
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
    ): Boolean {
        if (text.isBlank()) return false
        if (!host.isAttached() || host.rootView() == null) return false
        // MethodChannel 在主线程；以下返回值表示确实挂上了卡，不是只排入了 Handler。
        if (Looper.myLooper() != Looper.getMainLooper()) return false
        return try {
            if (host.isTucked()) {
                temporarilyUntuckedForBubble = true
            }
            val params = host.layoutParams() ?: return false
            val geom = host.geometry()
            val curSnapshot = host.snapshot()
            bubbleCard.show(
                bubbleId = bubbleId,
                text = text,
                emotions = emotions,
                category = category,
                actions = actions,
                durationMs = durationMs,
                important = important,
                anchorX = params.x,
                anchorY = params.y,
                petWidth = geom.petWidthPx.roundToInt(),
                petHeight = geom.petHeightPx.roundToInt(),
                dockSide = host.loadDock().side,
                topInset = geom.topPx.roundToInt(),
                bottomInset = geom.bottomPx.roundToInt(),
                themeColors = curSnapshot?.themeColors ?: emptyMap(),
                displayName = curSnapshot?.displayName,
                portraitAnimPath = curSnapshot?.slotAssetPath() ?: curSnapshot?.seatAssetPath(),
                portraitStillPath = curSnapshot?.avatarAsset,
                taskId = taskId,
                occurrenceId = occurrenceId,
                schedule = schedule,
            )
        } catch (busy: SpeakCardOverlayHost.Busy) {
            throw busy
        } catch (error: Throwable) {
            Log.w(TAG, "showEnhancedBubble failed: ${error.javaClass.simpleName}")
            false
        }
    }

    /** 收起气泡（窗口收起时调用，避免残留）。 */
    fun hideBubble() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            bubbleCard.dismiss()
        } else {
            mainHandler.post { bubbleCard.dismiss() }
        }
    }

    /** 供宿主在窗口尺寸或方向变化后复核气泡位置（不重新计时）。 */
    fun repositionBubble(
        anchorX: Int,
        anchorY: Int,
        petWidth: Int,
        petHeight: Int,
        dockSide: Dock.Side,
        topInset: Int,
        bottomInset: Int,
    ) {
        if (!bubbleCard.isShowing()) return
        bubbleCard.reposition(
            anchorX = anchorX,
            anchorY = anchorY,
            petWidth = petWidth,
            petHeight = petHeight,
            dockSide = dockSide,
            topInset = topInset,
            bottomInset = bottomInset,
        )
    }

    fun repositionBubbleForWindow(
        params: WindowManager.LayoutParams,
        geom: OverlayGeometry,
        dockSide: Dock.Side,
    ) {
        if (!bubbleCard.isShowing()) return
        bubbleCard.reposition(
            anchorX = params.x,
            anchorY = params.y,
            petWidth = geom.petWidthPx.roundToInt(),
            petHeight = geom.petHeightPx.roundToInt(),
            dockSide = dockSide,
            topInset = geom.topPx.roundToInt(),
            bottomInset = geom.bottomPx.roundToInt(),
        )
    }

    /** 按当前锚点弹出三态菜单；竖屏贴左右、横屏贴物理边由菜单内部夹取。 */
    fun openActionMenu(geom: OverlayGeometry, params: WindowManager.LayoutParams) {
        val state = PartnerHostService.instance?.currentPresenceState()
            ?: OverlayPresenceState(mode = OverlayPresenceMode.COMPANION)
        val themeColors = host.snapshot()?.themeColors
            ?: PartnerHostService.instance?.latestSnapshot()?.themeColors
            ?: emptyMap()
        ensureActionMenu().show(
            state = state,
            anchorX = params.x,
            anchorY = params.y,
            dockSide = host.loadDock().side,
            screenWidthPx = geom.widthPx.roundToInt(),
            screenHeightPx = geom.heightPx.roundToInt(),
            themeColors = themeColors,
            snapshot = host.snapshot(),
            safeLeft = geom.touchLeftPx.roundToInt(),
            safeRight = geom.touchRightPx.roundToInt(),
            safeTop = geom.topPx.roundToInt(),
            safeBottom = geom.bottomPx.roundToInt(),
        )
    }

    fun updateSnapshot(snapshot: PresentSnapshot) {
        actionMenu?.updateSnapshot(snapshot)
    }

    fun closeActionMenu() {
        actionMenu?.dismiss()
        actionMenu = null
    }

    private fun ensureActionMenu(): OverlayActionMenuView {
        actionMenu?.let { return it }
        val created = OverlayActionMenuView(
            context = context,
            onAction = { mode, minutes ->
                PartnerHostService.instance?.setPresenceFromMenu(mode, minutes)
                closeActionMenu()
            },
            onOpenSettings = {
                PartnerHostService.instance?.openSettingsFromMenu()
                closeActionMenu()
            },
            onDismiss = { actionMenu = null },
        )
        actionMenu = created
        return created
    }

    private fun handleBubbleInteraction(
        bubbleId: String,
        event: String,
        actionId: String?,
        actionKind: String?,
        payload: Map<String, String>,
        bubbleText: String,
    ) {
        try {
            if (event == "body_tap" || actionKind == "open_quick_chat") {
                if (temporarilyUntuckedForBubble || host.isTucked()) {
                    temporarilyUntuckedForBubble = false
                    if (host.isTucked()) {
                        host.exitTuckedMode(persist = true)
                    } else {
                        val cur = host.loadDock()
                        if (cur.tucked) {
                            host.saveDock(cur.copy(tucked = false))
                        }
                    }
                }
            }
            onBubbleInteraction?.invoke(bubbleId, event, actionId, actionKind, payload, bubbleText)
        } catch (error: Throwable) {
            Log.w(TAG, "handleBubbleInteraction failed: ${error.javaClass.simpleName}")
        }
    }

    /**
     * 应用内说话卡在场期间收起贴边小宠（复用气泡开口时的同一套机制）。
     *
     * 与应用内卡片不需要矩形相交判断：小宠贴边浮在屏幕边缘，应用内卡片横跨整屏宽度，
     * 小宠必压在卡片上。悬浮窗没挂上（被隐藏、安静态、无权限）时没有小宠可收，直接跳过。
     */
    internal fun setSpeakCardOcclusion(covered: Boolean) {
        changePetOcclusion(shade.setAppCard(covered))
    }

    /** 应用内说话卡收起后淡入恢复贴边小宠（含 tucked 探头态保真恢复）。 */
    private fun changePetOcclusion(changed: Boolean) {
        if (!changed || !host.isAttached()) return
        if (shade.covered) suppressPetForBubble() else restorePetAfterBubble()
    }

    /** 对话框弹出时立即隐去独立边缘小宠，消除双影并停止冗余解码。 */
    private fun suppressPetForBubble() {
        try {
            host.onSuppressPetForBubble()
            closeActionMenu()
            host.rootView()?.let { view ->
                view.animate().cancel()
                view.alpha = 0f
                view.visibility = View.GONE
            }
        } catch (error: Throwable) {
            Log.w(TAG, "suppressPetForBubble failed: ${error.javaClass.simpleName}")
        }
    }

    /** 对话框收起后平滑恢复贴边小宠态（含 tucked 探头态保真恢复）。 */
    private fun restorePetAfterBubble() {
        try {
            if (shade.covered || !host.isAttached()) return
            val view = host.rootView() ?: return
            val pet = host.petView() ?: return
            view.animate().cancel()
            view.visibility = View.VISIBLE
            if (temporarilyUntuckedForBubble) {
                temporarilyUntuckedForBubble = false
                val dock = host.loadDock()
                if (dock.tucked && !host.isTucked() && host.isResting() &&
                    !host.enterTuckedMode(dock, host.geometry())
                ) {
                    host.saveDock(dock.copy(tucked = false))
                }
            }
            if (!host.isTucked()) {
                host.onRestorePetSlot(pet)
            }
            // 动画作用于外层容器 rootView，避免覆盖 tucked 态 petView 自身的镜像与透明度。
            view.alpha = 0f
            view.scaleX = 0.90f
            view.scaleY = 0.90f
            view.animate()
                .alpha(1f)
                .scaleX(1f)
                .scaleY(1f)
                .setDuration(180L)
                .setInterpolator(DecelerateInterpolator())
                .start()
        } catch (error: Throwable) {
            Log.w(TAG, "restorePetAfterBubble failed: ${error.javaClass.simpleName}")
        }
    }

    companion object {
        private const val TAG = "PartnerOverlay"
    }
}
