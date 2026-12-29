package com.dshpartner.dshpartner.tts

import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import com.dshpartner.dshpartner.logging.NativeFileLogger
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.Locale
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * 语音朗读原生通道（MethodChannel dshpartner/tts_audio）。
 *
 * 三种引擎共用一条通道：
 * - cloud：Dart 侧云端合成，原生只负责把 PCM16 播出来（prepare + speakPcm）；
 * - offline：sherpa-onnx 本地合成（packLoad / packSpeak / packUnload），
 *   只有 arm64 变体带 .so，x86_64 上 engineProbe 会如实报 offline=false；
 * - system：Android TextToSpeech 直接合成播放（speakText）。
 *
 * 线程纪律：通道回调在主线程，AudioTrack.write 只在 dsh-tts-audio 线程，
 * 语音包加载与离线合成在 dsh-tts-synth 线程；所有回传 Dart 的事件都经
 * 主线程 Handler 投递（见 scripts/check_android_channel_thread.py）。
 */
class TtsAudioPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {

    private var channel: MethodChannel? = null
    private var app: Application? = null
    private var audioManager: AudioManager? = null
    private var activity: Activity? = null
    private val main = Handler(Looper.getMainLooper())
    private var synthExecutor: ExecutorService? = null
    private var probeExecutor: ExecutorService? = null

    @Volatile
    private var attached = false

    /** 当前 AudioTrack 的采样率（prepare 决定；packLoad 成功后对齐语音包采样率）。 */
    private var sampleRate: Int = TtsAudioSupport.DEFAULT_SAMPLE_RATE

    /** 当前朗读倍速。 */
    private var rate: Float = 1.0f

    private var pcmTrack: TtsPcmTrack? = null

    /** sherpa 的 OfflineTts 实例；只在合成线程上读写，所以标 volatile。 */
    @Volatile
    private var packedTts: Any? = null

    @Volatile
    private var packedSpeakers: Int = 0

    private var systemTts: TextToSpeech? = null
    private var systemReady = false
    private var systemSpeaking = false
    private var pendingSpeak: PendingSpeak? = null

    private class PendingSpeak(
        val text: String,
        val rate: Float,
        val result: MethodChannel.Result,
    )

    private val lifecycleCallbacks = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityPaused(a: Activity) {
            if (a === activity && isSpeaking()) stopAll()
        }

        override fun onActivityCreated(a: Activity, savedInstanceState: Bundle?) {}
        override fun onActivityStarted(a: Activity) {}
        override fun onActivityResumed(a: Activity) {}
        override fun onActivityStopped(a: Activity) {}
        override fun onActivitySaveInstanceState(a: Activity, outState: Bundle) {}
        override fun onActivityDestroyed(a: Activity) {}
    }

    private val utteranceListener = object : UtteranceProgressListener() {
        override fun onStart(utteranceId: String?) {}

        override fun onDone(utteranceId: String?) {
            systemSpeaking = false
            emit(TtsAudioSupport.EVENT_SPEAK_FINISHED, null)
        }

        // 旧签名 onError 必须一并实现：部分 ROM 的系统 TTS 只回调这个版本。
        @Suppress("OVERRIDE_DEPRECATION")
        override fun onError(utteranceId: String?) {
            systemSpeaking = false
            emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_SYSTEM_TTS)
        }

        override fun onError(utteranceId: String?, errorCode: Int) {
            systemSpeaking = false
            emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_SYSTEM_TTS)
        }
    }

    private val initListener = TextToSpeech.OnInitListener { status ->
        main.post {
            if (!attached) return@post
            if (status == TextToSpeech.SUCCESS) {
                val tts = systemTts ?: return@post
                val langResult = runCatching {
                    tts.setLanguage(Locale.SIMPLIFIED_CHINESE)
                }.getOrDefault(TextToSpeech.LANG_NOT_SUPPORTED)
                runCatching { tts.setOnUtteranceProgressListener(utteranceListener) }
                if (langResult == TextToSpeech.LANG_MISSING_DATA ||
                    langResult == TextToSpeech.LANG_NOT_SUPPORTED
                ) {
                    // 中文语音包缺失：不假装就绪，按系统 TTS 不可用处理。
                    systemReady = false
                    emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_SYSTEM_TTS)
                    val pending = pendingSpeak
                    pendingSpeak = null
                    pending?.result?.error(
                        TtsAudioSupport.ERROR_SYSTEM_TTS,
                        "system tts lacks chinese voice",
                        null,
                    )
                    return@post
                }
                systemReady = true
                val pending = pendingSpeak
                pendingSpeak = null
                if (pending != null) speakNow(pending.text, pending.rate, pending.result)
            } else {
                systemReady = false
                emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_SYSTEM_TTS)
                val pending = pendingSpeak
                pendingSpeak = null
                pending?.result?.error(
                    TtsAudioSupport.ERROR_SYSTEM_TTS,
                    "system tts init failed",
                    null,
                )
            }
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = binding.applicationContext
        app = context as? Application
        audioManager = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        synthExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, SYNTH_THREAD).apply { isDaemon = true }
        }
        // 探测单独一条线程：native 库的 dlopen 不能压在主线程上，
        // 也不该排在离线合成后面（一次合成可能要几秒）。
        probeExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, PROBE_THREAD).apply { isDaemon = true }
        }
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
        stopAll()
        // 用 shutdown 而不是 shutdownNow：已排队的 native release 必须真的跑到，
        // 否则卸载插件时语音包的内存与句柄就漏了。
        unloadPackAsync()
        synthExecutor?.shutdown()
        synthExecutor = null
        releaseSystemTts()
        probeExecutor?.shutdownNow()
        probeExecutor = null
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
        activity = null
    }

    override fun onDetachedFromActivity() {
        activity = null
        stopAll()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "prepare" -> handlePrepare(call, result)
                "speakPcm" -> handleSpeakPcm(call, result)
                "speakText" -> handleSpeakText(call, result)
                "stop" -> {
                    stopAll()
                    result.success(null)
                }
                "pause" -> {
                    pcmTrack?.pause()
                    result.success(null)
                }
                "resume" -> {
                    pcmTrack?.resume()
                    result.success(null)
                }
                "setRate" -> handleSetRate(call, result)
                "engineProbe" -> handleEngineProbe(result)
                "packLoad" -> handlePackLoad(call, result)
                "packSpeak" -> handlePackSpeak(call, result)
                "packUnload" -> {
                    unloadPackAsync()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (error: Throwable) {
            Log.w(TAG, "command=" + call.method + " failed type=" + error.javaClass.simpleName)
            NativeFileLogger.logNative(
                app,
                TAG,
                "ERROR",
                "event=tts.command.failed code=" + TtsAudioSupport.ERROR_INVALID_ARGUMENT +
                    " type=" + error.javaClass.simpleName,
            )
            runCatching {
                result.error(TtsAudioSupport.ERROR_INVALID_ARGUMENT, "tts command failed", null)
            }
        }
    }

    private fun handlePrepare(call: MethodCall, result: MethodChannel.Result) {
        val requested = call.argument<String>("engine") ?: ""
        if (!TtsAudioSupport.SUPPORTED_ENGINES.contains(requested)) {
            result.error(TtsAudioSupport.ERROR_INVALID_ARGUMENT, "unknown engine", null)
            return
        }
        stopAll()
        sampleRate = TtsAudioSupport.clampSampleRate(call.argument<Number>("sampleRate")?.toInt())
        rate = TtsAudioSupport.clampRate(call.argument<Number>("rate")?.toDouble())
        if (requested == "offline" && !TtsOfflineEngine.isNativeAvailable()) {
            emit(TtsAudioSupport.EVENT_OFFLINE_UNAVAILABLE, TtsAudioSupport.OFFLINE_REASON_NATIVE_MISSING)
            result.error(
                TtsAudioSupport.ERROR_ENGINE_UNAVAILABLE,
                TtsAudioSupport.OFFLINE_REASON_NATIVE_MISSING,
                null,
            )
            return
        }
        // 采样率变了就重建轨道：AudioTrack 的采样率建好之后不能改。
        releasePcmTrack()
        result.success(null)
    }

    private fun handleSpeakPcm(call: MethodCall, result: MethodChannel.Result) {
        val pcm = call.argument<ByteArray>("pcm")
        val last = call.argument<Boolean>("last") == true
        val overlayRun = call.argument<Int>("presentationRun")?.takeIf { it > 0 }
        if (pcm == null || pcm.isEmpty()) {
            if (last) {
                // 空尾包只表示「到此为止」：交给轨道收尾；压根没在播就当场回 finished，
                // 不让 Dart 侧等一个永远不会到的播完事件。
                if (pcmTrack?.isSpeaking() == true) {
                    pcmTrack?.enqueue(ByteArray(0), rate, true)
                } else {
                    emit(TtsAudioSupport.EVENT_SPEAK_FINISHED, null)
                }
            }
            result.success(null)
            return
        }
        val track = ensureTrack()
        if (track == null) {
            result.error(TtsAudioSupport.ERROR_AUDIO_OUTPUT, "audio track unavailable", null)
            return
        }
        if (!track.enqueue(pcm, rate, last, overlayRun)) {
            result.error(TtsAudioSupport.ERROR_AUDIO_OUTPUT, "audio track unavailable", null)
            return
        }
        result.success(null)
    }

    private fun handleSpeakText(call: MethodCall, result: MethodChannel.Result) {
        val text = call.argument<String>("text") ?: ""
        if (text.isBlank()) {
            result.success(null)
            return
        }
        val speed = TtsAudioSupport.clampRate(call.argument<Number>("rate")?.toDouble())
        stopPcm()
        rate = speed
        val tts = ensureSystemTts()
        if (tts == null) {
            emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_SYSTEM_TTS)
            result.error(TtsAudioSupport.ERROR_SYSTEM_TTS, "system tts unavailable", null)
            return
        }
        if (!systemReady) {
            val superseded = pendingSpeak
            pendingSpeak = null
            superseded?.result?.error(
                TtsAudioSupport.ERROR_SYSTEM_TTS,
                "system tts still initializing",
                null,
            )
            pendingSpeak = PendingSpeak(text, speed, result)
            return
        }
        speakNow(text, speed, result)
    }

    private fun speakNow(text: String, speed: Float, result: MethodChannel.Result) {
        val tts = systemTts
        if (tts == null) {
            emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_SYSTEM_TTS)
            result.error(TtsAudioSupport.ERROR_SYSTEM_TTS, "system tts unavailable", null)
            return
        }
        runCatching { tts.setSpeechRate(speed) }
        val status = runCatching {
            tts.speak(text, TextToSpeech.QUEUE_FLUSH, null, UTTERANCE_ID)
        }.getOrDefault(TextToSpeech.ERROR)
        if (status == TextToSpeech.ERROR) {
            systemSpeaking = false
            emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_SYSTEM_TTS)
            result.error(TtsAudioSupport.ERROR_SYSTEM_TTS, "system tts speak failed", null)
            return
        }
        systemSpeaking = true
        result.success(null)
    }

    private fun handleSetRate(call: MethodCall, result: MethodChannel.Result) {
        rate = TtsAudioSupport.clampRate(call.argument<Number>("rate")?.toDouble())
        runCatching { systemTts?.setSpeechRate(rate) }
        result.success(null)
    }

    private fun handlePackLoad(call: MethodCall, result: MethodChannel.Result) {
        val packRoot = call.argument<String>("packRoot") ?: ""
        val modelFile = call.argument<String>("modelFile") ?: ""
        val tokens = call.argument<String>("tokens") ?: ""
        val lexicon = call.argument<String>("lexicon")
        val dataDir = call.argument<String>("dataDir")
        val dictDir = call.argument<String>("dictDir")
        val numThreads = call.argument<Number>("numThreads")?.toInt() ?: 2
        val context = app
        if (context == null) {
            result.success(failureMap(TtsAudioSupport.ERROR_ENGINE_UNAVAILABLE))
            return
        }
        val executor = synthExecutor
        if (executor == null) {
            result.success(failureMap(TtsAudioSupport.ERROR_ENGINE_UNAVAILABLE))
            return
        }
        stopAll()
        // 释放与加载排在同一个合成线程上：native 侧的 generate 不可中断，
        // 在主线程直接 release 会和正在跑的合成撞成 use-after-free。
        executor.execute {
            unloadPack()
            val outcome = try {
                TtsOfflineEngine.load(
                    context = context,
                    packRoot = packRoot,
                    modelFile = modelFile,
                    tokens = tokens,
                    lexicon = lexicon,
                    dataDir = dataDir,
                    dictDir = dictDir,
                    numThreads = numThreads,
                )
            } catch (error: Throwable) {
                TtsOfflineEngine.LoadOutcome.LoadFailure(
                    TtsAudioSupport.ERROR_PACK_LOAD,
                    error.javaClass.simpleName,
                )
            }
            main.post {
                when (outcome) {
                    is TtsOfflineEngine.LoadOutcome.Loaded -> {
                        packedTts = outcome.instance
                        packedSpeakers = outcome.speakers
                        // 离线合成输出的采样率由语音包决定，轨道跟着它走，避免二次重采样。
                        if (outcome.sampleRate > 0 && outcome.sampleRate != sampleRate) {
                            sampleRate = outcome.sampleRate
                            releasePcmTrack()
                        }
                        NativeFileLogger.logNative(
                            app,
                            TAG,
                            "INFO",
                            "event=tts.pack.loaded speakers=" + outcome.speakers,
                        )
                        result.success(
                            mapOf(
                                "ok" to true,
                                "sampleRate" to outcome.sampleRate,
                                "speakers" to outcome.speakers,
                                "errorCode" to null,
                            ),
                        )
                    }
                    is TtsOfflineEngine.LoadOutcome.LoadFailure -> {
                        if (outcome.errorCode == TtsAudioSupport.ERROR_ENGINE_UNAVAILABLE) {
                            emit(TtsAudioSupport.EVENT_OFFLINE_UNAVAILABLE, outcome.reason)
                        }
                        emit(TtsAudioSupport.EVENT_PACK_LOAD_FAILED, outcome.reason)
                        NativeFileLogger.logNative(
                            app,
                            TAG,
                            "ERROR",
                            "event=tts.pack.loadFailed code=" + outcome.errorCode,
                        )
                        result.success(failureMap(outcome.errorCode))
                    }
                }
            }
        }
    }

    private fun handlePackSpeak(call: MethodCall, result: MethodChannel.Result) {
        val text = call.argument<String>("text") ?: ""
        if (text.isBlank()) {
            result.success(null)
            return
        }
        val instance = packedTts
        if (instance == null) {
            emit(TtsAudioSupport.EVENT_PACK_LOAD_FAILED, "packNotLoaded")
            result.error(TtsAudioSupport.ERROR_ENGINE_UNAVAILABLE, "offline pack not loaded", null)
            return
        }
        val executor = synthExecutor
        if (executor == null) {
            result.error(TtsAudioSupport.ERROR_ENGINE_UNAVAILABLE, "synth executor gone", null)
            return
        }
        val rawSpeaker = call.argument<Any>("speakerId")
        val parsedSpeaker = when (rawSpeaker) {
            is Number -> rawSpeaker.toInt()
            is String -> rawSpeaker.trim().toIntOrNull() ?: 0
            else -> 0
        }
        val speakerId = parsedSpeaker.coerceIn(0, (packedSpeakers - 1).coerceAtLeast(0))
        val speed = TtsAudioSupport.clampRate(call.argument<Number>("speed")?.toDouble())
        executor.execute {
            val audio = try {
                synthesize(instance, text, speakerId, speed)
            } catch (error: Throwable) {
                Log.w(TAG, "packSpeak failed type=" + error.javaClass.simpleName)
                null
            }
            main.post {
                if (audio == null) {
                    emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_SYNTHESIS)
                    result.error(TtsAudioSupport.ERROR_SYNTHESIS, "offline synthesis failed", null)
                    return@post
                }
                val track = ensureTrack()
                if (track == null || !track.enqueue(audio, 1.0f, true)) {
                    emit(TtsAudioSupport.EVENT_SPEAK_ERROR, TtsAudioSupport.ERROR_AUDIO_OUTPUT)
                    result.error(TtsAudioSupport.ERROR_AUDIO_OUTPUT, "audio track unavailable", null)
                    return@post
                }
                result.success(null)
            }
        }
    }

    /** 调 sherpa 的 generate 并把 float 采样转成 PCM16（反射，避免缺 jar 时类加载）。 */
    private fun synthesize(instance: Any, text: String, speakerId: Int, speed: Float): ByteArray? {
        val clazz = instance.javaClass
        val generate = clazz.getMethod(
            "generate",
            String::class.java,
            Int::class.javaPrimitiveType!!,
            Float::class.javaPrimitiveType!!,
        )
        val audio = generate.invoke(instance, text, speakerId, speed) ?: return null
        val samples = audio.javaClass.getMethod("getSamples").invoke(audio) as? FloatArray ?: return null
        return TtsAudioSupport.floatToPcm16(samples)
    }

    /** 真正释放（必须在合成线程上调）。 */
    private fun unloadPack() {
        val instance = packedTts ?: return
        packedTts = null
        packedSpeakers = 0
        runCatching {
            instance.javaClass.getMethod("release").invoke(instance)
        }
    }

    /** 把释放排进合成线程；线程已关时退化为同步释放。 */
    private fun unloadPackAsync() {
        val executor = synthExecutor
        if (executor == null || executor.isShutdown) {
            unloadPack()
            return
        }
        runCatching { executor.execute { unloadPack() } }
    }

    /**
     * engineProbe：native 库加载放到探测线程，结果回主线程再回 Dart。
     *
     * 不在主线程 System.loadLibrary 的理由：arm64 上那两个 .so 合计约 20MB，
     * 动态链接要几十到上百毫秒，压在主线程就是一次可感知的卡顿。
     */
    private fun handleEngineProbe(result: MethodChannel.Result) {
        val executor = probeExecutor
        if (executor == null) {
            result.success(probeEngines())
            return
        }
        executor.execute {
            val nativeOk = TtsOfflineEngine.isNativeAvailable()
            main.post { result.success(probeEngines(nativeOk)) }
        }
    }

    private fun probeEngines(nativeOk: Boolean = TtsOfflineEngine.isNativeAvailable()): Map<String, Any?> {
        val headphones = runCatching {
            val manager = audioManager ?: return@runCatching false
            val types = manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { it.type }.toIntArray()
            TtsAudioSupport.hasHeadphoneOutput(types)
        }.getOrDefault(false)
        // 系统 TTS 是否可用：问 PackageManager 有没有实现 TTS 服务的应用，
        // 不在这里真的建一个 TextToSpeech（探测不该有合成副作用）。
        val systemOk = runCatching {
            val context = app ?: return@runCatching false
            val intent = Intent(TextToSpeech.Engine.INTENT_ACTION_TTS_SERVICE)
            context.packageManager.queryIntentServices(intent, 0).isNotEmpty()
        }.getOrDefault(false)
        // cloud 在原生侧只有「播放 Dart 传来的 PCM」这一件事，不依赖任何本地能力，恒可用；
        // 云端合成是否可用由 Dart 侧按网络与配置判定，这里不越权。
        return mapOf(
            "cloud" to true,
            "offline" to nativeOk,
            "system" to systemOk,
            "headphones" to headphones,
            "offlineReason" to if (nativeOk) null else TtsAudioSupport.OFFLINE_REASON_NATIVE_MISSING,
        )
    }

    private fun failureMap(errorCode: String): Map<String, Any?> = mapOf(
        "ok" to false,
        "sampleRate" to 0,
        "speakers" to 0,
        "errorCode" to errorCode,
    )

    private fun ensureTrack(): TtsPcmTrack? {
        pcmTrack?.let { return it }
        val context = app ?: return null
        val created = TtsPcmTrack(
            context, sampleRate,
            onPresentationPlayback = { run, playing ->
                emit(if (playing) "tts.presentation.started" else "tts.presentation.ended", run.toString())
            },
        ) { errorCode ->
            if (errorCode == null) {
                emit(TtsAudioSupport.EVENT_SPEAK_FINISHED, null)
            } else {
                emit(TtsAudioSupport.EVENT_SPEAK_ERROR, errorCode)
            }
        }
        pcmTrack = created
        return created
    }

    private fun releasePcmTrack() {
        pcmTrack?.release()
        pcmTrack = null
    }

    private fun ensureSystemTts(): TextToSpeech? {
        systemTts?.let { return it }
        val context = app ?: return null
        return try {
            TextToSpeech(context, initListener).also { systemTts = it }
        } catch (error: Throwable) {
            Log.w(TAG, "system tts create failed type=" + error.javaClass.simpleName)
            null
        }
    }

    private fun releaseSystemTts() {
        systemReady = false
        systemSpeaking = false
        pendingSpeak = null
        runCatching { systemTts?.stop() }
        runCatching { systemTts?.shutdown() }
        systemTts = null
    }

    private fun isSpeaking(): Boolean =
        pcmTrack?.isSpeaking() == true || systemSpeaking || pendingSpeak != null

    private fun stopPcm() {
        pcmTrack?.stop()
    }

    private fun stopAll() {
        stopPcm()
        systemSpeaking = false
        // 还在等系统 TTS 初始化的那次调用必须给回音，否则 Dart 侧那个 Future 永远挂着。
        val superseded = pendingSpeak
        pendingSpeak = null
        superseded?.result?.error(
            TtsAudioSupport.ERROR_SYSTEM_TTS,
            "system tts superseded",
            null,
        )
        runCatching { systemTts?.stop() }
    }

    /**
     * 回传事件给 Dart。
     *
     * detail 只放短错误码：正文、绝对路径与异常堆栈一律不出原生层。
     */
    private fun emit(code: String, detail: String?) {
        main.post {
            val ch = channel ?: return@post
            runCatching {
                ch.invokeMethod(
                    TtsAudioSupport.EVENT_METHOD,
                    mapOf("code" to code, "detail" to detail),
                )
            }
        }
    }

    companion object {
        const val CHANNEL = "dshpartner/tts_audio"
        private const val TAG = "TtsAudioPlugin"
        private const val SYNTH_THREAD = "dsh-tts-synth"
        private const val PROBE_THREAD = "dsh-tts-probe"
        private const val UTTERANCE_ID = "dshpartner-tts"

        fun register(engine: FlutterEngine) {
            engine.plugins.add(TtsAudioPlugin())
        }
    }
}
