package com.dshpartner.dshpartner.present

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.ViewConfiguration
import android.util.Log
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.PartnerQuickChatActivity

/** 锁屏只呈现当前 occurrence 的安全快照；展示授权不授予回复、导航或写任务权限。 */
class PartnerWakeActivity : Activity() {

    private val handler = Handler(Looper.getMainLooper())

    /** 当前是否已解锁（PR3 唯一状态判据）。 */
    private var isUnlocked: Boolean = false

    private var privacyTier = WakePrivacyTier.HIDDEN
    private var sequence = 0L
    // 跨事项按触发批次排队；隐私闸门另存待揭示身份，绝不把 A 的文字绑在 B 的按钮上。
    private val waiting = WakeQueue<Intent>()
    private val pendingWhileLocked = ArrayDeque<String>()
    private fun Intent.identity(): String = getStringExtra(EXTRA_OCCURRENCE_ID).orEmpty() +
        "@" + getLongExtra(AlarmReceiver.EXTRA_TRIGGER_AT, -1L)
    private fun Intent.restriction(): String? =
        if (hasExtra(EXTRA_PRIVACY_TIER)) getStringExtra(EXTRA_PRIVACY_TIER) ?: WakePreview.HIDE else null
    private var currentReceived = false
    private var pendingSnooze = false
    private var snoozeTicket = 0L
    private var paused = false
    private var deliveredAt = ""
    private var lastSpec: SpeakCardSpec? = null
    private var portrait = WakePortrait("伙伴", null, null)
    private val roleChanged = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (!isFinishing && !isDestroyed && WakePortrait.observes(key)) refresh()
    }
    private val preferenceChanged = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
        if (!isFinishing && !isDestroyed) refresh()
    }
    private val screens = object : android.content.BroadcastReceiver() {
        override fun onReceive(context: Context, event: Intent) {
            if (!isFinishing && !isDestroyed) refresh(event.action == Intent.ACTION_SCREEN_OFF)
        }
    }

    /** 本次提醒的稳定 occurrenceId（不携带敏感正文）。 */
    private var occurrenceId: String = ""

    private var rawCategory: String? = null

    /** 说话卡（锁屏宿主）。 */
    private var speakCard: PartnerSpeakCardView? = null
    private var speakCardDisplayName: String = "伙伴"
    private var speakCardSnapshot: PresentSnapshot? = null

    /** 当前应当上屏的伙伴正文（隐私闸门已过）。 */
    private var renderedBody: String = ""
    private var showsLockedHint: Boolean = false
    private var overlayHiddenByWake: Boolean = false
    private var openingReplySurface: Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            suppressFloatingOverlay()

            // 锁屏亮屏（不自动弹系统解锁框；仅点击「解锁回复」时按需请求解锁）。
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(true)
                setTurnScreenOn(true)
            } else {
                @Suppress("DEPRECATION")
                window.addFlags(
                    WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                        WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
                )
            }
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            window.setBackgroundDrawable(ColorDrawable(0xB80E0D0C.toInt()))

            if (WakePreviewSettings.surface(this) == WakeSurface.BLOCKED && !isDeviceUnlocked()) {
                finish()
                return
            }
            val events = android.content.IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_USER_PRESENT)
            }
            if (Build.VERSION.SDK_INT >= 33) registerReceiver(screens, events, Context.RECEIVER_NOT_EXPORTED)
            else registerReceiver(screens, events)
            WakePreviewSettings.prefs(this).registerOnSharedPreferenceChangeListener(preferenceChanged)
            WakePortrait.prefs(this).registerOnSharedPreferenceChangeListener(roleChanged)
            savedInstanceState?.getStringArrayList(SAVED_CONSUMED)?.forEach {
                waiting.consume(it, 0L, 0)
            }
            @Suppress("DEPRECATION")
            val saved = savedInstanceState?.getParcelableArrayList<Intent>(SAVED_REQUESTS)
            if (!saved.isNullOrEmpty()) {
                setIntent(saved.first())
                for (request in saved.drop(1)) waiting.offer(request.identity(), request)
            }
            showCurrent()
        } catch (error: Exception) {
            Log.w(TAG, "wake onCreate failed: " + error.javaClass.simpleName)
            finish()
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val key = intent.identity()
        if (waiting.wasConsumed(key)) return
        val sameCard = this.intent.identity() == key
        val prior = if (sameCard) this.intent else waiting[key]
        WakePreview.restriction(prior?.restriction(), intent.restriction())?.let { intent.putExtra(EXTRA_PRIVACY_TIER, it) }
        if (!sameCard) {
            waiting.offer(key, Intent(intent))
            return
        }
        // 同一触发的重投保留当前工单和正在等待的回复。相同内容不重绑、不重启立绘。
        setIntent(intent)
        refresh()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        val requests = arrayListOf<Intent>()
        for (request in listOf(intent) + waiting.items()) {
            val copy = Intent().apply {
                putExtra(EXTRA_OCCURRENCE_ID, request.getStringExtra(EXTRA_OCCURRENCE_ID))
                putExtra("alarmId", request.getIntExtra("alarmId", -1))
                putExtra("taskId", request.getIntExtra("taskId", -1))
                if (request.hasExtra(AlarmReceiver.EXTRA_TRIGGER_AT)) {
                    putExtra(AlarmReceiver.EXTRA_TRIGGER_AT, request.getLongExtra(AlarmReceiver.EXTRA_TRIGGER_AT, -1L))
                }
                if (request.hasExtra(EXTRA_PRIVACY_TIER)) {
                    putExtra(EXTRA_PRIVACY_TIER, request.getStringExtra(EXTRA_PRIVACY_TIER) ?: "hidden")
                }
                if (request.getBooleanExtra(EXTRA_SAFE_SLOT, false)) {
                    putExtra(EXTRA_SAFE_SLOT, true)
                    putExtra(EXTRA_TITLE, request.getStringExtra(EXTRA_TITLE))
                    putExtra(EXTRA_CONTENT, request.getStringExtra(EXTRA_CONTENT))
                }
            }
            requests.add(copy)
        }
        outState.putStringArrayList(SAVED_CONSUMED, waiting.consumedKeys())
        outState.putParcelableArrayList(SAVED_REQUESTS, requests)
    }

    private fun nextOrFinish() {
        val next = waiting.next { AlarmReceiver.stillCurrent(this, it) }
        if (next == null) {
            finish()
            return
        }
        setIntent(next)
        speakCard?.release()
        speakCard = null
        showCurrent()
    }

    @Suppress("DEPRECATION")
    override fun onBackPressed() = dismissCard()

    private fun showCurrent() {
        sequence++
        val snapshot = PartnerHostService.instance?.latestSnapshot()
        setContentView(buildWakeCardLayout(snapshot?.displayName ?: "伙伴", snapshot))
        currentReceived = false
        pendingWhileLocked.clear()
        pendingSnooze = false
        lastSpec = null
        occurrenceId = intent.getStringExtra(EXTRA_OCCURRENCE_ID).orEmpty()
        rawCategory = intent.getStringExtra(EXTRA_CATEGORY)
        deliveredAt = SpeakCardSchedule.clock()
        if (refresh()) {
            val current = sequence
            val request = intent
            speakCard?.post {
                if (!isDestroyed && !isFinishing && current == sequence && speakCard?.isShown == true) {
                    AlarmReceiver.confirmLockScreenDelivery(this, request)
                    currentReceived = true
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        paused = false
        suppressFloatingOverlay()
        val open = openAfterResume == sequence
        openAfterResume = null
        if (refresh() && open && isUnlocked) openReplySurface()
    }

    override fun onPause() {
        paused = true
        // 不让上一帧的已解锁正文进入后台快照，或在再次锁定时短暂闪现。
        if (!isFinishing && !isDestroyed) refresh(forceLocked = true)
        super.onPause()
    }

    override fun onDestroy() {
        if (!isChangingConfigurations) {
            // **已经处理过的卡不再回落**：用户点了「知道了」/滑走/回复，或这一张
            // 已经因为换卡而下线，再发一条通知等于把刚关掉的东西又摆回来。
            if (!currentReceived && !waiting.wasConsumed(intent.identity())) {
                runCatching { AlarmReceiver.offerFallback(this, intent) }
            }
            waiting.items().forEach { request ->
                if (waiting.wasConsumed(request.identity())) return@forEach
                runCatching { AlarmReceiver.offerFallback(this, request) }
            }
        }
        runCatching { unregisterReceiver(screens) }
        WakePreviewSettings.prefs(this).unregisterOnSharedPreferenceChangeListener(preferenceChanged)
        WakePortrait.prefs(this).unregisterOnSharedPreferenceChangeListener(roleChanged)
        try {
            handler.removeCallbacksAndMessages(null)
            speakCard?.release()
            speakCard = null
            speakCardSnapshot = null
            if (overlayHiddenByWake && !openingReplySurface && !isChangingConfigurations) {
                PartnerHostService.instance?.setDesiredVisible(true)
            }
            overlayHiddenByWake = false
        } catch (error: Throwable) {
            Log.w(TAG, "wake onDestroy cleanup failed: ${error.javaClass.simpleName}")
        }
        super.onDestroy()
    }

    private fun suppressFloatingOverlay() {
        try {
            val host = PartnerHostService.instance ?: return
            if (host.isOverlayVisible()) {
                host.setDesiredVisible(false)
                overlayHiddenByWake = true
            }
        } catch (error: Throwable) {
            Log.w(TAG, "suppressFloatingOverlay failed: ${error.javaClass.simpleName}")
        }
    }

    /** 重新计算当前卡，不在新卡里回放旧提醒。收紧政策和回锁也经过此入口。 */
    private fun refresh(forceLocked: Boolean = false): Boolean {
        if (isFinishing || isDestroyed || speakCard == null) return false
        val system = WakePreviewSettings.surface(this)
        val wasLocked = !isUnlocked
        isUnlocked = !forceLocked && !paused && isDeviceUnlocked()
        if (system == WakeSurface.BLOCKED && !isUnlocked) {
            speakCard?.visibility = View.INVISIBLE
            finish()
            return false
        }
        val trusted = intent.getBooleanExtra(EXTRA_SAFE_SLOT, false)
        privacyTier = WakePreview.tier(
            system, WakePreviewSettings.details(this), intent.restriction(), trusted,
        )
        val title = intent.getStringExtra(EXTRA_TITLE).orEmpty()
        val fact = intent.getStringExtra(EXTRA_CONTENT).orEmpty()
        val text = if (trusted) WakePreview.task(title, fact) else fact.ifBlank { title }
        speakCardSnapshot = PartnerHostService.instance?.latestSnapshot()
        portrait = WakePortrait.from(this, speakCardSnapshot)
        speakCardDisplayName = portrait.name
        if (wasLocked && isUnlocked && pendingWhileLocked.isNotEmpty()) {
            revealPending(title, text)
        } else {
            renderPartnerText(title, text)
        }
        return true
    }

    private fun renderPartnerText(title: String, text: String) {
        val result = WakePrivacyPolicy.resolve(isUnlocked, privacyTier, title, text)
        val id = intent.identity()
        if (result.pendingRevealText != null && id !in pendingWhileLocked) pendingWhileLocked.addLast(id)
        val body = if (!isUnlocked && privacyTier == WakePrivacyTier.HIDDEN) {
            LOCKED_PLACEHOLDER
        } else result.displayText
        addMessage(body, result.showsLockedHint)
    }

    private fun revealPending(title: String, text: String) {
        while (pendingWhileLocked.isNotEmpty()) {
            if (pendingWhileLocked.removeFirst() != intent.identity()) continue
            if (isUnlocked && isDeviceUnlocked()) {
                addMessage(WakePrivacyPolicy.resolve(true, privacyTier, title, text).displayText, false)
                return
            }
            isUnlocked = false
        }
        renderPartnerText(title, text)
    }

    private fun addMessage(body: String, hint: Boolean) {
        renderedBody = body
        showsLockedHint = hint
        applyCardSpec()
    }

    private fun buildWakeCardLayout(
        displayName: String,
        snapshot: PresentSnapshot?,
    ): View {
        val marginPx = HadesDialogStyle.dp(this, BubbleLayoutMath.HORIZONTAL_MARGIN_DP)
        val verticalPadPx = HadesDialogStyle.dp(this, 24)

        val root = FrameLayout(this).apply {
            clipChildren = false
            clipToPadding = false
            setBackgroundColor(Color.TRANSPARENT)
            setPadding(marginPx, verticalPadPx, marginPx, verticalPadPx)
        }

        val bound = intent.identity()
        val card = PartnerSpeakCardView(
            context = this,
            onOpenPartner = { if (canAct(bound)) handleUnlockReplyClick() },
            onDismiss = { reason ->
                if (reason != "swipe") return@PartnerSpeakCardView
                dismissCard(bound)
            },
            onAction = { actionSpec -> if (canAct(bound)) handleCardAction(actionSpec) },
        )
        speakCard = card
        speakCardDisplayName = displayName
        speakCardSnapshot = snapshot
        val dm = resources.displayMetrics
        card.relayout(
            dm.widthPixels / dm.density, dm.heightPixels / dm.density,
            (dm.heightPixels - 2 * verticalPadPx) / dm.density,
        )
        card.bind(buildWakeSpec(renderedBody, showsLockedHint))

        // 宽高用组件自己算出来的窗口尺寸，不交给 WRAP_CONTENT 猜：
        // 破框区是负坐标画的，wrap 会把立绘上半截量丢。
        root.setOnClickListener { dismissCard(bound) }
        root.addView(
            card,
            FrameLayout.LayoutParams(
                card.windowWidthPx(),
                card.windowHeightPx(),
                Gravity.CENTER,
            ),
        )
        // 以真正的 Activity 内容区为准。旋转/多窗口时只重排，不重复投递或重新计时。
        root.addOnLayoutChangeListener { _, l, t, r, b, pl, pt, pr, pb ->
            if (r <= l || b <= t || (r - l == pr - pl && b - t == pb - pt)) return@addOnLayoutChangeListener
            val density = resources.displayMetrics.density
            val space = (b - t - 2 * verticalPadPx).coerceAtLeast(1)
            card.relayout((r - l) / density, (b - t) / density, space / density)
            card.layoutParams = card.layoutParams.apply {
                width = card.windowWidthPx()
                height = card.windowHeightPx()
            }
        }
        return root
    }

    private fun canAct(bound: String) =
        !pendingSnooze && !openingReplySurface && !isFinishing && !isDestroyed &&
            waiting.accepts(bound, intent.identity(), SystemClock.uptimeMillis())

    private fun consumeCurrent() {
        if (!currentReceived) {
            AlarmReceiver.confirmLockScreenDelivery(this, intent)
            currentReceived = true
        }
        waiting.consume(intent.identity(), SystemClock.uptimeMillis(), ViewConfiguration.getDoubleTapTimeout())
    }

    // 新卡出现时吞掉上一张的连续触摸，避免滑动动画先于动作回调把新卡移走。
    override fun dispatchTouchEvent(event: android.view.MotionEvent): Boolean {
        if (!waiting.accepts(intent.identity(), intent.identity(), event.downTime)) return true
        return super.dispatchTouchEvent(event)
    }

    private fun dismissCard(bound: String = intent.identity()) {
        if (!canAct(bound)) return
        consumeCurrent()
        PresentBridge.shared?.onWakeActionRequest(occurrenceId, "dismiss", "")
        nextOrFinish()
    }

    private fun handleCardAction(actionSpec: BubbleActionSpec) {
        when (actionSpec.id) {
            ACTION_DISMISS -> dismissCard()
            ACTION_REPLY -> handleUnlockReplyClick()
            ACTION_SNOOZE -> {
                if (pendingSnooze) return
                val current = sequence
                pendingSnooze = true
                val ticket = ++snoozeTicket
                val timeout = Runnable {
                    if (current == sequence && ticket == snoozeTicket && pendingSnooze && !isFinishing && !isDestroyed) {
                        pendingSnooze = false
                        showFailure("延后结果未确认，请解锁查看")
                    }
                }
                handler.postDelayed(timeout, 8_000L)
                val bridge = PresentBridge.shared
                if (bridge == null) {
                    handler.removeCallbacks(timeout)
                    pendingSnooze = false
                    showFailure("伙伴尚未连接，请稍后重试")
                    return
                }
                val safeTitle = if (intent.getBooleanExtra(EXTRA_SAFE_SLOT, false)) {
                    intent.getStringExtra(EXTRA_TITLE).orEmpty()
                } else ""
                bridge.requestSnooze(occurrenceId, safeTitle, intent.restriction()) { ok ->
                    handler.removeCallbacks(timeout)
                    if (current != sequence || ticket != snoozeTicket || !pendingSnooze || isFinishing || isDestroyed) return@requestSnooze
                    pendingSnooze = false
                    if (ok) {
                        consumeCurrent()
                        nextOrFinish()
                    } else showFailure("未能延后，请解锁查看")
                }
            }
        }
    }

    private fun showFailure(text: String) {
        android.widget.Toast.makeText(this, text, android.widget.Toast.LENGTH_SHORT).show()
    }

    /**
     * 锁屏卡的三枚固定动作。
     *
     * 主按钮是「解锁回复」：未解锁时先解锁再开回复面，已解锁时直接开。
     */
    private fun buildWakeSpec(body: String, hintVisible: Boolean): SpeakCardSpec = SpeakCardSpec(
        host = SpeakCardHost.WAKE,
        displayName = speakCardDisplayName.ifBlank { "伙伴" },
        eyebrow = wakeEyebrow(),
        body = body.ifBlank { LOCKED_PLACEHOLDER },
        chipText = wakeChipText(),
        actions = listOf(
            BubbleActionSpec(id = ACTION_DISMISS, label = "知道了", kind = "dismiss"),
            BubbleActionSpec(id = ACTION_SNOOZE, label = "稍后 10 分", kind = "snooze"),
            BubbleActionSpec(
                id = ACTION_REPLY,
                label = if (isUnlocked) "回复伙伴" else "解锁回复",
                kind = "open_reply",
            ),
        ),
        themeColors = speakCardSnapshot?.themeColors?.takeIf { it.isNotEmpty() } ?: mapOf(
            "isDark" to ((resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) ==
                android.content.res.Configuration.UI_MODE_NIGHT_YES).toString(),
        ),
        verifiedPack = portrait.pack,
        figureAnimPath = portrait.still,
        figureStillPath = speakCardSnapshot?.takeIf { it.packId == portrait.pack }?.avatarAsset ?: portrait.still,
        hintText = if (hintVisible) LOCKED_HINT else null,
    )

    /** 日程胶囊：有开始时间与标题时拼成「时间 标题」；锁屏隐藏档不出。 */
    private fun wakeChipText(): String? {
        if (!isUnlocked || intent.getBooleanExtra(EXTRA_SAFE_SLOT, false)) return null
        val start = intent?.getStringExtra("startTime")?.trim().orEmpty()
        val title = intent?.getStringExtra(EXTRA_TITLE)?.trim().orEmpty()
        if (start.isBlank() || title.isBlank()) return null
        return "$start $title"
    }

    /** 眉题：锁屏隐藏档只报「锁屏提醒」，其余按类别名。 */
    private fun wakeEyebrow(): String {
        if (!isUnlocked && privacyTier == WakePrivacyTier.HIDDEN) return "锁屏提醒"
        return BubbleLayoutMath.normalizeCategoryLabel(rawCategory ?: "reminder", important = true) + " · " + deliveredAt
    }

    /** 重绑一次卡片（正文、眉题、提示行、主按钮文案变化时调用）。 */
    private fun applyCardSpec() {
        val card = speakCard ?: return
        val next = buildWakeSpec(renderedBody, showsLockedHint)
        if (next == lastSpec) return
        card.bind(next)
        lastSpec = next
        card.layoutParams = card.layoutParams.apply {
            width = card.windowWidthPx()
            height = card.windowHeightPx()
        }
    }

    private fun handleUnlockReplyClick() {
        val current = sequence
        fun openIfUnlocked() {
            if (current != sequence || isFinishing || isDestroyed || !isDeviceUnlocked()) return
            if (refresh() && isUnlocked) openReplySurface()
        }
        if (isDeviceUnlocked()) return openIfUnlocked()
        val km = getSystemService(KeyguardManager::class.java) ?: return
        runCatching {
            km.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() {
                    if (current != sequence || isFinishing || isDestroyed) return
                    if (paused) openAfterResume = current else openIfUnlocked()
                }
                override fun onDismissCancelled() { if (current == sequence) refresh() }
                override fun onDismissError() { if (current == sequence) refresh() }
            })
        }.onFailure { refresh() }
    }

    private var openAfterResume: Long? = null

    private fun openReplySurface() {
        try {
            if (!isDeviceUnlocked() || openingReplySurface) return
            openingReplySurface = true
            PresentBridge.shared?.onWakeActionRequest(occurrenceId, "open_reply", "")
            val launched = if (PartnerHostService.instance != null && canDrawOverlay()) {
                try {
                    PartnerQuickChatActivity.launch(this)
                    true
                } catch (error: Throwable) {
                    Log.w(TAG, "wake quick chat launch failed: ${error.javaClass.simpleName}")
                    false
                }
            } else {
                false
            }
            if (!launched) {
                try {
                    startActivity(
                        Intent(this, MainActivity::class.java).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                        },
                    )
                    PresentBridge.shared?.notifyOpenQuickChat(external = false)
                } catch (error: Throwable) {
                    openingReplySurface = false
                    showFailure("无法打开对话，请重试")
                    return
                }
            }
            consumeCurrent()
            finish()
        } catch (error: Throwable) {
            openingReplySurface = false
            Log.w(TAG, "wake main launch failed: " + error.javaClass.simpleName)
        }
    }

    private fun canDrawOverlay(): Boolean =
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                android.provider.Settings.canDrawOverlays(this)
            } else {
                true
            }
        } catch (_: Throwable) {
            false
        }

    private fun isDeviceUnlocked(): Boolean =
        try {
            val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
            km != null && !km.isKeyguardLocked && !km.isDeviceLocked &&
                getSystemService(android.os.PowerManager::class.java)?.isInteractive == true
        } catch (_: Throwable) {
            false
        }

    companion object {
        private const val TAG = "PartnerWake"
        private const val SAVED_CONSUMED = "wake_consumed_keys"
        private const val SAVED_REQUESTS = "wake_card_requests"

        // Intent extra：只传稳定 ID 与快照版本，不传未脱敏原文。
        // `EXTRA_TITLE` 为受限例外（已在排程侧经 LockScreenRedactor 脱敏裁剪）。
        const val EXTRA_OCCURRENCE_ID = "occurrenceId"
        const val EXTRA_SNAPSHOT_VERSION = "snapshotVersion"
        const val EXTRA_TITLE = "title"
        const val EXTRA_CONTENT = "content"
        const val EXTRA_SAFE_SLOT = "verifiedTaskSlot"
        const val EXTRA_CATEGORY = "category"
        const val EXTRA_PRIVACY_TIER = "privacyTier"

        private const val LOCKED_PLACEHOLDER = "有一条新提醒"
        private const val LOCKED_HINT = "解锁后查看详情"
        private const val ACTION_DISMISS = "dismiss"
        private const val ACTION_SNOOZE = "snooze"
        private const val ACTION_REPLY = "open_reply"
    }
}