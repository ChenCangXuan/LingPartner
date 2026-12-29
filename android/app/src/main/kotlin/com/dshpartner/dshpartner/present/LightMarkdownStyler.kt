package com.dshpartner.dshpartner.present

import android.graphics.Typeface
import android.text.SpannableString
import android.text.Spanned
import android.text.style.BackgroundColorSpan
import android.text.style.StyleSpan
import android.text.style.TypefaceSpan

/**
 * 极简 Markdown 行内富文本（蓝图 §4.3 / 任务 B6）。
 *
 * 只处理三种可见噪声：`**加粗**`、反引号行内代码、行首 `- `。
 * 实现只用 android.text 的 SpannableString / StyleSpan / BackgroundColorSpan /
 * TypefaceSpan，不依赖 View/Looper/Instrumentation，可在 JVM 单测里直接跑。
 * 处理过程中标记字符替换为单个空格，U+FFFC 的数量与相对顺序不变，
 * 但**索引可能整体左移**（`**A**` 四个字符变成 ` A ` 三个字符）——
 * 所以行内表情一律按处理**后**的文本重新配对（契约 `08` §8.13a 占位符不变量）。
 */
internal data class LightMarkdownSpan(
    val start: Int,
    val end: Int,
    val kind: Kind,
    val codeBackground: Int = 0,
) {
    enum class Kind { BOLD, CODE_BACKGROUND, MONOSPACE }
}

/**
 * 极简 Markdown 行内富文本（蓝图 §4.3 / 任务 B6）。
 *
 * 上屏语法是契约 `08` §8.13a 的八项闭集：粗体、行内代码（底色 + 等宽）、
 * 行首列表圆点、标题降级为加粗整行、链接只显示文字不显示目标地址、
 * 行内表情占位出图（本类只把占位符原样留下）、流式未闭合尾部暂隐、其余原样。
 * 标记字符一律替换为**单个空格**而不是删除（删除会让占位符索引整体错位）。
 * **输出串与输入串不等长**：`**A**` 四个字符会变成 ` A ` 三个字符。
 * 唯一不变量是 U+FFFC 的数量相等、相对顺序不变；索引允许整体左移，
 * 所以行内表情一律按处理**后**的文本重新配对，不得沿用处理前的索引。
 * 纯解析阶段不创建任何 android.text 对象，JVM 单测可直接跑；
 * 真正生成 StyleSpan / BackgroundColorSpan / TypefaceSpan 只在 [applyTo]。
 */
internal class LightMarkdownStyler private constructor(
    val text: String,
    val spans: List<LightMarkdownSpan>,
) {
    /** 在运行时把纯数据 span 转成 android.text span（宿主 TextView 用）。 */
    fun applyTo(target: SpannableString): SpannableString {
        for (item in spans) {
            val span = when (item.kind) {
                LightMarkdownSpan.Kind.BOLD -> StyleSpan(Typeface.BOLD)
                LightMarkdownSpan.Kind.CODE_BACKGROUND -> BackgroundColorSpan(item.codeBackground)
                LightMarkdownSpan.Kind.MONOSPACE -> TypefaceSpan("monospace")
            }
            target.setSpan(span, item.start, item.end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
        return target
    }

    companion object {

        /**
         * 行内表情的占位符：Unicode Object Replacement Character（U+FFFC）。
         *
         * **唯一真源在这里**：这个常量的真值全工程只有这一处定义，
         * 宿主侧那个同名常量只是转发（同名、同类型、同值），
         * 两处任一被改坏都会被 JVM 单测的等价断言立刻抓到。
         */
        const val INLINE_PLACEHOLDER = '\uFFFC'

        /**
         * 把一段富文本摊平成「标记已换成空格」的文本 + span 表。
         *
         * [streaming] 为真时按契约 `08` §8.13a 的「流式未闭合尾部暂隐」处理：
         * 开标记（`**`、反引号、`[文字](`）找不到闭合时，从该标记起只保留 U+FFFC
         * 占位符、其余字符一律暂不上屏；闭合标记一到整段重算就自然显示。
         * 为假（终态）时未闭合标记原样上屏，不猜内容。
         */
        fun style(
            source: CharSequence,
            codeBackground: Int = 0,
            streaming: Boolean = false,
        ): LightMarkdownStyler {
            val out = StringBuilder(source.length)
            val spans = ArrayList<LightMarkdownSpan>()
            var i = 0
            // 标题降级：当前行的标题起点（>= 0 表示这一行是标题，换行时收口成 BOLD）。
            var headingStart = -1
            fun closeHeading(end: Int) {
                val start = headingStart
                headingStart = -1
                if (start >= 0 && end > start) {
                    spans.add(LightMarkdownSpan(start, end, LightMarkdownSpan.Kind.BOLD))
                }
            }
            while (i < source.length) {
                val ch = source[i]
                // 占位符原样保留：数量与相对顺序是唯一不变量。
                if (ch == INLINE_PLACEHOLDER) {
                    out.append(ch)
                    i += 1
                    continue
                }
                if (ch == '\n') {
                    closeHeading(out.length)
                    out.append(ch)
                    i += 1
                    continue
                }
                val atLineBegin = i == 0 || source[i - 1] == '\n'
                // 行首列表圆点（既有能力，保持不动）。
                if (atLineBegin && ch == '-' && i + 1 < source.length && source[i + 1] == ' ') {
                    out.append('•').append(' ')
                    i += 2
                    continue
                }
                // 标题降级为加粗整行：行首 1–3 个 '#' 后接空格。
                if (atLineBegin && ch == '#') {
                    var hashes = 0
                    while (i + hashes < source.length && source[i + hashes] == '#' && hashes < 3) {
                        hashes += 1
                    }
                    if (i + hashes < source.length && source[i + hashes] == ' ') {
                        for (k in 0 until hashes) out.append(' ')
                        out.append(' ')
                        i += hashes + 1
                        headingStart = out.length
                        continue
                    }
                }
                // 粗体：**…**
                if (i + 1 < source.length && ch == '*' && source[i + 1] == '*') {
                    val close = indexOfPair(source, i + 2, "**")
                    if (close >= 0) {
                        out.append(' ')
                        val start = out.length
                        out.append(source, i + 2, close)
                        val end = out.length
                        out.append(' ')
                        spans.add(LightMarkdownSpan(start, end, LightMarkdownSpan.Kind.BOLD))
                        i = close + 2
                        continue
                    }
                    // 「被占位符挡住配对」不是未闭合：只有连占位符都挡不住才算真的没闭合。
                    if (streaming && indexOfPairRaw(source, i + 2, "**") < 0) {
                        appendPlaceholdersOnly(source, i, out)
                        break
                    }
                }
                // 行内代码：`…`
                if (ch == '`') {
                    val close = source.indexOf('`', i + 1)
                    if (close > i + 1) {
                        out.append(' ')
                        val start = out.length
                        out.append(source, i + 1, close)
                        val end = out.length
                        out.append(' ')
                        spans.add(LightMarkdownSpan(start, end, LightMarkdownSpan.Kind.CODE_BACKGROUND, codeBackground))
                        spans.add(LightMarkdownSpan(start, end, LightMarkdownSpan.Kind.MONOSPACE))
                        i = close + 1
                        continue
                    }
                    if (streaming && close < 0) {
                        appendPlaceholdersOnly(source, i, out)
                        break
                    }
                }
                // 链接：只留文字，目标地址不上屏。
                if (ch == '[') {
                    val mid = source.indexOf(']', i + 1)
                    if (mid > i && mid + 1 < source.length && source[mid + 1] == '(') {
                        val close = source.indexOf(')', mid + 2)
                        if (close > mid) {
                            out.append(' ')
                            out.append(source, i + 1, mid)
                            out.append(' ')
                            i = close + 1
                            continue
                        }
                        // 已有 `](` 只差右括号：才算流式未闭合链接，暂隐尾部。
                        if (streaming) {
                            appendPlaceholdersOnly(source, i, out)
                            break
                        }
                    }
                }
                out.append(ch)
                i += 1
            }
            closeHeading(out.length)
            return LightMarkdownStyler(out.toString(), spans)
        }

        /**
         * 找配对标记的下标，**遇占位符立即放弃**（-1）：不允许跨占位符配对。
         *
         * 返回值 -1 有两种含义（真未闭合 / 被占位符挡住），用 [indexOfPairRaw] 区分。
         */
        private fun indexOfPair(source: CharSequence, from: Int, token: String): Int {
            var i = from
            while (i + token.length <= source.length) {
                if (source[i] == INLINE_PLACEHOLDER) return -1
                if (matchesAt(source, i, token)) return i
                i += 1
            }
            return -1
        }

        /** 与 [indexOfPair] 同样的配对，但**不因占位符而放弃**。 */
        private fun indexOfPairRaw(source: CharSequence, from: Int, token: String): Int {
            var i = from
            while (i + token.length <= source.length) {
                if (matchesAt(source, i, token)) return i
                i += 1
            }
            return -1
        }

        private fun matchesAt(source: CharSequence, at: Int, token: String): Boolean {
            for (k in token.indices) {
                if (source[at + k] != token[k]) return false
            }
            return true
        }

        /**
         * 从 [from] 起只按原顺序搬 U+FFFC 占位符，其余字符一律暂不上屏。
         *
         * 「流式未闭合尾部暂隐」只能这么做：占位符数量与相对顺序一旦变，
         * 整段行内表情都会错位（契约 `08` §8.13a 占位符不变量）。
         */
        private fun appendPlaceholdersOnly(source: CharSequence, from: Int, out: StringBuilder) {
            var i = from
            while (i < source.length) {
                if (source[i] == INLINE_PLACEHOLDER) out.append(source[i])
                i += 1
            }
        }
    }
}
