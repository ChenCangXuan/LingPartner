package com.dshpartner.dshpartner.tts

/**
 * 语音朗读原生层的纯逻辑集合（不依赖 android.*，JVM 单测可直接覆盖）。
 *
 * 事件码与错误码是 Dart 侧冻结的协议值：改一个字母就是改协议，而且失败形态是
 * 「Dart 侧静默收不到」，不会报错。所以常量集中在这里，由单测逐条钉住字面量。
 *
 * 平台常量说明（AudioDeviceInfo）：本文件不 import android.*，耳机类型 id 用
 * 平台公布的常量值字面量表示，单测同时钉住这些数字，避免「看着像常量、
 * 其实是笔误」的静默错判。
 */
object TtsAudioSupport {

    /** 通道回传事件用的方法名（原生 -> Dart 只走这一个方法）。 */
    const val EVENT_METHOD = "event"

    /** 一段朗读自然播完（speakPcm 的 last=true 或系统 TTS 的 onDone）。 */
    const val EVENT_SPEAK_FINISHED = "tts.speak.finished"

    /** 朗读失败（音频焦点丢失、合成失败、系统 TTS 出错等）。 */
    const val EVENT_SPEAK_ERROR = "tts.speak.error"

    /** 离线引擎不可用（native 库装不上，典型是 x86_64 变体没有 sherpa .so）。 */
    const val EVENT_OFFLINE_UNAVAILABLE = "tts.engine.offlineUnavailable"

    /** 离线语音包初始化失败。 */
    const val EVENT_PACK_LOAD_FAILED = "tts.pack.loadFailed"

    // ---- 稳定错误码（PlatformException.errorCode 与事件 detail 共用） ----

    /** 音频焦点被别的应用拿走。 */
    const val ERROR_AUDIO_FOCUS_LOST = "audioFocusLost"

    /** 引擎不可用（native 库缺失 / 离线引擎未加载）。 */
    const val ERROR_ENGINE_UNAVAILABLE = "engineUnavailable"

    /** 语音包文件缺失（model / tokens 找不到）。 */
    const val ERROR_PACK_MISSING = "packMissing"

    /** 语音包初始化失败（native 拒绝这份配置）。 */
    const val ERROR_PACK_LOAD = "packLoad"

    /** 离线合成失败。 */
    const val ERROR_SYNTHESIS = "synthesis"

    /** 音频输出通道不可用（AudioTrack 建不起来或写入失败）。 */
    const val ERROR_AUDIO_OUTPUT = "audioOutput"

    /** 系统 TTS 初始化或朗读失败。 */
    const val ERROR_SYSTEM_TTS = "systemTts"

    /** 入参非法（引擎名、pcm 为空、引擎与调用不匹配等）。 */
    const val ERROR_INVALID_ARGUMENT = "invalidArgument"

    /** 离线引擎 native 库缺失的短原因码（不放路径、不放堆栈）。 */
    const val OFFLINE_REASON_NATIVE_MISSING = "sherpaNativeMissing"

    /** 允许的引擎名（Dart 侧冻结）。 */
    val SUPPORTED_ENGINES: Set<String> = setOf("cloud", "offline", "system")

    const val DEFAULT_SAMPLE_RATE = 24_000
    const val MIN_SAMPLE_RATE = 8_000
    const val MAX_SAMPLE_RATE = 48_000

    /** 朗读倍速下界与上界（prepare / setRate / packSpeak 的 speed 共用）。 */
    const val MIN_RATE = 0.5f
    const val MAX_RATE = 2.0f

    /** AudioDeviceInfo.TYPE_WIRED_HEADSET。 */
    const val DEVICE_TYPE_WIRED_HEADSET = 3

    /** AudioDeviceInfo.TYPE_WIRED_HEADPHONES。 */
    const val DEVICE_TYPE_WIRED_HEADPHONES = 4

    /** AudioDeviceInfo.TYPE_BLUETOOTH_A2DP。 */
    const val DEVICE_TYPE_BLUETOOTH_A2DP = 8

    /** AudioDeviceInfo.TYPE_USB_HEADSET。 */
    const val DEVICE_TYPE_USB_HEADSET = 22

    /** 采样率夹取：非法或越界一律回到默认值 / 边界值。 */
    fun clampSampleRate(raw: Int?): Int {
        val value = raw ?: DEFAULT_SAMPLE_RATE
        return value.coerceIn(MIN_SAMPLE_RATE, MAX_SAMPLE_RATE)
    }

    /** 倍速夹取：NaN 回 1.0，越界夹到 [MIN_RATE, MAX_RATE]。 */
    fun clampRate(raw: Double?): Float {
        val value = (raw ?: 1.0).toFloat()
        if (value.isNaN()) return 1.0f
        return value.coerceIn(MIN_RATE, MAX_RATE)
    }

    /** 该输出设备类型是否算「耳机」（有线耳机 / 耳麦 / 蓝牙 A2DP / USB 耳麦）。 */
    fun isHeadphoneDeviceType(type: Int): Boolean =
        type == DEVICE_TYPE_WIRED_HEADSET ||
            type == DEVICE_TYPE_WIRED_HEADPHONES ||
            type == DEVICE_TYPE_BLUETOOTH_A2DP ||
            type == DEVICE_TYPE_USB_HEADSET

    /** 输出设备类型表里只要有一个耳机就算戴了耳机。 */
    fun hasHeadphoneOutput(types: IntArray): Boolean = types.any { isHeadphoneDeviceType(it) }

    /**
     * sherpa 合成出的 float 采样（[-1, 1]）转 PCM16 单声道小端字节。
     *
     * 越界值夹到满量程（不绕回、不溢出）；NaN 按静音处理——这两条都是
     * 「宁可小一声、不要炸一声」的选择。
     */
    fun floatToPcm16(samples: FloatArray): ByteArray {
        val out = ByteArray(samples.size * 2)
        for (i in samples.indices) {
            val raw = samples[i]
            val value = if (raw.isNaN()) 0f else raw.coerceIn(-1f, 1f)
            val scaled = (value * 32767f).toInt()
            out[i * 2] = (scaled and 0xFF).toByte()
            out[i * 2 + 1] = ((scaled shr 8) and 0xFF).toByte()
        }
        return out
    }

    /**
     * PCM16 单声道小端重采样（线性插值），factor > 1 表示「变快」。
     *
     * 用重采样而不是改 AudioTrack 的播放参数：采样率固定后，写入帧数与
     * 播放头位置的对照关系不变，播完判定不会因为中途改倍速而失准。
     */
    fun resamplePcm16(pcm: ByteArray, factor: Float): ByteArray {
        if (pcm.size < 4) return pcm
        val speed = if (factor.isNaN()) 1f else factor.coerceIn(MIN_RATE, MAX_RATE)
        if (speed == 1f) return pcm
        val frames = pcm.size / 2
        val outFrames = (frames / speed).toInt().coerceAtLeast(1)
        if (outFrames == frames) return pcm
        val out = ByteArray(outFrames * 2)
        val step = if (outFrames > 1) (frames - 1).toFloat() / (outFrames - 1) else 0f
        for (i in 0 until outFrames) {
            val pos = i * step
            val i0 = pos.toInt().coerceIn(0, frames - 1)
            val i1 = (i0 + 1).coerceAtMost(frames - 1)
            val frac = pos - i0
            val s0 = readPcm16(pcm, i0)
            val s1 = readPcm16(pcm, i1)
            val value = (s0 + (s1 - s0) * frac).toInt().coerceIn(-32768, 32767)
            out[i * 2] = (value and 0xFF).toByte()
            out[i * 2 + 1] = ((value shr 8) and 0xFF).toByte()
        }
        return out
    }

    /** 从 PCM16 字节流里取第 index 帧（小端，符号扩展）。 */
    fun readPcm16(pcm: ByteArray, index: Int): Int {
        val offset = index * 2
        if (offset < 0 || offset + 1 >= pcm.size) return 0
        val low = pcm[offset].toInt() and 0xFF
        val high = pcm[offset + 1].toInt()
        return (high shl 8) or low
    }

    /** 字节数对应的帧数（PCM16 单声道：2 字节一帧）。 */
    fun frameCount(byteCount: Int): Int = byteCount / 2
}
