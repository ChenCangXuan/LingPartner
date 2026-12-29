package com.dshpartner.dshpartner.share

import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * `FileOpenPlugin` 的纯 JVM 路径、流式拷贝、目录打包与标准 MIME 映射助手。
 */
internal object FileOpenHelpers {

    internal const val SHARE_DIR = "open_files"
    internal const val SHARE_BUNDLE_DIR = "share_bundles"
    internal const val IO_BUFFER_BYTES = 64 * 1024

    internal const val MIME_ZIP = "application/zip"
    internal const val MIME_APK = "application/vnd.android.package-archive"
    internal const val MIME_OCTET_STREAM = "application/octet-stream"

    private const val HEX_CHARS = "0123456789abcdef"
    private val ILLEGAL_FILE_NAME_CHARS = Regex("[/\\\\:*?\"<>|\\u0000-\\u001F\\u007F]")

    /**
     * 判断文件是否已经处于 FileProvider 共享目录根下（规范路径前缀匹配，防兄弟目录误判）。
     */
    internal fun isUnderAnyRoot(file: File, roots: List<File>): Boolean {
        val filePath = try {
            file.canonicalFile.toPath()
        } catch (_: Exception) {
            file.absoluteFile.toPath().normalize()
        }
        for (root in roots) {
            val rootPath = try {
                root.canonicalFile.toPath()
            } catch (_: Exception) {
                root.absoluteFile.toPath().normalize()
            }
            if (filePath.startsWith(rootPath)) {
                return true
            }
        }
        return false
    }

    /**
     * 清理文件名中的非法路径字符与控制字符，同时完整保留中文、Unicode 字符与扩展名。
     */
    internal fun sanitizeDisplayFileName(originalName: String): String {
        val trimmed = originalName.trim().replace(ILLEGAL_FILE_NAME_CHARS, "_")
        val collapsed = trimmed.replace(Regex("\\s+"), " ").trim(' ', '.')
        if (collapsed.isEmpty() || collapsed == "." || collapsed == "..") {
            return "file"
        }
        val dotIndex = collapsed.lastIndexOf('.')
        val hasExt = dotIndex > 0 && dotIndex < collapsed.length - 1
        val rawBase = if (hasExt) collapsed.substring(0, dotIndex) else collapsed
        val ext = if (hasExt) collapsed.substring(dotIndex) else ""
        val safeBase = rawBase.trim(' ', '.').ifEmpty { "file" }
        val maxBaseLen = (120 - ext.length).coerceAtLeast(16)
        val truncatedBase = if (safeBase.length > maxBaseLen) {
            safeBase.substring(0, maxBaseLen).trimEnd(' ', '.')
        } else {
            safeBase
        }.ifEmpty { "file" }
        return "$truncatedBase$ext"
    }

    /**
     * 准备可经 `FileProvider` 共享的文件：
     * - 已在共享目录根下：零拷贝直接返回源文件；
     * - 共享目录根外：拷贝到 `cacheDir/open_files/<指纹>/<保留中文原名>`，支持大文件流式拷贝与重复命中缓存。
     */
    internal fun prepareSharableFile(
        source: File,
        providerRoots: List<File>,
        cacheDir: File,
    ): FileOpenPlugin.PreparedShareFile? {
        if (isUnderAnyRoot(source, providerRoots)) {
            return FileOpenPlugin.PreparedShareFile(file = source, zeroCopy = true)
        }
        val stampKey = shortHexHash(
            "${source.absolutePath}|${source.length()}|${source.lastModified()}",
        )
        val bucketDir = File(File(cacheDir, SHARE_DIR), stampKey)
        if (!bucketDir.exists() && !bucketDir.mkdirs()) return null
        val targetName = sanitizeDisplayFileName(source.name)
        val target = File(bucketDir, targetName)
        if (target.exists() && target.length() == source.length()) {
            return FileOpenPlugin.PreparedShareFile(file = target, zeroCopy = false)
        }
        val tmp = File(bucketDir, "$targetName.part")
        transferZeroCopy(source, tmp)
        if (target.exists()) target.delete()
        return if (tmp.renameTo(target)) {
            FileOpenPlugin.PreparedShareFile(file = target, zeroCopy = false)
        } else {
            tmp.delete()
            null
        }
    }

    /**
     * 使用 NIO `FileChannel.transferTo`（Linux/Android 内核级 `sendfile` 零用户态拷贝）搬运大文件。
     */
    internal fun transferZeroCopy(source: File, destination: File) {
        FileInputStream(source).channel.use { src ->
            FileOutputStream(destination).channel.use { dst ->
                val size = src.size()
                var position = 0L
                while (position < size) {
                    val moved = src.transferTo(position, size - position, dst)
                    if (moved <= 0L) break
                    position += moved
                }
            }
        }
    }

    /**
     * 将源文件流式写入目标目录并自动解决重名冲突（用于 API 28 及以下 `Downloads` 落盘与单测）。
     */
    internal fun copyFileToDirectory(
        source: File,
        targetDir: File,
        displayName: String,
    ): File? {
        if (!targetDir.exists() && !targetDir.mkdirs()) return null
        val safeName = sanitizeDisplayFileName(displayName)
        val target = resolveUniqueTargetFile(targetDir, safeName)
        val tmp = File(targetDir, ".${target.name}.part")
        transferZeroCopy(source, tmp)
        return if (tmp.renameTo(target)) {
            target
        } else {
            tmp.delete()
            null
        }
    }

    internal fun resolveUniqueTargetFile(dir: File, fileName: String): File {
        val first = File(dir, fileName)
        if (!first.exists()) return first
        val dotIndex = fileName.lastIndexOf('.')
        val hasExt = dotIndex > 0 && dotIndex < fileName.length - 1
        val base = if (hasExt) fileName.substring(0, dotIndex) else fileName
        val ext = if (hasExt) fileName.substring(dotIndex) else ""
        var index = 1
        while (index < 10_000) {
            val candidate = File(dir, "$base ($index)$ext")
            if (!candidate.exists()) return candidate
            index += 1
        }
        return File(dir, "$base-${System.currentTimeMillis()}$ext")
    }

    /** 把 [dir] 全量打成 `cacheDir/share_bundles/<保留中文名>-<stamp>.zip`。 */
    internal fun zipDirectory(cacheDir: File, dir: File): File? {
        val outDir = File(cacheDir, SHARE_BUNDLE_DIR)
        if (!outDir.exists() && !outDir.mkdirs()) return null
        val base = sanitizeDisplayFileName(dir.name).take(64)
        val stamp = "${dir.lastModified()}"
        val target = File(outDir, "$base-$stamp.zip")
        if (target.exists() && target.length() > 0L) return target
        val tmp = File(outDir, "$base-$stamp.zip.part")
        ZipOutputStream(tmp.outputStream().buffered()).use { zos ->
            val root = dir.toPath()
            dir.walkTopDown().forEach { f ->
                if (f == dir) return@forEach
                val rel = root.relativize(f.toPath()).toString().replace(File.separatorChar, '/')
                if (f.isDirectory) {
                    zos.putNextEntry(ZipEntry("$rel/"))
                    zos.closeEntry()
                } else {
                    zos.putNextEntry(ZipEntry(rel))
                    f.inputStream().buffered().use { it.copyTo(zos, bufferSize = IO_BUFFER_BYTES) }
                    zos.closeEntry()
                }
            }
        }
        if (target.exists()) target.delete()
        return if (tmp.renameTo(target)) target else null
    }

    private fun shortHexHash(input: String): String {
        val bytes = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
        val sb = StringBuilder(16)
        for (i in 0 until 8) {
            val v = bytes[i].toInt() and 0xFF
            sb.append(HEX_CHARS[v ushr 4])
            sb.append(HEX_CHARS[v and 0x0F])
        }
        return sb.toString()
    }

    /** 完整标准 MIME 映射表（纯 JVM 可测，不依赖 Android Framework 桩）。 */
    internal fun mimeOf(fileName: String): String? {
        val ext = fileName.substringAfterLast('.', "").lowercase()
        if (ext.isEmpty() || ext == fileName.lowercase()) return null
        return MIME_TABLE[ext]
    }

    private val MIME_TABLE: Map<String, String> = mapOf(
        // 文档与电子书
        "pdf" to "application/pdf",
        "doc" to "application/msword",
        "docx" to "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xls" to "application/vnd.ms-excel",
        "xlsx" to "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "ppt" to "application/vnd.ms-powerpoint",
        "pptx" to "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "odt" to "application/vnd.oasis.opendocument.text",
        "ods" to "application/vnd.oasis.opendocument.spreadsheet",
        "odp" to "application/vnd.oasis.opendocument.presentation",
        "rtf" to "application/rtf",
        "epub" to "application/epub+zip",
        // 文本、网页与代码
        "txt" to "text/plain",
        "log" to "text/plain",
        "md" to "text/markdown",
        "markdown" to "text/markdown",
        "html" to "text/html",
        "htm" to "text/html",
        "xhtml" to "application/xhtml+xml",
        "css" to "text/css",
        "csv" to "text/csv",
        "tsv" to "text/tab-separated-values",
        "json" to "application/json",
        "jsonl" to "application/x-ndjson",
        "xml" to "application/xml",
        "yaml" to "text/yaml",
        "yml" to "text/yaml",
        "toml" to "text/plain",
        "ini" to "text/plain",
        "cfg" to "text/plain",
        "conf" to "text/plain",
        "properties" to "text/plain",
        "js" to "text/javascript",
        "mjs" to "text/javascript",
        "cjs" to "text/javascript",
        "ts" to "text/plain",
        "tsx" to "text/plain",
        "jsx" to "text/plain",
        "dart" to "text/plain",
        "kt" to "text/plain",
        "kts" to "text/plain",
        "java" to "text/plain",
        "py" to "text/plain",
        "rb" to "text/plain",
        "go" to "text/plain",
        "rs" to "text/plain",
        "c" to "text/plain",
        "h" to "text/plain",
        "cpp" to "text/plain",
        "cc" to "text/plain",
        "hpp" to "text/plain",
        "cs" to "text/plain",
        "swift" to "text/plain",
        "sh" to "text/plain",
        "bash" to "text/plain",
        "zsh" to "text/plain",
        "ps1" to "text/plain",
        "bat" to "text/plain",
        "cmd" to "text/plain",
        "sql" to "text/plain",
        "gradle" to "text/plain",
        "diff" to "text/plain",
        "patch" to "text/plain",
        // 图片
        "jpg" to "image/jpeg",
        "jpeg" to "image/jpeg",
        "png" to "image/png",
        "webp" to "image/webp",
        "gif" to "image/gif",
        "heic" to "image/heic",
        "heif" to "image/heif",
        "bmp" to "image/bmp",
        "ico" to "image/x-icon",
        "svg" to "image/svg+xml",
        "tif" to "image/tiff",
        "tiff" to "image/tiff",
        "avif" to "image/avif",
        // 音频
        "mp3" to "audio/mpeg",
        "m4a" to "audio/mp4",
        "aac" to "audio/aac",
        "wav" to "audio/wav",
        "ogg" to "audio/ogg",
        "oga" to "audio/ogg",
        "opus" to "audio/opus",
        "flac" to "audio/flac",
        "wma" to "audio/x-ms-wma",
        "amr" to "audio/amr",
        "mid" to "audio/midi",
        "midi" to "audio/midi",
        // 视频
        "mp4" to "video/mp4",
        "m4v" to "video/mp4",
        "mov" to "video/quicktime",
        "mkv" to "video/x-matroska",
        "webm" to "video/webm",
        "avi" to "video/x-msvideo",
        "3gp" to "video/3gpp",
        "3g2" to "video/3gpp2",
        "wmv" to "video/x-ms-wmv",
        "flv" to "video/x-flv",
        // 压缩包与安装包
        "zip" to MIME_ZIP,
        "tar" to "application/x-tar",
        "gz" to "application/gzip",
        "tgz" to "application/gzip",
        "bz2" to "application/x-bzip2",
        "xz" to "application/x-xz",
        "7z" to "application/x-7z-compressed",
        "rar" to "application/vnd.rar",
        "apk" to MIME_APK,
        "jar" to "application/java-archive",
        "iso" to "application/x-iso9660-image",
        // 字体
        "ttf" to "font/ttf",
        "otf" to "font/otf",
        "woff" to "font/woff",
        "woff2" to "font/woff2",
    )
}
