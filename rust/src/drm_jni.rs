//! JNI entry points for PCM pushed from Android's DRM playback path.
//!
//! Kotlin owns the Widevine session and the decoder (Media3); it hands the
//! decoded samples here, where they join the engine's normal output path. The
//! calls are made from the playback thread, never the UI thread.

use jni::objects::{JByteArray, JObject};
use jni::sys::{jboolean, jint, jlong};
use jni::JNIEnv;

fn bool_of(value: jboolean) -> bool {
    value
}

/// Start a session. Returns the engine's output sample rate, or 0 when the
/// engine refused (rate/channel mismatch, no output). A 0 tells the caller to
/// keep its own mixer.
#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativeStart(
    _env: JNIEnv<'_>,
    _bridge: JObject<'_>,
    sample_rate: jint,
    channels: jint,
    encoding: jint,
    allow_direct_usb: jboolean,
) -> jint {
    let requested_rate = sample_rate.max(0) as u32;
    let requested_channels = channels.clamp(0, i32::from(u16::MAX)) as u16;
    let requested_encoding = encoding.max(0) as u16;
    match crate::audio::external_pcm::start(
        requested_rate,
        requested_channels,
        requested_encoding,
        bool_of(allow_direct_usb),
    ) {
        Ok(rate) => rate as jint,
        Err(error) => {
            log::warn!(
                "[DRM] external PCM start refused (rate={} channels={} encoding={} direct={}): {}",
                requested_rate,
                requested_channels,
                requested_encoding,
                bool_of(allow_direct_usb),
                error
            );
            0
        }
    }
}

/// Push PCM. Returns the bytes accepted; 0 means retry the same buffer.
#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativeWrite(
    mut env: JNIEnv<'_>,
    _bridge: JObject<'_>,
    data: JByteArray<'_>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let len = data.len(env)?;
        if len == 0 {
            return Ok(0);
        }
        let mut bytes = vec![0i8; len];
        data.get_region(env, 0, &mut bytes)?;
        // jbyte and u8 have the same layout; the region is a plain byte buffer.
        let bytes = unsafe { std::slice::from_raw_parts(bytes.as_ptr().cast::<u8>(), bytes.len()) };
        match crate::audio::external_pcm::push(bytes) {
            Ok(accepted) => Ok(accepted as jint),
            Err(error) => {
                log::warn!("[DRM] external PCM write refused: {}", error);
                Ok(0)
            }
        }
    })
    .resolve_with::<jni::errors::LogContextErrorAndDefault, _>(|| {
        "DRM external PCM write".to_string()
    })
}

/// Drop queued audio after a seek and continue on the same output.
#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativeFlush(
    _env: JNIEnv<'_>,
    _bridge: JObject<'_>,
) -> jboolean {
    match crate::audio::external_pcm::flush() {
        Ok(_) => true.into(),
        Err(error) => {
            log::warn!("[DRM] external PCM flush failed: {}", error);
            false.into()
        }
    }
}

/// End of stream: play out what is queued, then end the track.
#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativeFinish(
    _env: JNIEnv<'_>,
    _bridge: JObject<'_>,
) -> jboolean {
    match crate::audio::external_pcm::finish() {
        Ok(()) => true.into(),
        Err(error) => {
            log::warn!("[DRM] external PCM finish failed: {}", error);
            false.into()
        }
    }
}

/// Stop the session and the engine's output.
#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativeStop(
    _env: JNIEnv<'_>,
    _bridge: JObject<'_>,
) {
    crate::audio::external_pcm::stop();
}

/// Pause or resume the engine's output.
#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativePause(
    _env: JNIEnv<'_>,
    _bridge: JObject<'_>,
) {
    crate::audio::external_pcm::pause();
}

#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativeResume(
    _env: JNIEnv<'_>,
    _bridge: JObject<'_>,
) {
    crate::audio::external_pcm::resume();
}

/// Audible position in microseconds, from the engine (DAC latency adjusted on
/// the direct path).
#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativePositionUs(
    _env: JNIEnv<'_>,
    _bridge: JObject<'_>,
) -> jlong {
    match crate::api::audio_api::audio_get_progress() {
        Some(progress) => (progress.position_secs.max(0.0) * 1_000_000.0) as jlong,
        None => -1,
    }
}

/// Whether the session is currently writing to a USB DAC directly.
#[no_mangle]
pub extern "system" fn Java_com_mossapps_flick_drm_DrmPcmBridge_nativeDirectActive(
    _env: JNIEnv<'_>,
    _bridge: JObject<'_>,
) -> jboolean {
    crate::audio::external_pcm::direct_active().into()
}
