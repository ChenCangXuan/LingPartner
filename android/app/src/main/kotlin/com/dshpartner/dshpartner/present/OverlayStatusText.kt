package com.dshpartner.dshpartner.present

// Defensive bridge boundary. Dart owns public copy and never supplies raw tool output.
private val exportedOverlayStatus = setOf(
    "连接暂不可用", "暂时不可用", "正在唤醒", "正在重连", "遇到阻碍", "等你回答", "等你确认",
    "在回复", "在处理", "在想", "在等你输入", "在朗读", "在这里",
)

internal fun overlayStatusText(raw: String?): String? = raw?.takeIf(exportedOverlayStatus::contains)

internal fun overlayAccessibilityLabel(snapshot: PresentSnapshot?): String =
    listOfNotNull(snapshot?.displayName?.takeIf(String::isNotBlank) ?: "伙伴", snapshot?.overlayStatus).joinToString("，")

internal fun overlayNotificationIdentity(snapshot: PresentSnapshot?): List<Any?> = listOf(
    snapshot?.personaKey, snapshot?.packId, snapshot?.packRevision, snapshot?.avatarAsset,
    snapshot?.state, snapshot?.unavailableReason, snapshot?.overlayStatus,
)
