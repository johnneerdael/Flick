package com.mossapps.flick.drm

import android.content.Context
import android.media.AudioDeviceInfo
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import java.nio.ByteBuffer

/**
 * The decoder→output boundary for DRM playback.
 *
 * Decoded PCM goes either to the Flick engine (which owns the USB DAC transport,
 * the bit-perfect policy and the mixer fallback) or straight to Media3's
 * [DefaultAudioSink]. Direct is allowed only when all of these hold:
 *
 * - the actual Widevine session is proven clear (not protected, not unknown);
 * - the user asked for direct USB output;
 * - the decoder produced plain PCM, with at least the source's bit depth;
 * - the engine accepted the exact rate and channel count.
 *
 * Anything else keeps playing on the mixer. A wrong bit-perfect badge is worse
 * than a mixer fallback, so every refusal names its reason.
 */
@OptIn(UnstableApi::class)
internal class DrmPcmSink(
    context: Context,
    private val trust: WidevineSessionTrust,
    private val sourceBitDepth: Int,
    private val onRoute: (direct: Boolean, reason: String?) -> Unit,
) : AudioSink {

    private val mixer: AudioSink = DefaultAudioSink.Builder(context).build()

    private var listener: AudioSink.Listener? = null
    private var format: Format? = null
    private var bufferSize = 0
    private var outputChannels: IntArray? = null
    private var attributes: AudioAttributes = AudioAttributes.DEFAULT
    private var volume = 1f

    private var direct = false
    private var playing = false
    private var ended = false
    private var mixerConfigured = false
    private var refusal: String? = null
    private var anchorUs = AudioSink.CURRENT_POSITION_NOT_SET
    private var lastPositionUs = AudioSink.CURRENT_POSITION_NOT_SET
    private var endPositionUs = 0L
    private var positionAdvancing = false
    private var lastStallPositionUs = -1L
    private var lastStallSinceNs = 0L

    /** Set from the user's USB-DAC preference; changing it only affects the next configure. */
    @Volatile
    var allowDirectUsb: Boolean = true

    override fun setListener(listener: AudioSink.Listener) {
        this.listener = listener
        mixer.setListener(listener)
    }

    override fun setPlayerId(playerId: PlayerId?) {
        mixer.setPlayerId(playerId)
    }

    override fun setClock(clock: androidx.media3.common.util.Clock) {
        mixer.setClock(clock)
    }

    override fun supportsFormat(format: Format): Boolean =
        getFormatSupport(format) != AudioSink.SINK_FORMAT_UNSUPPORTED

    override fun getFormatSupport(format: Format): Int {
        if (format.sampleMimeType == MimeTypes.AUDIO_RAW) {
            val encoding = DrmRoutePolicy.encodingOf(format.pcmEncoding)
            if (encoding != null) return AudioSink.SINK_FORMAT_SUPPORTED_DIRECTLY
            return AudioSink.SINK_FORMAT_SUPPORTED_WITH_TRANSCODING
        }
        // Compressed input (FLAC/ALAC/AAC) must be decoded by the renderer.
        return mixer.getFormatSupport(format)
    }

    override fun configure(format: Format, bufferSize: Int, outputChannels: IntArray?) {
        stopDirect()
        this.format = format
        this.bufferSize = bufferSize
        this.outputChannels = outputChannels
        this.ended = false
        this.mixerConfigured = false
        this.refusal = refusalFor(format, outputChannels)
        if (refusal != null) {
            configureMixer()
            onRoute(false, refusal)
        }
        // Otherwise the engine is opened on the first buffer: opening it during
        // configure would start a source with no audio in it yet.
    }

    override fun play() {
        playing = true
        if (direct) DrmPcmBridge.nativeResume()
        mixer.play()
    }

    override fun pause() {
        playing = false
        if (direct) DrmPcmBridge.nativePause()
        mixer.pause()
    }

    override fun handleDiscontinuity() {
        if (direct) return
        mixer.handleDiscontinuity()
    }

    override fun handleBuffer(buffer: ByteBuffer, presentationTimeUs: Long, encodedAccessUnitCount: Int): Boolean {
        val format = this.format ?: return false
        if (!playing) return false
        if (!direct) {
            // A refused configure never touches the engine; replay the buffer on the mixer.
            if (refusal != null) return mixer.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
            if (!startDirect(format)) {
                return mixer.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount)
            }
        }
        val bytesPerFrame = bytesPerFrame(format)
        if (bytesPerFrame <= 0 || buffer.remaining() < bytesPerFrame) return false
        val aligned = buffer.remaining() - buffer.remaining() % bytesPerFrame
        if (aligned == 0) return true
        val start = buffer.position()
        val bytes = ByteArray(aligned)
        buffer.get(bytes)
        val accepted = DrmPcmBridge.nativeWrite(bytes)
        if (accepted <= 0) {
            // The engine queue is full; keep the bytes and let Media3 retry.
            buffer.position(start)
            failIfStalled()
            return false
        }
        buffer.position(start + accepted)
        if (anchorUs == AudioSink.CURRENT_POSITION_NOT_SET) anchorUs = presentationTimeUs
        val consumedFrames = accepted / bytesPerFrame
        endPositionUs = presentationTimeUs + consumedFrames * 1_000_000L / format.sampleRate
        lastPositionUs = endPositionUs
        return !buffer.hasRemaining()
    }

    override fun playToEndOfStream() {
        if (!direct) {
            mixer.playToEndOfStream()
            return
        }
        if (!ended) {
            ended = true
            DrmPcmBridge.nativeFinish()
        }
    }

    override fun isEnded(): Boolean {
        if (!direct) return mixer.isEnded
        if (!ended) return false
        val positionUs = DrmPcmBridge.nativePositionUs()
        if (positionUs < 0) return true
        return positionUs + END_TOLERANCE_US >= endRelativeUs()
    }

    override fun hasPendingData(): Boolean {
        if (!direct) return mixer.hasPendingData()
        if (!ended) return true
        val positionUs = DrmPcmBridge.nativePositionUs()
        return positionUs >= 0 && positionUs + END_TOLERANCE_US < endRelativeUs()
    }

    /** The end position relative to the source the engine started, so a seek
     *  (absolute presentation times, a fresh engine source) still ends. */
    private fun endRelativeUs(): Long {
        if (anchorUs == AudioSink.CURRENT_POSITION_NOT_SET) return 0L
        return (endPositionUs - anchorUs).coerceAtLeast(0L)
    }

    override fun getCurrentPositionUs(sourceEnded: Boolean): Long {
        if (!direct) return mixer.getCurrentPositionUs(sourceEnded)
        if (anchorUs == AudioSink.CURRENT_POSITION_NOT_SET) return lastPositionUs
        val positionUs = DrmPcmBridge.nativePositionUs()
        if (positionUs < 0) return lastPositionUs
        if (!positionAdvancing) {
            positionAdvancing = true
            listener?.onPositionAdvancing(System.currentTimeMillis())
        }
        return anchorUs + positionUs
    }

    override fun setPlaybackParameters(playbackParameters: PlaybackParameters) {
        mixer.setPlaybackParameters(playbackParameters)
    }

    override fun getPlaybackParameters(): PlaybackParameters =
        if (direct) PlaybackParameters.DEFAULT else mixer.playbackParameters

    override fun setSkipSilenceEnabled(skipSilenceEnabled: Boolean) {
        mixer.setSkipSilenceEnabled(skipSilenceEnabled)
    }

    override fun getSkipSilenceEnabled(): Boolean =
        if (direct) false else mixer.skipSilenceEnabled

    override fun setAudioAttributes(audioAttributes: AudioAttributes) {
        attributes = audioAttributes
        mixer.setAudioAttributes(audioAttributes)
    }

    override fun getAudioAttributes(): AudioAttributes = attributes

    override fun setAudioSessionId(audioSessionId: Int) {
        mixer.setAudioSessionId(audioSessionId)
    }

    override fun setAuxEffectInfo(auxEffectInfo: androidx.media3.common.AuxEffectInfo) {
        mixer.setAuxEffectInfo(auxEffectInfo)
    }

    override fun setPreferredDevice(preferredAudioDevice: AudioDeviceInfo?) {
        mixer.setPreferredDevice(preferredAudioDevice)
    }

    override fun setOutputStreamOffsetUs(outputStreamOffsetUs: Long) {
        mixer.setOutputStreamOffsetUs(outputStreamOffsetUs)
    }

    override fun getAudioTrackBufferSizeUs(): Long =
        if (direct) 100_000L else mixer.audioTrackBufferSizeUs

    override fun enableTunnelingV21() {
        if (!direct) mixer.enableTunnelingV21()
    }

    override fun disableTunneling() {
        if (!direct) mixer.disableTunneling()
    }

    override fun setOffloadMode(pcmOffloadMode: Int) {
        if (!direct) mixer.setOffloadMode(pcmOffloadMode)
    }

    override fun setOffloadDelayPadding(delayInFrames: Int, paddingInFrames: Int) {
        if (!direct) mixer.setOffloadDelayPadding(delayInFrames, paddingInFrames)
    }

    override fun setVolume(volume: Float) {
        this.volume = volume
        // Direct output has one volume authority (the DAC or the engine); Media3
        // ducking must not scale already-decoded samples a second time.
        mixer.setVolume(volume)
    }

    override fun flush() {
        if (direct) {
            DrmPcmBridge.nativeFlush()
            clearPosition()
        }
        mixer.flush()
    }

    override fun reset() {
        stopDirect()
        mixer.reset()
    }

    override fun release() {
        stopDirect()
        mixer.release()
    }

    private fun clearPosition() {
        anchorUs = AudioSink.CURRENT_POSITION_NOT_SET
        lastPositionUs = AudioSink.CURRENT_POSITION_NOT_SET
        endPositionUs = 0L
        positionAdvancing = false
        ended = false
        lastStallPositionUs = -1L
        lastStallSinceNs = 0L
    }

    /**
     * A full queue is normal for a moment. A queue that is still full after
     * seconds while the engine's position has not moved means nothing is
     * consuming it (DAC unplugged, engine failure). Report a sink error so the
     * player fails visibly instead of hanging with no sound.
     */
    private fun failIfStalled() {
        val positionUs = DrmPcmBridge.nativePositionUs()
        val now = System.nanoTime()
        if (positionUs != lastStallPositionUs) {
            lastStallPositionUs = positionUs
            lastStallSinceNs = now
            return
        }
        if (lastStallSinceNs != 0L && now - lastStallSinceNs > STALL_TIMEOUT_NS) {
            lastStallSinceNs = 0L
            listener?.onAudioSinkError(
                IllegalStateException("DRM PCM output stalled: the engine is consuming nothing"),
            )
        }
    }

    private fun stopDirect() {
        if (direct) DrmPcmBridge.nativeStop()
        direct = false
        clearPosition()
    }

    private fun startDirect(format: Format): Boolean {
        // Re-check the two authorities that can change between configure and the
        // first buffer (a user toggle, a re-opened session). Never start the
        // engine in its mixer mode and then call the route "direct".
        if (!allowDirectUsb) return refuse("USB direct output is off")
        if (!trust.isClear) {
            return refuse("Widevine session is ${trust.state}; keeping the mixer")
        }
        val encoding = DrmRoutePolicy.encodingOf(format.pcmEncoding)
            ?: return refuse("Unsupported PCM encoding")
        val rate = DrmPcmBridge.nativeStart(
            format.sampleRate,
            format.channelCount,
            encoding,
            true,
        )
        if (rate == 0) return refuse("The DAC cannot carry this PCM format")
        if (rate != format.sampleRate) {
            DrmPcmBridge.nativeStop()
            return refuse("Engine opened ${rate} Hz for a ${format.sampleRate} Hz source")
        }
        if (!DrmPcmBridge.nativeDirectActive()) {
            // The engine chose a mixer backend (no DAC, bit-perfect policy,
            // format gate). Its own answer is the authority for "direct".
            DrmPcmBridge.nativeStop()
            return refuse("The engine did not select the direct USB path")
        }
        direct = true
        mixerConfigured = false
        positionAdvancing = false
        if (playing) DrmPcmBridge.nativeResume()
        onRoute(true, null)
        return true
    }

    private fun refuse(reason: String): Boolean {
        refusal = reason
        stopDirect()
        configureMixer()
        onRoute(false, reason)
        return false
    }

    private fun configureMixer() {
        val format = this.format ?: return
        if (!mixerConfigured) {
            mixer.configure(format, bufferSize, outputChannels)
            mixer.setAudioAttributes(attributes)
            mixer.setVolume(volume)
            if (playing) mixer.play()
            mixerConfigured = true
        }
    }

    private fun refusalFor(format: Format, outputChannels: IntArray?): String? =
        DrmRoutePolicy.refusal(
            DrmRoutePolicy.Request(
                allowDirectUsb = allowDirectUsb,
                trustClear = trust.isClear,
                trustState = trust.state,
                sampleMimeType = format.sampleMimeType,
                pcmEncoding = format.pcmEncoding,
                sampleRate = format.sampleRate,
                channelCount = format.channelCount,
                remapsChannels = outputChannels != null,
                sourceBitDepth = sourceBitDepth,
            ),
        )

    private fun bytesPerFrame(format: Format): Int {
        val bytes = DrmRoutePolicy.bytesPerSample(
            DrmRoutePolicy.encodingOf(format.pcmEncoding) ?: return 0,
        )
        return bytes * format.channelCount
    }

    private companion object {
        /** How close the engine's position must get to the last written frame. */
        const val END_TOLERANCE_US = 200_000L

        /** A queue full this long with no engine progress is a dead output. */
        const val STALL_TIMEOUT_NS = 3_000_000_000L
    }
}
