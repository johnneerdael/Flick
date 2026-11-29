package com.mossapps.flick.drm

import androidx.media3.common.C
import androidx.media3.common.MimeTypes

/**
 * The direct-USB decision for one decoded format, kept pure so the whole table
 * can be unit tested on the JVM.
 *
 * Returns null when the format may go to the engine's direct USB path, or the
 * human-readable reason it must stay on the mixer. Fail closed: every unknown
 * (trust, encoding, rate, depth) has a refusal.
 */
internal object DrmRoutePolicy {

    // Kept in step with rust/src/audio/external_pcm.rs.
    const val ENCODING_S16 = 16
    const val ENCODING_S24 = 24
    const val ENCODING_S32 = 32
    const val ENCODING_F32 = 100

    data class Request(
        val allowDirectUsb: Boolean,
        val trustClear: Boolean,
        val trustState: String,
        val sampleMimeType: String?,
        val pcmEncoding: Int,
        val sampleRate: Int,
        val channelCount: Int,
        val remapsChannels: Boolean,
        val sourceBitDepth: Int,
    )

    fun refusal(request: Request): String? {
        if (!request.allowDirectUsb) return "USB direct output is off"
        if (!request.trustClear) {
            return "Widevine session is ${request.trustState}; keeping the mixer"
        }
        if (request.sampleMimeType != MimeTypes.AUDIO_RAW) {
            return "Encoded passthrough is not a PCM path"
        }
        if (request.remapsChannels) return "The decoder requires channel remapping"
        if (request.channelCount !in 1..8) {
            return "Unsupported channel count ${request.channelCount}"
        }
        if (request.sampleRate <= 0) return "Unknown sample rate"
        val encoding = encodingOf(request.pcmEncoding) ?: return "Unsupported PCM encoding"
        val decodedBits = if (encoding == ENCODING_F32) 32 else encoding
        if (request.sourceBitDepth <= 0) return null
        if (request.sourceBitDepth <= decodedBits) return null
        return "Decoder output ($decodedBits-bit) is narrower than the source " +
            "(${request.sourceBitDepth}-bit)"
    }

    /** Python-style: our encoding id for a Media3 `pcmEncoding`, or null. */
    fun encodingOf(pcmEncoding: Int): Int? = when (pcmEncoding) {
        C.ENCODING_PCM_16BIT -> ENCODING_S16
        C.ENCODING_PCM_24BIT -> ENCODING_S24
        C.ENCODING_PCM_32BIT -> ENCODING_S32
        C.ENCODING_PCM_FLOAT -> ENCODING_F32
        else -> null
    }

    /** Bytes per sample on the wire for our encoding id, or 0. */
    fun bytesPerSample(encoding: Int): Int = when (encoding) {
        ENCODING_S16 -> 2
        ENCODING_S24 -> 3
        ENCODING_S32, ENCODING_F32 -> 4
        else -> 0
    }
}
