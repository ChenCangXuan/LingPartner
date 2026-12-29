package com.dshpartner.dshpartner.present

internal fun isMotionAllowed(
    interactive: Boolean,
    batterySaver: Boolean,
    animatorEnabled: Boolean,
): Boolean = interactive && !batterySaver && animatorEnabled
