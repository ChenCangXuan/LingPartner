package com.dshpartner.dshpartner.phone

/**
 * 目录树授权的记账（**纯 Kotlin，不 import 任何 Android 类型**）。
 *
 * ## 为什么从 [SafStore] 里抽出来
 *
 * [SafStore] 握着 `Context`，在 JVM 单测里根本构造不出来（`Context` 是 Android
 * 框架类，`android.jar` 的桩一调用就抛 `RuntimeException: Method ... not mocked`），
 * 于是「撤销文件夹授权」这件事今天只能靠真机手点一遍。真正要钉住的三条语义里，
 * 只有「释放系统持久授权」那一步真的需要 Android；其余全是列表加减与 JSON 读写，
 * 可以整块搬到 JVM 下——本机 `C:\\Projects\\gradle-home` 缓存里没有 Robolectric 也没有
 * Mockito，加依赖就是给构建引联网与版本风险，所以宁可把纯逻辑抽干净。
 *
 * 本文件只依赖 JDK：[SecurityException] 是 `java.lang` 的，
 * [SafUriReleaser] 是注入点，单测给它一个抛异常的假实现就能验「系统侧先失效」。
 *
 * ## JSON 为什么手写
 *
 * `org.json` 是 Android 框架的一部分（`JSONArray`/`JSONObject` 在 JVM 单测里一律
 * 「not mocked」），把 [parse]/[encode] 留在 [SafStore] 里就等于把它们锁死在设备上，
 * 而「空串/非法 JSON 不抛」「缺字段的行跳过」恰恰是最需要回归的几条。这里只实现
 * SharedPreferences 里那种形状（对象数组 + 字符串字段）够用的子集，**编码输出与今天
 * 的 `JSONArray`/`JSONObject` 逐字一致**（同样的键序、同样的转义），否则已经存在
 * 设备上的记录会被读成另一个样子。
 */
object SafTreeLedger {

    /**
     * 解析 `phone.saf.trees` 的原始字符串。
     *
     * 空串 / null / 非法 JSON / 顶层不是数组 → 空表，**不抛**；数组里不是对象的元素、
     * `treeId` 或 `treeUri` 为空（含缺字段）的元素一律跳过，其它元素保留。这套宽容度
     * 与今天 `JSONArray(...)` 用 `runCatching` 包住、再 `optString` 判空的行为一致：
     * 记账只是「用户的一次选择」，坏了就让他再选一次，不该把整个能力带崩。
     */
    fun parse(raw: String?): List<SafTree> {
        if (raw.isNullOrBlank()) return emptyList()
        val root = runCatching { JsonReader(raw).readDocument() }.getOrNull() ?: return emptyList()
        val rows = root as? List<*> ?: return emptyList()
        val trees = mutableListOf<SafTree>()
        for (row in rows) {
            val item = row as? Map<*, *> ?: continue
            val treeId = text(item["treeId"])
            val treeUri = text(item["treeUri"])
            if (treeId.isEmpty() || treeUri.isEmpty()) continue
            trees.add(
                SafTree(
                    treeId = treeId,
                    treeUri = treeUri,
                    displayName = text(item["displayName"]),
                    addedAt = text(item["addedAt"]),
                ),
            )
        }
        return trees
    }

    /**
     * 序列化成 `phone.saf.trees`。字段名与顺序（treeId → treeUri → displayName →
     * addedAt）与今天的 `JSONObject` 逐字相同；中文原样输出、不加 `\u` 转义，
     * 正斜杠写作 `\/`——这三条不是猜的：`docs/evidence/d5-2026-11-18-saf-revoke/`
     * 里存着设备上今天的原文（`content:\/\/com.android…`），字节级对齐见
     * `SafTreeLedgerTest` 的 D5 金样用例。
     */
    fun encode(trees: List<SafTree>): String {
        val builder = StringBuilder()
        builder.append('[')
        for (index in trees.indices) {
            if (index > 0) builder.append(',')
            val tree = trees[index]
            builder.append("{\"treeId\":").append(quote(tree.treeId))
            builder.append(",\"treeUri\":").append(quote(tree.treeUri))
            builder.append(",\"displayName\":").append(quote(tree.displayName))
            builder.append(",\"addedAt\":").append(quote(tree.addedAt))
            builder.append('}')
        }
        builder.append(']')
        return builder.toString()
    }

    /** 同 `treeId` 覆盖（并在表尾追加），不新增第二条——treeId 由 Uri 摘要而来，天然唯一。 */
    fun upsert(trees: List<SafTree>, tree: SafTree): List<SafTree> =
        trees.filterNot { it.treeId == tree.treeId } + tree

    /** 命中则删，未命中返回内容相同的表（调用方照样写回也不会有变化）。 */
    fun remove(trees: List<SafTree>, treeId: String): List<SafTree> =
        trees.filterNot { it.treeId == treeId }

    /**
     * `documents` 这个 root 用的是「最近一次选的那棵树」。
     *
     * 这里比的是 `addedAt` 字符串——它由 `Times.iso` 产出，一律 UTC（`Z` 结尾），
     * 字典序即时间序——与今天的
     * `maxByOrNull { it.addedAt }` 同一口径；并列时取先出现的那条（Kotlin 的既有行为）。
     */
    fun latest(trees: List<SafTree>): SafTree? = trees.maxByOrNull { it.addedAt }

    /**
     * 撤销一棵树：先释放系统侧授权，再从记账里删。
     *
     * @return (新记账, 是否撤掉了)。`false` 表示 treeId 未知——**不调** [releaser]、
     *   记账原样（同一个实例）返回。
     *
     * [releaser] 抛 [SecurityException] 时**吞掉**：系统侧本来就没授权（用户先在系统
     * 设置里撤了，或系统回收了），也就是目标状态已经成立，不能因为系统侧先失效就把
     * 本地脏记录留着。这条是刻意的语义，不是漏 catch。
     */
    fun revoke(
        trees: List<SafTree>,
        treeId: String,
        releaser: SafUriReleaser,
    ): Pair<List<SafTree>, Boolean> {
        val tree = trees.firstOrNull { it.treeId == treeId } ?: return trees to false
        try {
            releaser.release(tree.treeUri)
        } catch (error: SecurityException) {
            // 本来就没授权：目标状态已成立，继续清记账。
        }
        return remove(trees, treeId) to true
    }

    /** 把 JSON 里的字段值转成记账用的字符串：缺失/`null` → 空串，标量取字面量。 */
    private fun text(value: Any?): String = when (value) {
        null -> ""
        is String -> value
        is Number, is Boolean -> value.toString()
        else -> ""
    }

    /** 与 Android `JSONStringer` 同规则：引号、反斜杠、正斜杠、`0x20` 以下与 `0x7F`–`0x9F` 一律转义。 */
    private fun quote(value: String): String {
        val builder = StringBuilder(value.length + 2)
        builder.append('"')
        for (ch in value) {
            when (ch) {
                '"' -> builder.append("\\\"")
                '\\' -> builder.append("\\\\")
                '\t' -> builder.append("\\t")
                '\b' -> builder.append("\\b")
                '\n' -> builder.append("\\n")
                '\r' -> builder.append("\\r")
                '\u000C' -> builder.append("\\f")
                '/' -> builder.append("\\/")
                else -> {
                    if (ch < ' ' || ch in '\u007F'..'\u009F') {
                        builder.append("\\u")
                        val code = ch.code
                        builder.append(HEX[(code shr 12) and 0xF])
                        builder.append(HEX[(code shr 8) and 0xF])
                        builder.append(HEX[(code shr 4) and 0xF])
                        builder.append(HEX[code and 0xF])
                    } else {
                        builder.append(ch)
                    }
                }
            }
        }
        builder.append('"')
        return builder.toString()
    }

    private const val HEX = "0123456789abcdef"

    /**
     * 够用就好的 JSON 读入器：对象/数组/字符串/数字/true/false/null 六种值。
     *
     * 不做容错修复——坏输入一律 [IllegalArgumentException]，由 [parse] 的
     * `runCatching` 转成空表；这是为了不让半截 JSON 被读成「一个字段失真的树」。
     */
    private class JsonReader(private val source: String) {

        private var cursor = 0

        /**
         * 顶层值读完就停，**不检查尾部**。
         *
         * 与今天 `JSONArray(raw)` 的行为对齐：`JSONTokener` 也是读完一个值就收手，
         * 尾部多出垃圾内容不会让它抛。若改成「尾部有内容就报错」，一条带脏尾巴的旧
         * 记录会从「能读出一棵树」变成「整表清空」——那是行为变化，不在本波范围。
         */
        fun readDocument(): Any? = readValue()

        private fun readValue(): Any? {
            skipWhitespace()
            val ch = peek()
            return when {
                ch == '{' -> readObject()
                ch == '[' -> readArray()
                ch == '"' -> readString()
                ch == 't' -> readLiteral("true", true)
                ch == 'f' -> readLiteral("false", false)
                ch == 'n' -> readLiteral("null", null)
                ch == '-' || ch in '0'..'9' -> readNumber()
                else -> throw IllegalArgumentException("非法字符：$ch")
            }
        }

        private fun readObject(): Map<String, Any?> {
            expect('{')
            val result = LinkedHashMap<String, Any?>()
            skipWhitespace()
            if (peekOrNull() == '}') {
                cursor++
                return result
            }
            while (true) {
                skipWhitespace()
                if (peekOrNull() != '"') throw IllegalArgumentException("对象的键必须是字符串")
                val key = readString()
                skipWhitespace()
                expect(':')
                result[key] = readValue()
                skipWhitespace()
                when (peek()) {
                    ',' -> cursor++
                    '}' -> {
                        cursor++
                        return result
                    }
                    else -> throw IllegalArgumentException("对象缺少 , 或 }")
                }
            }
        }

        private fun readArray(): List<Any?> {
            expect('[')
            val result = mutableListOf<Any?>()
            skipWhitespace()
            if (peekOrNull() == ']') {
                cursor++
                return result
            }
            while (true) {
                result.add(readValue())
                skipWhitespace()
                when (peek()) {
                    ',' -> cursor++
                    ']' -> {
                        cursor++
                        return result
                    }
                    else -> throw IllegalArgumentException("数组缺少 , 或 ]")
                }
            }
        }

        private fun readString(): String {
            expect('"')
            val builder = StringBuilder()
            while (true) {
                if (cursor >= source.length) throw IllegalArgumentException("字符串没有闭合")
                val ch = source[cursor++]
                when (ch) {
                    '"' -> return builder.toString()
                    '\\' -> {
                        if (cursor >= source.length) throw IllegalArgumentException("转义符没有内容")
                        when (val escaped = source[cursor++]) {
                            '"' -> builder.append('"')
                            '\\' -> builder.append('\\')
                            '/' -> builder.append('/')
                            'b' -> builder.append('\b')
                            'f' -> builder.append('\u000C')
                            'n' -> builder.append('\n')
                            'r' -> builder.append('\r')
                            't' -> builder.append('\t')
                            'u' -> builder.append(readUnicode())
                            else -> throw IllegalArgumentException("未知转义：$escaped")
                        }
                    }
                    else -> builder.append(ch)
                }
            }
        }

        private fun readUnicode(): Char {
            if (cursor + 4 > source.length) throw IllegalArgumentException("\\u 后面不足四位")
            var code = 0
            for (offset in 0 until 4) {
                val digit = Character.digit(source[cursor + offset], 16)
                if (digit < 0) throw IllegalArgumentException("\\u 后面不是十六进制")
                code = code * 16 + digit
            }
            cursor += 4
            return code.toChar()
        }

        private fun readNumber(): String {
            val start = cursor
            while (cursor < source.length && (source[cursor] == '-' || source[cursor] == '+' ||
                    source[cursor] == '.' || source[cursor] == 'e' || source[cursor] == 'E' ||
                    source[cursor] in '0'..'9')
            ) {
                cursor++
            }
            return source.substring(start, cursor)
        }

        private fun readLiteral(word: String, value: Any?): Any? {
            if (!source.startsWith(word, cursor)) throw IllegalArgumentException("非法字面量")
            cursor += word.length
            return value
        }

        private fun expect(ch: Char) {
            if (peek() != ch) throw IllegalArgumentException("期望 $ch")
            cursor++
        }

        private fun peek(): Char = peekOrNull() ?: throw IllegalArgumentException("JSON 意外结束")

        private fun peekOrNull(): Char? = if (cursor < source.length) source[cursor] else null

        private fun skipWhitespace() {
            while (cursor < source.length && source[cursor].isWhitespace()) cursor++
        }
    }
}

/**
 * 释放一棵树的系统持久授权。
 *
 * 抽出接口只为可注入：[SafStore.forgetTree] 的三条语义里有两条只在「系统侧抛
 * SecurityException」时才有区别，而在 JVM 单测里造不出真 `ContentResolver`。
 */
fun interface SafUriReleaser {
    fun release(treeUri: String)
}

/**
 * 一棵已授权的树（契约 06 §6.3.6）。
 *
 * treeId 是 `treeUri` 里 tree document id 的 SHA-256 截断摘要，不是自增序号：序号
 * 在删除后会被重用，而 fileId 里嵌着 treeId，重用的序号会让旧 fileId 指向新的树。
 */
data class SafTree(
    val treeId: String,
    val treeUri: String,
    val displayName: String,
    val addedAt: String,
)
