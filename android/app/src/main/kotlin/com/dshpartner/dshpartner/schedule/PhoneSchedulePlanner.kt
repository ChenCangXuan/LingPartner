package com.dshpartner.dshpartner.schedule

import java.time.Instant
import java.time.LocalTime
import java.time.ZoneId
import java.time.ZonedDateTime

internal object PhoneSchedulePlanner {
    /**
     * 以当地日期、星期、钟点和时区计算严格晚于 [afterEpochMillis] 的第一次触发。
     *
     * 星期使用周一为 1、周日为 7。夏令时缺失的本地钟点由 java.time 顺延到当天
     * 实际可表示的钟点；重复钟点只取第一次，避免同一当地时刻重复提醒。
     */
    fun nextAfter(
        minuteOfDay: Int,
        weekdays: List<Int>,
        afterEpochMillis: Long,
        zoneId: ZoneId,
    ): Long? {
        if (!PhoneScheduleValidation.validMinuteOfDay(minuteOfDay)) return null
        val allowed = weekdays.toSet()
        if (allowed.isEmpty() || allowed.any { it !in 1..7 }) return null

        val localNow = Instant.ofEpochMilli(afterEpochMillis).atZone(zoneId)
        val localTime = LocalTime.of(minuteOfDay / 60, minuteOfDay % 60)
        for (dayOffset in 0L..8L) {
            val date = localNow.toLocalDate().plusDays(dayOffset)
            if (date.dayOfWeek.value !in allowed) continue
            val candidate = ZonedDateTime.of(date, localTime, zoneId).toInstant().toEpochMilli()
            if (candidate > afterEpochMillis) return candidate
        }
        return null
    }
}
