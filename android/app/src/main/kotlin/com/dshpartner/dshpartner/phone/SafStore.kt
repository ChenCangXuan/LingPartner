package com.dshpartner.dshpartner.phone

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.util.Base64

/**
 * 目录树授权的记账（契约 06 §6.3.6 的三个 root）。
 *
 * ## 为什么是「用户选过的树」而不是固定目录
 *
 * `documents` 不是 `/sdcard/Documents`：Android 10 起应用拿不到任意路径，
 * 唯一合法的方式是 ACTION_OPEN_DOCUMENT_TREE 让用户亲手指定一棵树，再用
 * takePersistableUriPermission 把授权持久化。写死一个路径在多数设备上直接
 * SecurityException，而那个错误看起来像权限没给——用户会反复去设置页找，
 * 但那里没有这项权限可开。
 *
 * ## 授权失效不是异常，是状态
 *
 * 用户可以在系统设置里「撤销目录访问」，也可以把 SD 卡拔掉。这两种情况下
 * Uri 还在，但 openInputStream 抛 SecurityException / FileNotFoundException。
 * 契约 §6.3.1 要求这时返回 `permission_revoked:saf` 加「需重新选择目录」，
 * 且**不静默回落到别的目录**——回落会让模型以为它读的是用户指的那个目录。
 *
 * ## 持久化在哪里
 *
 * SharedPreferences 存 treeUri + displayName。不落数据库：这是「用户的一次
 * 选择」，不是业务数据，丢了只是让用户再选一次。
 */
class SafStore(
    private val context: Context,
    /**
     * 释放系统持久授权这一步。
     *
     * 抽成构造参数（**带默认值**，生产调用方 `SafStore(context)` 一行不改）只为让
     * 「系统侧抛 SecurityException 也要清记账」这条语义能在 JVM 单测里被钉住：
     * 真 `ContentResolver` 在单测里造不出来，见 [SafTreeLedger] 的头注释。
     */
    private val releaser: SafUriReleaser = SafUriReleaser { treeUri ->
        context.contentResolver.releasePersistableUriPermission(
            Uri.parse(treeUri),
            Intent.FLAG_GRANT_READ_URI_PERMISSION,
        )
    },
) {

    private val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /**
     * 所有已授权的树：[(treeId, treeUri, displayName, addedAt)]。
     *
     * 解析与宽容度全在 [SafTreeLedger.parse]（空串/非法 JSON/缺字段的行 → 跳过，不抛）。
     */
    fun trees(): List<SafTree> = SafTreeLedger.parse(prefs.getString(KEY_TREES, null))

    /**
     * 记一棵树。
     *
     * treeId 取 treeUri 的稳定摘要而不是自增序号：序号会在删除后重用，
     * 而 fileId 里嵌着 treeId——重用的序号会让旧 fileId 指向新的树。
     */
    fun remember(uri: Uri): SafTree {
        val existing = trees()
        val treeId = treeIdOf(uri)
        val name = displayNameOf(uri)
        val tree = SafTree(
            treeId = treeId,
            treeUri = uri.toString(),
            displayName = name,
            addedAt = Times.iso(java.time.Instant.now()),
        )
        persist(SafTreeLedger.upsert(existing, tree))
        return tree
    }

    fun find(treeId: String): SafTree? = trees().firstOrNull { it.treeId == treeId }

    /** `documents` 这个 root 用的就是「最近一次选的那棵树」。 */
    fun latest(): SafTree? = SafTreeLedger.latest(trees())

    /**
     * 撤销一棵树的授权（D91）：**系统持久授权与本机记账两边都撤**。
     *
     * 只清 SharedPreferences 是「本地说没选过、系统说还给着」——用户在系统设置里
     * 仍然能看到这个文件夹对本应用可读；只放系统授权不清记账，则下一次
     * [requireGrant] 发现授权没了、又悄悄 forget 一次，同一个状态前后读法不一致。
     *
     * `releasePersistableUriPermission` 对已经不持有的授权抛 `SecurityException`
     * （用户先在系统设置里撤了，或系统回收了）：那是「本来就没授权」，也就是目标
     * 状态已经成立，catch 住继续清记账——不能因为系统侧先失效就把本地脏记录留着。
     *
     * @return true 表示本机记账里有这棵树并被移除；false 表示 treeId 未知（无需撤）。
     */
    fun forgetTree(treeId: String): Boolean {
        val (remaining, revoked) = SafTreeLedger.revoke(trees(), treeId, releaser)
        if (revoked) persist(remaining)
        return revoked
    }

    /**
     * 打开一棵树的文档列表。
     *
     * 先确认授权仍在：takePersistableUriPermission 给的授权可以被用户撤掉，
     * 而 DocumentsContract 在授权失效时抛的是 SecurityException，与「权限没给」
     * 同一个类型——不先查一次就没法区分，只能笼统报错。
     */
    fun children(tree: SafTree, parentDocumentId: String? = null): List<Map<String, Any?>> {
        val resolver = context.contentResolver
        requireGrant(tree)
        val treeUri = Uri.parse(tree.treeUri)
        val documentId = parentDocumentId ?: DocumentsContract.getTreeDocumentId(treeUri)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, documentId)

        val result = mutableListOf<Map<String, Any?>>()
        try {
            resolver.query(
                childrenUri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    DocumentsContract.Document.COLUMN_MIME_TYPE,
                    DocumentsContract.Document.COLUMN_SIZE,
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                ),
                null,
                null,
                null,
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    val docId = cursor.getString(0)
                    val name = cursor.getString(1) ?: ""
                    val mime = cursor.getString(2) ?: ""
                    val size = if (cursor.isNull(3)) 0L else cursor.getLong(3)
                    val modified = if (cursor.isNull(4)) 0L else cursor.getLong(4)
                    val isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR
                    result.add(
                        mapOf(
                            "fileId" to SafIds.encode(tree.treeId, docId),
                            "name" to name,
                            "root" to "safTree",
                            "size" to size,
                            "modifiedAt" to if (modified > 0) Times.isoFromMillis(modified) else null,
                            "mime" to mime,
                            "isDirectory" to isDir,
                            "treeId" to tree.treeId,
                            "treeName" to tree.displayName,
                        ),
                    )
                }
            }
        } catch (error: SecurityException) {
            forget(tree.treeId)
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.SAF,
                "目录授权已失效，需重新选择目录：${PhoneCapability.hint(PhoneCapability.SAF)}",
            )
        } catch (error: java.io.FileNotFoundException) {
            forget(tree.treeId)
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.SAF,
                "目录已不可用（可能被移除），需重新选择目录：${PhoneCapability.hint(PhoneCapability.SAF)}",
            )
        }
        return result
    }

    fun openStream(tree: SafTree, documentId: String): java.io.InputStream {
        requireGrant(tree)
        val uri = DocumentsContract.buildDocumentUriUsingTree(Uri.parse(tree.treeUri), documentId)
        return try {
            context.contentResolver.openInputStream(uri)
                ?: throw PhoneFailure.notFound("打不开这个文件")
        } catch (error: SecurityException) {
            forget(tree.treeId)
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.SAF,
                "目录授权已失效，需重新选择目录：${PhoneCapability.hint(PhoneCapability.SAF)}",
            )
        } catch (error: java.io.FileNotFoundException) {
            forget(tree.treeId)
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.SAF,
                "目录已不可用（可能被移除），需重新选择目录：${PhoneCapability.hint(PhoneCapability.SAF)}",
            )
        }
    }

    /**
     * 校验持久化授权还在。
     *
     * `persistedUriPermissions` 是唯一可信来源：SharedPreferences 里的记录
     * 只说明「用户曾经选过」，不说明「现在还能读」。
     */
    private fun requireGrant(tree: SafTree) {
        val uri = Uri.parse(tree.treeUri)
        val held = context.contentResolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission
        }
        if (!held) {
            forget(tree.treeId)
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.SAF,
                "目录授权已被撤销，需重新选择目录：${PhoneCapability.hint(PhoneCapability.SAF)}",
            )
        }
    }

    private fun forget(treeId: String) {
        persist(SafTreeLedger.remove(trees(), treeId))
    }

    private fun persist(trees: List<SafTree>) {
        prefs.edit().putString(KEY_TREES, SafTreeLedger.encode(trees)).apply()
    }

    private fun treeIdOf(uri: Uri): String {
        val treeDocumentId = runCatching { DocumentsContract.getTreeDocumentId(uri) }.getOrNull()
            ?: uri.toString()
        val digest = java.security.MessageDigest.getInstance("SHA-256")
            .digest(treeDocumentId.toByteArray(Charsets.UTF_8))
        return "tree_" + Base64.encodeToString(digest, Base64.NO_WRAP or Base64.URL_SAFE)
            .replace("=", "")
            .take(12)
    }

    private fun displayNameOf(uri: Uri): String {
        val treeDocumentId = runCatching { DocumentsContract.getTreeDocumentId(uri) }.getOrNull()
        if (treeDocumentId.isNullOrEmpty()) return uri.lastPathSegment ?: "目录"
        val tail = treeDocumentId.substringAfterLast(':').substringAfterLast('/')
        return tail.ifEmpty { treeDocumentId }
    }

    companion object {
        private const val PREFS = "phone.saf"
        private const val KEY_TREES = "phone.saf.trees"
    }
}

/** SAF 文件 ID 的编码（契约 A1：fileId 内含 treeId，调用方不必另传）。 */
object SafIds {
    private const val PREFIX = "fil_"

    fun encode(treeId: String, documentId: String): String {
        val raw = "$treeId|$documentId"
        return PREFIX + Base64.encodeToString(
            raw.toByteArray(Charsets.UTF_8),
            Base64.NO_WRAP or Base64.URL_SAFE,
        ).replace("=", "")
    }

    /** 返回 (treeId, documentId)；downloads 的文件没有 treeId，用 "downloads"。 */
    fun parse(value: String): Pair<String, String> {
        if (!value.startsWith(PREFIX)) {
            throw PhoneFailure.badArgument("fileId 必须以前缀 $PREFIX 开头")
        }
        val encoded = value.removePrefix(PREFIX)
        val decoded = runCatching {
            String(Base64.decode(encoded, Base64.NO_WRAP or Base64.URL_SAFE), Charsets.UTF_8)
        }.getOrNull() ?: throw PhoneFailure.badArgument("fileId 不是合法的 base64url")
        val separator = decoded.indexOf('|')
        if (separator <= 0) throw PhoneFailure.badArgument("fileId 缺少 treeId")
        return decoded.substring(0, separator) to decoded.substring(separator + 1)
    }

    /** downloads root 的文件用这个前缀（不指向任何 SAF 树）。 */
    fun encodeDownloads(rowId: Long): String {
        val raw = "downloads|$rowId"
        return PREFIX + Base64.encodeToString(
            raw.toByteArray(Charsets.UTF_8),
            Base64.NO_WRAP or Base64.URL_SAFE,
        ).replace("=", "")
    }
}

/**
 * 文档树的系统选择器。
 *
 * 必须在 Activity 里起（startActivityForResult），载体本身拿不到结果；
 * 所以这里只提供 Intent 构造与结果解析，宿主是 MainActivity 转发过来的。
 */
object SafPicker {
    const val REQUEST_CODE = 4311

    fun intent(): Intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
        addFlags(
            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
        )
    }

    /**
     * 落授权并记账。
     *
     * takePersistableUriPermission 必须在拿到 URI 之后立刻调用（Intent 的授权
     * 只在本次返回里有效），否则下次启动就没有读权限了。
     */
    fun accept(resolver: ContentResolver, store: SafStore, uri: Uri): SafTree {
        resolver.takePersistableUriPermission(
            uri,
            Intent.FLAG_GRANT_READ_URI_PERMISSION,
        )
        return store.remember(uri)
    }
}
