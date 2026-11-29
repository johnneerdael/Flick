package com.mossapps.flick.drm

/**
 * Per-attempt answer to one question: did this playback's Widevine session open
 * with decoded samples the app may read?
 *
 * Starts unknown, which is treated as protected. [record] is called only from
 * the real `ExoMediaDrm.openSession` result of the session that is about to
 * play. [reset] runs for every new track/player, so a previous session can never
 * lend its trust to a new one.
 */
internal class WidevineSessionTrust {
    @Volatile
    private var known = false

    @Volatile
    private var clear = false

    @Volatile
    var securityLevel: Int = 0
        private set

    val isClear: Boolean get() = known && clear

    val state: String
        get() = when {
            !known -> "unknown"
            clear -> "clear"
            else -> "secure"
        }

    fun record(secure: Boolean, level: Int) {
        clear = !secure
        known = true
        securityLevel = level
    }

    fun reset() {
        clear = false
        known = false
        securityLevel = 0
    }
}
