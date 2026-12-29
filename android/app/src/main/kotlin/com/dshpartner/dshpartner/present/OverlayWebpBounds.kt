package com.dshpartner.dshpartner.present

import java.nio.ByteBuffer
import java.nio.ByteOrder

/** Common transparent margins of all animation frames, independent of decode size. */
internal data class RailPadding(val left: Float, val right: Float) {
    companion object {
        // The 1.1.0 six original still canvases are 360px with horizontal ink in [86,274).
        val geminiStill = RailPadding(86f / 360f, 86f / 360f)

        /** Walk only the headers in the player's byte cache, never decode or sample a moving frame. */
        fun fromWebP(bytes: ByteArray): RailPadding? {
            if (bytes.size < 30) return null
            val b = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            if (b.int != 0x46464952 || b.int != bytes.size - 8 || b.int != 0x50424557 ||
                b.int != 0x58385056 || b.int != 10 || b.int and 2 == 0
            ) return null // RIFF WEBP VP8X, animated
            fun u24(i: Int) = (b.getShort(i).toInt() and 0xffff) or ((bytes[i + 2].toInt() and 255) shl 16)
            val width = u24(24) + 1
            val height = u24(27) + 1
            var left = width
            var right = width
            var cursor = 30
            var chunks = 0
            while (cursor < bytes.size) {
                if (++chunks > 4096 || bytes.size - cursor < 8) return null
                val length = b.getInt(cursor + 4)
                if (length !in 0..(bytes.size - cursor - 8)) return null
                if (b.getInt(cursor) == 0x464d4e41) { // ANMF
                    if (length < 24) return null
                    val x = u24(cursor + 8) * 2
                    val end = x + u24(cursor + 14) + 1
                    if (end > width || u24(cursor + 11) * 2 + u24(cursor + 17) + 1 > height) return null
                    left = minOf(left, x)
                    right = minOf(right, width - end)
                }
                cursor += 8 + length + (length and 1)
            }
            if (cursor != bytes.size || left == width) return null
            return RailPadding(left.toFloat() / width, right.toFloat() / width)
        }
    }
}
