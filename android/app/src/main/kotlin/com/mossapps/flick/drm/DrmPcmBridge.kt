package com.mossapps.flick.drm

/**
 * The engine's PCM input for a DRM session.
 *
 * Android's MediaDrm/Media3 stack owns the Widevine session and the decoder;
 * only decoded PCM crosses this bridge. The PCM joins the normal engine output
 * path, so the USB DAC transport, the bit-perfect policy and the mixer fallback
 * are the same ones local files use. Nothing here sees a key, a license or an
 * encrypted byte.
 *
 * All calls are made from the playback thread. `nativeStart` is deliberately not
 * called on the main thread: it may open the DAC and take a clock.
 */
internal object DrmPcmBridge {
    init {
        System.loadLibrary("rust_lib_flick_player")
    }

    /** Returns the engine's output rate, or 0 when it refused. */
    external fun nativeStart(
        sampleRate: Int,
        channels: Int,
        encoding: Int,
        allowDirectUsb: Boolean,
    ): Int

    external fun nativePause()

    external fun nativeResume()

    /** Returns the bytes accepted; 0 means retry the same buffer. */
    external fun nativeWrite(data: ByteArray): Int

    external fun nativeFlush(): Boolean

    external fun nativeFinish(): Boolean

    external fun nativeStop()

    /** Audible position in microseconds, or -1 when there is no progress. */
    external fun nativePositionUs(): Long

    external fun nativeDirectActive(): Boolean
}
