package com.dshpartner.dshpartner.phone

import android.content.ContentResolver
import android.content.Context
import android.os.Build
import android.os.Bundle
import android.provider.Telephony

/**
 * 短信载体（契约 06 §6.3.2 的载体表：SmsReader / Telephony.Sms ContentResolver / READ_SMS）。
 *
 * ## 只读
 *
 * 这里没有任何 update / delete / insert。不是「还没写」，是这一族的设计边界：
 * 发短信是以用户身份对外说话，属于 handoff；标已读与删除改的是用户自己的收件箱
 * 状态，而 Worker 的职责是读取并理解。把写能力留在这里，等于给模型一条
 * 「悄悄替用户回一条短信」的路。
 *
 * ## messageId 与 threadId 的前缀
 *
 * 契约 A1：所有 ID 带前缀，前缀不合法即 bad_argument。前缀不只是命名习惯——
 * 它让「把 fileId 传进 sms_read_thread」在解析层就失败，而不是变成一次
 * 语义错误的全表扫描。
 *
 * ## flags 是启发式，不是事实
 *
 * hasCode / hasOrder / hasAppointment 由正文关键词判定（[SmsFlags]），目的是让
 * 模型不必把每条短信读一遍才知道哪条像验证码。它**会错**，所以只做提示，
 * 不参与任何过滤或自动动作。
 */
class SmsReader(private val context: Context) {

    fun list(limit: Int, cursor: String?, since: String?): Map<String, Any?> {
        requirePermission()
        val after = cursor?.takeIf { it.isNotEmpty() }?.let { SmsIds.parseMessageId(it) }
        val sinceMs = Times.parseIso(since)?.toEpochMilli()

        val selection = StringBuilder()
        val args = mutableListOf<String>()
        if (after != null) {
            selection.append("${Telephony.Sms._ID} < ?")
            args.add(after.toString())
        }
        if (sinceMs != null) {
            if (selection.isNotEmpty()) selection.append(" AND ")
            selection.append("${Telephony.Sms.DATE} >= ?")
            args.add(sinceMs.toString())
        }

        val rows = query(
            selection = selection.toString().takeIf { it.isNotEmpty() },
            args = args.takeIf { it.isNotEmpty() }?.toTypedArray(),
            order = "${Telephony.Sms.DATE} DESC",
            limit = limit,
        )
        return page(rows, limit)
    }

    fun search(
        query: String,
        sender: String?,
        since: String?,
        until: String?,
        limit: Int,
    ): Map<String, Any?> {
        requirePermission()
        val selection = StringBuilder("${Telephony.Sms.BODY} LIKE ?")
        val args = mutableListOf("%$query%")
        if (!sender.isNullOrEmpty()) {
            selection.append(" AND ${Telephony.Sms.ADDRESS} LIKE ?")
            args.add("%$sender%")
        }
        val sinceMs = Times.parseIso(since)?.toEpochMilli()
        if (sinceMs != null) {
            selection.append(" AND ${Telephony.Sms.DATE} >= ?")
            args.add(sinceMs.toString())
        }
        val untilMs = Times.parseIso(until)?.toEpochMilli()
        if (untilMs != null) {
            selection.append(" AND ${Telephony.Sms.DATE} <= ?")
            args.add(untilMs.toString())
        }
        val rows = query(
            selection = selection.toString(),
            args = args.toTypedArray(),
            order = "${Telephony.Sms.DATE} DESC",
            limit = limit,
        )
        return page(rows, limit)
    }

    /**
     * 读一整串会话。
     *
     * 正序（早→晚）：会话的意义是「他们后来说了什么」，倒序会让模型把因果读反。
     * 上限 [maxMessages] 条取**最近的**若干条，再正序输出——先截断再正序，
     * 而不是先正序再截断，否则拿到的是很久以前的开头。
     */
    fun readThread(threadId: String, maxMessages: Int): Map<String, Any?> {
        requirePermission()
        val thread = SmsIds.parseThreadId(threadId)
        val rows = query(
            selection = "${Telephony.Sms.THREAD_ID} = ?",
            args = arrayOf(thread.toString()),
            order = "${Telephony.Sms.DATE} DESC",
            limit = maxMessages,
        )
        val ordered = rows.reversed()
        return mapOf(
            "threadId" to threadId,
            "messages" to ordered,
            "truncated" to (rows.size >= maxMessages),
        )
    }

    private fun query(
        selection: String?,
        args: Array<String>?,
        order: String,
        limit: Int,
    ): List<Map<String, Any?>> {
        val projection = arrayOf(
            Telephony.Sms._ID,
            Telephony.Sms.THREAD_ID,
            Telephony.Sms.ADDRESS,
            Telephony.Sms.BODY,
            Telephony.Sms.DATE,
        )
        val result = mutableListOf<Map<String, Any?>>()
        val safeLimit = limit.coerceAtLeast(1)
        try {
            val cursor = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val queryArgs = Bundle().apply {
                    if (!selection.isNullOrEmpty()) {
                        putString(ContentResolver.QUERY_ARG_SQL_SELECTION, selection)
                    }
                    if (args != null) {
                        putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, args)
                    }
                    putString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER, order)
                    putInt(ContentResolver.QUERY_ARG_LIMIT, safeLimit)
                }
                context.contentResolver.query(Telephony.Sms.CONTENT_URI, projection, queryArgs, null)
            } else {
                context.contentResolver.query(
                    Telephony.Sms.CONTENT_URI,
                    projection,
                    selection,
                    args,
                    "$order LIMIT $safeLimit",
                )
            }
            cursor?.use { c ->
                val idIndex = c.getColumnIndexOrThrow(Telephony.Sms._ID)
                val threadIndex = c.getColumnIndexOrThrow(Telephony.Sms.THREAD_ID)
                val addressIndex = c.getColumnIndexOrThrow(Telephony.Sms.ADDRESS)
                val bodyIndex = c.getColumnIndexOrThrow(Telephony.Sms.BODY)
                val dateIndex = c.getColumnIndexOrThrow(Telephony.Sms.DATE)
                while (c.moveToNext() && result.size < safeLimit) {
                    val id = c.getLong(idIndex)
                    val body = c.getString(bodyIndex) ?: ""
                    val date = c.getLong(dateIndex)
                    result.add(
                        mapOf(
                            "messageId" to SmsIds.messageId(id),
                            "threadId" to SmsIds.threadId(c.getLong(threadIndex)),
                            "sender" to (c.getString(addressIndex) ?: ""),
                            "body" to body,
                            "receivedAt" to Times.isoFromMillis(date),
                            "flags" to SmsFlags.of(body),
                        ),
                    )
                }
            }
        } catch (error: SecurityException) {
            // 权限在运行期被撤销：契约 §6.3.1 的传播表要求立刻如实上报。
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.SMS,
                PhoneCapability.hint(PhoneCapability.SMS),
            )
        }
        return result
    }

    private fun page(rows: List<Map<String, Any?>>, limit: Int): Map<String, Any?> {
        val hasMore = rows.size >= limit
        return mapOf(
            "messages" to rows,
            "nextCursor" to if (hasMore && rows.isNotEmpty()) rows.last()["messageId"] else null,
        )
    }

    private fun requirePermission() {
        if (!PhoneCapability.hasPermission(context, android.Manifest.permission.READ_SMS)) {
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.SMS,
                PhoneCapability.hint(PhoneCapability.SMS),
            )
        }
    }
}

/** 短信 ID 的前缀与解析。 */
object SmsIds {
    private const val MESSAGE_PREFIX = "sms_"
    private const val THREAD_PREFIX = "thr_"

    fun messageId(rowId: Long): String = MESSAGE_PREFIX + rowId

    fun threadId(rowId: Long): String = THREAD_PREFIX + rowId

    fun parseMessageId(value: String): Long {
        if (!value.startsWith(MESSAGE_PREFIX)) {
            throw PhoneFailure.badArgument("messageId 必须以前缀 $MESSAGE_PREFIX 开头")
        }
        return value.removePrefix(MESSAGE_PREFIX).toLongOrNull()
            ?: throw PhoneFailure.badArgument("messageId 里的行号不是数字")
    }

    fun parseThreadId(value: String): Long {
        if (!value.startsWith(THREAD_PREFIX)) {
            throw PhoneFailure.badArgument("threadId 必须以前缀 $THREAD_PREFIX 开头")
        }
        return value.removePrefix(THREAD_PREFIX).toLongOrNull()
            ?: throw PhoneFailure.badArgument("threadId 里的行号不是数字")
    }
}

/** 正文里的三类线索（契约 §6.3.2 的 flags）。 */
object SmsFlags {
    private val codeHints = listOf("验证码", "校验码", "动态码", "verification code", "otp", "code is", "code:")
    private val orderHints = listOf("订单", "快递", "物流", "已发货", "签收", "order", "shipped", "delivery")
    private val appointmentHints = listOf("预约", "挂号", "会议", "面试", "日程", "appointment", "meeting", "schedule")

    /** 验证码数字位数的下界。少于 4 位多是年份、楼层、验证码序号这类噪声。 */
    private const val MIN_CODE_DIGITS = 4

    /** 验证码数字位数的上界。超过 8 位几乎一定是订单号、流水号、手机号，不是验证码。 */
    private const val MAX_CODE_DIGITS = 8

    /**
     * 一条短信的线索判定。
     *
     * ## hasCode 为什么是「与」不是「或」
     *
     * 改动前是 `关键词命中 || 有 4 位以上数字`，两侧各自都能单独成立，于是
     * 「订单 12345678 已发货」这种纯物流短信会被判成验证码——只要正文里出现一串
     * 数字就够了。这会让验证码提取把快递单号当验证码塞进剪贴板。
     *
     * 现在要求两侧同时成立：正文或线程标题里**有验证码语义词**，且正文里有
     * 4–8 位的连续数字。位数上界同样是必需的：`验证码 123456789` 里的 9 位数是
     * 业务流水号，不是可填的验证码。
     *
     * ## threadTitle 为什么是可选的
     *
     * 银行与运营商的验证码常写成「正文只有 6 位数字，语义词在发送方签名或会话标题里」
     * （如标题「【某银行】验证码」+ 正文「123456」）。只读正文会漏掉这一整类。
     *
     * 但当前 [SmsReader.query] 的投影只有 _ID/THREAD_ID/ADDRESS/BODY/DATE，拿不到
     * 会话标题，所以列表与搜索路径传 null，行为与改动前一致；只有能拿到标题的调用方
     * 才传值。取不到标题就不传，不猜。
     */
    fun of(body: String, threadTitle: String? = null): Map<String, Any?> {
        val lowered = body.lowercase()
        val loweredTitle = threadTitle?.lowercase()
        val hasCodeWord = codeHints.any { lowered.contains(it) } ||
            (loweredTitle != null && codeHints.any { loweredTitle.contains(it) })
        return mapOf(
            "hasCode" to (hasCodeWord && containsDigitRun(body)),
            "hasOrder" to orderHints.any { lowered.contains(it) },
            "hasAppointment" to appointmentHints.any { lowered.contains(it) },
        )
    }

    /**
     * 是否存在 4–8 位的连续数字。
     *
     * 上界与下界都要判：短于 4 位是噪声，长于 8 位是订单号 / 流水号。判定在数字串
     * 结束时做，所以「123456789 和 1234」这种同一段文本里的长串不会被短串掩盖。
     */
    private fun containsDigitRun(text: String): Boolean {
        var run = 0
        for (ch in text) {
            if (ch.isDigit()) {
                run++
            } else {
                if (run in MIN_CODE_DIGITS..MAX_CODE_DIGITS) return true
                run = 0
            }
        }
        return run in MIN_CODE_DIGITS..MAX_CODE_DIGITS
    }
}
