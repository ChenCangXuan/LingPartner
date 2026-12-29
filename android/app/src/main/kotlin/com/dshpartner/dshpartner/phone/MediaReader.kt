package com.dshpartner.dshpartner.phone

import android.Manifest
import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.util.Base64
import android.webkit.MimeTypeMap
import com.dshpartner.dshpartner.storage.StorageAccess
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap

/**
 * 纯 JVM 可测的相册原路径零拷贝解析器。
 *
 * 优先识别 `MediaStore.MediaColumns.DATA` 提供的真实绝对路径，次选
 * `RELATIVE_PATH + DISPLAY_NAME` 拼装路径，并校验 `canRead`（真实磁盘可读且无路径穿越）。
 */
object MediaDirectPathResolver {

    fun resolveReadablePath(
        dataPath: String?,
        relativePath: String?,
        displayName: String?,
        externalRoot: String = "/storage/emulated/0",
        canRead: (String) -> Boolean = { path ->
            runCatching {
                val f = File(path)
                f.isFile && f.canRead()
            }.getOrDefault(false)
        },
    ): String? {
        val cleanedData = dataPath?.trim().orEmpty()
        if (cleanedData.startsWith("/") && !hasPathTraversal(cleanedData) && canRead(cleanedData)) {
            return cleanedData
        }
        val rel = relativePath?.trim()?.trimStart('/')?.trimEnd('/').orEmpty()
        val name = displayName?.trim()?.trimStart('/').orEmpty()
        if (rel.isNotEmpty() && name.isNotEmpty() && !hasPathTraversal(rel) && !hasPathTraversal(name)) {
            val root = externalRoot.trimEnd('/')
            val candidate = "$root/$rel/$name"
            if (canRead(candidate)) {
                return candidate
            }
        }
        return null
    }

    private fun hasPathTraversal(path: String): Boolean =
        path.split('/', '\\').any { it == ".." }
}

/**
 * 纯 JVM 可测的相册合并、时间回退、中英文截屏识别与稳定游标分页引擎。
 *
 * 分别从 `MediaStore.Images.Media` 与 `MediaStore.Video.Media` 读取候选行，
 * 统一按 `(takenMs DESC, id DESC, kind DESC)` 排序与游标切片。
 */
data class RawMediaRecord(
    val kind: String, // "i" or "v"
    val id: Long,
    val dateTakenMs: Long?,
    val dateAddedSec: Long,
    val mime: String,
    val width: Int,
    val height: Int,
    val size: Long,
    val album: String,
    val name: String,
    val uriString: String,
    val localFilePath: String? = null,
) {
    val effectiveTakenMs: Long
        get() = MediaQueryEngine.resolveTakenMillis(dateTakenMs, dateAddedSec)

    val addedMs: Long
        get() = if (dateAddedSec > 0L) dateAddedSec * 1000L else 0L

    val mediaId: String
        get() = MediaIds.encode(kind, id)
}

object MediaQueryEngine {

    private val SCREENSHOT_KEYWORDS = listOf("screenshot", "截屏", "截图")

    /**
     * 修复 `DATE_TAKEN` 为 null、`0` 或负数时回退 `DATE_ADDED * 1000L`，防止产出 `1970-01-01`。
     */
    fun resolveTakenMillis(dateTakenMs: Long?, dateAddedSec: Long): Long {
        if (dateTakenMs != null && dateTakenMs > 0L) return dateTakenMs
        if (dateAddedSec > 0L) return dateAddedSec * 1000L
        return 0L
    }

    /**
     * 同时识别英文 `screenshot` 与中文 `截屏` / `截图`（匹配文件名或相簿名）。
     */
    fun isScreenshotMedia(name: String?, album: String? = null): Boolean {
        val n = name.orEmpty()
        val a = album.orEmpty()
        return SCREENSHOT_KEYWORDS.any { kw ->
            n.contains(kw, ignoreCase = true) || a.contains(kw, ignoreCase = true)
        }
    }

    /**
     * 时间窗过滤：兼容拍摄时间与添加时间（任一落在 `[fromMs, toMs]` 内即保留）。
     */
    fun matchesTimeWindow(record: RawMediaRecord, fromMs: Long?, toMs: Long?): Boolean {
        if (fromMs == null && toMs == null) return true
        val taken = record.effectiveTakenMs
        val added = record.addedMs
        val takenOk = (fromMs == null || taken >= fromMs) && (toMs == null || taken <= toMs)
        val addedOk = added > 0L &&
            (fromMs == null || added >= fromMs) &&
            (toMs == null || added <= toMs)
        return takenOk || addedOk
    }

    val comparator: Comparator<RawMediaRecord> = Comparator { a, b ->
        val c1 = b.effectiveTakenMs.compareTo(a.effectiveTakenMs)
        if (c1 != 0) return@Comparator c1
        val c2 = b.id.compareTo(a.id)
        if (c2 != 0) return@Comparator c2
        b.kind.compareTo(a.kind)
    }

    /**
     * 合并图片与视频候选并按游标稳定分页。
     */
    fun mergeAndPage(
        candidates: List<RawMediaRecord>,
        limit: Int,
        fromMs: Long? = null,
        toMs: Long? = null,
        anchor: RawMediaRecord? = null,
        cursorPair: Pair<String, Long>? = null,
    ): Pair<List<RawMediaRecord>, String?> {
        val safeLimit = limit.coerceAtLeast(1)
        val filtered = candidates
            .asSequence()
            .filter { matchesTimeWindow(it, fromMs, toMs) }
            .distinctBy { it.mediaId }
            .sortedWith(comparator)
            .filter { item ->
                when {
                    anchor != null -> comparator.compare(anchor, item) < 0
                    cursorPair != null -> {
                        val (cKind, cId) = cursorPair
                        if (item.kind == cKind) item.id < cId else item.id <= cId
                    }
                    else -> true
                }
            }
            .take(safeLimit + 1)
            .toList()

        val hasMore = filtered.size > safeLimit
        val pageItems = if (hasMore) filtered.take(safeLimit) else filtered
        val nextCursor = if (hasMore && pageItems.isNotEmpty()) pageItems.last().mediaId else null
        return pageItems to nextCursor
    }
}

/**
 * 相册载体（契约 06 §6.3.5：双表查询 `MediaStore.Images` + `MediaStore.Video` + 零拷贝原路径直通 + 全盘目录兜底）。
 */
class MediaReader(private val context: Context) {

    fun list(limit: Int, cursor: String?, from: String?, to: String?): Map<String, Any?> {
        requirePermission()
        val parsedCursor = cursor?.takeIf { it.isNotEmpty() }?.let { MediaIds.parse(it) }
        val anchor = parsedCursor?.let { findById(it.first, it.second) }
        val fromMs = Times.parseIso(from)?.toEpochMilli()
        val toMs = Times.parseIso(to)?.toEpochMilli()

        val fetchSize = (limit.coerceIn(1, 100) * 3).coerceAtLeast(60)
        val (timeSql, timeArgs) = buildTimeWindowSql(fromMs, toMs)
        val combined = queryBothCollections(
            extraSelection = timeSql,
            extraArgs = timeArgs,
            perTableLimit = fetchSize,
            anchorTakenMs = anchor?.effectiveTakenMs,
        )
        val effectiveCandidates = if (combined.isEmpty() && isAllFilesGranted()) {
            scanFallbackMediaDirs(query = null, album = null)
        } else {
            combined
        }

        val (pageRows, nextCursor) = MediaQueryEngine.mergeAndPage(
            candidates = effectiveCandidates,
            limit = limit,
            fromMs = fromMs,
            toMs = toMs,
            anchor = anchor,
            cursorPair = parsedCursor,
        )
        return buildPageResponse(pageRows, nextCursor)
    }

    fun read(mediaId: String, includeOcr: Boolean, maxTextChars: Int): Map<String, Any?> {
        requirePermission()
        val (kind, id) = MediaIds.parse(mediaId)
        val record = findById(kind, id)
            ?: throw PhoneFailure.notFound("找不到这条媒体：$mediaId")
        return toMap(record) + mapOf(
            "includeOcr" to includeOcr,
            "ocrAvailable" to false,
            "text" to "",
            "maxTextChars" to maxTextChars,
        )
    }

    fun search(
        query: String,
        album: String?,
        from: String?,
        to: String?,
        limit: Int,
    ): Map<String, Any?> {
        requirePermission()
        val fromMs = Times.parseIso(from)?.toEpochMilli()
        val toMs = Times.parseIso(to)?.toEpochMilli()

        val sqlParts = mutableListOf<String>()
        val sqlArgs = mutableListOf<String>()
        sqlParts.add(
            "(${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ? OR ${MediaStore.MediaColumns.BUCKET_DISPLAY_NAME} LIKE ?)",
        )
        sqlArgs.add("%$query%")
        sqlArgs.add("%$query%")
        if (!album.isNullOrEmpty()) {
            sqlParts.add("${MediaStore.MediaColumns.BUCKET_DISPLAY_NAME} LIKE ?")
            sqlArgs.add("%$album%")
        }
        val (timeSql, timeArgs) = buildTimeWindowSql(fromMs, toMs)
        if (!timeSql.isNullOrEmpty()) {
            sqlParts.add("($timeSql)")
            sqlArgs.addAll(timeArgs)
        }

        val fetchSize = (limit.coerceIn(1, 100) * 3).coerceAtLeast(60)
        val combined = queryBothCollections(
            extraSelection = sqlParts.joinToString(" AND "),
            extraArgs = sqlArgs,
            perTableLimit = fetchSize,
            anchorTakenMs = null,
        )
        val extraScreenshotHits = if (
            combined.isEmpty() &&
            (query.contains("截图") || query.contains("截屏") || query.equals("screenshot", ignoreCase = true))
        ) {
            queryBothCollections(
                extraSelection = "(${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ? OR ${MediaStore.MediaColumns.BUCKET_DISPLAY_NAME} LIKE ?)",
                extraArgs = listOf("%screenshot%", "%Screenshots%"),
                perTableLimit = fetchSize,
                anchorTakenMs = null,
            )
        } else {
            emptyList()
        }

        val mediaHits = combined + extraScreenshotHits
        val effectiveCandidates = if (mediaHits.isEmpty() && isAllFilesGranted()) {
            scanFallbackMediaDirs(query = query, album = album)
        } else {
            mediaHits
        }

        val (pageRows, nextCursor) = MediaQueryEngine.mergeAndPage(
            candidates = effectiveCandidates,
            limit = limit,
            fromMs = fromMs,
            toMs = toMs,
        )
        return buildPageResponse(pageRows, nextCursor)
    }

    /**
     * 读取媒体原始字节（具备可读原路径时直接按原路径流式读取，不拷贝至私有缓存）。
     */
    fun bytes(mediaId: String, maxBytes: Int): Map<String, Any?> {
        requirePermission()
        val (kind, id) = MediaIds.parse(mediaId)
        val record = findById(kind, id)
            ?: throw PhoneFailure.notFound("找不到这条媒体：$mediaId")

        val localPath = record.localFilePath ?: fallbackPathCache[id]
        val stream = try {
            if (!localPath.isNullOrEmpty() && File(localPath).let { it.isFile && it.canRead() }) {
                FileInputStream(File(localPath))
            } else {
                context.contentResolver.openInputStream(uriOf(kind, id))
                    ?: throw PhoneFailure.notFound("打不开这条媒体：$mediaId")
            }
        } catch (_: SecurityException) {
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.MEDIA,
                PhoneCapability.hint(PhoneCapability.MEDIA),
            )
        }

        val buffer = ByteArrayOutputStream()
        stream.use { input ->
            val chunk = ByteArray(8192)
            var total = 0
            while (true) {
                val read = input.read(chunk)
                if (read <= 0) break
                total += read
                if (total > maxBytes) {
                    throw PhoneFailure(
                        "file_too_large",
                        "媒体文件超过 $maxBytes 字节上限，无法整体读取",
                    )
                }
                buffer.write(chunk, 0, read)
            }
        }
        val data = buffer.toByteArray()
        val safeName = record.name.ifBlank { "$mediaId.${if (kind == "v") "mp4" else "jpg"}" }
        val safeMime = record.mime.ifBlank { if (kind == "v") "video/mp4" else "image/jpeg" }
        return buildMap {
            put("mediaId", mediaId)
            put("name", safeName)
            put("mime", safeMime)
            put("size", data.size)
            put("base64", Base64.encodeToString(data, Base64.NO_WRAP))
            if (!localPath.isNullOrEmpty()) {
                put("path", localPath)
                put("zeroCopy", true)
            }
        }
    }

    private fun findById(kind: String, id: Long): RawMediaRecord? {
        if (id >= SYNTHETIC_FILE_ID_BASE) {
            val cachedPath = fallbackPathCache[id]
            if (cachedPath != null) {
                val f = File(cachedPath)
                if (f.isFile) return fileToRecord(f, f.parentFile?.name.orEmpty())
            }
            val rescanned = scanFallbackMediaDirs(query = null, album = null)
            return rescanned.firstOrNull { it.id == id && it.kind == kind }
        }
        val uri = collectionUriOf(kind)
        val rows = queryCollection(
            collectionUri = uri,
            kind = kind,
            selection = "${MediaStore.MediaColumns._ID} = ?",
            selectionArgs = arrayOf(id.toString()),
            limit = 1,
        )
        return rows.firstOrNull()
    }

    private fun queryBothCollections(
        extraSelection: String?,
        extraArgs: List<String>,
        perTableLimit: Int,
        anchorTakenMs: Long?,
    ): List<RawMediaRecord> {
        val selBuilder = StringBuilder()
        val argsList = mutableListOf<String>()
        if (!extraSelection.isNullOrBlank()) {
            selBuilder.append("(").append(extraSelection).append(")")
            argsList.addAll(extraArgs)
        }
        if (anchorTakenMs != null && anchorTakenMs > 0L) {
            if (selBuilder.isNotEmpty()) selBuilder.append(" AND ")
            val anchorSec = (anchorTakenMs / 1000L) + 1L
            selBuilder.append(
                "((${MediaStore.MediaColumns.DATE_TAKEN} > 0 AND ${MediaStore.MediaColumns.DATE_TAKEN} <= ?) " +
                    "OR (${MediaStore.MediaColumns.DATE_TAKEN} IS NULL OR ${MediaStore.MediaColumns.DATE_TAKEN} <= 0) " +
                    "AND ${MediaStore.MediaColumns.DATE_ADDED} <= ?)",
            )
            argsList.add(anchorTakenMs.toString())
            argsList.add(anchorSec.toString())
        }
        val finalSel = selBuilder.toString().takeIf { it.isNotEmpty() }
        val finalArgs = argsList.takeIf { it.isNotEmpty() }?.toTypedArray()

        val images = runCatching {
            queryCollection(
                collectionUri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                kind = "i",
                selection = finalSel,
                selectionArgs = finalArgs,
                limit = perTableLimit,
            )
        }.getOrElse { error ->
            if (error is SecurityException) emptyList() else throw error
        }
        val videos = runCatching {
            queryCollection(
                collectionUri = MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                kind = "v",
                selection = finalSel,
                selectionArgs = finalArgs,
                limit = perTableLimit,
            )
        }.getOrElse { error ->
            if (error is SecurityException) emptyList() else throw error
        }
        return images + videos
    }

    @Suppress("DEPRECATION")
    private fun queryCollection(
        collectionUri: Uri,
        kind: String,
        selection: String?,
        selectionArgs: Array<String>?,
        limit: Int,
    ): List<RawMediaRecord> {
        val projectionCols = mutableListOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DATE_ADDED,
            MediaStore.MediaColumns.DATE_TAKEN,
            MediaStore.MediaColumns.MIME_TYPE,
            MediaStore.MediaColumns.WIDTH,
            MediaStore.MediaColumns.HEIGHT,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.BUCKET_DISPLAY_NAME,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.DATA,
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            projectionCols.add(MediaStore.MediaColumns.RELATIVE_PATH)
        }
        val projection = projectionCols.toTypedArray()
        val safeLimit = limit.coerceAtLeast(1)
        val sortExpr = "${MediaStore.MediaColumns.DATE_ADDED} DESC, ${MediaStore.MediaColumns._ID} DESC"

        val cursor = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val queryArgs = Bundle().apply {
                    if (!selection.isNullOrEmpty()) {
                        putString(ContentResolver.QUERY_ARG_SQL_SELECTION, selection)
                    }
                    if (selectionArgs != null) {
                        putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, selectionArgs)
                    }
                    putString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER, sortExpr)
                    putInt(ContentResolver.QUERY_ARG_LIMIT, safeLimit)
                }
                context.contentResolver.query(collectionUri, projection, queryArgs, null)
            } else {
                context.contentResolver.query(
                    collectionUri,
                    projection,
                    selection,
                    selectionArgs,
                    "$sortExpr LIMIT $safeLimit",
                )
            }
        } catch (_: SecurityException) {
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.MEDIA,
                PhoneCapability.hint(PhoneCapability.MEDIA),
            )
        }

        val externalRoot = runCatching { Environment.getExternalStorageDirectory()?.absolutePath }
            .getOrNull() ?: "/storage/emulated/0"
        val out = mutableListOf<RawMediaRecord>()
        cursor?.use { c ->
            val idIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
            val addedIdx = c.getColumnIndex(MediaStore.MediaColumns.DATE_ADDED)
            val takenIdx = c.getColumnIndex(MediaStore.MediaColumns.DATE_TAKEN)
            val mimeIdx = c.getColumnIndex(MediaStore.MediaColumns.MIME_TYPE)
            val widthIdx = c.getColumnIndex(MediaStore.MediaColumns.WIDTH)
            val heightIdx = c.getColumnIndex(MediaStore.MediaColumns.HEIGHT)
            val sizeIdx = c.getColumnIndex(MediaStore.MediaColumns.SIZE)
            val albumIdx = c.getColumnIndex(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)
            val nameIdx = c.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
            val dataIdx = c.getColumnIndex(MediaStore.MediaColumns.DATA)
            val relIdx = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                c.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH)
            } else {
                -1
            }

            while (c.moveToNext() && out.size < safeLimit) {
                val id = c.getLong(idIdx)
                val addedSec = if (addedIdx >= 0 && !c.isNull(addedIdx)) c.getLong(addedIdx) else 0L
                val takenMs = if (takenIdx >= 0 && !c.isNull(takenIdx)) c.getLong(takenIdx) else null
                val displayName = if (nameIdx >= 0) (c.getString(nameIdx) ?: "") else ""
                val rawData = if (dataIdx >= 0 && !c.isNull(dataIdx)) c.getString(dataIdx) else null
                val rawRel = if (relIdx >= 0 && !c.isNull(relIdx)) c.getString(relIdx) else null
                val directPath = MediaDirectPathResolver.resolveReadablePath(
                    dataPath = rawData,
                    relativePath = rawRel,
                    displayName = displayName,
                    externalRoot = externalRoot,
                )
                out.add(
                    RawMediaRecord(
                        kind = kind,
                        id = id,
                        dateTakenMs = takenMs,
                        dateAddedSec = addedSec,
                        mime = if (mimeIdx >= 0) (c.getString(mimeIdx) ?: "") else "",
                        width = if (widthIdx >= 0 && !c.isNull(widthIdx)) c.getInt(widthIdx) else 0,
                        height = if (heightIdx >= 0 && !c.isNull(heightIdx)) c.getInt(heightIdx) else 0,
                        size = if (sizeIdx >= 0 && !c.isNull(sizeIdx)) c.getLong(sizeIdx) else 0L,
                        album = if (albumIdx >= 0) (c.getString(albumIdx) ?: "") else "",
                        name = displayName,
                        uriString = uriOf(kind, id).toString(),
                        localFilePath = directPath,
                    ),
                )
            }
        }
        return out
    }

    /**
     * 当已开启「所有文件访问权限」而 MediaStore 索引为空时，兜底扫描标准相册目录并返回真实原路径。
     */
    private fun scanFallbackMediaDirs(query: String?, album: String?): List<RawMediaRecord> {
        val base = runCatching { Environment.getExternalStorageDirectory() }.getOrNull()
            ?: File("/storage/emulated/0")
        val roots = listOf(
            File(base, "DCIM"),
            File(base, "Pictures"),
            File(base, "Movies"),
        )
        val out = mutableListOf<RawMediaRecord>()
        val loweredQuery = query?.trim()?.lowercase()
        val loweredAlbum = album?.trim()?.lowercase()

        fun walk(dir: File, depth: Int) {
            if (depth > 4 || out.size >= MAX_FALLBACK_SCAN_FILES) return
            val children = runCatching { dir.listFiles() }.getOrNull() ?: return
            for (child in children) {
                if (out.size >= MAX_FALLBACK_SCAN_FILES) break
                val name = child.name
                if (name.startsWith(".")) continue
                if (child.isDirectory) {
                    walk(child, depth + 1)
                } else if (child.isFile && child.canRead() && isMediaFileName(name)) {
                    val albumName = child.parentFile?.name.orEmpty()
                    if (!loweredAlbum.isNullOrEmpty() && !albumName.lowercase().contains(loweredAlbum)) {
                        continue
                    }
                    if (!loweredQuery.isNullOrEmpty()) {
                        val hitName = name.lowercase().contains(loweredQuery)
                        val hitAlbum = albumName.lowercase().contains(loweredQuery)
                        val hitShot = (loweredQuery.contains("截图") || loweredQuery.contains("截屏")) &&
                            MediaQueryEngine.isScreenshotMedia(name, albumName)
                        if (!hitName && !hitAlbum && !hitShot) continue
                    }
                    out.add(fileToRecord(child, albumName))
                }
            }
        }

        for (r in roots) {
            if (r.isDirectory) walk(r, 0)
        }
        return out
    }

    private fun fileToRecord(file: File, albumName: String): RawMediaRecord {
        val ext = file.extension.lowercase()
        val isVideo = ext in VIDEO_EXTENSIONS
        val kind = if (isVideo) "v" else "i"
        val id = syntheticFileId(file.absolutePath)
        fallbackPathCache[id] = file.absolutePath
        val modMs = file.lastModified().coerceAtLeast(0L)
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            ?: if (isVideo) "video/mp4" else "image/jpeg"
        return RawMediaRecord(
            kind = kind,
            id = id,
            dateTakenMs = modMs,
            dateAddedSec = modMs / 1000L,
            mime = mime,
            width = 0,
            height = 0,
            size = file.length(),
            album = albumName,
            name = file.name,
            uriString = Uri.fromFile(file).toString(),
            localFilePath = file.absolutePath,
        )
    }

    private fun buildTimeWindowSql(fromMs: Long?, toMs: Long?): Pair<String?, List<String>> {
        if (fromMs == null && toMs == null) return null to emptyList()
        val clauses = mutableListOf<String>()
        val args = mutableListOf<String>()
        if (fromMs != null) {
            val fromSec = fromMs / 1000L
            clauses.add(
                "(${MediaStore.MediaColumns.DATE_TAKEN} >= ? OR ${MediaStore.MediaColumns.DATE_ADDED} >= ?)",
            )
            args.add(fromMs.toString())
            args.add(fromSec.toString())
        }
        if (toMs != null) {
            val toSec = (toMs / 1000L) + 1L
            clauses.add(
                "((${MediaStore.MediaColumns.DATE_TAKEN} > 0 AND ${MediaStore.MediaColumns.DATE_TAKEN} <= ?) " +
                    "OR ${MediaStore.MediaColumns.DATE_ADDED} <= ?)",
            )
            args.add(toMs.toString())
            args.add(toSec.toString())
        }
        return clauses.joinToString(" AND ") to args
    }

    private fun buildPageResponse(rows: List<RawMediaRecord>, nextCursor: String?): Map<String, Any?> {
        val items = rows.map { toMap(it) }
        val base = LinkedHashMap<String, Any?>()
        base["items"] = items
        base["nextCursor"] = nextCursor
        if (items.isEmpty() && !isAllFilesGranted()) {
            base["hint"] = EMPTY_GALLERY_HINT
        }
        return base
    }

    private fun toMap(record: RawMediaRecord): Map<String, Any?> = buildMap {
        put("mediaId", record.mediaId)
        put("uri", record.uriString)
        put("takenAt", Times.isoFromMillis(record.effectiveTakenMs))
        put("mime", record.mime)
        put("width", record.width)
        put("height", record.height)
        put("size", record.size)
        put("album", record.album)
        put("name", record.name)
        put(
            "flags",
            mapOf(
                "isVideo" to (record.kind == "v"),
                "isScreenshot" to MediaQueryEngine.isScreenshotMedia(record.name, record.album),
            ),
        )
        if (!record.localFilePath.isNullOrEmpty()) {
            put("path", record.localFilePath)
            put("zeroCopy", true)
        }
    }

    private fun collectionUriOf(kind: String): Uri =
        if (kind == "v") {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }

    private fun uriOf(kind: String, id: Long): Uri =
        ContentUris.withAppendedId(collectionUriOf(kind), id)

    private fun isAllFilesGranted(): Boolean =
        StorageAccess.isAllFilesAccessGranted(context)

    private fun requirePermission() {
        if (isAllFilesGranted()) return
        val granted = when {
            Build.VERSION.SDK_INT >= 34 ->
                PhoneCapability.hasPermission(context, Manifest.permission.READ_MEDIA_IMAGES) ||
                    PhoneCapability.hasPermission(context, Manifest.permission.READ_MEDIA_VIDEO) ||
                    PhoneCapability.hasPermission(context, Manifest.permission.READ_EXTERNAL_STORAGE) ||
                    PhoneCapability.hasPermission(context, "android.permission.READ_MEDIA_VISUAL_USER_SELECTED")
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ->
                PhoneCapability.hasPermission(context, Manifest.permission.READ_MEDIA_IMAGES) ||
                    PhoneCapability.hasPermission(context, Manifest.permission.READ_MEDIA_VIDEO) ||
                    PhoneCapability.hasPermission(context, Manifest.permission.READ_EXTERNAL_STORAGE)
            else ->
                PhoneCapability.hasPermission(context, Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        if (!granted) {
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.MEDIA,
                PhoneCapability.hint(PhoneCapability.MEDIA),
            )
        }
    }

    companion object {
        private const val MAX_FALLBACK_SCAN_FILES = 500
        private const val SYNTHETIC_FILE_ID_BASE = 1_000_000_000_000L

        const val EMPTY_GALLERY_HINT =
            "当前相册返回 0 条媒体。若手机中确有照片，请检查系统是否设为「仅允许访问选定的照片」或厂商「空白通行证」，也可在「设置 → 系统权限总览」开启「所有文件访问权限」后重试。"

        private val IMAGE_EXTENSIONS = setOf("jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp")
        private val VIDEO_EXTENSIONS = setOf("mp4", "mov", "mkv", "webm", "avi", "3gp", "m4v")
        private val fallbackPathCache = ConcurrentHashMap<Long, String>()

        private fun isMediaFileName(name: String): Boolean {
            val ext = name.substringAfterLast('.', "").lowercase()
            return ext in IMAGE_EXTENSIONS || ext in VIDEO_EXTENSIONS
        }

        fun syntheticFileId(absPath: String): Long {
            val digest = MessageDigest.getInstance("SHA-256").digest(absPath.toByteArray(Charsets.UTF_8))
            var hash = 0L
            for (i in 0 until 6) {
                hash = (hash shl 8) or (digest[i].toLong() and 0xFFL)
            }
            return SYNTHETIC_FILE_ID_BASE + (hash and 0x0000_FFFF_FFFF_FFFFL)
        }
    }
}

/** 媒体 ID 的前缀与解析（契约 A1）。 */
object MediaIds {
    private const val PREFIX = "med_"

    fun encode(kind: String, id: Long): String = "$PREFIX${kind}_$id"

    /** 返回 (kind, rowId)。 */
    fun parse(value: String): Pair<String, Long> {
        if (!value.startsWith(PREFIX)) {
            throw PhoneFailure.badArgument("mediaId 必须以前缀 $PREFIX 开头")
        }
        val body = value.removePrefix(PREFIX)
        val separator = body.indexOf('_')
        if (separator <= 0) throw PhoneFailure.badArgument("mediaId 缺少集合标记")
        val kind = body.substring(0, separator)
        if (kind != "i" && kind != "v") throw PhoneFailure.badArgument("mediaId 的集合标记只能是 i 或 v")
        val id = body.substring(separator + 1).toLongOrNull()
            ?: throw PhoneFailure.badArgument("mediaId 里的行号不是数字")
        return kind to id
    }
}
