package com.dshpartner.dshpartner.present

internal enum class SpeakCardBlockKind { PARAGRAPH, QUOTE, CODE }

internal data class SpeakCardBlock(val kind: SpeakCardBlockKind, val text: String) {
    /** 读屏时明确谁在说话，不把引文内容误报成伙伴的断言。 */
    fun spokenText(): String {
        val plain = if (kind == SpeakCardBlockKind.CODE) text else LightMarkdownStyler.style(text).text
        val words = plain.replace(LightMarkdownStyler.INLINE_PLACEHOLDER.toString(), "表情")
            .replace('\n', ' ').trim()
        return if (kind == SpeakCardBlockKind.QUOTE) "引用：$words。引用结束" else words
    }
}

private val fenceStart = Regex("""^ {0,3}(```+|~~~+).*""")
private val marker = Regex("""^ {0,3}>[ \t]?""")
private val escapedMarker = Regex("""^( {0,3})\\>""")

/**
 * 只对明确带 > 的行标记来源。相邻引用行共用一块，裸 > 只作块内空行。
 * 普通行、空白行结束引用；忽略转义、四空格代码和围栏中的引用标记。
 */
internal fun parseSpeakCardBlocks(body: String): List<SpeakCardBlock> {
    val blocks = mutableListOf<SpeakCardBlock>()
    val lines = mutableListOf<String>()
    var kind = SpeakCardBlockKind.PARAGRAPH
    var fence: String? = null
    fun flush() {
        val content = lines.joinToString("\n").trim('\n')
        if (content.isNotBlank()) blocks += SpeakCardBlock(kind, content)
        lines.clear()
    }
    for (line in body.lineSequence()) {
        val close = fence
        if (close != null) {
            val trimmed = line.trimEnd().dropWhile { it == ' ' }
            if (line.takeWhile { it == ' ' }.length <= 3 &&
                trimmed.length >= close.length && trimmed.all { it == close.first() }
            ) {
                flush()
                fence = null
            } else {
                lines += line
            }
            continue
        }
        val open = fenceStart.matchEntire(line)
        if (open != null) {
            flush()
            kind = SpeakCardBlockKind.CODE
            fence = open.groupValues[1]
            continue
        }
        if (line.isBlank()) {
            flush()
            continue
        }
        val quote = marker.find(line)
        val next = if (quote != null) SpeakCardBlockKind.QUOTE else SpeakCardBlockKind.PARAGRAPH
        if (kind != next) flush()
        kind = next
        val value = if (quote == null) line.replaceFirst(escapedMarker, "$1>") else line.drop(quote.value.length)
        lines += value.trimEnd()
    }
    flush()
    return blocks
}
