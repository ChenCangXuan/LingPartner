package com.dshpartner.dshpartner.present

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

/**
 * Only the reviewed Gemini executing slot. The caller must check the active pack and
 * slot first. Unknown revisions stay untouched; null means "play the original".
 * No pixel decoding, disk copies, shared cache or changes to the installed pack.
 */
internal object GeminiLaptopLoop {
    private const val SOURCE_SIZE = 1_940_682
    private const val SOURCE_SHA256 =
        "4c92bd9731b7bf8269cb1a4e4b59873c163ccb8d0987a58ae3c44952ca529958"
    private const val HEADER_SIZE = 44 // RIFF/WEBP, VP8X and ANIM
    private const val FIRST = 45
    private const val LAST = 78

    fun select(bytes: ByteArray): ByteArray? {
        if (bytes.size != SOURCE_SIZE) return null
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        if (digest.joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') } != SOURCE_SHA256) {
            return null
        }
        // This exact source has a 360 x 360 alpha canvas, infinite loop, 120 ANMFs.
        val input = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        fun u24(at: Int) = input.getInt(at) and 0xffffff
        if (input.getInt(4) != bytes.size - 8 || u24(24) != 359 || u24(27) != 359) return null
        var cursor = HEADER_SIZE
        var start = 0
        var end = 0
        var time = 0
        for (frame in 0 until 120) {
            if (cursor > bytes.size - 24 || input.getInt(cursor) != 0x464d4e41) return null // ANMF
            val size = input.getInt(cursor + 4)
            if (size !in 24..(bytes.size - cursor - 8)) return null
            val next = cursor + 8 + size + (size and 1)
            if (next > bytes.size) return null
            if (frame == FIRST) {
                if (time != 3750) return null
                start = cursor
            }
            val duration = u24(cursor + 20)
            if (duration !in 83..84) return null
            time += duration
            // Keep whole, non-blending frame chunks, preserving offsets, alpha and disposal.
            if (frame in FIRST..LAST && bytes[cursor + 23].toInt() !in 2..3) return null
            if (frame == LAST) {
                if (time != 6583) return null
                end = next
            }
            cursor = next
        }
        if (cursor != bytes.size || time != 9999 || start < HEADER_SIZE || end <= start) return null
        val loop = ByteArray(HEADER_SIZE + end - start)
        bytes.copyInto(loop, 0, 0, HEADER_SIZE)
        bytes.copyInto(loop, HEADER_SIZE, start, end)
        ByteBuffer.wrap(loop).order(ByteOrder.LITTLE_ENDIAN).putInt(4, loop.size - 8)
        return loop
    }
}
