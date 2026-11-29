package com.mossapps.flick.drm

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Base64
import androidx.media3.common.MimeTypes
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Dart-facing host for DRM playback. Process lifetime, like the player engine:
 * a track keeps playing when the activity is recreated.
 *
 * The Dart side resolves the manifest/license descriptor (Subsonic extension
 * fields) and says whether the user wants direct USB. Everything after that —
 * the Widevine session, the trust decision, decoding and the output route — is
 * native.
 */
internal object DrmPlaybackHost {
    private const val CHANNEL = "com.mossapps.flick/drm"
    private const val EVENT_CHANNEL = "com.mossapps.flick/drm_events"

    private val mainHandler = Handler(Looper.getMainLooper())
    private var player: DrmPlayer? = null
    private var eventChannel: MethodChannel? = null
    private var allowDirectUsb = true

    fun attach(context: Context, messenger: BinaryMessenger) {
        val appContext = context.applicationContext
        eventChannel = MethodChannel(messenger, EVENT_CHANNEL)
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            try {
                handle(appContext, call, result)
            } catch (error: Throwable) {
                result.error("DRM_ERROR", error.message ?: error.javaClass.simpleName, null)
            }
        }
    }

    private fun handle(context: Context, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                val descriptor = readDescriptor(call)
                allowDirectUsb = call.argument<Boolean>("allowDirectUsb") ?: true
                val autoPlay = call.argument<Boolean>("autoPlay") ?: true
                val startPositionMs = (call.argument<Number>("startPositionMs") ?: 0).toLong()
                stopPlayer()
                val created = DrmPlayer(context, descriptor, allowDirectUsb, ::emit)
                player = created
                created.prepare(startPositionMs, autoPlay)
                result.success(
                    mapOf(
                        "started" to true,
                        "allowDirectUsb" to allowDirectUsb,
                    ),
                )
            }
            "play" -> {
                player?.play()
                result.success(null)
            }
            "pause" -> {
                player?.pause()
                result.success(null)
            }
            "seek" -> {
                player?.seek((call.argument<Number>("positionMs") ?: 0).toLong())
                result.success(null)
            }
            "setVolume" -> {
                player?.setVolume((call.argument<Number>("volume") ?: 1).toFloat())
                result.success(null)
            }
            "setAllowDirectUsb" -> {
                allowDirectUsb = call.argument<Boolean>("allowDirectUsb") ?: true
                player?.setAllowDirectUsb(allowDirectUsb)
                result.success(null)
            }
            "stop" -> {
                stopPlayer()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun stopPlayer() {
        player?.stop()
        player = null
        emit(mapOf("event" to "stopped"))
    }

    private fun emit(event: Map<String, Any?>) {
        mainHandler.post {
            eventChannel?.invokeMethod("event", event)
        }
    }

    private fun readDescriptor(call: MethodCall): DrmDescriptor {
        val manifest = call.argument<String>("manifestUrl")
            ?: throw IllegalArgumentException("manifestUrl is required")
        val license = call.argument<String>("licenseUrl")
            ?: throw IllegalArgumentException("licenseUrl is required")
        val certificate = call.argument<String>("serviceCertificate")?.let { encoded ->
            runCatching { Base64.decode(encoded, Base64.DEFAULT) }.getOrNull()
        }
        return DrmDescriptor(
            manifestUrl = manifest,
            licenseUrl = license,
            manifestMime = call.argument<String>("manifestMime"),
            audioMime = call.argument<String>("audioMime") ?: MimeTypes.AUDIO_FLAC,
            title = call.argument<String>("title"),
            sourceBitDepth = call.argument<Int>("sourceBitDepth") ?: 0,
            headers = stringMap(call.argument<Any>("headers")),
            licenseHeaders = stringMap(call.argument<Any>("licenseHeaders")),
            serviceCertificate = certificate,
            multiSession = call.argument<Boolean>("multiSession") ?: false,
        )
    }

    private fun stringMap(value: Any?): Map<String, String> {
        val map = value as? Map<*, *> ?: return emptyMap()
        return map.entries
            .mapNotNull { (key, entry) ->
                val name = key as? String ?: return@mapNotNull null
                val text = entry as? String ?: return@mapNotNull null
                name to text
            }
            .toMap()
    }
}
