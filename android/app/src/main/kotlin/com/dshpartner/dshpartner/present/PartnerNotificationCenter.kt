package com.dshpartner.dshpartner.present

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import android.util.Log
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.R

/**
 * 通知面（契约 `07` §7.9、§7.11、§7.12；验收 S17）。
 *
 * 三类通知的唯一构建点：
 *
 * | 类型 | 用途 | 本节依据 |
 * |---|---|---|
 * | 常驻通知 | FGS 在场证据 | §7.9 第 1 行 + §7.12 归并 |
 * | 触达通知 | overlay 不可用时的兜底触达面 | §7.9 第 2 行 |
 * | 可行动回落通知 | 后台启动被系统拒绝 | §7.9 第 3 行 |
 *
 * **四条硬约束**（§7.9 NT1–NT4）：
 * 1. **NT1 不携带敏感正文**：本文件里所有进系统 UI 的字符串都是
 *    `private const val` 固定文案；`outreachNotification` 虽接收 Router 文案，
 *    但经 [sanitizeCopy] 的长度/换行/占位符三重闸门，超限一律丢弃并回落到
 *    固定文案——**正文永远不可能整段进入通知**。
 * 2. **NT2 不静默双发**：见 [shouldPostOutreach]（判据唯一实现处）。
 * 3. **NT3 点击回跳只进 `app` / `overlay` / `wake_card`**：见 [normalizeSurface]，
 *    未知值（含 `notification`）一律落到 `app`；**本文件不定义第四个面**。
 * 4. **NT4 触达通知必有「打开完整对话」直达动作**：见 [ACTION_OPEN_FULL]，
 *    `outreachNotification` 无条件挂载。
 *
 * **§7.11 文案纪律**：常驻通知正文**只由同一快照的 `state` 派生**
 * （[presenceTextFor] / [presenceTitleFor]），不与窗口、时钟或第二次推导挂钩。
 * `unavailable` 时标题不得宣称「伙伴在场/在线」——那正是 fail-closed 一致性
 * 要求禁止的形态。
 *
 * **通知归口**：本文件只管伙伴在场这一条通知。**本文件不 `cancel` 任何
 * 通知**——其它前台服务（如提醒闹钟）的常驻通知归其自身生命周期。
 */
object PartnerNotificationCenter {

    private const val TAG = "PartnerNotify"

    // -----------------------------------------------------------------------
    // 协议值（不是文案，可公开；文案一律 private）
    // -----------------------------------------------------------------------

    /** 会话面 `app`（`04` 章 §4.11.1 三值之一）。 */
    const val SURFACE_APP = "app"

    /** 会话面 `overlay`。 */
    const val SURFACE_OVERLAY = "overlay"

    /** 会话面 `wake_card`。 */
    const val SURFACE_WAKE_CARD = "wake_card"

    /** 触达通知 id（**不是** FGS 的 4201，也不得复用 3080）。 */
    const val OUTREACH_NOTIFICATION_ID = 4202

    /** 可行动回落通知 id。 */
    const val NAV_REJECTED_NOTIFICATION_ID = 4203

    /** 触达通知渠道（IMPORTANCE_DEFAULT：它是兜底触达，允许发声）。 */
    const val CHANNEL_ID_OUTREACH = "partner_outreach"

    /** 取不到对方 group 时自用的 group key（§7.12 末句）。 */
    const val OWN_GROUP = "dshpartner_presence"

    // -----------------------------------------------------------------------
    // 文案（NT1：全部固定常量，禁止拼接用户正文）
    // -----------------------------------------------------------------------

    private const val COPY_TITLE_PRESENT = "伙伴在场"
    private const val COPY_TITLE_NEUTRAL = "伙伴"
    private const val COPY_IDLE = "在等你"
    private const val COPY_THINKING = "正在想"
    private const val COPY_WORKING = "在做一件事"
    private const val COPY_WAITING = "有事等你确认"
    private const val COPY_BLOCKED = "卡住了，需要你"
    private const val COPY_LISTENING = "在听你说"
    private const val COPY_WAKING = "正在唤醒"
    private const val COPY_UNAVAILABLE_ENGINE = "暂时不可用"
    private const val COPY_UNAVAILABLE_NETWORK = "连不上，但我在"

    /** §7.9 第 3 行要求的原话，一字不改。 */
    private const val COPY_NAV_REJECTED_TITLE = "伙伴想打开对话"
    private const val COPY_NAV_REJECTED_TEXT = "本想打开完整对话但被系统阻止"

    /** 触达通知在 Router 文案不可用时的固定回落（**不宣称在线**）。 */
    private const val COPY_OUTREACH_TITLE = "有件事要告诉你"
    private const val COPY_OUTREACH_TEXT = "打开看详情"

    /** NT4 动作标签。 */
    private const val ACTION_OPEN_FULL = "打开完整对话"

    private const val CHANNEL_NAME_PRESENCE = "伙伴在场"
    private const val CHANNEL_NAME_OUTREACH = "伙伴提醒"

    /** NT1 结构闸门：标题上限（中文按字符计）。 */
    private const val MAX_TITLE_CHARS = 20

    /** NT1 结构闸门：正文上限。 */
    private const val MAX_BODY_CHARS = 40

    private const val EXTRA_SURFACE = "partner_surface"
    private const val EXTRA_ITEM_ID = "partner_item_id"

    private const val REQUEST_PRESENCE = 4201
    private const val REQUEST_OUTREACH = 4202
    private const val REQUEST_NAV_REJECTED = 4203
    private const val REQUEST_OPEN_FULL = 4204

    // -----------------------------------------------------------------------
    // 1. 常驻通知
    // -----------------------------------------------------------------------

    /**
     * 常驻通知（FGS 在场证据，§7.9 第 1 行；§7.12 归并）。
     *
     * [snapshot] 为 null 表示「服务已起、快照还没到」——按 `waking` 出文案
     * （**不猜在线**）。快照只取 `state` 与 `unavailableReason`，
     * `nameLine` 等 Dart 下发字符串**一律不进通知**（NT1）。
     */
    fun presenceNotification(
        context: Context,
        snapshot: PresentSnapshot?,
        presence: OverlayPresenceState = OverlayPresenceState(
            mode = OverlayPresenceMode.COMPANION,
        ),
        nowMs: Long = System.currentTimeMillis(),
    ): Notification {
        ensurePresenceChannel(context)
        val engineUnavailable = snapshot?.state == PresentationState.UNAVAILABLE &&
            snapshot.unavailableReason?.collapsesOverlay == true
        val effective = OverlayPresencePolicy.resolveEffectiveState(
            presence.copy(
                appContextVisible = true,
                engineUnavailable = engineUnavailable,
            ),
            nowMs,
        )
        val spec = OverlayPresencePolicy.notificationSpec(effective, nowMs)
        // 引擎不可用时维持原有中性标题/文案（R11）；常态正文由快照状态词回填。
        val title = if (engineUnavailable) {
            presenceTitleFor(snapshot?.state, snapshot?.unavailableReason)
        } else {
            spec.title
        }
        val text = when {
            engineUnavailable -> presenceTextFor(snapshot?.state, snapshot?.unavailableReason)
            spec.text.isEmpty() -> snapshot?.overlayStatus ?: presenceTextFor(snapshot?.state, snapshot?.unavailableReason)
            else -> spec.text
        }
        val builder = baseBuilder(context, PartnerHostService.CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentIntent(surfaceIntent(context, SURFACE_APP, REQUEST_PRESENCE, null))
            // 常驻：点它不消失，ongoing 是 FGS 通知的硬性形态。
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            // §7.12：与引擎侧那条共用 group（取不到才用自己的）。
            .setGroup(groupKeyFor(context))
            .setGroupSummary(false)
        // R4：召回/切换按钮按当前态分流；引擎不可用一律不挂按钮。
        for (button in spec.buttons) {
            if (engineUnavailable) break
            builder.addAction(
                android.R.drawable.ic_menu_edit,
                button.label,
                buildPresencePendingIntent(context, button),
            )
        }
        // ID3：大头像与席位同源（失败即不设，绝不用应用图标冒充）。
        applyLargeIcon(context, builder, snapshot?.avatarAsset)
        return builder.build()
    }

    /** 三态通知按钮走 Service action，requestCode 全局唯一（R4）。 */
    private fun buildPresencePendingIntent(
        context: Context,
        button: PresenceActionButton,
    ): PendingIntent {
        val intent = Intent(context, PartnerHostService::class.java).apply {
            action = PartnerHostService.ACTION_SET_PRESENCE
            putExtra(PartnerHostService.EXTRA_MODE, button.mode.wireName)
            button.durationMinutes?.let {
                putExtra(PartnerHostService.EXTRA_DURATION_MINUTES, it)
            }
        }
        return PendingIntent.getService(
            context,
            OverlayPresencePolicy.requestCodeFor(button.mode, button.durationMinutes),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /**
     * 常驻通知标题（§7.11：不得与状态脱钩）。
     *
     * 引擎类 `unavailable` 时浮窗已 fail-closed 收起，此时再写「伙伴在场」
     * 就是空壳式宣称，故降级为中性的「伙伴」。
     */
    private fun presenceTitleFor(
        state: PresentationState?,
        reason: UnavailableReason?,
    ): String = if (
        state == PresentationState.UNAVAILABLE &&
        reason != UnavailableReason.NETWORK_UNREACHABLE
    ) {
        COPY_TITLE_NEUTRAL
    } else {
        COPY_TITLE_PRESENT
    }

    /** 常驻通知正文（§7.11 映射表逐条实现）。 */
    private fun presenceTextFor(
        state: PresentationState?,
        reason: UnavailableReason?,
    ): String = when (state) {
        null -> COPY_WAKING
        PresentationState.IDLE -> COPY_IDLE
        PresentationState.THINKING -> COPY_THINKING
        PresentationState.WORKING -> COPY_WORKING
        PresentationState.WAITING -> COPY_WAITING
        PresentationState.BLOCKED -> COPY_BLOCKED
        PresentationState.LISTENING -> COPY_LISTENING
        PresentationState.WAKING -> COPY_WAKING
        PresentationState.UNAVAILABLE -> when (reason) {
            // 引擎类两档（以及非法缺失 reason）统一按 fail-closed 处理。
            UnavailableReason.ENGINE_REBUILD_FAILED -> COPY_UNAVAILABLE_ENGINE
            UnavailableReason.ENGINE_STORE_CORRUPT -> COPY_UNAVAILABLE_ENGINE
            // 网络类：伙伴仍在场，只是连不上（§7.10.3 NET1/NET2）。
            UnavailableReason.NETWORK_UNREACHABLE -> COPY_UNAVAILABLE_NETWORK
            null -> COPY_UNAVAILABLE_ENGINE
        }
    }

    // -----------------------------------------------------------------------
    // 2. 触达通知
    // -----------------------------------------------------------------------

    /**
     * 触达通知（§7.9 第 2 行；overlay 不可用时的兜底触达面）。
     *
     * [title] / [body] 来自 Router（`02` 章 §2.4 唯一用户出口），
     * **已在快照生成路径脱敏**（NT1 与 PR2 同源）。本方法不信任它们：
     * 经 [sanitizeCopy] 超限即丢弃并回落到固定文案。
     *
     * [itemId] 只作为**稳定 ID** 进 Intent extra（§7.8.6 同构形态），
     * 不显示、不进 title/text。[surfaceHint] 由 [normalizeSurface] 收敛到三面。
     *
     * NT4：`addAction` 无条件挂载「打开完整对话」，直达 `MainActivity`。
     */
    /**
     * [privacyTier] 是**这一条**的隐私档（`WakePreview` 的 wire 值）。
     *
     * 唤醒卡按它裁剪，系统通知回落也必须按它裁剪：两个出口守不同的档，
     * 用户把某条设成「不显示内容」之后重新锁屏，通知栏里还是能看见标题。
     * 传 null 表示这条没有事件级限制，沿用全局预览设置（旧行为）。
     */
    fun outreachNotification(
        context: Context,
        title: String,
        body: String,
        itemId: String,
        surfaceHint: String,
        privacyTier: String? = null,
        trusted: Boolean = true,
        redactedSummary: String? = null,
    ): Notification {
        ensureOutreachChannel(context)
        val surface = normalizeSurface(surfaceHint)
        // 普通触达保持系统 PRIVATE 的上限。用户关闭预览时改为 SECRET，绝不以 PUBLIC 绕过系统。
        val details = WakePreviewSettings.details(context)
        val preview = details && WakePreviewSettings.surface(context) == WakeSurface.DETAILS
        // **系统、全局、单条三者取严**：任一环收紧，这条通知就按最严出。
        val tier = WakePreview.notificationTier(
            systemAllows = preview,
            details = details,
            event = privacyTier,
            trusted = trusted,
        )
        val (safeTitle, safeText) = WakePreview.notificationCopy(
            tier, title, body, redactedSummary, COPY_OUTREACH_TITLE, COPY_OUTREACH_TEXT,
        )
        val builder = baseBuilder(context, CHANNEL_ID_OUTREACH)
            .setVisibility(WakePreview.notificationVisibility(tier, preview))
            .setContentTitle(sanitizeCopy(safeTitle, MAX_TITLE_CHARS) ?: COPY_OUTREACH_TITLE)
            .setContentText(sanitizeCopy(safeText, MAX_BODY_CHARS) ?: COPY_OUTREACH_TEXT)
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentIntent(surfaceIntent(context, surface, REQUEST_OUTREACH, itemId))
            .setAutoCancel(true)
            .setOngoing(false)
            .setOnlyAlertOnce(false)
            // **不并入常驻通知的 group**：触达是瞬时打扰，折进常驻组会被
            // 用户当成「常驻通知变了个样子」。§7.12 的归并只针对两条 FGS。
            .addAction(
                android.R.drawable.ic_menu_edit,
                ACTION_OPEN_FULL,
                surfaceIntent(context, SURFACE_APP, REQUEST_OPEN_FULL, itemId),
            )
        // ID3：与席位同源。触达通知没有 snapshot 参数，取**当前那张**
        // （与席位显示的是同一个文件）；拿不到就不设，不拿图标顶替。
        applyLargeIcon(context, builder, latestSnapshot()?.avatarAsset)
        return builder.build()
    }

    /**
     * NT2 判据：同一 item 已在某触达面 `shown` 时**不再发通知**。
     *
     * 判据两个条件同时成立才允许发：
     * 1. 该 item 没有任何面处于 `shown`；
     * 2. 仲裁器选中的面**就是**触达通知面（`outreach-arbiter` 的
     *    `OutreachSurface.outreachNotification` wire 值）。
     *
     * 也就是说：overlay 存活时这里必然返回 false——「双发」在类型层面
     * 被挡住，而不是靠调用方自觉。
     */
    fun shouldPostOutreach(chosenSurfaceWire: String, itemAlreadyShown: Boolean): Boolean =
        !itemAlreadyShown && chosenSurfaceWire == ARBITER_OUTREACH_SURFACE

    /** 仲裁器「触达通知」面的 wire 值（`lib/present/outreach_arbiter.dart`）。 */
    private const val ARBITER_OUTREACH_SURFACE = "outreach-notification"

    /** 触达通知的稳定 tag：同一 item 重发会替换而不是堆叠。 */
    fun tagForItem(itemId: String): String = "outreach:$itemId"

    /** 投递触达通知（tag + 固定 id，便于按 item 精确撤回）。 */
    fun postOutreach(context: Context, itemId: String, notification: Notification): Boolean {
        val manager = notificationManager(context) ?: return false
        // Android 的 notify() 在用户关闭通知时可能静默返回；不能把它记为发送成功。
        if (!manager.areNotificationsEnabled()) return false
        val channel = manager.getNotificationChannel(CHANNEL_ID_OUTREACH) ?: return false
        if (channel.importance == NotificationManager.IMPORTANCE_NONE) return false
        manager.notify(tagForItem(itemId), OUTREACH_NOTIFICATION_ID, notification)
        return true
    }

    /** 撤回某 item 的触达通知（**只撤自己的**，不碰引擎侧 3080）。 */
    fun cancelOutreach(context: Context, itemId: String) {
        notificationManager(context)?.cancel(tagForItem(itemId), OUTREACH_NOTIFICATION_ID)
    }

    // -----------------------------------------------------------------------
    // 3. 可行动回落通知
    // -----------------------------------------------------------------------

    /**
     * 可行动回落通知（§7.9 第 3 行；§7.3.6 分支 1）。
     *
     * 后台启动被系统拒绝时**必须如实说明**：文案固定为
     * 「本想打开完整对话但被系统阻止」，并带直达 [target] 的动作——
     * 不给动作的「已阻止」通知等于把失败转嫁给用户。
     */
    fun navigationRejectedNotification(context: Context, target: String): Notification {
        ensureOutreachChannel(context)
        val surface = normalizeSurface(target)
        val direct = surfaceIntent(context, surface, REQUEST_NAV_REJECTED, null)
        val builder = baseBuilder(context, CHANNEL_ID_OUTREACH)
            .setContentTitle(COPY_NAV_REJECTED_TITLE)
            .setContentText(COPY_NAV_REJECTED_TEXT)
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentIntent(direct)
            .setAutoCancel(true)
            .setOngoing(false)
            .setOnlyAlertOnce(true)
            .addAction(
                android.R.drawable.ic_menu_edit,
                ACTION_OPEN_FULL,
                surfaceIntent(context, SURFACE_APP, REQUEST_OPEN_FULL, null),
            )
        // ID3：与席位同源（失败即不设）。
        applyLargeIcon(context, builder, latestSnapshot()?.avatarAsset)
        return builder.build()
    }

    // -----------------------------------------------------------------------
    // 4. §7.12 group 归并
    // -----------------------------------------------------------------------

    /**
     * 读取已存在通知的 `group` 字符串并复用（§7.12 表格第 2 行）。
     *
     * 三条纪律：
     * 1. **不 import 引擎侧类**（两包划界，§7.2）——只读系统侧的
     *    `activeNotifications`，`getActiveNotifications` 无需权限且只返回
     *    本包通知；
     * 2. 排除**自己**的 [PartnerHostService.NOTIFICATION_ID]，否则会把上一轮
     *    自己的 group 当成对方的复用目标（自指）；
     * 3. 取不到（对方没设 group / 抛异常 / 列表为空）时回落到 [OWN_GROUP]。
     */
    fun groupKeyFor(context: Context): String {
        val manager = notificationManager(context) ?: return OWN_GROUP
        return try {
            val existing = manager.activeNotifications.firstOrNull { sbn ->
                sbn.id != PartnerHostService.NOTIFICATION_ID &&
                    !sbn.notification.group.isNullOrBlank()
            }
            existing?.notification?.group?.takeIf { it.isNotBlank() } ?: OWN_GROUP
        } catch (error: Throwable) {
            // 取不到不是错误路径：归并是呈现优化，不该让 FGS 起不来。
            OWN_GROUP
        }
    }

    // -----------------------------------------------------------------------
    // 内部构件
    // -----------------------------------------------------------------------

    private fun notificationManager(context: Context): NotificationManager? =
        context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager

    private fun baseBuilder(context: Context, channelId: String): Notification.Builder =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, channelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }

    // -----------------------------------------------------------------------
    // 大头像（`07` §7.9 ID3：与席位同源，不得用应用图标充当）
    // -----------------------------------------------------------------------

    /**
     * 给三条通知挂上「与席位同源」的大头像。
     *
     * ## 为什么取 `snapshot.avatarAsset`
     *
     * ID3 明文：通知与唤醒卡的头像与席位头像同源（`avatar` 文件），
     * **不得用应用图标充当**。应用图标是品牌标识，不是伙伴本人；拿它顶替会让
     * 「是谁在提醒我」这件事在系统 UI 里失真。
     *
     * ## 为什么失败不抛
     *
     * 头像缺失只影响观感，不该让通知发不出去（`03` §3.10.5 末句同一纪律）。
     * 解码不到就**不设 large icon**——保持现有小图标，并留一行可 grep 的日志
     * `large icon unavailable: <原因>`。**绝不用应用图标兜底**。
     *
     * ## 路径口径
     *
     * 走 `PartnerPackFiles.open`：先私有目录（外置包 `01` §1.7.5），再回落
     * `assets/flutter_assets/...`（包内 `_placeholder`）。与 `PartnerOverlayWindow`
     * 的 `slotPlayer` 是同一个打开点——这正是「同源」的实现形态。
     */
    private fun applyLargeIcon(
        context: Context,
        builder: Notification.Builder,
        avatarAsset: String?,
    ): Notification.Builder {
        if (avatarAsset.isNullOrBlank()) {
            Log.i(TAG, "large icon unavailable: no avatarAsset in snapshot")
            return builder
        }
        val bitmap: Bitmap = try {
            PartnerPackFiles.open(context, avatarAsset).use { stream ->
                BitmapFactory.decodeStream(stream)
            } ?: run {
                Log.i(TAG, "large icon unavailable: decode returned null for $avatarAsset")
                return builder
            }
        } catch (error: Throwable) {
            // 只记异常类型：路径与异常正文不进日志（`09` 证据纪律）。
            Log.i(TAG, "large icon unavailable: ${error.javaClass.simpleName}")
            return builder
        }
        return builder.setLargeIcon(bitmap)
    }

    /** 最近一张快照（触达/回落通知没有 snapshot 参数，与席位取同一张）。 */
    private fun latestSnapshot(): PresentSnapshot? = PartnerHostService.instance?.latestSnapshot()

    private fun ensurePresenceChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = notificationManager(context) ?: return
        // 渠道已存在时 createNotificationChannel 是幂等的空操作，
        // 且**不会**覆盖用户改过的渠道设置。
        manager.createNotificationChannel(
            NotificationChannel(
                PartnerHostService.CHANNEL_ID,
                CHANNEL_NAME_PRESENCE,
                // **LOW**：常驻通知是「在场」的表达，不是打扰。
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "伙伴常驻运行"
                setShowBadge(false)
            },
        )
    }

    private fun ensureOutreachChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = notificationManager(context) ?: return
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID_OUTREACH,
                CHANNEL_NAME_OUTREACH,
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = "overlay 不可用时的兜底触达"
                setShowBadge(true)
            },
        )
    }

    /**
     * NT3 收敛：只允许三个会话面。
     *
     * **任何未知值（包括 `notification`）一律落到 `app`**——这是「不得新增
     * 第四个面」的可执行形态：本函数没有「透传」分支。
     */
    private fun normalizeSurface(raw: String): String = when (raw) {
        SURFACE_OVERLAY -> SURFACE_OVERLAY
        SURFACE_WAKE_CARD -> SURFACE_WAKE_CARD
        else -> SURFACE_APP
    }

    /**
     * 按面构造回跳 Intent。
     *
     * - `app` / `overlay` → `MainActivity`（overlay 由服务在 App 回到前台时
     *   原位显示，因此两者同一个落点，只是 `partner_surface` 标注不同）；
     * - `wake_card` → `PartnerWakeActivity`（只带稳定 ID，不带正文）。
     */
    private fun surfaceIntent(
        context: Context,
        surface: String,
        requestCode: Int,
        itemId: String?,
    ): PendingIntent {
        val intent = if (surface == SURFACE_WAKE_CARD) {
            Intent(context, PartnerWakeActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                // 稳定 ID 走既有 extra，不新增正文类 extra（§7.8.6）。
                if (!itemId.isNullOrEmpty()) {
                    putExtra(PartnerWakeActivity.EXTRA_OCCURRENCE_ID, itemId)
                }
            }
        } else {
            Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            }
        }
        intent.putExtra(EXTRA_SURFACE, surface)
        if (!itemId.isNullOrEmpty()) intent.putExtra(EXTRA_ITEM_ID, itemId)
        return PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /**
     * NT1 结构闸门：Router 文案只有在「短、单行、无占位符」时才允许进通知。
     *
     * 三条拒绝条件都指向同一件事——**通知不是正文的载体**：
     * 1. 超过 [maxChars]：真实消息/任务内容必然超限，直接丢弃；
     * 2. 含换行：多行文本是正文形态，通知只容一句话；
     * 3. 含 `%s` / `{` / `}`：说明调用方传了模板或未填充的结构化串。
     *
     * 返回 null 表示「不采用」，调用方回落到固定文案。
     */
    private fun sanitizeCopy(raw: String, maxChars: Int): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        if (trimmed.length > maxChars) return null
        if (trimmed.contains('\n') || trimmed.contains('\r')) return null
        if (trimmed.contains("%s") || trimmed.contains('{') || trimmed.contains('}')) return null
        return trimmed
    }
}
