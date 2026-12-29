package com.dshpartner.dshpartner.present

internal data class OverlayArtFit(val scale: Float, val x: Float, val y: Float)

/** Move half the empty space to the far side, never the physical window or a visible pixel out of it. */
internal fun fitPaddedPortrait(
    width: Float, height: Float, box: Float, side: Dock.Side, blank: RailPadding,
): OverlayArtFit {
    val scale = minOf(box / width, box / height)
    val canvas = width * scale
    val centered = (box - canvas).coerceAtLeast(0f) / 2
    val x = if (side == Dock.Side.LEFT) centered - (centered + canvas * blank.left) / 2
        else centered + (centered + canvas * blank.right) / 2
    return OverlayArtFit(scale, x, (box - height * scale).coerceAtLeast(0f) / 2)
}

/** Whitespace-free trusted still is positioned inside the interaction window, not clipped by its edge. */
internal fun fitStaticPortrait(
    width: Float,
    height: Float,
    box: Float,
    side: Dock.Side,
    staticIdleArtwork: PresentSnapshot? = null,
): OverlayArtFit {
    val scale = minOf(box / width, box / height)
    val x = if (side == Dock.Side.LEFT) 0f else (box - width * scale).coerceAtLeast(0f)
    // This independently reviewed still has a full-width foreground desk.
    // It is not part of the body. Move only that revision's *idle still*;
    // the moving frames, other slots, other revisions and the touch target
    // remain unchanged. The conservative shift keeps the outline, hands and tail.
    val reviewed = staticIdleArtwork?.packId == "dafeiyu-core" &&
        staticIdleArtwork.packRevision == "75d2d6f9cd398be04b0880251d7ff4ca3e2fee1adebb28b871f24e8e59c0cd9a"
    val inset = if (!reviewed) 0f else if (side == Dock.Side.LEFT) -0.11f else 0.034f
    return OverlayArtFit(scale, x + box * inset, (box - height * scale).coerceAtLeast(0f) / 2)
}
