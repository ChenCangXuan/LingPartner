package com.dshpartner.dshpartner.present

/** In-app cards and the Android overlay card are independent owners of one hidden pet. */
internal class OverlayOcclusion {
    private var appCard = false
    private var bubble = false
    val covered: Boolean get() = appCard || bubble
    fun setAppCard(next: Boolean): Boolean {
        val before = covered
        appCard = next
        return before != covered
    }
    fun setBubble(next: Boolean): Boolean {
        val before = covered
        bubble = next
        return before != covered
    }
}
