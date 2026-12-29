package com.dshpartner.dshpartner.schedule

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.util.Base64
import java.util.zip.CRC32

internal object PhoneScheduleCodec {
    private const val MAGIC = 0x50485331
    private const val SCHEMA_VERSION = 1
    private const val ENVELOPE_HEADER_BYTES = 16
    private const val MAX_PAYLOAD_BYTES = 2_000_000
    private const val MAX_RECORDS = 4_096
    private const val MAX_ID_BYTES = 256
    private const val MAX_TEXT_BYTES = 1_024
    private const val MAX_OUTCOME_BYTES = 64
    private const val MAX_TOKEN_BYTES = 256

    fun encode(state: PhoneScheduleStoreState): String {
        val payloadBytes = ByteArrayOutputStream().use { buffer ->
            DataOutputStream(buffer).use { output ->
                output.writeLong(state.nextSequence)
                output.writeInt(state.schedules.size)
                for (schedule in state.schedules) {
                    output.writeText(schedule.id, MAX_ID_BYTES)
                    output.writeInt(schedule.revision)
                    output.writeText(schedule.title, MAX_TEXT_BYTES)
                    output.writeText(schedule.message, MAX_TEXT_BYTES)
                    output.writeInt(schedule.minuteOfDay)
                    output.writeInt(schedule.weekdays.size)
                    for (weekday in schedule.weekdays) output.writeInt(weekday)
                    output.writeBoolean(schedule.enabled)
                    output.writeNullableLong(schedule.nextMillis)
                    output.writeNullableText(schedule.lastOutcome, MAX_OUTCOME_BYTES)
                }
                val pending = state.pendingAlarm
                output.writeBoolean(pending != null)
                if (pending != null) {
                    output.writeText(pending.scheduleId, MAX_ID_BYTES)
                    output.writeInt(pending.revision)
                    output.writeLong(pending.triggerAtMillis)
                    output.writeText(pending.token, MAX_TOKEN_BYTES)
                }
            }
            buffer.toByteArray()
        }

        val crc = CRC32().apply { update(payloadBytes) }.value.toInt()
        val envelopeBytes = ByteArrayOutputStream().use { buffer ->
            DataOutputStream(buffer).use { output ->
                output.writeInt(MAGIC)
                output.writeInt(SCHEMA_VERSION)
                output.writeInt(payloadBytes.size)
                output.writeInt(crc)
                output.write(payloadBytes)
            }
            buffer.toByteArray()
        }
        return Base64.getUrlEncoder().withoutPadding().encodeToString(envelopeBytes)
    }

    fun decode(encoded: String): PhoneScheduleStoreState? {
        if (encoded.isEmpty() || encoded.length > MAX_PAYLOAD_BYTES * 2) return null
        return try {
            val raw = Base64.getUrlDecoder().decode(encoded)
            if (raw.size < ENVELOPE_HEADER_BYTES) return null
            DataInputStream(ByteArrayInputStream(raw)).use { input ->
                if (input.readInt() != MAGIC) return null
                if (input.readInt() != SCHEMA_VERSION) return null
                val payloadLength = input.readInt()
                val expectedCrc = input.readInt()
                if (payloadLength !in 0..MAX_PAYLOAD_BYTES) return null
                if (payloadLength != input.available()) return null
                val payload = ByteArray(payloadLength)
                input.readFully(payload)
                val actualCrc = CRC32().apply { update(payload) }.value.toInt()
                if (actualCrc != expectedCrc) return null
                decodePayload(payload)
            }
        } catch (_: IOException) {
            null
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    private fun decodePayload(payload: ByteArray): PhoneScheduleStoreState? {
        DataInputStream(ByteArrayInputStream(payload)).use { input ->
            val nextSequence = input.readLong()
            if (nextSequence < 1L) return null
            val count = input.readInt()
            if (count !in 0..MAX_RECORDS) return null
            val schedules = ArrayList<StoredSchedule>(count)
            val ids = HashSet<String>(count)
            repeat(count) {
                val id = input.readText(MAX_ID_BYTES)
                val revision = input.readInt()
                val title = input.readText(MAX_TEXT_BYTES)
                val message = input.readText(MAX_TEXT_BYTES)
                val minuteOfDay = input.readInt()
                val weekdayCount = input.readInt()
                if (weekdayCount !in 1..7) return null
                val weekdays = ArrayList<Int>(weekdayCount)
                repeat(weekdayCount) { weekdays.add(input.readInt()) }
                val enabled = input.readBoolean()
                val nextMillis = input.readNullableLong()
                val lastOutcome = input.readNullableText(MAX_OUTCOME_BYTES)

                val schedule = StoredSchedule(
                    id = id,
                    revision = revision,
                    title = title,
                    message = message,
                    minuteOfDay = minuteOfDay,
                    weekdays = weekdays,
                    enabled = enabled,
                    nextMillis = nextMillis,
                    lastOutcome = lastOutcome,
                )
                if (!validSchedule(schedule) || !ids.add(id)) return null
                schedules.add(schedule)
            }

            val hasPending = input.readBoolean()
            val pending = if (hasPending) {
                PendingAlarm(
                    scheduleId = input.readText(MAX_ID_BYTES),
                    revision = input.readInt(),
                    triggerAtMillis = input.readLong(),
                    token = input.readText(MAX_TOKEN_BYTES),
                )
            } else {
                null
            }
            if (input.read() != -1) return null
            if (pending != null &&
                (pending.scheduleId.isBlank() ||
                    pending.revision < 1 ||
                    pending.triggerAtMillis <= 0L ||
                    pending.token.isBlank())
            ) {
                return null
            }
            return PhoneScheduleStoreState(
                schedules = schedules,
                pendingAlarm = pending,
                nextSequence = nextSequence,
            )
        }
    }

    private fun validSchedule(schedule: StoredSchedule): Boolean =
        schedule.id.isNotBlank() &&
            schedule.revision >= 1 &&
            PhoneScheduleValidation.validTitle(schedule.title) &&
            PhoneScheduleValidation.validMessage(schedule.message) &&
            PhoneScheduleValidation.validMinuteOfDay(schedule.minuteOfDay) &&
            PhoneScheduleValidation.validWeekdays(schedule.weekdays) &&
            (schedule.nextMillis == null || schedule.nextMillis > 0L) &&
            (schedule.lastOutcome == null || schedule.lastOutcome in PhoneScheduleOutcome.all)

    private fun DataOutputStream.writeText(value: String, maxBytes: Int) {
        val bytes = value.toByteArray(Charsets.UTF_8)
        require(bytes.size <= maxBytes) { "text too large" }
        writeInt(bytes.size)
        write(bytes)
    }

    private fun DataInputStream.readText(maxBytes: Int): String {
        val length = readInt()
        if (length !in 0..maxBytes) throw IOException("invalid text length")
        val bytes = ByteArray(length)
        readFully(bytes)
        return String(bytes, Charsets.UTF_8)
    }

    private fun DataOutputStream.writeNullableLong(value: Long?) {
        writeBoolean(value != null)
        if (value != null) writeLong(value)
    }

    private fun DataInputStream.readNullableLong(): Long? =
        if (readBoolean()) readLong() else null

    private fun DataOutputStream.writeNullableText(value: String?, maxBytes: Int) {
        writeBoolean(value != null)
        if (value != null) writeText(value, maxBytes)
    }

    private fun DataInputStream.readNullableText(maxBytes: Int): String? =
        if (readBoolean()) readText(maxBytes) else null
}
