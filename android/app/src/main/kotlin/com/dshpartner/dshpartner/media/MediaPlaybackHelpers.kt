package com.dshpartner.dshpartner.media

import java.io.File
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

/**
 * 原生音视频纹理播放与后台单飞首帧抽帧的纯 JVM 辅助模块（总方案 §2.1 #4、P1-7）。
 */
internal object MediaPlaybackHelpers {

    internal const val DEFAULT_POSTER_MAX_EDGE = 512
    internal const val MAX_POSTER_CACHE_ENTRIES = 32
    internal const val MAX_POSTER_CACHE_BYTES = 8 * 1024 * 1024

    internal fun isValidLocalFile(path: String?): Boolean {
        if (path.isNullOrBlank()) return false
        val f = File(path)
        return f.isAbsolute && f.isFile && f.length() > 0L
    }

    internal fun clampSeekPosition(positionMs: Long, durationMs: Long): Long =
        positionMs.coerceIn(0L, maxOf(0L, durationMs))

    internal fun clampSpeed(value: Double?): Float {
        val raw = value ?: 1.0
        val finite = if (raw.isFinite()) raw else 1.0
        return finite.coerceIn(0.25, 4.0).toFloat()
    }

    internal fun normalizeRotation(degrees: Int): Int =
        when (val normalized = ((degrees % 360) + 360) % 360) {
            90, 180, 270 -> normalized
            else -> 0
        }

    internal fun computeDisplaySize(
        width: Int,
        height: Int,
        rotationDegrees: Int,
    ): Pair<Int, Int> {
        if (width <= 0 || height <= 0) return 0 to 0
        return if (normalizeRotation(rotationDegrees) % 180 == 0) {
            width to height
        } else {
            height to width
        }
    }

    internal fun computePosterSize(
        width: Int,
        height: Int,
        maxEdge: Int = DEFAULT_POSTER_MAX_EDGE,
    ): Pair<Int, Int> {
        val safeEdge = maxEdge.coerceIn(64, 1024)
        val longest = maxOf(1, width, height)
        val scale = minOf(1.0, safeEdge.toDouble() / longest.toDouble())
        return maxOf(1, (width * scale).roundToInt()) to
            maxOf(1, (height * scale).roundToInt())
    }

    internal fun cacheKeyFor(file: File, maxEdge: Int): String {
        val canonical = try {
            file.canonicalPath
        } catch (_: Exception) {
            file.absolutePath
        }
        return "$canonical|${file.length()}|${file.lastModified()}|$maxEdge"
    }

    /**
     * 按文件路径 + 文件元信息去重的后台单飞首帧抽帧缓存。
     *
     * 同一视频文件并发请求抽帧时只执行一次后台解码，所有等待方共享同一结果；
     * 已解码结果按有界 LRU 驻留，避免滚动卡片或反复进入预览重复触发 `MediaMetadataRetriever`。
     */
    internal class PosterSingleFlight(
        private val maxEntries: Int = MAX_POSTER_CACHE_ENTRIES,
        private val maxTotalBytes: Int = MAX_POSTER_CACHE_BYTES,
    ) {
        private val cache = LinkedHashMap<String, ByteArray>(16, 0.75f, true)
        private val inFlight = ConcurrentHashMap<String, CompletableFuture<ByteArray?>>()
        private var cachedBytes = 0

        @Synchronized
        internal fun getCached(key: String): ByteArray? = cache[key]

        @Synchronized
        internal fun putCached(key: String, bytes: ByteArray) {
            if (bytes.isEmpty() || bytes.size > maxTotalBytes) return
            val existing = cache.remove(key)
            if (existing != null) {
                cachedBytes -= existing.size
            }
            cache[key] = bytes
            cachedBytes += bytes.size
            while (cache.size > maxEntries || cachedBytes > maxTotalBytes) {
                val eldestKey = cache.keys.firstOrNull() ?: break
                val removed = cache.remove(eldestKey) ?: break
                cachedBytes -= removed.size
            }
        }

        @Synchronized
        internal fun clear() {
            cache.clear()
            cachedBytes = 0
        }

        @Synchronized
        internal fun cacheSize(): Int = cache.size

        @Synchronized
        internal fun totalCachedBytes(): Int = cachedBytes

        internal fun submit(
            key: String,
            executor: ExecutorService,
            decode: () -> ByteArray?,
        ): CompletableFuture<ByteArray?> {
            getCached(key)?.let { return CompletableFuture.completedFuture(it) }

            val created = AtomicBoolean(false)
            val future = inFlight.computeIfAbsent(key) {
                created.set(true)
                CompletableFuture<ByteArray?>()
            }
            if (!created.get()) {
                return future
            }
            try {
                executor.execute {
                    val bytes = try {
                        decode()
                    } catch (_: Throwable) {
                        null
                    }
                    if (bytes != null && bytes.isNotEmpty()) {
                        putCached(key, bytes)
                    }
                    inFlight.remove(key, future)
                    future.complete(bytes)
                }
            } catch (_: Throwable) {
                inFlight.remove(key, future)
                future.complete(null)
            }
            return future
        }
    }
}
