package com.dshpartner.dshpartner.present

import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

/** The store pack's two natural profiles: no reflection of the eyes, star or lettering. */
internal object GeminiPeekFrame {
    const val REVISION = "76b217dec73163c864b3469624db6c419949bf0a54f80a4508b080636abb64f7"
    private const val SOURCE = "extra/act_dance_catgirl.webp"
    private const val SOURCE_SIZE = 1_878_654L

    fun matches(snapshot: PresentSnapshot?): Boolean =
        snapshot?.packId == "gemini" && snapshot.packRevision == REVISION

    // Offsets are a seek index into the *reviewed* 1.1.0 file, not a frame-size estimate.
    // SHA-256 covers the entire ANMF chunk, including flags, bounds, ALPH and VP8.
    private data class Frame(val offset: Long, val size: Int, val sha256: String)
    private val left = Frame(1_121_784, 13_370,  // zero-based frame 70, looking right
        "6a26880a4b00bb21d928730fde661ccb486608f5e87b8daacb9a6b3722ea573f")
    private val right = Frame(1_225_790, 12_548, // frame 79, looking left
        "55353dc4891fb709052f207833c1613af54791f59e40fa1f0bdb07b3c70491c2")

    /** Read just one independent frame. No decoder for the loop and no network access. */
    fun read(packRoot: File, snapshot: PresentSnapshot?, side: Dock.Side): ByteArray? {
        if (!matches(snapshot)) return null
        val frame = if (side == Dock.Side.LEFT) left else right
        val data = ByteArray(frame.size)
        try {
            RandomAccessFile(File(packRoot, SOURCE), "r").use { file ->
                if (file.length() != SOURCE_SIZE || frame.offset !in 0..(file.length() - data.size)) return null
                file.seek(frame.offset)
                file.readFully(data)
            }
        } catch (_: IOException) {
            return null
        } catch (_: SecurityException) {
            return null
        }
        val hash = MessageDigest.getInstance("SHA-256").digest(data)
        if (hash.joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') } != frame.sha256) return null
        // These two exact ANMF chunks replace (do not blend with) the prior frame.
        // Reuse their compressed pixels verbatim in a single-frame alpha WebP.
        val input = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
        if (input.int != 0x464d4e41 || input.int != data.size - 8 || data[23].toInt() and 2 == 0) return null
        val output = ByteBuffer.allocate(30 + data.size - 24).order(ByteOrder.LITTLE_ENDIAN)
        output.putInt(0x46464952).putInt(output.capacity() - 8).putInt(0x50424557) // RIFF ... WEBP
        output.putInt(0x58385056).putInt(10).putInt(0x10) // VP8X, alpha, no animation
        output.put(data, 14, 6) // two 24-bit size-minus-one fields
        output.put(data, 24, data.size - 24)
        return output.array()
    }
}
