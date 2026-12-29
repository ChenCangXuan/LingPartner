package com.dshpartner.dshpartner.phone

import java.time.Instant
import java.time.LocalDate
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

/**
 * 时间解析与格式化的唯一出口（契约 06 参数通则 A6：时间一律 ISO 8601 带偏移）。
 *
 * ## 为什么不用 SimpleDateFormat
 *
 * 它默认跟随时区与 Locale，同一个字符串在不同设备上解析出不同的瞬间；而且它
 * 对「带偏移 / 不带偏移 / 只有日期」三种形态的处理要靠模式串穷举。java.time
 * 的 OffsetDateTime 一次就能覆盖前两种，LocalDate 覆盖第三种，minSdk 26 起
 * 原生可用。
 *
 * ## 不带偏移的输入按 UTC 解释
 *
 * 这是**约定**而不是猜测：Worker 的输入来自模型，模型写 "2026-11-12T08:00:00"
 * 时想表达的通常是「那一刻」，而设备时区随用户旅行会变。按 UTC 解释至少是
 * 稳定的；按设备时区解释会让同一个任务在不同时间重跑得到不同结果。
 */
object Times {

    private val isoFormatter: DateTimeFormatter = DateTimeFormatter.ISO_OFFSET_DATE_TIME

    /** 解析 ISO 8601；不带偏移按 UTC；解析不出来返回 null（调用方决定是拒绝还是忽略）。 */
    fun parseIso(value: String?): Instant? {
        if (value.isNullOrEmpty()) return null
        val text = value.trim()
        runCatching { return OffsetDateTime.parse(text, isoFormatter).toInstant() }
        runCatching { return Instant.parse(text) }
        runCatching { return LocalDate.parse(text).atStartOfDay(ZoneOffset.UTC).toInstant() }
        runCatching { return LocalDate.parse(text).atStartOfDay(ZoneId.systemDefault()).toInstant() }
        return null
    }

    /** 必须解析成功（必填参数的场景）。 */
    fun requireIso(value: String?, field: String): Instant =
        parseIso(value) ?: throw PhoneFailure.badArgument("$field 不是合法的 ISO 8601 时间")

    fun isoFromMillis(millis: Long): String = Instant.ofEpochMilli(millis).toString()

    fun iso(instant: Instant): String = instant.toString()

    /** 设备时区的当天零点（App 行为统计按天聚合时用）。 */
    fun startOfLocalDay(instant: Instant, zone: ZoneId = ZoneId.systemDefault()): Instant =
        instant.atZone(zone).toLocalDate().atStartOfDay(zone).toInstant()
}
