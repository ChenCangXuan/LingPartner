package com.dshpartner.dshpartner.present

/** 同一份 PresentThemeColors 同时驱动应用内、悬浮和锁屏卡。对比度与层级由 SpeakCardTheme 一次解析。 */
internal data class SpeakCardColors(
    val paper: Int,
    val paperBorder: Int,
    val ink: Int,
    val inkBody: Int,
    val inkSoft: Int,
    val hairline: Int,
    val quoteFill: Int,
    val quoteRail: Int,
    val quoteInk: Int,
    val chipInk: Int,
    val btnFill: Int,
    val btnInk: Int,
    val btnGhostFill: Int,
    val btnGhostInk: Int,
    val codeBg: Int,
    val isDark: Boolean,
) {
    companion object {
        fun of(isDark: Boolean) = resolve(mapOf("isDark" to isDark.toString()))

        fun resolve(values: Map<String, String>): SpeakCardColors {
            val fallback = HadesDialogStyle.resolvePalette(values)
            fun token(key: String, default: Int) = HadesDialogStyle.parseHexColorOrNull(values[key]) ?: default
            // 兼容旧版快照以及 Flutter 尚未启动的锁屏，不推导独立色板。
            val paper = token("speakPaper", fallback.cardBg)
            val ink = token("speakInk", token("textPrimary", fallback.textPrimary))
            val soft = token("speakMeta", fallback.textSecondary)
            return SpeakCardColors(
                paper = paper,
                paperBorder = token("speakBorder", fallback.borderColor),
                ink = ink,
                inkBody = ink,
                inkSoft = soft,
                hairline = token("speakRule", fallback.dividerColor),
                quoteFill = token("speakQuote", fallback.pillBg),
                quoteRail = token("speakRail", soft),
                quoteInk = token("speakQuoteInk", ink),
                chipInk = token("speakTime", fallback.primary),
                btnFill = token("speakPrimary", ink),
                btnInk = token("speakOnPrimary", paper),
                btnGhostFill = token("speakSecondary", fallback.pillBg),
                btnGhostInk = token("speakOnSecondary", ink),
                codeBg = token("speakCode", fallback.codeBg),
                isDark = fallback.isDark,
            )
        }
    }
}
