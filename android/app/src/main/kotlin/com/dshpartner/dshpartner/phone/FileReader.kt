package com.dshpartner.dshpartner.phone

import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.os.Build
import android.provider.MediaStore

/**
 * 文件载体（契约 06 §6.3.6 的载体表：SafReader / DocumentsContract + ACTION_OPEN_DOCUMENT_TREE）。
 *
 * ## 三个 root，三种完全不同的取法
 *
 * | root | 取法 | 为什么 |
 * |---|---|---|
 * | downloads | 只走 MediaStore.Downloads（要求 Android 10+） | 公共下载目录从 10 起不再是普通路径，直接拼 `/sdcard/Download` 会 EACCES；而 9- 上 MediaStore.Downloads 集合还不存在，故 9- 如实降级（见下） |
 * | documents | 用户选定的那棵 SAF 树 | 见 [SafStore] |
 * | safTree | 用户额外添加的树，按 treeId 指定 | 同上 |
 *
 * **不申请 MANAGE_EXTERNAL_STORAGE**（契约 §6.3.6 明确）：那是「所有文件访问」，
 * 应用商店会因此拒审，而且它换来的只是「少让用户点一次」。
 *
 * **也不自己拼公共存储路径**（`Environment` 的 public directory 取法）：
 * 那条路只有 9- 能走通，代价是把「下载目录在哪」这件事重新变成硬编码假设，
 * 而且与 MediaStore 的游标语义对不上（同一份文件会有两套 id）。9- 上
 * `downloads` 直接如实报 `permission_revoked:downloads` 并指向 `documents`
 * 树——降级要如实，不能装作有数据。
 *
 * ## 不写文件
 *
 * 这一族只有 list / read / search。写文件是不可逆动作，需要 handoff，不是
 * Worker 的日常能力。
 */
class FileReader(
    private val context: Context,
    private val saf: SafStore,
) {

    fun list(
        root: String,
        cursor: String?,
        limit: Int,
        extensions: List<String>?,
    ): Map<String, Any?> = when (root) {
        "downloads" -> listDownloads(cursor, limit, extensions)
        "documents" -> {
            val tree = saf.latest() ?: throw missingDocuments()
            listTree(tree, cursor, limit, extensions)
        }
        "safTree" -> {
            val tree = treeOf(cursor) ?: throw missingDocuments()
            listTree(tree, cursor, limit, extensions)
        }
        else -> throw PhoneFailure.badArgument("root 只能是 downloads / documents / safTree")
    }

    fun read(fileId: String, maxChars: Int, encoding: String): Map<String, Any?> {
        val (treeId, documentId) = SafIds.parse(fileId)
        val charset = runCatching { charset(encoding) }.getOrElse {
            throw PhoneFailure.badArgument("不支持的编码：$encoding")
        }
        val (name, mime, size, modifiedAt, bytes) = if (treeId == "downloads") {
            readDownload(documentId, maxChars, charset)
        } else {
            val tree = saf.find(treeId) ?: throw missingDocuments()
            readTree(tree, documentId, maxChars, charset)
        }
        val text = String(bytes, charset)
        return mapOf(
            "fileId" to fileId,
            "name" to name,
            "root" to if (treeId == "downloads") "downloads" else "safTree",
            "size" to size,
            "modifiedAt" to modifiedAt,
            "mime" to mime,
            "encoding" to encoding,
            "preview" to text.take(PREVIEW_CHARS),
            "text" to text,
            "truncated" to (size > text.toByteArray(charset).size),
        )
    }

    /** 原始字节（邮件附件用；文本读法会把二进制弄坏）。 */
    fun bytes(fileId: String, maxBytes: Int): Map<String, Any?> {
        val (treeId, documentId) = SafIds.parse(fileId)
        val stream = if (treeId == "downloads") {
            openDownload(documentId)
        } else {
            val tree = saf.find(treeId) ?: throw missingDocuments()
            saf.openStream(tree, documentId)
        }
        val buffer = java.io.ByteArrayOutputStream()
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
                        "文件超过 $maxBytes 字节上限，无法整体读取",
                    )
                }
                buffer.write(chunk, 0, read)
            }
        }
        val data = buffer.toByteArray()
        val name = nameOf(fileId)
        return mapOf(
            "fileId" to fileId,
            "name" to name,
            "mime" to mimeOfName(name),
            "size" to data.size,
            "base64" to android.util.Base64.encodeToString(data, android.util.Base64.NO_WRAP),
        )
    }

    fun search(
        query: String,
        root: String?,
        contentSearch: Boolean,
        limit: Int,
    ): Map<String, Any?> {
        val roots = when (root) {
            null, "" -> listOf("downloads", "documents")
            else -> listOf(root)
        }
        val lowered = query.lowercase()
        val hits = mutableListOf<Map<String, Any?>>()
        for (item in roots) {
            val rows = runCatching { list(item, null, SEARCH_SCAN_LIMIT, null) }.getOrNull()
                ?: continue
            val items = rows["items"] as? List<*> ?: continue
            for (entry in items) {
                if (hits.size >= limit) break
                val row = entry as? Map<*, *> ?: continue
                val name = row["name"]?.toString() ?: ""
                val matchedByName = name.lowercase().contains(lowered)
                var matchedByContent = false
                if (!matchedByName && contentSearch) {
                    val fileId = row["fileId"]?.toString()
                    if (fileId != null) {
                        matchedByContent = runCatching {
                            val read = read(fileId, SEARCH_CONTENT_CHARS, "utf-8")
                            (read["text"] as? String)?.lowercase()?.contains(lowered) == true
                        }.getOrDefault(false)
                    }
                }
                if (matchedByName || matchedByContent) {
                    // row 来自通道返回的 Map<*, *>，直接 + mapOf 会得到 Map<Any?, Any?>，
                    // 而通道只收 Map<String, Any?>。显式重建一遍键。
                    val hit = LinkedHashMap<String, Any?>()
                    for (cell in row.entries) {
                        hit[cell.key.toString()] = cell.value
                    }
                    hit["root"] = item
                    hit["matchedBy"] = if (matchedByName) "name" else "content"
                    hits.add(hit)
                }
            }
        }
        return mapOf("items" to hits.take(limit))
    }

    // ---- downloads -------------------------------------------------------

    private fun listDownloads(
        cursor: String?,
        limit: Int,
        extensions: List<String>?,
    ): Map<String, Any?> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val after = cursor?.takeIf { it.isNotEmpty() }?.let { SafIds.parse(it).second.toLongOrNull() }
            val selection = StringBuilder()
            val args = mutableListOf<String>()
            if (after != null) {
                selection.append("${MediaStore.Downloads._ID} < ?")
                args.add(after.toString())
            }
            val rows = mutableListOf<Map<String, Any?>>()
            try {
                context.contentResolver.query(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    arrayOf(
                        MediaStore.Downloads._ID,
                        MediaStore.Downloads.DISPLAY_NAME,
                        MediaStore.Downloads.MIME_TYPE,
                        MediaStore.Downloads.SIZE,
                        MediaStore.Downloads.DATE_MODIFIED,
                    ),
                    selection.toString().takeIf { it.isNotEmpty() },
                    args.takeIf { it.isNotEmpty() }?.toTypedArray(),
                    "${MediaStore.Downloads._ID} DESC",
                )?.use { row ->
                    while (row.moveToNext() && rows.size < limit * 4) {
                        val id = row.getLong(0)
                        val name = row.getString(1) ?: ""
                        if (!matchesExtensions(name, extensions)) continue
                        rows.add(
                            mapOf(
                                "fileId" to SafIds.encodeDownloads(id),
                                "name" to name,
                                "root" to "downloads",
                                "size" to row.getLong(3),
                                "modifiedAt" to Times.isoFromMillis(row.getLong(4) * 1000L),
                                "mime" to (row.getString(2) ?: ""),
                                "preview" to null,
                                "isDirectory" to false,
                            ),
                        )
                        if (rows.size >= limit) break
                    }
                }
            } catch (error: SecurityException) {
                throw PhoneFailure.permissionRevoked(
                    "downloads",
                    "需要读取下载目录的权限，或改用「选择文档目录」授权一棵树。",
                )
            }
            return page(rows, limit)
        }

        // Android 9 及以下没有 MediaStore.Downloads 集合，也**不拼公共存储路径**
        // （见类注释）：如实报权限不可用，并把用户指向 documents 树。
        throw downloadsUnsupported()
    }

    private fun readDownload(
        documentId: String,
        maxChars: Int,
        charset: java.nio.charset.Charset,
    ): Quadruple {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val id = documentId.toLongOrNull()
                ?: throw PhoneFailure.badArgument("downloads 的 fileId 里不是行号")
            val uri = ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, id)
            var name = ""
            var mime = ""
            var size = 0L
            var modified = 0L
            context.contentResolver.query(
                uri,
                arrayOf(
                    MediaStore.Downloads.DISPLAY_NAME,
                    MediaStore.Downloads.MIME_TYPE,
                    MediaStore.Downloads.SIZE,
                    MediaStore.Downloads.DATE_MODIFIED,
                ),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    name = cursor.getString(0) ?: ""
                    mime = cursor.getString(1) ?: ""
                    size = cursor.getLong(2)
                    modified = cursor.getLong(3) * 1000L
                }
            }
            if (name.isEmpty()) throw PhoneFailure.notFound("找不到这个下载文件")
            val bytes = context.contentResolver.openInputStream(uri)?.use { readCapped(it, maxChars * 4) }
                ?: throw PhoneFailure.notFound("打不开这个下载文件")
            return Quadruple(name, mime, size, Times.isoFromMillis(modified), bytes)
        }
        throw downloadsUnsupported()
    }

    private fun openDownload(documentId: String): java.io.InputStream {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val id = documentId.toLongOrNull()
                ?: throw PhoneFailure.badArgument("downloads 的 fileId 里不是行号")
            val uri = ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, id)
            return context.contentResolver.openInputStream(uri)
                ?: throw PhoneFailure.notFound("打不开这个下载文件")
        }
        throw downloadsUnsupported()
    }

    /**
     * 9- 的 downloads 降级：如实报不可用，不返空集合、不装作读到了。
     *
     * 提示里给出可执行的替代路径——用户选一棵文档树，`documents` root 就活了。
     */
    private fun downloadsUnsupported(): PhoneFailure = PhoneFailure.permissionRevoked(
        "downloads",
        "Android 9 及以下没有可用的下载目录通道，请用「选择文档目录」授权一棵树后改用 documents",
    )

    // ---- SAF 树 ----------------------------------------------------------

    private fun listTree(
        tree: SafTree,
        cursor: String?,
        limit: Int,
        extensions: List<String>?,
    ): Map<String, Any?> {
        val parentDocumentId = cursor?.takeIf { it.isNotEmpty() }?.let { SafIds.parse(it).second }
        val all = saf.children(tree, parentDocumentId)
        val filtered = if (extensions.isNullOrEmpty()) {
            all
        } else {
            all.filter { matchesExtensions(it["name"]?.toString() ?: "", extensions) }
        }
        return mapOf(
            "items" to filtered.take(limit),
            "nextCursor" to if (filtered.size > limit) filtered[limit]["fileId"] else null,
            "treeId" to tree.treeId,
            "treeName" to tree.displayName,
        )
    }

    private fun readTree(
        tree: SafTree,
        documentId: String,
        maxChars: Int,
        charset: java.nio.charset.Charset,
    ): Quadruple {
        val stream = saf.openStream(tree, documentId)
        val bytes = stream.use { readCapped(it, maxChars * 4) }
        var name = documentId.substringAfterLast('/')
        var mime = ""
        var size = bytes.size.toLong()
        var modified = 0L
        val uri = android.provider.DocumentsContract.buildDocumentUriUsingTree(
            Uri.parse(tree.treeUri),
            documentId,
        )
        runCatching {
            context.contentResolver.query(
                uri,
                arrayOf(
                    android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    android.provider.DocumentsContract.Document.COLUMN_MIME_TYPE,
                    android.provider.DocumentsContract.Document.COLUMN_SIZE,
                    android.provider.DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                ),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    name = cursor.getString(0) ?: name
                    mime = cursor.getString(1) ?: ""
                    if (!cursor.isNull(2)) size = cursor.getLong(2)
                    if (!cursor.isNull(3)) modified = cursor.getLong(3)
                }
            }
        }
        return Quadruple(
            name,
            mime,
            size,
            if (modified > 0) Times.isoFromMillis(modified) else null,
            bytes,
        )
    }

    private fun treeOf(cursor: String?): SafTree? {
        if (cursor.isNullOrEmpty()) return saf.latest()
        val treeId = runCatching { SafIds.parse(cursor).first }.getOrNull() ?: return saf.latest()
        return saf.find(treeId)
    }

    // ---- 辅助 ------------------------------------------------------------

    private fun page(rows: List<Map<String, Any?>>, limit: Int): Map<String, Any?> = mapOf(
        "items" to rows,
        "nextCursor" to if (rows.size >= limit && rows.isNotEmpty()) rows.last()["fileId"] else null,
    )

    private fun missingDocuments(): PhoneFailure = PhoneFailure.permissionRevoked(
        PhoneCapability.SAF,
        "还没选择过文档目录，需重新选择目录：${PhoneCapability.hint(PhoneCapability.SAF)}",
    )

    private fun matchesExtensions(name: String, extensions: List<String>?): Boolean {
        if (extensions.isNullOrEmpty()) return true
        val lowered = name.lowercase()
        return extensions.any { lowered.endsWith(".${it.lowercase().removePrefix(".")}") }
    }

    private fun nameOf(fileId: String): String {
        val (treeId, documentId) = runCatching { SafIds.parse(fileId) }.getOrNull()
            ?: return ""
        if (treeId == "downloads") {
            val read = runCatching { readDownload(documentId, 1, Charsets.UTF_8) }.getOrNull()
            return read?.name ?: ""
        }
        return documentId.substringAfterLast('/')
    }

    private fun charset(encoding: String): java.nio.charset.Charset = when (encoding.lowercase()) {
        "utf-8", "utf8" -> Charsets.UTF_8
        "gbk" -> java.nio.charset.Charset.forName("GBK")
        "utf-16", "utf16" -> Charsets.UTF_16
        else -> java.nio.charset.Charset.forName(encoding)
    }

    private fun mimeOfName(name: String): String =
        android.webkit.MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            ?: "application/octet-stream"

    private data class Quadruple(
        val name: String,
        val mime: String,
        val size: Long,
        val modifiedAt: String?,
        val bytes: ByteArray,
    )

    companion object {
        private const val PREVIEW_CHARS = 400
        private const val SEARCH_SCAN_LIMIT = 200
        private const val SEARCH_CONTENT_CHARS = 2000

        /** 逐块读的块大小（与 bytes() 一致）。 */
        const val CHUNK_BYTES = 8192

        /**
         * 读至多 limit 字节，超出的部分丢弃。
         *
         * 为什么不用 InputStream.readNBytes：它是 API 33 才有的方法，在 Android 12
         * 及以下会抛 NoSuchMethodError，整个文件工具在旧机上直接崩。这里用 8KB 块
         * 循环，语义与「读到上限为止」一致，且从 API 21 起可用。
         * 只依赖 JDK，纯 JVM 可测。
         */
        fun readCapped(stream: java.io.InputStream, limit: Int): ByteArray {
            if (limit <= 0) return ByteArray(0)
            val buffer = java.io.ByteArrayOutputStream()
            val chunk = ByteArray(CHUNK_BYTES)
            var remaining = limit
            while (remaining > 0) {
                val read = stream.read(chunk, 0, minOf(chunk.size, remaining))
                if (read <= 0) break
                buffer.write(chunk, 0, read)
                remaining -= read
            }
            return buffer.toByteArray()
        }
    }
}
