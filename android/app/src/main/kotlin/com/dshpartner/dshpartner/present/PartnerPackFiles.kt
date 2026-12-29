package com.dshpartner.dshpartner.present

import android.content.Context
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.InputStream

/**
 * 多角色外部包与尺寸偏好的原生端共享读取与资源打开点（契约 `01` §1.7.5、`08` §8.13）。
 *
 * 从 Flutter 同一份 `FlutterSharedPreferences` 读取当前启用的角色 packId 及尺寸档位，
 * 并解析对应 `<filesDir>/pets/<packId>/` 下的动画素材与 `seatViewport` 固定基准视口。
 */
internal object PartnerPackFiles {

    private const val FLUTTER_PREFS = "FlutterSharedPreferences"
    private const val PREF_ACTIVE_PACK = "flutter.partner.activePackId"
    private const val PREF_SEAT_SIZE = "flutter.partner.seatSize"
    private const val PREF_OVERLAY_SIZE = "flutter.partner.overlaySize"
    private const val FALLBACK_PACK_ID = "gemini"
    private const val RETIRED_PACK_ID = "dafeiyu-core"

    private fun flutterPrefs(context: Context) =
        context.getSharedPreferences(FLUTTER_PREFS, Context.MODE_PRIVATE)

    /** 解析当前应生效的角色 packId（优先偏好，其次已安装目录，最后兼容回落）。 */
    fun activePackId(context: Context): String {
        val snapshot = PartnerHostService.instance?.latestSnapshot()
        if (!snapshot?.personaKey.isNullOrBlank()) {
            if (snapshot?.packId == RETIRED_PACK_ID) return FALLBACK_PACK_ID
            return snapshot?.packId?.takeIf { it.matches(Regex("[A-Za-z0-9][A-Za-z0-9_-]{0,63}")) }
                ?: "_placeholder"
        }
        val preferred = flutterPrefs(context).getString(PREF_ACTIVE_PACK, null)?.trim()
        if (!preferred.isNullOrEmpty() && preferred != RETIRED_PACK_ID && externalPresentFor(context, preferred)) {
            return preferred
        }
        for (candidate in listOf(FALLBACK_PACK_ID, "dsh")) {
            if (externalPresentFor(context, candidate)) return candidate
        }
        val petsDir = File(context.filesDir, "pets")
        val firstValid = petsDir.listFiles()
            ?.filter { it.isDirectory && it.name != RETIRED_PACK_ID && !it.name.startsWith(".") }
            ?.sortedBy { it.name }
            ?.firstOrNull { File(it, "manifest.json").isFile }
            ?.name
        return firstValid ?: FALLBACK_PACK_ID
    }

    /**
     * 当前席位档位对应的**轻量对话席位直径**（dp）。
     *
     * ## 2026-11-22 改口径（契约 `08` §8.13，用户裁定 2026-11-21、数值 11-22 修订）
     *
     * 修前是 small 62 / medium 78 / else 96（默认 `large`），契约早已改成
     * 中 68（默认）/ 小 56 / 大 88，三档咬合量 6 / 5 / 8。原生这一份是
     * **与 Dart 侧 `PartnerSeatSize.composerDiameterDp` 并存的第二真源**，
     * 只在「还没收到快照」时兜底（见 `PartnerComposer.currentSeatDp`），
     * 但两处数值必须一致，否则冷启动第一帧会跳一下尺寸。
     *
     * **默认键从 `large` 改成 `medium`**：老用户从未设置过档位时存的是
     * 没有这个键，旧代码因此落到 `else -> 96f`（= 当时的 large）。契约把
     * 默认档改成 medium 68dp，所以这里必须一起改，否则「没设过档位的人」
     * 与「显式选了中档的人」看到两种尺寸。
     *
     * **wire 值不变**：仍然只认 `small` / `medium` / `large` 三个字符串，
     * 旧用户已存的偏好原样生效，只是物理尺寸按新契约换算。
     */
    fun readSeatSizeDp(context: Context): Float =
        when (flutterPrefs(context).getString(PREF_SEAT_SIZE, "medium")) {
            "small" -> 56f
            "large" -> 88f
            else -> 68f
        }

    // 显式选择的中档和首次使用的默认档数值相同，首字避让只调整后者。
    fun hasOverlaySizePreference(context: Context): Boolean =
        flutterPrefs(context).contains(PREF_OVERLAY_SIZE)

    fun readOverlaySizeDp(context: Context): Float =
        when (flutterPrefs(context).getString(PREF_OVERLAY_SIZE, "medium")) {
            "small" -> 72f
            "large" -> 116f
            else -> 96f
        }

    @Volatile
    private var cachedViewportPackId: String? = null

    @Volatile
    private var cachedViewportSpec: SeatViewportSpec = SeatViewportSpec()

    /** 读取当前激活外部包 `manifest.json` 的固定基准 `seatViewport`。 */
    fun readActiveSeatViewport(context: Context): SeatViewportSpec {
        val snapshot = PartnerHostService.instance?.latestSnapshot()
        if (snapshot != null && (!snapshot.personaKey.isNullOrBlank() || !snapshot.packId.isNullOrBlank())) {
            return snapshot.seatViewport
        }
        val packId = activePackId(context)
        if (cachedViewportPackId == packId) {
            return cachedViewportSpec
        }
        val manifest = File(externalRoot(context, packId), "manifest.json")
        if (!manifest.isFile) return SeatViewportSpec()
        val parsed = try {
            val obj = JSONObject(manifest.readText())
            val jsonVp = obj.optJSONObject("seatViewport")
            if (jsonVp != null) {
                SeatViewportSpec(
                    scale = jsonVp.optDouble("scale", 1.0).toFloat().coerceIn(0.5f, 4.0f),
                    anchorX = jsonVp.optDouble("anchorX", 0.5).toFloat().coerceIn(0f, 1f),
                    anchorY = jsonVp.optDouble("anchorY", 0.5).toFloat().coerceIn(0f, 1f),
                )
            } else {
                SeatViewportSpec()
            }
        } catch (_: Throwable) {
            SeatViewportSpec()
        }
        cachedViewportPackId = packId
        cachedViewportSpec = parsed
        return parsed
    }

    private fun externalRoot(context: Context, packId: String): String =
        "${context.filesDir.absolutePath}/pets/$packId/"

    private fun externalPresentFor(context: Context, packId: String): Boolean =
        File(externalRoot(context, packId) + "manifest.json").isFile

    /**
     * 打开一张 pack 素材：
     * 1. `assetPath` 已是绝对路径 → 直接读取文件；
     * 2. 相对路径 → 优先读取当前激活包私有目录；
     * 3. 兜底读取 APK 内 `_placeholder` asset。
     */
    fun open(context: Context, assetPath: String): InputStream {
        if (assetPath.startsWith("/")) {
            val direct = File(assetPath)
            if (direct.isFile) return FileInputStream(direct)
        }
        val cleanRel = assetPath.trimStart('/')
        val external = File(externalRoot(context, activePackId(context)) + cleanRel)
        if (external.isFile) return FileInputStream(external)
        return context.assets.open("flutter_assets/$cleanRel")
    }

    fun externalPresent(context: Context): Boolean =
        externalPresentFor(context, activePackId(context))
}
