package com.dshpartner.dshpartner.tts

import android.content.Context
import android.content.res.AssetManager
import android.util.Log
import com.dshpartner.dshpartner.logging.NativeFileLogger
import java.io.File

/**
 * sherpa-onnx 离线语音合成引擎的薄封装。
 *
 * ## 为什么这么绕
 *
 * sherpa 的公开构造只吃 AssetManager：它要么从 assets 里读模型，要么在
 * AssetManager 为 null 时走私有的 newFromFile（纯绝对路径）。本工程的语音包
 * 是放在应用私有目录的普通文件，不是打包进 APK 的 asset，所以：
 *
 * 1. 先按「绝对路径填进 config」试一次公开构造；
 * 2. 不认再反射调私有 newFromFile（绝对路径唯一能保证走通的那条）；
 * 3. 两条都不通就返回稳定错误码，绝不把异常抛给 Flutter 侧。
 *
 * ## 为什么不直接拿构造出来的对象问 sampleRate
 *
 * native 加载失败时句柄是 0，而 sampleRate() 会拿 0 当指针解引用——那是
 * 进程级 SIGSEGV，try/catch 拦不住。所以每次构造后先反射读私有字段 ptr，
 * 为 0 就当失败，绝不在 0 句柄上碰任何 native 方法。
 *
 * ## native 库
 *
 * 这个 jar 里的类在静态初始化里 System.loadLibrary("sherpa-onnx-jni")，
 * 所以碰任何 sherpa 类型之前必须先 System.loadLibrary 并捕获
 * UnsatisfiedLinkError——否则 x86_64 变体（没有 sherpa 的 .so）一加载类
 * 就是 NoClassDefFoundError 崩进程，而不是「离线不可用」。
 */
internal object TtsOfflineEngine {

    private const val TAG = "TtsOfflineEngine"
    private const val JNI_LIBRARY = "sherpa-onnx-jni"

    private const val CLASS_OFFLINE_TTS = "com.k2fsa.sherpa.onnx.OfflineTts"
    private const val CLASS_TTS_CONFIG = "com.k2fsa.sherpa.onnx.OfflineTtsConfig"
    private const val CLASS_MODEL_CONFIG = "com.k2fsa.sherpa.onnx.OfflineTtsModelConfig"
    private const val CLASS_MATCHA_CONFIG = "com.k2fsa.sherpa.onnx.OfflineTtsMatchaModelConfig"
    private const val CLASS_KOKORO_CONFIG = "com.k2fsa.sherpa.onnx.OfflineTtsKokoroModelConfig"
    private const val CLASS_KITTEN_CONFIG = "com.k2fsa.sherpa.onnx.OfflineTtsKittenModelConfig"
    private const val CLASS_VITS_CONFIG = "com.k2fsa.sherpa.onnx.OfflineTtsVitsModelConfig"

    /** 上一次探测的结论缓存：loadLibrary 的结果在进程内不会变。 */
    @Volatile
    private var nativeLoaded: Boolean? = null

    /** 真实加载 native 库，返回是否可用（不缓存）。 */
    fun loadNativeLibrary(): Boolean = try {
        System.loadLibrary(JNI_LIBRARY)
        true
    } catch (error: UnsatisfiedLinkError) {
        Log.i(TAG, "sherpa native missing type=" + error.javaClass.simpleName)
        false
    } catch (error: Throwable) {
        Log.i(TAG, "sherpa native load failed type=" + error.javaClass.simpleName)
        false
    }

    /** 带缓存的可用性判断。 */
    fun isNativeAvailable(): Boolean {
        nativeLoaded?.let { return it }
        val loaded = loadNativeLibrary()
        nativeLoaded = loaded
        return loaded
    }

    /** 解析包内模型与音色表路径：入参为空时自动扫描 packRoot 下 .onnx 与 tokens.txt 兜底。 */
    internal fun resolvePackFiles(
        packRoot: String,
        modelFile: String,
        tokens: String,
    ): Pair<String, String> {
        if (packRoot.isBlank()) return "" to ""
        val rootDir = File(packRoot)
        if (!rootDir.isDirectory) return modelFile to tokens

        val resolvedModel = when {
            modelFile.isNotBlank() -> {
                val direct = File(modelFile)
                if (direct.isFile) {
                    direct.absolutePath
                } else {
                    val nested = File(rootDir, modelFile)
                    if (nested.isFile) nested.absolutePath else modelFile
                }
            }
            else -> {
                val defaultModel = File(rootDir, "model.onnx")
                if (defaultModel.isFile) {
                    defaultModel.absolutePath
                } else {
                    rootDir.listFiles()
                        ?.filter { it.isFile && it.name.endsWith(".onnx", ignoreCase = true) }
                        ?.minByOrNull { it.name }
                        ?.absolutePath
                        ?: ""
                }
            }
        }

        val resolvedTokens = when {
            tokens.isNotBlank() -> {
                val direct = File(tokens)
                if (direct.isFile) {
                    direct.absolutePath
                } else {
                    val nested = File(rootDir, tokens)
                    if (nested.isFile) nested.absolutePath else tokens
                }
            }
            else -> {
                val defaultTokens = File(rootDir, "tokens.txt")
                if (defaultTokens.isFile) defaultTokens.absolutePath else ""
            }
        }

        return resolvedModel to resolvedTokens
    }

    /** 语音包文件是否齐全（只判存在，不读内容）。 */
    fun packFilesReady(packRoot: String, modelFile: String, tokens: String): Boolean {
        val (resolvedModel, resolvedTokens) = resolvePackFiles(packRoot, modelFile, tokens)
        if (packRoot.isBlank() || resolvedModel.isBlank() || resolvedTokens.isBlank()) return false
        return File(packRoot).isDirectory && File(resolvedModel).isFile && File(resolvedTokens).isFile
    }

    /** 把绝对路径拼成 sherpa 的 config 对象（返回 Any，缺 jar 时不会提前加载类）。 */
    private fun buildConfig(
        modelFile: String,
        tokens: String,
        lexicon: String?,
        dataDir: String?,
        dictDir: String?,
        numThreads: Int,
    ): Any? = try {
        val vits = Class.forName(CLASS_VITS_CONFIG).getConstructor(
            String::class.java,
            String::class.java,
            String::class.java,
            String::class.java,
            String::class.java,
            Float::class.javaPrimitiveType!!,
            Float::class.javaPrimitiveType!!,
            Float::class.javaPrimitiveType!!,
        ).newInstance(
            modelFile,
            lexicon ?: "",
            tokens,
            dataDir ?: "",
            dictDir ?: "",
            0.667f,
            0.8f,
            1.0f,
        )
        val model = Class.forName(CLASS_MODEL_CONFIG).getConstructor(
            vits.javaClass,
            Class.forName(CLASS_MATCHA_CONFIG),
            Class.forName(CLASS_KOKORO_CONFIG),
            Class.forName(CLASS_KITTEN_CONFIG),
            Int::class.javaPrimitiveType!!,
            Boolean::class.javaPrimitiveType!!,
            String::class.java,
        ).newInstance(
            vits,
            null,
            null,
            null,
            numThreads.coerceIn(1, 8),
            false,
            "cpu",
        )
        Class.forName(CLASS_TTS_CONFIG).getConstructor(
            model.javaClass,
            String::class.java,
            String::class.java,
            Int::class.javaPrimitiveType!!,
            Float::class.javaPrimitiveType!!,
        ).newInstance(model, "", "", 1, 0.2f)
    } catch (error: Throwable) {
        Log.w(TAG, "config build failed type=" + error.javaClass.simpleName)
        null
    }

    /** 反射调私有 newFromFile；失败返回 0。 */
    private fun newFromFile(config: Any): Long = try {
        val clazz = Class.forName(CLASS_OFFLINE_TTS)
        val method = clazz.getDeclaredMethod("newFromFile", Class.forName(CLASS_TTS_CONFIG))
        method.isAccessible = true
        (method.invoke(null, config) as? Long) ?: 0L
    } catch (error: Throwable) {
        Log.w(TAG, "newFromFile failed type=" + error.javaClass.simpleName)
        0L
    }

    /**
     * 加载语音包。
     *
     * 成功返回 [LoadOutcome.Loaded]，失败返回 [LoadOutcome.LoadFailure]（带稳定错误码）。
     */
    fun load(
        context: Context,
        packRoot: String,
        modelFile: String,
        tokens: String,
        lexicon: String?,
        dataDir: String?,
        dictDir: String?,
        numThreads: Int,
    ): LoadOutcome {
        if (!isNativeAvailable()) {
            return LoadOutcome.LoadFailure(
                TtsAudioSupport.ERROR_ENGINE_UNAVAILABLE,
                TtsAudioSupport.OFFLINE_REASON_NATIVE_MISSING,
            )
        }
        val (resolvedModel, resolvedTokens) = resolvePackFiles(packRoot, modelFile, tokens)
        if (!packFilesReady(packRoot, resolvedModel, resolvedTokens)) {
            return LoadOutcome.LoadFailure(TtsAudioSupport.ERROR_PACK_MISSING, "packFilesMissing")
        }
        val resolvedLexicon = if (!lexicon.isNullOrBlank()) {
            lexicon
        } else {
            val candidate = File(packRoot, "lexicon.txt")
            if (candidate.isFile) candidate.absolutePath else null
        }
        val config = buildConfig(
            modelFile = resolvedModel,
            tokens = resolvedTokens,
            lexicon = resolvedLexicon,
            dataDir = dataDir,
            dictDir = dictDir,
            numThreads = numThreads,
        ) ?: return LoadOutcome.LoadFailure(TtsAudioSupport.ERROR_PACK_LOAD, "configBuildFailed")

        // 路径 1：公开构造（AssetManager 非空），绝对路径能被认下来时这条最干净。
        tryPublicConstructor(context, config)?.let { return it }

        // 路径 2：反射私有 newFromFile（绝对路径唯一保证走通的那条）。
        val handle = newFromFile(config)
        if (handle == 0L) {
            return LoadOutcome.LoadFailure(TtsAudioSupport.ERROR_PACK_LOAD, "nativeRejectedConfig")
        }
        return attachHandle(handle, config, context)
    }

    private fun tryPublicConstructor(context: Context, config: Any): LoadOutcome? = try {
        val clazz = Class.forName(CLASS_OFFLINE_TTS)
        val ctor = clazz.getConstructor(AssetManager::class.java, Class.forName(CLASS_TTS_CONFIG))
        val instance = ctor.newInstance(context.applicationContext.assets, config)
        val ptr = readPtr(instance)
        if (ptr == 0L) {
            null
        } else {
            LoadOutcome.Loaded(instance, sampleRateOf(instance), speakersOf(instance))
        }
    } catch (error: Throwable) {
        Log.i(TAG, "asset ctor rejected type=" + error.javaClass.simpleName)
        null
    }

    private fun attachHandle(handle: Long, config: Any, context: Context): LoadOutcome = try {
        val clazz = Class.forName(CLASS_OFFLINE_TTS)
        val instance = allocateInstance(clazz)
        clazz.getDeclaredField("ptr").apply { isAccessible = true }.setLong(instance, handle)
        clazz.getDeclaredField("config").apply { isAccessible = true }.set(instance, config)
        LoadOutcome.Loaded(instance, sampleRateOf(instance), speakersOf(instance))
    } catch (error: Throwable) {
        NativeFileLogger.logNative(
            context,
            TAG,
            "ERROR",
            "event=tts.pack.loadFailed code=" + TtsAudioSupport.ERROR_PACK_LOAD +
                " type=" + error.javaClass.simpleName,
        )
        LoadOutcome.LoadFailure(TtsAudioSupport.ERROR_PACK_LOAD, "handleAttachFailed")
    }

    /** 读私有字段 ptr（0 表示 native 没建起来）。 */
    private fun readPtr(instance: Any): Long = runCatching {
        Class.forName(CLASS_OFFLINE_TTS)
            .getDeclaredField("ptr")
            .apply { isAccessible = true }
            .getLong(instance)
    }.getOrDefault(0L)

    private fun sampleRateOf(instance: Any): Int = runCatching {
        (Class.forName(CLASS_OFFLINE_TTS).getMethod("sampleRate").invoke(instance) as? Int) ?: 0
    }.getOrDefault(0)

    private fun speakersOf(instance: Any): Int = runCatching {
        (Class.forName(CLASS_OFFLINE_TTS).getMethod("numSpeakers").invoke(instance) as? Int) ?: 0
    }.getOrDefault(0)

    private fun allocateInstance(clazz: Class<*>): Any {
        val unsafeClass = Class.forName("sun.misc.Unsafe")
        val field = unsafeClass.getDeclaredField("theUnsafe").apply { isAccessible = true }
        val unsafe = field.get(null)
        val allocate = unsafeClass.getMethod("allocateInstance", Class::class.java)
        return allocate.invoke(unsafe, clazz)!!
    }

    /** 加载结果：成功带引擎句柄，失败带稳定错误码与短原因。 */
    sealed class LoadOutcome {
        /** instance 是 sherpa 的 OfflineTts 实例（只能通过反射调方法）。 */
        class Loaded(val instance: Any, val sampleRate: Int, val speakers: Int) : LoadOutcome()

        class LoadFailure(val errorCode: String, val reason: String) : LoadOutcome()
    }
}
