package com.dshpartner.dshpartner.present

internal fun decodePresentSnapshot(raw: Map<String, Any?>?, protocolVersion: Int): PresentSnapshot? {
    if (raw == null) return null
    if (raw["protocolVersion"] != protocolVersion) return null
    val snapshot = raw["snapshot"] as? Map<*, *> ?: return null
    val state = PresentationState.fromWire(snapshot["state"] as? String) ?: return null
    val generation = (snapshot["generation"] as? Number)?.toInt() ?: return null
    val derivedAt = snapshot["derivedAt"] as? String ?: return null
    val millis = parseIso8601(derivedAt) ?: return null
    val reason = UnavailableReason.fromWire(snapshot["reason"] as? String)
    // 与 Dart 侧 `isValid` 同一条：unavailable 必须有 reason，其余不得有。
    if ((state == PresentationState.UNAVAILABLE) != (reason != null)) return null

    val slotKeys = mutableMapOf<String, String>()
    (raw["slotAssetKeys"] as? Map<*, *>)?.forEach { (k, v) ->
        if (k is String && v is String) slotKeys[k] = v
    }

    // 主题色（`07` §7.1.1 D1/D2）：Dart 算好下发，Kotlin 只消费。
    // **缺省为空 map**——旧版 Dart 发来的快照没有这个字段，
    // 那时保留 Kotlin 内置的兜底色（见 `PartnerComposer.applyTheme`）。
    val themeColors = mutableMapOf<String, String>()
    (raw["themeColors"] as? Map<*, *>)?.forEach { (k, v) ->
        if (k is String && v is String) themeColors[k] = v
    }

    // 动作池（`03` §3.10.3a）：**照 slotAssetKeys 的宽松写法**——
    // 类型不符只跳过该条，不整体返回 null。理由是动作池是可选增强：
    // 一条声明坏了不该让整张快照被丢弃（那会让宠物停在上一个状态）。
    val extraAnimations = mutableMapOf<String, ExtraAnimationSpec>()
    (raw["extraAnimations"] as? Map<*, *>)?.forEach { (k, v) ->
        if (k !is String || v !is Map<*, *>) return@forEach
        val path = v["path"] as? String ?: return@forEach
        extraAnimations[k] = ExtraAnimationSpec(
            assetPath = path,
            loop = v["loop"] == true,
        )
    }

    // 交接动画素材（07 §7.3.5；H7）：照 slotAssetKeys 的宽松写法——
    // 类型不符只跳过该条。空表表示没有可用交接素材，调用方必须退回瞬切。
    val handoffKeys = mutableMapOf<String, String>()
    (raw["handoffAssetKeys"] as? Map<*, *>)?.forEach { (k, v) ->
        if (k is String && v is String && v.isNotEmpty()) handoffKeys[k] = v
    }

    val rawVp = raw["seatViewport"] as? Map<*, *>
    val vpScale = (rawVp?.get("scale") as? Number)?.toFloat()?.coerceIn(0.5f, 4.0f) ?: 1.0f
    val vpAnchorX = (rawVp?.get("anchorX") as? Number)?.toFloat()?.coerceIn(0f, 1f) ?: 0.5f
    val vpAnchorY = (rawVp?.get("anchorY") as? Number)?.toFloat()?.coerceIn(0f, 1f) ?: 0.5f
    val seatViewport = SeatViewportSpec(scale = vpScale, anchorX = vpAnchorX, anchorY = vpAnchorY)
    // 席位直径兜底 **68f**（契约 `08` §8.13 的默认中档，2026-11-22 改口径）。
    // 修前是 96f，对应旧的 large 档——旧版 Dart 不发这个字段时，
    // 原生会画一个比 Flutter 侧大一圈的圆。
    val seatSizeDp = (raw["seatSizeDp"] as? Number)?.toFloat()?.coerceIn(48f, 140f) ?: 68f
    val overlaySizeDp = (raw["overlaySizeDp"] as? Number)?.toFloat()?.coerceIn(48f, 160f) ?: 96f
    val dragAction = (raw["dragAction"] as? String)?.takeIf { it.isNotBlank() }

    return PresentSnapshot(
        generation = generation,
        derivedAtMillis = millis,
        state = state,
        unavailableReason = reason,
        streaming = snapshot["streaming"] == true,
        desiredVisible = snapshot["desiredVisible"] != false,
        nameLine = snapshot["nameLine"] as? String,
        displayName = raw["displayName"] as? String,
        personaKey = snapshot["personaKey"] as? String,
        packId = snapshot["packId"] as? String,
        tier = (raw["tier"] as? String) ?: "animated",
        avatarAsset = raw["avatarAsset"] as? String,
        slotAssetKeys = slotKeys,
        themeColors = themeColors,
        extraAnimations = extraAnimations,
        handoffAssetKeys = handoffKeys,
        seatViewport = seatViewport,
        seatSizeDp = seatSizeDp,
        overlaySizeDp = overlaySizeDp,
        dragAction = dragAction,
        packRevision = (raw["packRevision"] as? String)?.takeIf { it.matches(Regex("[0-9a-fA-F]{1,64}")) },
        overlayStatus = overlayStatusText(raw["overlayStatus"] as? String),

    )
}

/**
 * 解析 ISO-8601 时间。
 *
 * **容忍无时区后缀**：Dart 的 `DateTime.toIso8601String()` 在本地时间下
 * 不带 `Z`（`2026-11-02T15:19:33.878222`），而 `Instant.parse` 严格要求
 * 带时区。首版只走 `Instant.parse`，于是 Dart 下发的每张快照都在这里
 * 被静默判非法丢弃——协调器说「就绪」，宠物却不显示。
 *
 * 兜底策略：无时区时按**本地时区**解释（那是 Dart 用本地时间时的真意）。
 */
private fun parseIso8601(text: String): Long? {
    // 快路径：带 Z 或偏移量的标准形态。
    try {
        return java.time.Instant.parse(text).toEpochMilli()
    } catch (_: Throwable) {
        // 落到慢路径。
    }
    return try {
        java.time.LocalDateTime.parse(text)
            .atZone(java.time.ZoneId.systemDefault())
            .toInstant()
            .toEpochMilli()
    } catch (_: Throwable) {
        null
    }
}
