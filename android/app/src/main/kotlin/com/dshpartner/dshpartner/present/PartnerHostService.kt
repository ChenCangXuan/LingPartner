package com.dshpartner.dshpartner.present

import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.PartnerQuickChatActivity
import com.dshpartner.dshpartner.logging.NativeFileLogger

/**
 * 伙伴宿主服务（契约 `07` §7.3.1、§7.10、§7.11；S1、S7、S8）。
 *
 * **specialUse FGS**：承载当前活跃 persona 的形象。它是「除完整 Flutter 对话页外，
 * 伙伴统一由原生悬浮层承载」这一产品前提的技术落地。
 *
 * 四条硬约束：
 * 1. **不区分 App 前后台**（§7.3.1）：`onStartCommand` 不因 Activity 前后台变化
 *    重建窗口、不重算位置。唯一例外是完整对话页可见时 `desired=false` 收起
 *    （同屏两个同身份伙伴是产品事故）。
 * 2. **fail-closed**（§7.11、S8）：进程被杀后窗口消失，不留「在线但无响应」的空壳；
 *    下次外部触发恢复时窗口与响应一起回来。
 * 3. **窗口回收**（§7.3.6 分支 3）：`onDestroy` 必须销毁窗口。
 * 4. **不推导状态**（§7.5.1）：本类不碰 `PresentationState`，只把 Dart 下发的
 *    快照交给窗口。
 *
 * **为什么服务持有窗口而不是 Activity**：悬浮层要跨 App 存在，
 * Activity 一退出就会被销毁。
 */
class PartnerHostService : Service() {

    private var overlay: PartnerOverlayWindow? = null

    /** 快聊宿主是否已展开。 */
    var isComposerExpanded: Boolean = false
        private set

    /** 当前是否由服务持有窗口（`actual` 的权威来源之一）。 */
    var isOverlayAttached: Boolean = false
        private set

    /**
     * 是否已进入前台（`startForeground` 调用过）。
     *
     * 用来防止「`notify` 早于 `startForeground`」——那种顺序会留下一条非 FGS
     * 通知，Android 10+ 会额外提示「应用在后台显示通知」。
     */
    private var isForeground: Boolean = false

    private var lastSnapshot: PresentSnapshot? = null
    private val appSpeakCards = java.util.Collections.newSetFromMap(java.util.IdentityHashMap<Any, Boolean>())

    /** 三态当前值（§8.9.5）；只在主线程读写，跨线程入口统一 post 到这里。 */
    @Volatile
    private var presenceState: OverlayPresenceState = OverlayPresenceState(
        mode = OverlayPresenceMode.COMPANION,
    )

    private val mainHandler = Handler(Looper.getMainLooper())

    /** 引擎引导闸门：服务回调里绝不同步建引擎（见 [HostBootstrapGate]）。 */
    private val bootstrapGate = HostBootstrapGate()

    /** 定时模式到期归位任务。 */
    private var expiryRunnable: Runnable? = null

    /** 临时露面 3 秒退回任务；期间来新气泡或用户点伙伴即撤。 */
    private var tempPeekDismissRunnable: Runnable? = null

    /** 通道实例，onDestroy 时注销，避免持有已死的 messenger。 */
    private val controlChannel: OverlayControlChannel?
        get() = OverlayControlChannel.forRegisteredEngine()

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        // START_STICKY 重建后按持久化三态对账；临时露面不落盘，重启后自然消失。
        restorePresenceAfterRebuild()
        // Re-arm the existing absolute deadline; do not write or extend it.
        scheduleExpiry()
        try {
            startAsForeground()
        } catch (error: Throwable) {
            android.util.Log.e(
                TAG,
                "startAsForeground failed type=${error.javaClass.simpleName}",
            )
            NativeFileLogger.logNative(
                this,
                TAG,
                "ERROR",
                "startAsForeground_onCreate_failed type=${error.javaClass.simpleName} at=${NativeFileLogger.formatStackFrames(error.stackTrace, 6)}",
            )
        }
        // **持有 Dart 引擎**（契约 `01` §1.9 的 K1）。
        //
        // 引擎引导是主线程重活，放在服务回调里会让回调迟迟不返回；这里只登记引导、
        // 立即返回（前台通知已落地），由 [prepareOverlay] 延后到主线程下一轮执行。
        prepareOverlay()
    }

    /**
     * 让「服务活着 ⇒ 窗口在」成立，且**不在服务回调里同步建引擎**。
     *
     * 引擎已在（主界面或快聊先建好）就直接建浮窗；没在就登记一次延后引导，
     * 投到主线程下一轮执行。多个回调同时进来也只会有一条引导消息。
     */
    private fun prepareOverlay() {
        val engineAlive = com.dshpartner.dshpartner.PartnerEngineHolder.peek() != null
        when (bootstrapGate.onServiceCallback(engineAlive, instance === this)) {
            HostBootstrapGate.Action.BUILD_OVERLAY -> ensureOverlay()
            HostBootstrapGate.Action.DEFER_BOOTSTRAP -> mainHandler.post { runDeferredBootstrap() }
            else -> Unit
        }
    }

    /**
     * 延后引导真正执行：建引擎，成功才建浮窗。
     *
     * 引擎起不来就不建窗（契约 §1.11 fail-closed），日志留痕，等下次外部触发重建。
     */
    private fun runDeferredBootstrap() {
        if (bootstrapGate.onDeferredRun(instance === this) != HostBootstrapGate.Action.BOOTSTRAP_ENGINE) {
            return
        }
        if (com.dshpartner.dshpartner.PartnerEngineHolder.ensure(this) == null) {
            android.util.Log.e(TAG, "engine unavailable, skip overlay (fail-closed)")
            NativeFileLogger.logNative(this, TAG, "ERROR", "engine_unavailable_skip_overlay")
            return
        }
        ensureOverlay()
    }

    /**
     * 保活梯 **K1** 的入口（契约 `01` §1.8.3、`07` §7.11；验收 S7 的 K1 步）。
     *
     * 三种进入路径都要落到「服务活着 ⇒ 窗口在」这同一条判据上：
     *
     * | 进入路径 | `intent` | 含义 |
     * |---|---|---|
     * | Dart / Channel 正常启动 | 非 null（action 为空或 `ACTION_ENSURE`） | 首次起服务或幂等重启 |
     * | **START_STICKY 重建** | **null** | 进程被系统回收后 ActivityManager 重建服务（K1 自愈的形态） |
     * | 任务被划掉后的再次拉起 | 非 null | 见 `onTaskRemoved`：划掉任务**不**停服务，此路径是用户重新打开 App |
     *
     * `intent == null` 必须单独记一行：它是「进程死过一回」的唯一可观测签名，
     * 排查保活问题时分不清这一行就会把「重建成功」误读成「从未死过」。
     */
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // **START_STICKY**：系统杀掉后重建（S7「重启手机后 FGS 自动重建」的
        // 一半；另一半是 BOOT_COMPLETED 广播）。但重建后**不假设窗口还在**——
        // 走 fail-closed：先确认窗口，没有就重新建。
        val action = intent?.action
        android.util.Log.i(
            TAG,
            "onStartCommand startId=$startId flags=$flags action=${action ?: "null"} " +
                "stickyRebuild=${intent == null}",
        )
        if (intent == null) {
            NativeFileLogger.logNative(this, TAG, "WARN", "sticky_rebuild action=null")
        }
        try {
            startAsForeground()
        } catch (error: Throwable) {
            android.util.Log.e(
                TAG,
                "startAsForeground onStartCommand failed type=${error.javaClass.simpleName}",
            )
            NativeFileLogger.logNative(
                this,
                TAG,
                "ERROR",
                "startAsForeground_onStart_failed type=${error.javaClass.simpleName} at=${NativeFileLogger.formatStackFrames(error.stackTrace, 6)}",
            )
        }
        if (action == ACTION_SET_PRESENCE) {
            val mode = OverlayPresenceMode.fromWire(intent?.getStringExtra(EXTRA_MODE))
            val minutes = if (intent?.hasExtra(EXTRA_DURATION_MINUTES) == true) {
                intent.getIntExtra(EXTRA_DURATION_MINUTES, OverlayPresencePolicy.DEFAULT_TIMED_MINUTES)
            } else {
                null
            }
            mainHandler.post { setPresenceInternal(mode, minutes) }
        }
        // **重建后不假设窗口还在**：进程死过一回时 overlay 字段必然是 null
        // （新对象），prepareOverlay 会重新引导引擎并 addView；若权限已失效它会记
        // `overlay show failed` 并保持 `isOverlayAttached=false`（§7.11 不留空壳）。
        prepareOverlay()
        return START_STICKY
    }

    /**
     * 用户从最近任务划掉 App（保活梯 **K1/K2** 判据，契约 `07` §7.11 承诺 S3）。
     *
     * **这里绝不 `stopSelf()`，也绝不收窗口。** 划掉最近任务是「关掉那面墙」，
     * 不是「让伙伴离开」——产品前提是悬浮伙伴跨 App 存在（`07` §7.3.1）。
     * 清单里的 `android:stopWithTask="false"` 已经让系统**不停**本服务；
     * 本方法的存在有两个作用：
     * 1. 把这条决定显式写在代码里（默认实现什么都不做，读代码的人无法判断
     *    「划掉后还活着」是刻意的还是巧合）；
     * 2. 留一行带 `keepAlive=true` 的日志，供设备实测对账
     *    （`tmp/test_k1k2.py` 的 K2 判据：划掉任务后窗口计数与服务存活）。
     *
     * 唯一动作是 `ensureOverlay()`：任务回收在部分 ROM 上会顺带把 overlay 视图
     * 从窗口树上摘掉，这里补建回来；补不出来（权限没了）由 `PartnerOverlayWindow`
     * 记 `show-failed` 并把 `isOverlayAttached` 置假——那是 §7.11 的 fail-closed，
     * 不是这里要掩盖的东西。
     */
    override fun onTaskRemoved(rootIntent: Intent?) {
        android.util.Log.i(
            TAG,
            "onTaskRemoved root=${rootIntent?.component?.flattenToShortString() ?: "null"} " +
                "keepAlive=true overlayAttached=$isOverlayAttached",
        )
        NativeFileLogger.logNative(
            this,
            TAG,
            "INFO",
            "onTaskRemoved overlayAttached=$isOverlayAttached",
        )
        prepareOverlay()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        android.util.Log.i(TAG, "onDestroy overlayAttached=$isOverlayAttached")
        NativeFileLogger.logNative(
            this,
            TAG,
            "INFO",
            "onDestroy overlayAttached=$isOverlayAttached",
        )
        expiryRunnable?.let { mainHandler.removeCallbacks(it) }
        tempPeekDismissRunnable?.let { mainHandler.removeCallbacks(it) }
        expiryRunnable = null
        tempPeekDismissRunnable = null
        // **必须回收全部窗口，不留僵尸宠**（S8）。
        isComposerExpanded = false
        overlay?.destroy()
        overlay = null
        isOverlayAttached = false
        super.onDestroy()
    }

    /** 应用一张快照。返回是否真的应用。 */
    fun applySnapshot(snapshot: PresentSnapshot): Boolean {
        val previous = lastSnapshot
        if (!snapshot.isValid || (previous != null && snapshot.generation <= previous.generation)) return false
        val existing = overlay
        lastSnapshot = snapshot
        val window = ensureOverlay(snapshot)
        if (window == null || (existing != null && !window.apply(snapshot))) {
            lastSnapshot = previous
            return false
        }
        applyPresenceToWindow()
        if (overlayNotificationIdentity(snapshot) != overlayNotificationIdentity(previous)) {
            refreshForegroundNotification()
        }
        return true
    }

    /**
     * 用当前 `lastSnapshot` 重建常驻通知（同 id 覆盖）。
     *
     * 只在服务已进入前台后调用——`startForeground` 之前调 `notify` 会留下
     * 一条非 FGS 通知，Android 10+ 会另行提示。
     */
    private fun refreshForegroundNotification() {
        if (!isForeground) return
        try {
            val notification = PartnerNotificationCenter.presenceNotification(
                context = this,
                snapshot = lastSnapshot,
                presence = presenceState,
                nowMs = System.currentTimeMillis(),
            )
            val manager =
                getSystemService(android.content.Context.NOTIFICATION_SERVICE) as
                    android.app.NotificationManager
            manager.notify(NOTIFICATION_ID, notification)
            Log.i(TAG, "presence notification rebuilt: largeIcon=${lastSnapshot?.avatarAsset != null}")
        } catch (error: Throwable) {
            // 重建失败不影响展示链路：大头像缺一个比服务崩掉好得多。
            Log.w(TAG, "presence notification rebuild failed: ${error.javaClass.simpleName}")
        }
    }

    /** 最近一张快照（供轻量层 onCreate 时取主题色）。 */
    fun latestSnapshot(): PresentSnapshot? = lastSnapshot

    /**
     * 设置 `desired` 可见性（Dart 的决定权）。
     *
     * ## 2026-11-08 修：**不再经过 `ensureOverlay()`**
     *
     * 修前写法是 `val window = ensureOverlay() ?: return`。而
     * `ensureOverlay()` 里有这一句：
     *
     * ```kotlin
     * overlay?.let { existing ->
     *     if (!existing.isVisible) existing.show()   // ← 会把隐藏的窗口重新显示
     *     return existing
     * }
     * ```
     *
     * 于是 `setDesiredVisible(false)` 变成「先 show 再 hide」——
     * 两者抵消，且中间那一帧窗口真的可见。更糟的是任何后续的
     * `ensureOverlay()` 调用（快照下发、通知重建、ticker）都会把窗口
     * **重新显示出来**，`desired=false` 被静默撤销。
     *
     * **设备实测后果**（`docs/evidence/screens-2026-11-08-final/11-轻量对话.png`）：
     * 轻量层打开后宠物仍在屏上，且压住输入框左端（重叠约 31dp）；
     * 键盘弹出时宠物直接压在键盘上。这同时违反
     * `07` §7.3.4 H2（可见形象 ≤ 1）与 §7.3.2（输入框可用）。
     *
     * 修法：可见性只操作**已存在**的窗口，不为了设可见性而建窗口。
     * 窗口还没建时 `desired` 记为「想要的」，等它建起来时按这个值决定
     * show 还是 hide（见 [desiredVisible] 与 `ensureOverlay` 的收尾）。
     */
    fun setDesiredVisible(visible: Boolean) {
        // 只改在场上下文维度，绝不碰三态模式（§8.9.5 两层正交）。
        desiredVisible = visible
        applyPresenceToWindow()
        Log.i(TAG, "setDesiredVisible($visible) -> isVisible=${overlay?.isVisible == true}")
    }

    /** Dart 侧最近一次下发的 `desired` 可见性（默认可见）。 */
    var desiredVisible: Boolean = true
        private set

    /** 当前 `actual` 可见性。 */
    fun isOverlayVisible(): Boolean = overlay?.isVisible == true

    /**
     * 打开统一快聊界面（V1.6-W1 路线 B）：
     * - 应用已在前台且不在完整对话页时，直接在当前应用内叠出半透明磨砂快聊卡片；
     * - 应用在后台或位于其他第三方应用之上时，拉起透明共享引擎载体 [PartnerQuickChatActivity]。
     */
    fun expandComposer() {
        isComposerExpanded = true
        if (com.dshpartner.dshpartner.MainActivity.inForeground) {
            PresentBridge.shared?.notifyOpenQuickChat(external = false)
            return
        }
        try {
            PartnerQuickChatActivity.launch(this)
        } catch (error: Throwable) {
            isComposerExpanded = false
            Log.w(TAG, "quick chat launch failed: ${error.javaClass.simpleName}")
            PresentBridge.shared?.onNavigationRejected("quick-chat-launch")
        }
    }

    /** 收起快聊界面，通知宿主回收并将伙伴恢复至原位。 */
    fun collapseComposer() {
        PartnerQuickChatActivity.dismissActive()
        PresentBridge.shared?.notifyQuickChatClosed()
        if (!isComposerExpanded) return
        isComposerExpanded = false
        setDesiredVisible(true)
        // 快聊关闭即普通气泡结束的一种：临时露面也要按时退回（§8.9.5）。
        scheduleTempPeekDismiss()
    }

    /** 只复位快聊展开标记（宿主 Activity 已自行退出时调用）。 */
    fun resetComposerExpanded() {
        isComposerExpanded = false
        scheduleTempPeekDismiss()
    }

    /** 兼容状态转发入口（路线 B 下 Flutter 唯一对话页直接订阅协调器）。 */
    fun applyStateToComposer(stateWire: String, nameLine: String?) {
        // V1.6-W1 路线 B 起快聊与完整对话页共用 Flutter 侧状态流。
    }

    /**
     * 取得（必要时创建）悬浮窗对象，**并确保它真的显示出来**。
     *
     * 首版只 `new` 了对象、没调 `show()`：服务起来了、日志说“已启动”，
     * 但屏上什么都没有。这类缺陷的形态特别难查——所有状态都对，只是窗口没加。
     *
     * 这里的行为是「服务在 ⇒ 伙伴在」（§7.3.1 产品前提）。`desired` 的
     * 微调仍由 Dart 通过 `setDesiredVisible` 控制；此处只保证初始态可见，
     * 否则「服务起来了但伙伴不出现」会让用户以为功能没做。
     */
    private fun ensureOverlay(initial: PresentSnapshot? = lastSnapshot): PartnerOverlayWindow? {
        // 显隐统一交给 applyPresenceToWindow，本方法只负责对象存在。
        overlay?.let { return it }
        val created = PartnerOverlayWindow(
            context = this,
            // **轻点宠物直接展开轻量对话**，不先选模式（§7.3.2）。
            onTap = {
                onPartnerTapped()
                PresentBridge.shared?.onOverlayTapped()
                expandComposer()
            },
            onLongPress = { PresentBridge.shared?.onOverlayLongPressed() },
            onMoved = { x, y -> PresentBridge.shared?.onOverlayMoved(x, y) },
            onWindowEvent = { kind, visible ->
                isOverlayAttached = visible
                PresentBridge.shared?.onWindowEvent(kind, visible)
            },
        )
        created.onBubbleInteraction = { bubbleId, event, actionId, actionKind, payload, bubbleText ->
            val external = !com.dshpartner.dshpartner.MainActivity.inForeground
            PresentBridge.shared?.onBubbleInteraction(
                bubbleId = bubbleId,
                event = event,
                actionId = actionId,
                actionKind = actionKind,
                payload = payload,
                bubbleText = bubbleText,
                external = external,
            )
            if (external && (event == "body_tap" || actionKind == "open_quick_chat")) {
                expandComposer()
            }
        }
        initial?.let(created::apply)
        created.setSpeakCardOcclusion(appSpeakCards.isNotEmpty())
        overlay = created
        created.onBubbleVisibilityChanged = { visible ->
            // 普通气泡结束/滑走后才退回，交互气泡由既有计时器自己收尾。
            if (!visible) scheduleTempPeekDismiss()
        }
        applyPresenceToWindow()
        isOverlayAttached = created.isVisible
        return created
    }

    /** 由 EngineHolder 在注册通道后回填，供 presenceChanged 主动回推。 */
    /** 供通道控制器读取当前五键快照（R3）。 */
    internal fun presenceSnapshot(): Map<String, Any?> {
        val now = System.currentTimeMillis()
        val effective = OverlayPresencePolicy.resolveEffectiveState(
            presenceState.copy(
                appContextVisible = desiredVisible,
                engineUnavailable = currentEngineUnavailable(),
            ),
            now,
        )
        return effective.snapshotMap()
    }

    /** 引擎类不可用才算真不可用；网络类不可用伙伴仍在场（§7.5.4）。 */
    private fun currentEngineUnavailable(): Boolean {
        val snapshot = lastSnapshot ?: return false
        return snapshot.state == PresentationState.UNAVAILABLE &&
            snapshot.unavailableReason?.collapsesOverlay == true
    }

    /** 进程重建后读持久化三态；临时露面不落盘，重启自然消失（R5/S5）。 */
    private fun restorePresenceAfterRebuild() {
        val loaded = OverlayPresenceStore.load(this)
        presenceState = OverlayPresencePolicy.resolveEffectiveState(
            loaded,
            System.currentTimeMillis(),
        )
    }

    /** 三态的唯一写入口：落盘 + 显隐 + 通知 + 回推，一处收口。 */
    private fun applyPresence(next: OverlayPresenceState) {
        presenceState = next
        OverlayPresenceStore.save(this, next)
        scheduleExpiry()
        applyPresenceToWindow()
        refreshForegroundNotification()
        notifyPresenceChanged()
    }

    /** 显隐只由 resolveWindowVisible 决定；引擎不可用一并隐藏（R8）。 */
    private fun applyPresenceToWindow() {
        val now = System.currentTimeMillis()
        val effective = OverlayPresencePolicy.resolveEffectiveState(
            presenceState.copy(
                appContextVisible = desiredVisible,
                engineUnavailable = currentEngineUnavailable(),
            ),
            now,
        )
        presenceState = effective.copy(visible = effective.visible)
        val window = overlay ?: return
        if (effective.visible) {
            if (!window.isVisible) window.show()
        } else if (window.isVisible) {
            window.hide()
        }
        isOverlayAttached = window.isVisible
    }

    /** 定时到期归位：到期 Runnable 执行前先撤旧任务，避免重复排队。 */
    private fun scheduleExpiry() {
        expiryRunnable?.let { mainHandler.removeCallbacks(it) }
        expiryRunnable = null
        val until = presenceState.untilEpochMs ?: return
        val runnable = Runnable {
            expiryRunnable = null
            // 定时到期归位：临时露面的退回任务一并撤销（S5），
            // 免得回到常态后旧 Runnable 又把状态改回隐藏。
            cancelTempPeekDismiss()
            applyPresence(
                OverlayPresencePolicy.resolveEffectiveState(
                    presenceState,
                    System.currentTimeMillis(),
                ),
            )
        }
        expiryRunnable = runnable
        val delay = until - System.currentTimeMillis()
        if (delay <= 0L) mainHandler.post(runnable) else mainHandler.postDelayed(runnable, delay)
    }

    /** 临时露面 3 秒退回；期间来新气泡或用户点伙伴由 cancelTempPeekDismiss 撤销。 */
    private fun scheduleTempPeekDismiss() {
        if (presenceState.mode != OverlayPresenceMode.HIDDEN_TIMED ||
            !presenceState.tempPeekActive
        ) return
        tempPeekDismissRunnable?.let { mainHandler.removeCallbacks(it) }
        val runnable = Runnable {
            tempPeekDismissRunnable = null
            if (presenceState.tempPeekActive) {
                applyPresence(presenceState.copy(tempPeekActive = false))
            }
        }
        tempPeekDismissRunnable = runnable
        mainHandler.postDelayed(runnable, OverlayPresencePolicy.TEMP_PEEK_DISMISS_DELAY_MS)
    }

    private fun cancelTempPeekDismiss() {
        tempPeekDismissRunnable?.let { mainHandler.removeCallbacks(it) }
        tempPeekDismissRunnable = null
    }

    private fun notifyPresenceChanged() {
        controlChannel?.pushPresenceChanged(presenceSnapshot()) { instance === this }
    }

    /** 气泡放行前的统一门控；拦截原因写入 lastBubbleBlockCode 供回执读取（R7）。 */
    internal fun gateBubble(actions: List<BubbleActionSpec>, important: Boolean): BubbleDecision {
        val decision = OverlayPresencePolicy.shouldAllowBubble(
            presenceState,
            actions.size,
            important,
        )
        if (!decision.ok) {
            lastBubbleBlockCode = decision.code
            Log.i(TAG, "bubble blocked code=${decision.code} source=DoNotDisturb")
            return decision
        }
        lastBubbleBlockCode = null
        // **必须内联**：临时露面的下一步是 showEnhancedBubble，它要求窗口已 attach
        // （PartnerOverlayWindow::showEnhancedBubble 的 `!attached` 提前返回）。
        // 早先这里无条件 post，窗口要等下一帧才 attach，气泡必然被当成 no-surface 丢掉——
        // 用户看到的是「安静/躲起来时来消息根本不露面」。
        runOnMainInline {
            if (decision.tempPeek) {
                cancelTempPeekDismiss()
                if (!presenceState.tempPeekActive) {
                    applyPresence(presenceState.copy(tempPeekActive = true))
                }
            } else {
                cancelTempPeekDismiss()
            }
        }
        return decision
    }

    /** 已在主线程就内联执行，否则转投主线程；供需要「调用后立刻看到窗口状态」的路径用。 */
    private fun runOnMainInline(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) block() else mainHandler.post(block)
    }

    /** 用户点伙伴：撤销临时露面退回任务，不让刚叫出来的气泡立刻消失。 */
    internal fun onPartnerTapped() {
        cancelTempPeekDismiss()
    }

    /** 供悬浮菜单读取完整状态对象（菜单要显示状态头与恢复按钮）。 */
    internal fun currentPresenceState(): OverlayPresenceState = presenceState

    /** 悬浮菜单项入口：切模式走同一条 applyPresence 路径。 */
    internal fun setPresenceFromMenu(mode: OverlayPresenceMode, minutes: Int?) {
        mainHandler.post { setPresenceInternal(mode, minutes) }
    }

    /** 悬浮菜单「打开设置」入口：R6 定案不改 MainActivity 本身。 */
    internal fun openSettingsFromMenu() {
        mainHandler.post {
            // 走通道同一条流程：置标记 + 立刻推 Dart + 拉起前台。
            // App 已在前台时只 startActivity 不会重放 onResume，页面是动不了的。
            val channel = controlChannel
            if (channel != null) {
                channel.requestOpenSettings()
                return@post
            }
            try {
                startActivity(
                    Intent(this, MainActivity::class.java).addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP,
                    ),
                )
            } catch (error: Throwable) {
                Log.w(TAG, "open settings from menu failed: ${error.javaClass.simpleName}")
            }
        }
    }

    private fun setPresenceInternal(mode: OverlayPresenceMode, minutes: Int?) {
        cancelTempPeekDismiss()
        val now = System.currentTimeMillis()
        val until = OverlayPresencePolicy.durationMinutesToUntilMs(minutes, now)
        val next = OverlayPresencePolicy.resolveEffectiveState(
            presenceState.copy(
                mode = mode,
                untilEpochMs = until,
                tempPeekActive = false,
            ),
            now,
        )
        applyPresence(next)
    }

    private fun recallInternal() {
        setPresenceInternal(OverlayPresenceMode.COMPANION, null)
    }

    private fun setTempPeekInternal(enabled: Boolean) {
        applyPresence(presenceState.copy(allowTempPeekOnMessage = enabled))
    }

    /** 通道控制器：所有读写入口都经过本服务，严禁绕过五键协议。 */
    internal object OverlayControlController : OverlayControlChannel.Controller {
        override fun snapshot(): Map<String, Any?> =
            PartnerHostService.instance?.presenceSnapshot()
                ?: OverlayPresencePolicy.failClosedSnapshot()

        // 三个写方法都必须**先落地再回包**：通道调用本身就在主线程（MethodChannel
        // 的约定），post 到下一帧会让随后同步读到的快照仍是旧模式——设置页因此显示
        // 上一次的状态，直到下次快照才跳变。runOnMainInline 在主线程直接执行。
        override fun setPresence(mode: String, durationMinutes: Int?): Map<String, Any?> {
            val service = PartnerHostService.instance ?: return OverlayPresencePolicy.failClosedSnapshot()
            service.runOnMainInline {
                service.setPresenceInternal(OverlayPresenceMode.fromWire(mode), durationMinutes)
            }
            return service.presenceSnapshot()
        }

        override fun recall(): Map<String, Any?> {
            val service = PartnerHostService.instance ?: return OverlayPresencePolicy.failClosedSnapshot()
            service.runOnMainInline { service.recallInternal() }
            return service.presenceSnapshot()
        }

        override fun setTempPeekOnMessage(enabled: Boolean): Map<String, Any?> {
            val service = PartnerHostService.instance ?: return OverlayPresencePolicy.failClosedSnapshot()
            service.runOnMainInline { service.setTempPeekInternal(enabled) }
            return service.presenceSnapshot()
        }

        override fun openOverlaySettings() {
            PartnerHostService.instance?.openSettingsFromMenu()
        }

        override fun consumeOpenSettingsRequest(): Boolean = false
    }

    private fun startAsForeground() {
        // 通知的构建全部交给 `PartnerNotificationCenter`（契约 07 §7.9、§7.11、§7.12）：
        // - 文案由**同一快照**的 `state` 派生，快照还没到（null）时按 `waking`
        //   出文案，不猜「在线」；
        // - 渠道创建、`ongoing`、`group` 归并都在那里，本方法不再内联任何文案。
        val notification = PartnerNotificationCenter.presenceNotification(
            context = this,
            snapshot = lastSnapshot,
            presence = presenceState,
            nowMs = System.currentTimeMillis(),
        )

        // targetSdk=28：走两参 startForeground（三参的 type 参数在 28 上不存在）。
        startForeground(NOTIFICATION_ID, notification)
        isForeground = true
    }

    companion object {
        private const val TAG = "PartnerHost"
        // `internal` 而不是 `private`：`PartnerNotificationCenter`（同包）要读它。
        internal const val CHANNEL_ID = "partner_presence"
        internal const val NOTIFICATION_ID = 4201

        /** 通知 Action 用：设置三态的 Service action。 */
        internal const val ACTION_SET_PRESENCE = "com.dshpartner.dshpartner.action.SET_PRESENCE"
        internal const val EXTRA_MODE = "presence_mode"
        internal const val EXTRA_DURATION_MINUTES = "presence_duration_minutes"

        /** 最近一次气泡被拦截的 code，供调用方读取（R7）。 */
        @Volatile
        var lastBubbleBlockCode: String? = null
            private set

        @Volatile
        var instance: PartnerHostService? = null
            private set

        /**
         * 在浮层上显示一条伙伴气泡（触达 `overlayBubble` 面的落点）。
         *
         * 返回是否**真的显示出来了**：服务没起、浮层窗口没 attach、气泡视图没建
         * 都会返回 false。**调用方必须看返回值**——修前 `appendPartnerBubble`
         * 走的是 `PartnerComposerWindow` 的同名方法，与浮层无关，浮层没文字
         * 视图时也返回 `ok=true`，回执说谎。
         */
        fun showOverlayBubble(
            text: String,
            emotions: List<String> = emptyList(),
        ): Boolean {
            val service = instance ?: return false
            // 在场门控：安静/勿扰/手动关闭时静默丢弃，回执带 code（R7）。
            if (!service.gateBubble(emptyList(), false).ok) return false
            return service.overlay?.showBubble(text, emotions) == true
        }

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
        ): Boolean {
            val service = instance ?: return false
            if (!service.gateBubble(actions, important).ok) return false
            return service.overlay?.showEnhancedBubble(
                bubbleId = bubbleId,
                text = text,
                emotions = emotions,
                category = category, actions = actions, durationMs = durationMs,
                important = important, taskId = taskId, occurrenceId = occurrenceId,
                schedule = schedule,
            ) == true
        }

        /** 收起浮层气泡（窗口收起/隐藏时调用）。 */
        fun hideOverlayBubble() = instance?.overlay?.hideBubble()

        /** 应用内说话卡在场时收起贴边小宠，收起后淡入恢复；没有小宠可收时静默跳过（契约 08 §8.9.6）。 */
        fun setEdgePetForSpeakCard(owner: Any, visible: Boolean) {
            val service = instance ?: return
            service.mainHandler.post {
                if (instance !== service) return@post
                if (visible) service.appSpeakCards.remove(owner) else service.appSpeakCards.add(owner)
                service.overlay?.setSpeakCardOcclusion(service.appSpeakCards.isNotEmpty())
            }
        }

        /** 只读：贴边小宠是否已被收起。浮窗没起时 attached 为 false，调用方据此区分「没有小宠可收」与「已收起」。 */
        fun speakCardEdgePetState(): Map<String, Any?> {
            val window = instance?.overlay
            return mapOf(
                "attached" to (window?.isAttachedForProbe() == true),
                "suppressed" to (window?.isPetSuppressedForSpeakCard() == true),
            )
        }

        fun setOverlayDockForTest(
            side: Dock.Side,
            yFraction: Float,
            tucked: Boolean,
        ): Boolean {
            val service = instance ?: return false
            service.overlay?.setDockForTest(side, yFraction, tucked) ?: return false
            return true
        }

        /**
         * 应用级 Context（供 `PartnerHostChannel` 启动服务用）。
         *
         * 必须用 `applicationContext`：`PartnerHostChannel` 是单例对象没有 Context，
         * 而 `MainActivity` 传进来的 Context 在 Activity 销毁后会泄漏。
         * 由 `MainActivity.configureFlutterEngine` 时写入（那时进程一定在）。
         */
        @Volatile
        var appContext: android.content.Context? = null
            private set

        fun initContext(context: android.content.Context) {
            if (appContext == null) appContext = context.applicationContext
        }
    }
}
