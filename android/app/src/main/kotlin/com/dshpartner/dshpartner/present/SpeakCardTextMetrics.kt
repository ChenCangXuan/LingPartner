package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Paint
import android.text.StaticLayout
import android.text.TextPaint
import android.util.Log
import android.util.TypedValue

/**
 * 说话卡从窗口里量出来的四个尺寸：屏宽、屏高、宿主可用高、字体自带行高。
 *
 * 抽成独立文件有两个理由。其一是 [PartnerSpeakCardView] 已经贴着 800 行上限，
 * 再往里塞测量细节就过不去行数棘轮；其二这几个量都只依赖 [Context] 与 density，
 * 不碰视图状态，放在一起才好单独讲清楚每个量的口径。
 *
 * 行距这一项尤其容易写错，所以单独强调：`TypedValue.COMPLEX_UNIT_SP` 已经把系统
 * 字号缩放算进去了（scaledDensity），这里**不能再乘** `spec.fontScale`，否则 1.3 倍
 * 字号下量出的字体行高会大于几何行高，补差被 max(0, …) 吞掉，渲染行距退回字体自带值。
 */
internal class SpeakCardTextMetrics(
    private val context: Context,
    private val density: Float,
) {

    fun screenWidthDp(): Float = screenWidthPx() / density

    fun screenHeightDp(): Float = screenHeightPx() / density

    fun screenWidthPx(): Int {
        val dm = context.resources.displayMetrics
        return if (dm.widthPixels > 0) dm.widthPixels else 1080
    }

    fun screenHeightPx(): Int {
        val dm = context.resources.displayMetrics
        return if (dm.heightPixels > 0) dm.heightPixels else 1920
    }

    /**
     * 宿主可用高。
     *
     * 锁屏卡是整屏 Activity，内容区比物理屏矮一条状态栏；不扣这一条，超长正文会把卡片
     * 顶出屏幕下沿。悬浮窗不扣：它自己就画在状态栏之上，insets 由宿主按实况传入。
     */
    fun availableHeightDp(host: SpeakCardHost): Float {
        val screenH = screenHeightDp()
        return if (host == SpeakCardHost.WAKE) {
            (screenH - WAKE_STATUS_BAR_DP).coerceAtLeast(screenH * 0.6f)
        } else {
            screenH
        }
    }

    /**
     * 当前字号下字体自带的行高（像素，不含额外加值）。
     *
     * 用 StaticLayout 排两行同一段文字，量第二行基线到第一行的距离——这是唯一能拿到
     * 「实际渲染行距」的口径：Paint.getFontMetrics 的 ascent/descent 之和不含行间距
     * （leading），据此算行距会差出一截。
     */
    fun naturalLinePitchPx(textSizeSp: Float, fallbackPx: Float): Float {
        val probe = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = PartnerFonts.sansRegular(context)
            textSize = TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_SP,
                textSizeSp,
                context.resources.displayMetrics,
            )
        }
        return try {
            val probeText = "国\n国"
            val layout = StaticLayout.Builder
                .obtain(probeText, 0, probeText.length, probe, 4096)
                .setIncludePad(false)
                .setLineSpacing(0f, 1f)
                .build()
            if (layout.lineCount < 2) {
                fallbackPx
            } else {
                (layout.getLineBaseline(1) - layout.getLineBaseline(0)).toFloat()
            }
        } catch (error: Throwable) {
            Log.w(TAG, "naturalLinePitch failed: " + error.javaClass.simpleName)
            fallbackPx
        }
    }

    private companion object {
        const val TAG = "PartnerSpeakCard"

        /** 锁屏卡可用高要扣掉的状态栏高度（dp）。 */
        const val WAKE_STATUS_BAR_DP = 24f
    }
}
