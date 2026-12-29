package com.dshpartner.dshpartner.present

import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/** 元数据与正文分开传输。只展示既有日程，绝不从正文或按钮中猜测时间、生成动作。 */
internal data class SpeakCardSchedule(
    val title: String,
    val time: String = "",
    val date: String = "",
    val compactBody: String? = null,
) {
    companion object {
        private val hhmm = DateTimeFormatter.ofPattern("HH:mm", Locale.ROOT)
        private val legacyTime = Regex("""^([01]\d:[0-5]\d|2[0-3]:[0-5]\d|全天)\s+(.+)$""")

        fun clock(): String = LocalTime.now().format(hhmm)

        /** 应用内/锁屏旧协议已经过隐私过滤，不反查日程表。 */
        fun legacy(value: String?): SpeakCardSchedule? {
            val text = value?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            val match = legacyTime.matchEntire(text) ?: return SpeakCardSchedule(text)
            return SpeakCardSchedule(title = match.groupValues[2], time = match.groupValues[1])
        }

        fun fromMap(
            raw: Map<*, *>?,
            zone: ZoneId = ZoneId.systemDefault(),
            today: LocalDate = LocalDate.now(zone),
        ): SpeakCardSchedule? {
            val fields = raw ?: return null
            val title = (fields["title"] as? String)?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            val millis = (fields["startMs"] as? Number)?.toLong() ?: return null
            val start = Instant.ofEpochMilli(millis).atZone(zone)
            val date = start.toLocalDate()
            val prefix = when {
                date == today -> "今天 · "
                date == today.plusDays(1) -> "明天 · "
                date.year != today.year -> date.year.toString() + "年"
                else -> ""
            }
            return SpeakCardSchedule(
                title = title,
                compactBody = (fields["compactBody"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
                time = if (fields["allDay"] == true) "全天" else start.format(hhmm),
                date = prefix + date.monthValue + "月" + date.dayOfMonth + "日",
            )
        }
    }
}
