package com.dshpartner.dshpartner.present

/** 屏幕展示的上限。BLOCKED 不是“已展示了脱敏内容”。 */
internal enum class WakeSurface { BLOCKED, HIDDEN, DETAILS }

internal object WakePreview {
    const val SHOW = "details"
    const val HIDE = "hidden"

    /** 仅已确认的个人版在没有偏好时显示，脏值和未知发行版从严。 */
    fun details(packageId: String, stored: String?): Boolean = when (stored) {
        null -> packageId == "com.dshpartner.dshpartner"
        SHOW -> true
        else -> false
    }

    fun surface(allowed: Boolean?, unredacted: Boolean?, blocked: Boolean): WakeSurface = when {
        blocked || allowed == false -> WakeSurface.BLOCKED
        allowed == true && unredacted == true -> WakeSurface.DETAILS
        else -> WakeSurface.HIDDEN
    }

    /** 事件可以收紧用户选择，不能反向提权。旧版没有事件级设置。 */
    fun tier(system: WakeSurface, details: Boolean, event: String?, trusted: Boolean): WakePrivacyTier {
        if (system != WakeSurface.DETAILS || !details || !trusted) return WakePrivacyTier.HIDDEN
        // 没写档位 = 继承全局（此时上面已确认全局允许详情）；写坏了按最严。
        return if (event == null) WakePrivacyTier.FULL else WakePrivacyTier.fromWire(event)
    }

    /**
     * 系统通知实际可用的档位：**系统、全局、单条三者取严**。
     *
     * 三者缺一不可：系统层面关掉通知/锁屏预览时，单条设成「显示详情」也不能
     * 让内容出现在锁屏上；反之单条收紧时，全局开着也不能把它放开。
     */
    fun notificationTier(
        systemAllows: Boolean,
        details: Boolean,
        event: String?,
        trusted: Boolean,
    ): WakePrivacyTier {
        if (!systemAllows || !details || !trusted) return WakePrivacyTier.HIDDEN
        return if (event == null) WakePrivacyTier.FULL else WakePrivacyTier.fromWire(event)
    }

    /** 仅记录单次事项的额外限制。继承用户选择时不写键，重投不能把严格档提到较宽档。 */
    fun restriction(a: String?, b: String?): String? {
        val first = a?.let { WakePrivacyTier.fromWire(it) } ?: WakePrivacyTier.FULL
        val second = b?.let { WakePrivacyTier.fromWire(it) } ?: WakePrivacyTier.FULL
        return minOf(first, second).takeUnless { it == WakePrivacyTier.FULL }?.wire
    }

    // 任务快照是已脱敏标题 + 事实时段。正文不是第二份标题，也不接受任意字符串。
    private val time = Regex("""(?:(?:[01]\d|2[0-3]):[0-5]\d)(?: 开始|–(?:[01]\d|2[0-3]):[0-5]\d)?""")
    private val allDay = Regex("""有 (?:0|[1-9]\d{0,8}) 个全天任务""")
    /**
     * 系统通知回落的正文：按**这一条**的隐私档裁剪。
     *
     * 回落通知与锁屏卡是同一件事的两个出口，隐私档必须一致——否则用户把某条
     * 设成「不显示内容」，锁屏卡守住了，通知栏却把标题原样摆出来，重新锁屏
     * 就能看见。取不到档位时 [WakePrivacyTier.fromWire] 已经 fail-closed。
     */
    fun notificationBody(tier: WakePrivacyTier, title: String, summary: String = ""): String =
        WakePrivacyPolicy.resolve(
            isUnlocked = false,
            tier = tier,
            // 摘要档只能出**已脱敏短摘要**，不能把正文原样当摘要用。
            redactedSummary = summary,
            fullContent = title,
        ).displayText

    /**
     * 回落通知的系统可见度。
     *
     * 只有「全局预览开着」且这一条是 FULL 时才允许 PRIVATE；其余一律 SECRET。
     * **绝不用 PUBLIC 绕过系统**：PUBLIC 会让内容在安全锁屏上整段显示，那正是
     * 用户关掉预览想避免的事。
     */
    fun notificationVisibility(tier: WakePrivacyTier, preview: Boolean): Int =
        if (preview && tier == WakePrivacyTier.FULL) {
            android.app.Notification.VISIBILITY_PRIVATE
        } else {
            android.app.Notification.VISIBILITY_SECRET
        }

    /** 只有任务排程中已脱敏的短标题可以用作摘要，普通正文绝不充当摘要。 */
    fun notificationCopy(
        tier: WakePrivacyTier,
        title: String,
        body: String,
        summary: String?,
        genericTitle: String,
        genericText: String,
    ): Pair<String, String> = when (tier) {
        WakePrivacyTier.HIDDEN -> genericTitle to genericText
        WakePrivacyTier.SUMMARY -> genericTitle to
            notificationBody(tier, body, summary?.takeIf { it.isNotBlank() } ?: genericText)
        WakePrivacyTier.FULL -> title to body
    }

    fun task(title: String, fact: String): String {
        val head = WakePrivacyPolicy.sanitizeSummary(title).ifBlank { "待办提醒" }
        val detail = fact.trim()
        if (detail == head || detail.isEmpty() || head.contains(detail)) return head
        return if (time.matches(detail) || allDay.matches(detail) || detail == "今天（全天）" || detail == "到点了") {
            "$head\n$detail"
        } else head
    }
}
