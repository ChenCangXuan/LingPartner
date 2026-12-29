package com.dshpartner.dshpartner.media

import android.app.Activity
import android.app.Application
import android.content.Context
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.media.PlaybackParams
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * 原生音视频纹理播放与单飞首帧抽帧通道（MethodChannel `dshpartner/media_playback`，总方案 §2.1 #4）。
 *
 * 1. 视频直接渲染到 Flutter `TextureRegistry.SurfaceProducer`，音频共享同一原生播放引擎与音频焦点；
 * 2. 首帧缩略图通过 `MediaMetadataRetriever` 在独立单线程后台执行器上按路径单飞抽帧并带 LRU 缓存；
 * 3. App 退后台、失去音频焦点或 Activity 销毁时自动暂停/释放，杜绝纹理泄漏与后台偷播。
 */
class MediaPlaybackPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {

    private var channel: MethodChannel? = null
    private var textures: TextureRegistry? = null
    private var app: Application? = null
    private var audioManager: AudioManager? = null
    private val main = Handler(Looper.getMainLooper())
    private val clips = HashMap<Long, ActiveClip>()
    private val posterSingleFlight = MediaPlaybackHelpers.PosterSingleFlight()
    private var posterExecutor: ExecutorService? = null
    private var activity: Activity? = null
    private var attached = false

    private class ActiveClip(
        val id: Long,
        val isAudio: Boolean,
        val producer: TextureRegistry.SurfaceProducer?,
        val player: MediaPlayer,
        var rotationDegrees: Int,
        var focusRequest: AudioFocusRequest?,
    ) {
        var prepared = false
        var completed = false
        var pending: MethodChannel.Result? = null
        var timeout: Runnable? = null
    }

    private val audioFocusListener = AudioManager.OnAudioFocusChangeListener { change ->
        if (change == AudioManager.AUDIOFOCUS_LOSS ||
            change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
        ) {
            main.post { pauseAll() }
        }
    }

    private val lifecycleCallbacks = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityPaused(a: Activity) {
            if (a === activity) pauseAll()
        }

        override fun onActivityDestroyed(a: Activity) {
            if (a === activity) closeAll()
        }

        override fun onActivityCreated(a: Activity, savedInstanceState: Bundle?) {}
        override fun onActivityStarted(a: Activity) {}
        override fun onActivityResumed(a: Activity) {}
        override fun onActivityStopped(a: Activity) {}
        override fun onActivitySaveInstanceState(a: Activity, outState: Bundle) {}
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = binding.applicationContext
        app = context as? Application
        audioManager = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        textures = binding.textureRegistry
        posterExecutor = newPosterExecutor()
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        attached = true
        app?.registerActivityLifecycleCallbacks(lifecycleCallbacks)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        attached = false
        channel?.setMethodCallHandler(null)
        channel = null
        app?.unregisterActivityLifecycleCallbacks(lifecycleCallbacks)
        closeAll()
        posterSingleFlight.clear()
        posterExecutor?.shutdownNow()
        posterExecutor = null
        textures = null
        audioManager = null
        app = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() {
        pauseAll()
        activity = null
    }

    override fun onDetachedFromActivity() {
        closeAll()
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "open" -> handleOpen(
                path = call.argument<String>("path"),
                isAudio = call.argument<Boolean>("audio") == true,
                result = result,
            )
            "extractFirstFrame" -> handleExtractFirstFrame(
                path = call.argument<String>("path"),
                maxEdge = call.argument<Number>("maxEdge")?.toInt()
                    ?: MediaPlaybackHelpers.DEFAULT_POSTER_MAX_EDGE,
                result = result,
            )
            "close" -> {
                val id = call.argument<Number>("textureId")?.toLong() ?: -1L
                closeClip(id)
                result.success(null)
            }
            "play", "pause", "seek", "speed", "state" -> handleClipCommand(call, result)
            else -> result.notImplemented()
        }
    }

    private fun handleClipCommand(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<Number>("textureId")?.toLong() ?: -1L
        val clip = clips[id]
        if (clip == null || !clip.prepared) {
            result.error("closed", "media clip is closed", null)
            return
        }
        val player = clip.player
        try {
            when (call.method) {
                "play" -> {
                    clips.values.filter { it !== clip && it.prepared }.forEach {
                        runCatching { if (it.player.isPlaying) it.player.pause() }
                    }
                    requestAudioFocus(clip)
                    if (clip.completed) {
                        player.seekTo(0)
                        clip.completed = false
                    }
                    player.start()
                    result.success(null)
                }
                "pause" -> {
                    if (player.isPlaying) player.pause()
                    abandonAudioFocus(clip)
                    result.success(null)
                }
                "seek" -> {
                    val target = MediaPlaybackHelpers.clampSeekPosition(
                        positionMs = call.argument<Number>("positionMs")?.toLong() ?: 0L,
                        durationMs = safeDuration(player),
                    )
                    player.seekTo(target.toInt())
                    clip.completed = false
                    result.success(null)
                }
                "speed" -> {
                    val speed = MediaPlaybackHelpers.clampSpeed(
                        call.argument<Number>("speed")?.toDouble(),
                    )
                    val params: PlaybackParams = try {
                        player.playbackParams
                    } catch (_: Exception) {
                        PlaybackParams()
                    }
                    params.speed = speed
                    player.playbackParams = params
                    result.success(null)
                }
                "state" -> {
                    val duration = safeDuration(player)
                    val position = if (clip.completed) {
                        duration
                    } else {
                        safePosition(player).coerceIn(0L, maxOf(0L, duration))
                    }
                    result.success(
                        mapOf(
                            "positionMs" to position,
                            "durationMs" to duration,
                            "playing" to runCatching { player.isPlaying }.getOrDefault(false),
                            "completed" to clip.completed,
                        ),
                    )
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "command=${call.method} failed ex=${e.javaClass.simpleName}")
            closeClip(id, "playback")
            result.error("playback", "media playback failed", null)
        }
    }

    private fun handleOpen(path: String?, isAudio: Boolean, result: MethodChannel.Result) {
        if (!MediaPlaybackHelpers.isValidLocalFile(path)) {
            result.error("invalid", "local media file required", null)
            return
        }
        val registry = textures
        if (registry == null) {
            result.error("unavailable", "texture registry unavailable", null)
            return
        }
        closeAll()
        var producer: TextureRegistry.SurfaceProducer? = null
        var player: MediaPlayer? = null
        try {
            val surfaceProducer = if (isAudio) null else registry.createSurfaceProducer().also {
                producer = it
            }
            val clipId = surfaceProducer?.id() ?: nextAudioClipId()
            val rotation = if (isAudio) 0 else readVideoRotation(path!!)
            val mp = MediaPlayer().also { player = it }
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(
                    if (isAudio) AudioAttributes.CONTENT_TYPE_MUSIC
                    else AudioAttributes.CONTENT_TYPE_MOVIE,
                )
                .build()
            mp.setAudioAttributes(attrs)
            val focusReq = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(attrs)
                .setOnAudioFocusChangeListener(audioFocusListener)
                .build()
            val clip = ActiveClip(
                id = clipId,
                isAudio = isAudio,
                producer = surfaceProducer,
                player = mp,
                rotationDegrees = rotation,
                focusRequest = focusReq,
            ).also { it.pending = result }
            clips[clipId] = clip

            val timeout = Runnable {
                if (clip.pending != null) closeClip(clipId, "timeout")
            }
            clip.timeout = timeout
            main.postDelayed(timeout, OPEN_TIMEOUT_MS)

            surfaceProducer?.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() {
                    if (clips[clipId] === clip) {
                        runCatching { mp.setSurface(surfaceProducer.surface) }
                    }
                }

                override fun onSurfaceCleanup() {
                    if (clips[clipId] === clip) {
                        pauseAll()
                        runCatching { mp.setSurface(null) }
                    }
                }
            })

            mp.setOnVideoSizeChangedListener { _, w, h ->
                if (clips[clipId] === clip && w > 0 && h > 0) {
                    surfaceProducer?.setSize(w, h)
                }
            }
            mp.setOnCompletionListener {
                if (clips[clipId] === clip) {
                    clip.completed = true
                    abandonAudioFocus(clip)
                }
            }
            mp.setOnPreparedListener { readyPlayer ->
                if (clips[clipId] !== clip || clip.prepared) return@setOnPreparedListener
                val rawW = readyPlayer.videoWidth
                val rawH = readyPlayer.videoHeight
                if (!isAudio && (rawW <= 0 || rawH <= 0)) {
                    closeClip(clipId, "unsupported")
                    return@setOnPreparedListener
                }
                if (!isAudio && rawW > 0 && rawH > 0) {
                    surfaceProducer?.setSize(rawW, rawH)
                }
                clip.prepared = true
                clip.timeout?.let(main::removeCallbacks)
                val pending = clip.pending
                clip.pending = null
                val (displayW, displayH) = MediaPlaybackHelpers.computeDisplaySize(
                    width = rawW,
                    height = rawH,
                    rotationDegrees = clip.rotationDegrees,
                )
                val effectiveRotation = if (isAudio || surfaceProducer?.handlesCropAndRotation() == true) {
                    0
                } else {
                    MediaPlaybackHelpers.normalizeRotation(clip.rotationDegrees)
                }
                pending?.success(
                    mapOf(
                        "textureId" to clipId,
                        "width" to displayW,
                        "height" to displayH,
                        "durationMs" to safeDuration(readyPlayer),
                        "rotation" to effectiveRotation,
                    ),
                )
            }
            mp.setOnErrorListener { _, _, _ ->
                if (clips[clipId] === clip) {
                    closeClip(clipId, if (clip.prepared) "playback" else "unsupported")
                }
                true
            }

            FileInputStream(path!!).use { fis ->
                mp.setDataSource(fis.fd)
            }
            if (!isAudio && surfaceProducer != null) {
                mp.setSurface(surfaceProducer.surface)
            }
            mp.prepareAsync()
        } catch (e: Exception) {
            Log.w(TAG, "open failed ex=${e.javaClass.simpleName}")
            val id = producer?.id()
            if (id != null && clips.containsKey(id)) {
                closeClip(id, "unsupported")
            } else {
                runCatching { player?.release() }
                runCatching { producer?.release() }
                result.error("unsupported", "cannot open media file", null)
            }
        }
    }

    private fun handleExtractFirstFrame(
        path: String?,
        maxEdge: Int,
        result: MethodChannel.Result,
    ) {
        if (!MediaPlaybackHelpers.isValidLocalFile(path)) {
            result.success(null)
            return
        }
        val file = File(path!!)
        val key = MediaPlaybackHelpers.cacheKeyFor(file, maxEdge)
        val executor = posterExecutor ?: newPosterExecutor().also { posterExecutor = it }
        var answered = false
        val timeout = Runnable {
            if (!answered) {
                answered = true
                if (attached) result.success(null)
            }
        }
        main.postDelayed(timeout, POSTER_TIMEOUT_MS)
        val future = posterSingleFlight.submit(key, executor) {
            decodeFirstFrameJpeg(file, maxEdge)
        }
        future.whenComplete { bytes, _ ->
            main.post {
                main.removeCallbacks(timeout)
                if (!answered) {
                    answered = true
                    if (attached) result.success(bytes)
                }
            }
        }
    }

    private fun decodeFirstFrameJpeg(file: File, maxEdge: Int): ByteArray? {
        val retriever = MediaMetadataRetriever()
        return try {
            FileInputStream(file).use { retriever.setDataSource(it.fd) }
            val w = retriever.extractMetadata(
                MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH,
            )?.toIntOrNull() ?: 0
            val h = retriever.extractMetadata(
                MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT,
            )?.toIntOrNull() ?: 0
            if (w <= 0 || h <= 0) return null
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O_MR1 &&
                w.toLong() * h.toLong() > 4_000_000L
            ) {
                return null
            }
            val (pw, ph) = MediaPlaybackHelpers.computePosterSize(w, h, maxEdge)
            val frame = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                retriever.getScaledFrameAtTime(
                    0L,
                    MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                    pw,
                    ph,
                )
            } else {
                retriever.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            } ?: return null
            try {
                val (sw, sh) = MediaPlaybackHelpers.computePosterSize(
                    frame.width,
                    frame.height,
                    maxEdge,
                )
                val scaled = if (sw == frame.width && sh == frame.height) {
                    frame
                } else {
                    Bitmap.createScaledBitmap(frame, sw, sh, true)
                }
                try {
                    ByteArrayOutputStream().use { out ->
                        scaled.compress(Bitmap.CompressFormat.JPEG, 80, out)
                        out.toByteArray()
                    }
                } finally {
                    if (scaled !== frame) scaled.recycle()
                }
            } finally {
                frame.recycle()
            }
        } catch (e: Throwable) {
            Log.w(TAG, "poster decode failed ex=${e.javaClass.simpleName}")
            null
        } finally {
            runCatching { retriever.release() }
        }
    }

    private fun readVideoRotation(path: String): Int {
        val retriever = MediaMetadataRetriever()
        return try {
            FileInputStream(path).use { retriever.setDataSource(it.fd) }
            val raw = retriever.extractMetadata(
                MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION,
            )?.toIntOrNull() ?: 0
            MediaPlaybackHelpers.normalizeRotation(raw)
        } catch (_: Throwable) {
            0
        } finally {
            runCatching { retriever.release() }
        }
    }

    private fun requestAudioFocus(clip: ActiveClip) {
        val req = clip.focusRequest ?: return
        runCatching { audioManager?.requestAudioFocus(req) }
    }

    private fun abandonAudioFocus(clip: ActiveClip) {
        val req = clip.focusRequest ?: return
        runCatching { audioManager?.abandonAudioFocusRequest(req) }
    }

    private fun safeDuration(player: MediaPlayer): Long =
        runCatching { player.duration.toLong().coerceAtLeast(0L) }.getOrDefault(0L)

    private fun safePosition(player: MediaPlayer): Long =
        runCatching { player.currentPosition.toLong().coerceAtLeast(0L) }.getOrDefault(0L)

    private fun pauseAll() {
        clips.values.filter { it.prepared }.forEach { clip ->
            runCatching { if (clip.player.isPlaying) clip.player.pause() }
            abandonAudioFocus(clip)
        }
    }

    private fun closeAll() {
        clips.keys.toList().forEach { closeClip(it) }
    }

    private fun closeClip(id: Long, errorCode: String = "closed") {
        val clip = clips.remove(id) ?: return
        clip.timeout?.let(main::removeCallbacks)
        clip.pending?.error(errorCode, "media unavailable", null)
        clip.pending = null
        abandonAudioFocus(clip)
        runCatching { clip.player.release() }
        runCatching { clip.producer?.release() }
    }

    private fun newPosterExecutor(): ExecutorService =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "dsh-media-poster").apply { isDaemon = true }
        }

    companion object {
        const val CHANNEL = "dshpartner/media_playback"
        private const val TAG = "MediaPlaybackPlugin"
        private const val OPEN_TIMEOUT_MS = 15_000L
        private const val POSTER_TIMEOUT_MS = 10_000L
        private var audioClipSeq = -100L

        private fun nextAudioClipId(): Long {
            audioClipSeq -= 1L
            return audioClipSeq
        }

        fun register(engine: FlutterEngine) {
            engine.plugins.add(MediaPlaybackPlugin())
        }
    }
}
