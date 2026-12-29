package com.dshpartner.dshpartner.tts

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import com.dshpartner.dshpartner.logging.NativeFileLogger
import java.util.concurrent.ConcurrentLinkedQueue

/**
 * 语音朗读的 PCM16 单声道播放器（自带音频焦点与专用播放线程）。
 *
 * 设计要点：
 * 1. **播放线程专用**：AudioTrack.write 只在 dsh-tts-audio 线程上发生，主线程只做入队；
 *    MODE_STREAM 的写是阻塞的，放主线程会直接卡 UI。
 * 2. **采样率固定**：AudioTrack 的采样率由 prepare 入参决定，倍速靠写入前重采样实现，
 *    这样「播放头帧数 vs 已写帧数」的对照关系全程有效，播完判定不会因中途改倍速失准。
 * 3. **播完判定**：last=true 之后等「已写帧数达标 + 播放头追平」才回 idle，
 *    避免最后一帧刚写进缓冲就报 finished、实际还差半秒声音。
 * 4. **音频焦点**：API 26+ 才有 AudioFocusRequest（本工程 minSdk=26，无需降级分支）。
 *    失焦立即停播并回传 audioFocusLost，不与其他播放器抢声音。
 */
internal class TtsPcmTrack(
    private val context: Context,
    private val sampleRate: Int,
    private val onPresentationPlayback: ((Int, Boolean) -> Unit)? = null,
    private val onIdle: (String?) -> Unit,
) {

    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val chunks = ConcurrentLinkedQueue<ByteArray>()
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager

    @Volatile
    private var quit = false

    @Volatile
    private var paused = false

    @Volatile
    private var drainPending = false

    @Volatile
    private var speaking = false

    @Volatile
    private var generation = 0

    /** 播放线程已经死掉（写入失败）：下次入队必须重建轨道，不能往没人消费的队列里塞。 */
    @Volatile
    private var dead = false

    private var framesQueued = 0L
    private var framesWritten = 0L
    private var presentationRun: Int? = null
    private var presentationReported = false
    private var presentationStartHead = 0L

    // Read the head only in the existing PCM pump/drain. No listener thread,
    // new timer, audio capture, polling service or change to playback control.
    private fun confirmPresentationAudio(head: Long) = synchronized(lock) {
        val run = presentationRun ?: return@synchronized
        if (!presentationReported && !paused && framesWritten > 0 && head > presentationStartHead) {
            presentationReported = true
            onPresentationPlayback?.invoke(run, true)
        }
    }

    private fun finishPresentationAudio() {
        val run = presentationRun
        presentationRun = null
        presentationReported = false
        if (run != null) onPresentationPlayback?.invoke(run, false)
    }

    private var track: AudioTrack? = null
    private var focusRequest: AudioFocusRequest? = null
    private var thread: Thread? = null

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        if (change == AudioManager.AUDIOFOCUS_LOSS ||
            change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
        ) {
            // 回调线程不固定，统一回主线程做状态收敛与事件回传。
            main.post {
                stop()
                onIdle(TtsAudioSupport.ERROR_AUDIO_FOCUS_LOST)
            }
        }
    }

    /** 当前是否有一段朗读在播（含缓冲中）。 */
    fun isSpeaking(): Boolean = speaking

    /**
     * 入队一段 PCM16（入参是未重采样的原始字节，factor 为倍速）。
     *
     * 返回 false 表示音频输出建不起来（已通过 onIdle 回传错误码）。
     */
    fun enqueue(pcm: ByteArray, factor: Float, last: Boolean, overlayRun: Int? = null): Boolean {
        if (!ensureStarted()) return false
        val data = TtsAudioSupport.resamplePcm16(pcm, factor)
        synchronized(lock) {
            if (overlayRun != null && presentationRun != overlayRun) {
                finishPresentationAudio()
                presentationRun = overlayRun
                presentationStartHead = runCatching { track?.playbackHeadPosition?.toLong() ?: 0L }.getOrDefault(0L)
            }
            chunks.add(data)
            framesQueued += TtsAudioSupport.frameCount(data.size).toLong()
            if (last) drainPending = true
            speaking = true
        }
        return true
    }

    fun pause() {
        paused = true
        runCatching { track?.pause() }
        synchronized(lock) {
            if (presentationReported) presentationRun?.let { onPresentationPlayback?.invoke(it, false) }
            presentationReported = false
            presentationStartHead = runCatching { track?.playbackHeadPosition?.toLong() ?: 0L }.getOrDefault(0L)
        }
    }

    fun resume() {
        paused = false
        runCatching {
            val t = track
            if (t != null && t.playState != AudioTrack.PLAYSTATE_PLAYING) t.play()
        }
    }

    /** 立即停止并丢弃缓冲（不回调 finished，调用方自己决定要不要回事件）。 */
    fun stop() {
        synchronized(lock) {
            finishPresentationAudio()
            chunks.clear()
            drainPending = false
            framesQueued = 0L
            framesWritten = 0L
            speaking = false
            generation += 1
        }
        paused = false
        runCatching { track?.pause() }
        runCatching { track?.flush() }
        abandonFocus()
    }

    fun release() {
        quit = true
        stop()
        thread?.let { t ->
            runCatching { t.join(200L) }
        }
        thread = null
        runCatching { track?.release() }
        track = null
        abandonFocus()
    }

    private fun ensureStarted(): Boolean {
        if (track != null && !dead) return true
        if (dead) {
            // 上一条轨道写挂了：先彻底回收，再建新的，避免队列无消费者导致永不回 finished。
            runCatching { track?.release() }
            track = null
            thread?.let { t -> runCatching { t.join(300L) } }
            thread = null
            dead = false
        }
        val minBuffer = AudioTrack.getMinBufferSize(
            sampleRate,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuffer <= 0) {
            NativeFileLogger.logNative(
                context,
                TAG,
                "ERROR",
                "event=tts.track.initFailed code=" + TtsAudioSupport.ERROR_AUDIO_OUTPUT,
            )
            main.post { onIdle(TtsAudioSupport.ERROR_AUDIO_OUTPUT) }
            return false
        }
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val created = try {
            AudioTrack.Builder()
                .setAudioAttributes(attrs)
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(sampleRate)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .build(),
                )
                .setBufferSizeInBytes(minBuffer * 2)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
        } catch (error: Throwable) {
            NativeFileLogger.logNative(
                context,
                TAG,
                "ERROR",
                "event=tts.track.createFailed code=" + TtsAudioSupport.ERROR_AUDIO_OUTPUT +
                    " type=" + error.javaClass.simpleName,
            )
            main.post { onIdle(TtsAudioSupport.ERROR_AUDIO_OUTPUT) }
            return false
        }
        if (created.state != AudioTrack.STATE_INITIALIZED) {
            runCatching { created.release() }
            main.post { onIdle(TtsAudioSupport.ERROR_AUDIO_OUTPUT) }
            return false
        }
        track = created
        if (!requestFocus()) {
            runCatching { created.release() }
            track = null
            main.post { onIdle(TtsAudioSupport.ERROR_AUDIO_FOCUS_LOST) }
            return false
        }
        quit = false
        thread = Thread({ pump() }, THREAD_NAME).apply {
            isDaemon = true
            start()
        }
        return true
    }

    private fun pump() {
        while (!quit) {
            if (paused) {
                sleepQuietly(20L)
                continue
            }
            track?.let { current ->
                if (synchronized(lock) { presentationRun != null && !presentationReported }) {
                    confirmPresentationAudio(runCatching { current.playbackHeadPosition.toLong() }.getOrDefault(0L))
                }
            }
            val chunk = chunks.poll()
            if (chunk == null) {
                if (maybeFinish()) continue
                sleepQuietly(20L)
                continue
            }
            val t = track ?: return
            if (t.playState != AudioTrack.PLAYSTATE_PLAYING) {
                runCatching { t.play() }
            }
            var offset = 0
            while (offset < chunk.size && !quit) {
                val written = try {
                    t.write(chunk, offset, chunk.size - offset)
                } catch (error: Throwable) {
                    NativeFileLogger.logNative(
                        context,
                        TAG,
                        "ERROR",
                        "event=tts.track.writeFailed code=" + TtsAudioSupport.ERROR_AUDIO_OUTPUT +
                            " type=" + error.javaClass.simpleName,
                    )
                    -1
                }
                if (written <= 0) {
                    dead = true
                    synchronized(lock) {
                        chunks.clear()
                        drainPending = false
                        framesQueued = 0L
                        framesWritten = 0L
                        speaking = false
                        finishPresentationAudio()
                        generation += 1
                    }
                    main.post { onIdle(TtsAudioSupport.ERROR_AUDIO_OUTPUT) }
                    return
                }
                offset += written
            }
            if (quit) return
            synchronized(lock) {
                framesWritten += TtsAudioSupport.frameCount(chunk.size).toLong()
            }
        }
    }

    /**
     * 队列排空且最后一帧已写完时，等播放头追平再回 idle。
     *
     * 返回 true 表示这一段已经收尾（无论是否真的发出事件）。
     */
    private fun maybeFinish(): Boolean {
        val target: Long
        val gen: Int
        synchronized(lock) {
            if (!drainPending || paused) return false
            if (chunks.isNotEmpty()) return false
            if (framesWritten < framesQueued) return false
            target = framesQueued
            gen = generation
        }
        val t = track ?: return false
        val timeoutMs = (target * 1000L / sampleRate.coerceAtLeast(1)) + 3_000L
        val deadline = SystemClock.uptimeMillis() + timeoutMs
        while (!quit && SystemClock.uptimeMillis() < deadline) {
            val played = runCatching { t.playbackHeadPosition.toLong() }.getOrDefault(0L)
            confirmPresentationAudio(played)
            if (played >= target) break
            sleepQuietly(10L)
        }
        val stillValid = synchronized(lock) {
            if (gen != generation) {
                false
            } else {
                drainPending = false
                speaking = false
                finishPresentationAudio()
                framesQueued = 0L
                framesWritten = 0L
                true
            }
        }
        // 收尾后停一次轨道，把播放头计数归零，下一段朗读的对照关系仍然成立。
        runCatching { t.stop() }
        abandonFocus()
        if (stillValid) main.post { onIdle(null) }
        return true
    }

    private fun requestFocus(): Boolean {
        val manager = audioManager ?: return true
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(attrs)
            .setWillPauseWhenDucked(false)
            .setOnAudioFocusChangeListener(focusListener)
            .build()
        focusRequest = request
        val result = runCatching { manager.requestAudioFocus(request) }
            .getOrDefault(AudioManager.AUDIOFOCUS_REQUEST_FAILED)
        return result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    private fun abandonFocus() {
        val request = focusRequest ?: return
        focusRequest = null
        runCatching { audioManager?.abandonAudioFocusRequest(request) }
    }

    private fun sleepQuietly(ms: Long) {
        try {
            Thread.sleep(ms)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
    }

    private companion object {
        const val TAG = "TtsAudio"
        const val THREAD_NAME = "dsh-tts-audio"
    }
}
