package com.mossapps.flick.drm

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.drm.DefaultDrmSessionManager
import androidx.media3.exoplayer.drm.DrmSessionManager
import androidx.media3.exoplayer.drm.DrmSessionManagerProvider
import androidx.media3.exoplayer.drm.DummyExoMediaDrm
import androidx.media3.exoplayer.drm.ExoMediaDrm
import androidx.media3.exoplayer.drm.FrameworkMediaDrm
import androidx.media3.exoplayer.drm.HttpMediaDrmCallback
import androidx.media3.exoplayer.drm.MediaDrmCallback
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import java.util.UUID

/** What the Dart side resolved for one DRM track. Never contains keys. */
internal data class DrmDescriptor(
    val manifestUrl: String,
    val licenseUrl: String,
    val manifestMime: String?,
    val audioMime: String,
    val title: String?,
    val sourceBitDepth: Int,
    val headers: Map<String, String>,
    val licenseHeaders: Map<String, String>,
    val serviceCertificate: ByteArray?,
    val multiSession: Boolean,
)

internal fun interface DrmEvents {
    fun emit(event: Map<String, Any?>)
}

/**
 * One Widevine-protected track, played by Media3 and routed through [DrmPcmSink].
 *
 * The actual `MediaDrm` session is the only authority for whether the decoded
 * PCM is readable. Opening it at L3 is requested per playback (never globally),
 * and the sink starts without trust. A secure or unknown session therefore uses
 * the mixer and still plays.
 */
@OptIn(UnstableApi::class)
internal class DrmPlayer(
    private val context: Context,
    private val descriptor: DrmDescriptor,
    allowDirectUsb: Boolean,
    private val events: DrmEvents,
) : Player.Listener {

    private val trust = WidevineSessionTrust()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val sink = DrmPcmSink(
        context = context,
        trust = trust,
        sourceBitDepth = descriptor.sourceBitDepth,
        onRoute = { direct, reason ->
            events.emit(
                mapOf(
                    "event" to "route",
                    "direct" to direct,
                    "reason" to reason,
                    "trust" to trust.state,
                    "level" to trust.securityLevel,
                ),
            )
        },
    ).apply { this.allowDirectUsb = allowDirectUsb }

    private var player: ExoPlayer? = null
    private var positionTicker: Runnable? = null

    val isPlaying: Boolean get() = player?.isPlaying == true

    fun prepare(startPositionMs: Long, autoPlay: Boolean) {
        trust.reset()
        val drmManager = buildDrmSessionManager()
        val renderers = object : DefaultRenderersFactory(context) {
            override fun buildAudioSink(
                context: Context,
                enableFloatOutput: Boolean,
                enableAudioTrackPlaybackParams: Boolean,
            ): AudioSink = sink
        }
        val http = DefaultHttpDataSource.Factory()
            .setDefaultRequestProperties(descriptor.headers)
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(15_000)
            .setReadTimeoutMs(15_000)
        val mediaSourceFactory = DefaultMediaSourceFactory(http)
            .setDrmSessionManagerProvider(DrmSessionManagerProvider { drmManager })
        val item = MediaItem.Builder()
            .setUri(descriptor.manifestUrl)
            .apply { descriptor.manifestMime?.let { setMimeType(it) } }
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(descriptor.title ?: "")
                    .build(),
            )
            .setDrmConfiguration(
                MediaItem.DrmConfiguration.Builder(C.WIDEVINE_UUID)
                    .setLicenseUri(descriptor.licenseUrl)
                    .setLicenseRequestHeaders(descriptor.licenseHeaders)
                    .setMultiSession(descriptor.multiSession)
                    .setForceDefaultLicenseUri(true)
                    .build(),
            )
            .build()
        val exo = ExoPlayer.Builder(context)
            .setRenderersFactory(renderers)
            .setMediaSourceFactory(mediaSourceFactory)
            .build()
        exo.addListener(this)
        exo.setMediaItem(item, startPositionMs.coerceAtLeast(0))
        exo.prepare()
        exo.playWhenReady = autoPlay
        player = exo
        startPositionTicker()
        events.emit(
            mapOf(
                "event" to "started",
                "trust" to trust.state,
                "allowDirectUsb" to sink.allowDirectUsb,
            ),
        )
    }

    fun play() {
        player?.play()
    }

    fun pause() {
        player?.pause()
    }

    fun seek(positionMs: Long) {
        player?.seekTo(positionMs.coerceAtLeast(0))
    }

    fun setVolume(volume: Float) {
        player?.volume = volume.coerceIn(0f, 1f)
    }

    fun setAllowDirectUsb(enabled: Boolean) {
        sink.allowDirectUsb = enabled
    }

    fun stop() {
        stopPositionTicker()
        player?.let { exo ->
            exo.removeListener(this)
            exo.stop()
            exo.release()
        }
        player = null
        DrmPcmBridge.nativeStop()
        trust.reset()
    }

    override fun onPlaybackStateChanged(playbackState: Int) {
        events.emit(
            mapOf(
                "event" to "state",
                "state" to when (playbackState) {
                    Player.STATE_IDLE -> "idle"
                    Player.STATE_BUFFERING -> "buffering"
                    Player.STATE_READY -> "ready"
                    Player.STATE_ENDED -> "ended"
                    else -> "unknown"
                },
                "positionMs" to (player?.currentPosition ?: 0L),
                "durationMs" to (player?.duration ?: C.TIME_UNSET),
            ),
        )
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
        events.emit(
            mapOf(
                "event" to "playing",
                "playing" to isPlaying,
                "positionMs" to (player?.currentPosition ?: 0L),
            ),
        )
        if (isPlaying) startPositionTicker() else stopPositionTicker()
    }

    override fun onPlayerError(error: PlaybackException) {
        // Names only: no PSSH, license bytes, tokens or keys.
        events.emit(
            mapOf(
                "event" to "error",
                "code" to error.errorCodeName,
                "message" to (error.message ?: "DRM playback failed"),
                "trust" to trust.state,
                "level" to trust.securityLevel,
            ),
        )
    }

    private fun startPositionTicker() {
        if (positionTicker != null) return
        val ticker = object : Runnable {
            override fun run() {
                val exo = player ?: return
                events.emit(
                    mapOf(
                        "event" to "position",
                        "positionMs" to exo.currentPosition,
                        "durationMs" to exo.duration,
                        "bufferedMs" to exo.bufferedPosition,
                        "direct" to DrmPcmBridge.nativeDirectActive(),
                    ),
                )
                mainHandler.postDelayed(this, 250)
            }
        }
        positionTicker = ticker
        mainHandler.postDelayed(ticker, 250)
    }

    private fun stopPositionTicker() {
        positionTicker?.let { mainHandler.removeCallbacks(it) }
        positionTicker = null
    }

    private fun buildDrmSessionManager(): DrmSessionManager {
        val licenseHttp = DefaultHttpDataSource.Factory()
            .setDefaultRequestProperties(descriptor.headers + descriptor.licenseHeaders)
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(15_000)
            .setReadTimeoutMs(15_000)
        val keyCallback = HttpMediaDrmCallback(descriptor.licenseUrl, true, licenseHttp)
        val provisionHttp = DefaultHttpDataSource.Factory()
            .setDefaultRequestProperties(descriptor.headers)
            .setAllowCrossProtocolRedirects(true)
        val provisionCallback = HttpMediaDrmCallback(null, provisionHttp)
        val callback = object : MediaDrmCallback {
            override fun executeProvisionRequest(
                uuid: UUID,
                request: ExoMediaDrm.ProvisionRequest,
            ): ByteArray = provisionCallback.executeProvisionRequest(uuid, request)

            override fun executeKeyRequest(
                uuid: UUID,
                request: ExoMediaDrm.KeyRequest,
            ): ByteArray = keyCallback.executeKeyRequest(uuid, request)
        }
        val provider = ExoMediaDrm.Provider { uuid ->
            val framework = runCatching { FrameworkMediaDrm.newInstance(uuid) }.getOrNull()
                ?: return@Provider DummyExoMediaDrm.getInstance()
            val certificate = descriptor.serviceCertificate
            if (certificate != null) {
                val applied = runCatching {
                    framework.setPropertyByteArray("serviceCertificate", certificate)
                }
                if (applied.isFailure) {
                    framework.release()
                    return@Provider DummyExoMediaDrm.getInstance()
                }
            }
            ClearPcmMediaDrm(framework, trust, descriptor.audioMime) { secure, level ->
                events.emit(
                    mapOf(
                        "event" to "trust",
                        "trust" to trust.state,
                        "secure" to secure,
                        "level" to level,
                    ),
                )
            }
        }
        return DefaultDrmSessionManager.Builder()
            .setUuidAndExoMediaDrmProvider(C.WIDEVINE_UUID, provider)
            .setMultiSession(descriptor.multiSession)
            .build(callback)
    }

    /**
     * Asks for a session whose decoded samples the app may read, and records the
     * CDM's actual answer. It never turns an L1 refusal into a direct-USB attempt.
     */
    private class ClearPcmMediaDrm(
        private val delegate: ExoMediaDrm,
        private val trust: WidevineSessionTrust,
        private val audioMime: String,
        private val onTrust: (secure: Boolean, level: Int) -> Unit,
    ) : ExoMediaDrm by delegate {

        init {
            runCatching { delegate.setPropertyString("securityLevel", "L3") }
        }

        override fun openSession(): ByteArray {
            val session = delegate.openSession()
            val secure = runCatching {
                delegate.requiresSecureDecoder(session, audioMime)
            }.getOrDefault(true)
            // Media3 does not surface the session's level, but the CDM's
            // securityLevel property is the level it opened ("L1"/"L3").
            val level = runCatching { delegate.getPropertyString("securityLevel") }
                .getOrNull()
                ?.trim()
                ?.uppercase()
                ?.removePrefix("L")
                ?.toIntOrNull()
                ?: 0
            trust.record(secure, level)
            onTrust(secure, level)
            return session
        }
    }
}
