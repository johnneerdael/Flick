//! PCM produced outside the engine, played through the engine.
//!
//! DRM-protected content is decrypted and decoded by Android's MediaDrm/Media3
//! stack (the CDM keys never leave the platform). Only the decoded PCM is
//! readable when the session does not require a secure decoder, and that PCM
//! has to reach the same output the local decoders use. Rather than growing a
//! second USB transport, this module turns the caller's PCM into an ordinary
//! [`AudioSource`]: strategy selection, the direct USB path, bit-perfect policy,
//! the mixer fallback, volume and diagnostics all stay exactly as they are for
//! a local file.
//!
//! The caller pushes little-endian integer or float PCM; it is normalised to
//! the engine's interleaved `f32` with the same scaling the local decoder uses
//! (`i16 / 32768`, `i24 / 8388608`, `i32 / 2147483648`), so a DRM track decodes
//! to the same samples as the identical unencrypted file.

use crossbeam_channel::{bounded, Receiver, Sender, TrySendError};
use once_cell::sync::Lazy;
use parking_lot::Mutex;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

use super::decoder_handle::DecoderHandle;
use super::source::{AudioSource, PlaybackRange, SourceInfo, SourceProducer};

/// How many pushed chunks may wait for the source thread. Each chunk is what a
/// decoder hands over at once (tens of milliseconds); the `AudioSource` ring is
/// the real buffer, this only absorbs scheduling jitter.
const FEED_CAPACITY: usize = 48;

/// Sample layout of the bytes a caller pushes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PcmEncoding {
    /// Signed 16-bit little-endian, two bytes per sample.
    S16,
    /// Signed 24-bit little-endian, three bytes per sample (Media3 packed).
    S24,
    /// Signed 32-bit little-endian, four bytes per sample.
    S32,
    /// IEEE float little-endian, four bytes per sample.
    F32,
}

/// Encoding ids as the platform caller passes them (`dr_mossapps_flick_drm_PcmEncoding`).
pub const ENCODING_S16: u16 = 16;
pub const ENCODING_S24: u16 = 24;
pub const ENCODING_S32: u16 = 32;
pub const ENCODING_F32: u16 = 100;

impl PcmEncoding {
    pub fn from_id(id: u16) -> Option<Self> {
        match id {
            ENCODING_S16 => Some(Self::S16),
            ENCODING_S24 => Some(Self::S24),
            ENCODING_S32 => Some(Self::S32),
            ENCODING_F32 => Some(Self::F32),
            _ => None,
        }
    }

    pub fn bytes_per_sample(self) -> usize {
        match self {
            Self::S16 => 2,
            Self::S24 => 3,
            Self::S32 | Self::F32 => 4,
        }
    }

}

/// Convert little-endian PCM into the engine's interleaved `f32`, appending to
/// `out`. Returns the number of samples appended. A trailing partial sample is
/// ignored (the caller is expected to push whole frames).
pub fn to_f32(bytes: &[u8], encoding: PcmEncoding, out: &mut Vec<f32>) -> usize {
    let width = encoding.bytes_per_sample();
    let samples = bytes.len() / width;
    out.reserve(samples);
    for chunk in bytes.chunks_exact(width) {
        let value = match encoding {
            PcmEncoding::S16 => {
                i16::from_le_bytes([chunk[0], chunk[1]]) as f32 / 32_768.0
            }
            PcmEncoding::S24 => {
                // Sign-extend the packed 24-bit value into an i32.
                let raw = i32::from_le_bytes([chunk[0], chunk[1], chunk[2], 0]);
                (raw << 8 >> 8) as f32 / 8_388_608.0
            }
            PcmEncoding::S32 => {
                i32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]) as f32
                    / 2_147_483_648.0
            }
            PcmEncoding::F32 => f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]),
        };
        // A non-finite sample from a decoder must never poison the DSP chain.
        out.push(if value.is_finite() { value } else { 0.0 });
    }
    samples
}

enum Message {
    Samples(Vec<f32>),
    Finish,
}

/// The caller's end of a running session.
pub struct ExternalPcmFeed {
    tx: Sender<Message>,
    stop: Arc<AtomicBool>,
}

impl ExternalPcmFeed {
    /// Queue samples. False means the queue is full: the caller should retry
    /// with the same data rather than drop audio.
    pub fn push(&self, samples: Vec<f32>) -> bool {
        if samples.is_empty() {
            return true;
        }
        match self.tx.try_send(Message::Samples(samples)) {
            Ok(()) => true,
            Err(TrySendError::Full(_)) => false,
            Err(TrySendError::Disconnected(_)) => false,
        }
    }

    /// No more samples: let the source drain and end.
    pub fn finish(&self) {
        let _ = self.tx.try_send(Message::Finish);
    }

    /// Stop now; buffered samples are discarded.
    pub fn abort(&self) {
        self.stop.store(true, Ordering::Release);
    }
}

/// The engine's end of a running session; holds the producer thread so the
/// engine can stop and join it like any decoder.
pub struct ExternalPcmThread {
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
}

impl ExternalPcmThread {
    pub fn stop(&self) {
        self.stop.store(true, Ordering::Release);
    }

    pub fn is_running(&self) -> bool {
        self.join
            .as_ref()
            .is_some_and(|handle| !handle.is_finished())
    }

    pub fn join(mut self) -> anyhow::Result<()> {
        self.stop();
        if let Some(handle) = self.join.take() {
            handle
                .join()
                .map_err(|_| anyhow::anyhow!("external PCM producer panicked"))?;
        }
        Ok(())
    }
}

impl Drop for ExternalPcmThread {
    fn drop(&mut self) {
        // A dropped handle must not leave a producer writing into a source the
        // engine has already thrown away.
        self.stop.store(true, Ordering::Release);
    }
}

/// Start the producer thread for `producer`.
pub fn spawn(producer: SourceProducer, stop: Arc<AtomicBool>) -> (ExternalPcmFeed, ExternalPcmThread) {
    let (tx, rx) = bounded(FEED_CAPACITY);
    let thread_stop = Arc::clone(&stop);
    let join = thread::Builder::new()
        .name("flick-drm-pcm".to_string())
        .spawn(move || run_producer(producer, rx, thread_stop))
        .expect("failed to spawn the external PCM thread");
    (
        ExternalPcmFeed {
            tx,
            stop: Arc::clone(&stop),
        },
        ExternalPcmThread {
            stop,
            join: Some(join),
        },
    )
}

fn run_producer(mut producer: SourceProducer, rx: Receiver<Message>, stop: Arc<AtomicBool>) {
    while !stop.load(Ordering::Acquire) {
        match rx.recv_timeout(Duration::from_millis(20)) {
            Ok(Message::Samples(samples)) => {
                if !write_all(&mut producer, &samples, &stop) {
                    break;
                }
            }
            Ok(Message::Finish) => break,
            Err(crossbeam_channel::RecvTimeoutError::Timeout) => continue,
            Err(crossbeam_channel::RecvTimeoutError::Disconnected) => break,
        }
    }
    // Marks the source finished; the engine ends the track once the ring drains.
    producer.finish();
}

fn write_all(producer: &mut SourceProducer, samples: &[f32], stop: &AtomicBool) -> bool {
    let mut offset = 0;
    while offset < samples.len() {
        if stop.load(Ordering::Acquire) || producer.should_stop() {
            return false;
        }
        let written = producer.write(&samples[offset..]);
        if written == 0 {
            // A full ring is not an error: wait for the engine to consume.
            if !producer.wait_for_space(1, 50) {
                return false;
            }
            continue;
        }
        offset += written;
    }
    true
}

/// The live session, if a caller is pushing PCM.
struct Session {
    feed: ExternalPcmFeed,
    sample_rate: u32,
    channels: usize,
    encoding: PcmEncoding,
}

static SESSION: Lazy<Mutex<Option<Session>>> = Lazy::new(|| Mutex::new(None));

/// Strategies that must not be chosen when direct USB is not allowed. A
/// protected or unknown DRM session uses the mixer, exactly like a secure
/// Widevine session in a Media3 player.
fn excluded_without_direct_usb(allow_direct_usb: bool) -> Vec<super::strategy::OutputStrategy> {
    use super::strategy::OutputStrategy;
    if allow_direct_usb {
        Vec::new()
    } else {
        vec![
            OutputStrategy::UsbDirect,
            OutputStrategy::UsbDsdNative,
            OutputStrategy::DsdNative,
            OutputStrategy::DsdDoP,
        ]
    }
}

fn install_source(sample_rate: u32, channels: usize) -> Result<ExternalPcmFeed, String> {
    let info = SourceInfo {
        path: PathBuf::from("drm-pcm://stream"),
        range: PlaybackRange::default(),
        original_sample_rate: sample_rate,
        output_sample_rate: sample_rate,
        channels,
        total_samples: 0,
        duration_secs: 0.0,
        http_origin: None,
    };
    let (source, producer) = AudioSource::new(info);
    let stop = Arc::new(AtomicBool::new(false));
    let (feed, thread) = spawn(producer, stop);
    let (completion, _identity) = crate::api::audio_api::with_audio_engine(|handle| {
        handle.set_dop_override(false)?;
        handle.play_prepared(source, DecoderHandle::ExternalPcm(thread))
    })?;
    completion
        .recv_timeout(Duration::from_secs(5))
        .map_err(|error| format!("External PCM playback did not start: {error}"))?;
    Ok(feed)
}

/// Start playing PCM pushed from the platform.
///
/// `allow_direct_usb` is false for a DRM session that is not proven clear: the
/// engine may then only use the mixer. Returns the engine's output sample rate,
/// which must equal `sample_rate` for the stream to be played at the right
/// speed; a caller that gets an error should use its own mixer.
pub fn start(
    sample_rate: u32,
    channels: u16,
    encoding_id: u16,
    allow_direct_usb: bool,
) -> Result<u32, String> {
    crate::assert_android_debug_logging();
    let encoding =
        PcmEncoding::from_id(encoding_id).ok_or_else(|| format!("Unsupported PCM encoding {encoding_id}"))?;
    let channels = usize::from(channels);
    if !(1..=8).contains(&channels) {
        return Err(format!("Unsupported channel count {channels}"));
    }
    if !(8_000..=768_000).contains(&sample_rate) {
        return Err(format!("Unsupported sample rate {sample_rate}"));
    }

    stop();
    crate::api::audio_api::ensure_audio_engine_excluded(
        Some(sample_rate),
        excluded_without_direct_usb(allow_direct_usb),
    )?;
    let (engine_rate, engine_channels) = crate::api::audio_api::with_audio_engine(|handle| {
        Ok((handle.sample_rate(), handle.channels()))
    })?;
    if engine_rate != sample_rate {
        return Err(format!(
            "Engine opened at {engine_rate} Hz for a {sample_rate} Hz source"
        ));
    }
    if engine_channels != channels {
        return Err(format!(
            "Engine opened {engine_channels} channels for a {channels}-channel source"
        ));
    }

    let feed = install_source(engine_rate, engine_channels)?;
    *SESSION.lock() = Some(Session {
        feed,
        sample_rate: engine_rate,
        channels: engine_channels,
        encoding,
    });
    Ok(engine_rate)
}

/// Push PCM. Returns how many bytes were accepted; 0 means the queue is full
/// and the caller should retry with the same bytes.
pub fn push(bytes: &[u8]) -> Result<usize, String> {
    let mut session = SESSION.lock();
    let session = session
        .as_mut()
        .ok_or_else(|| "No external PCM session is running".to_string())?;
    let frame_bytes = session.encoding.bytes_per_sample() * session.channels;
    let accepted = bytes.len() / frame_bytes * frame_bytes;
    if accepted == 0 {
        return Ok(0);
    }
    let mut samples = Vec::with_capacity(accepted / session.encoding.bytes_per_sample());
    to_f32(&bytes[..accepted], session.encoding, &mut samples);
    if session.feed.push(samples) {
        Ok(accepted)
    } else {
        Ok(0)
    }
}

/// Drop audio queued at the sink and continue with a fresh source, keeping the
/// same output stream and rate. Used when the player seeks.
pub fn flush() -> Result<u32, String> {
    let (sample_rate, channels) = {
        let mut session = SESSION.lock();
        let current = session
            .as_mut()
            .ok_or_else(|| "No external PCM session is running".to_string())?;
        current.feed.abort();
        (current.sample_rate, current.channels)
    };
    let feed = install_source(sample_rate, channels)?;
    let mut session = SESSION.lock();
    match session.as_mut() {
        Some(current) => {
            current.feed = feed;
            Ok(sample_rate)
        }
        None => {
            feed.abort();
            Err("External PCM session ended while flushing".to_string())
        }
    }
}

/// No more PCM is coming; play out what is queued and end the track.
pub fn finish() -> Result<(), String> {
    let session = SESSION.lock();
    match session.as_ref() {
        Some(current) => {
            current.feed.finish();
            Ok(())
        }
        None => Ok(()),
    }
}

/// Stop pushing and stop the engine's output.
pub fn stop() {
    let session = SESSION.lock().take();
    if let Some(session) = session {
        session.feed.abort();
        if let Ok(completion) =
            crate::api::audio_api::with_audio_engine(|handle| handle.stop())
        {
            // Wait for the native output to close, outside the manager lock.
            let _ = completion.recv_timeout(Duration::from_secs(2));
        }
    }
}

/// Pause the engine's output without dropping the pushed PCM.
pub fn pause() {
    if let Ok(completion) =
        crate::api::audio_api::with_audio_engine(|handle| handle.pause())
    {
        // Wait outside the engine-manager lock, as the public audio API does.
        let _ = completion.recv_timeout(Duration::from_secs(1));
    }
}

/// Resume after [`pause`].
pub fn resume() {
    if let Ok(completion) =
        crate::api::audio_api::with_audio_engine(|handle| handle.resume())
    {
        let _ = completion.recv_timeout(Duration::from_secs(1));
    }
}

/// Whether the session is currently on the direct USB path.
pub fn direct_active() -> bool {
    crate::api::audio_api::read_audio_engine(|handle| handle.output_runtime().direct_usb_active)
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn convert(encoding: PcmEncoding, bytes: &[u8]) -> Vec<f32> {
        let mut out = Vec::new();
        let samples = to_f32(bytes, encoding, &mut out);
        assert_eq!(samples, out.len(), "sample count must match output length");
        out
    }

    #[test]
    fn encoding_ids_are_stable() {
        assert_eq!(PcmEncoding::from_id(16), Some(PcmEncoding::S16));
        assert_eq!(PcmEncoding::from_id(24), Some(PcmEncoding::S24));
        assert_eq!(PcmEncoding::from_id(32), Some(PcmEncoding::S32));
        assert_eq!(PcmEncoding::from_id(100), Some(PcmEncoding::F32));
        assert_eq!(PcmEncoding::from_id(0), None);
        assert_eq!(PcmEncoding::from_id(4), None, "Media3 float id is not ours");
    }

    #[test]
    fn sixteen_bit_scales_like_the_local_decoder() {
        let samples = convert(
            PcmEncoding::S16,
            &[0x00, 0x00, 0xFF, 0x7F, 0x00, 0x80, 0x00, 0x40],
        );
        assert_eq!(samples, vec![0.0, 32767.0 / 32768.0, -1.0, 0.5]);
    }

    #[test]
    fn twenty_four_bit_is_sign_extended_and_packed() {
        // +1 LSB of a 24-bit sample, full scale, and -1.
        let samples = convert(
            PcmEncoding::S24,
            &[0x01, 0x00, 0x00, 0xFF, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF],
        );
        assert_eq!(
            samples,
            vec![1.0 / 8_388_608.0, 8_388_607.0 / 8_388_608.0, -1.0 / 8_388_608.0]
        );
    }

    #[test]
    fn thirty_two_bit_and_float_keep_their_value() {
        assert_eq!(convert(PcmEncoding::S32, &0i32.to_le_bytes()), vec![0.0]);
        assert_eq!(
            convert(PcmEncoding::S32, &i32::MIN.to_le_bytes()),
            vec![-1.0]
        );
        assert_eq!(convert(PcmEncoding::F32, &0.25f32.to_le_bytes()), vec![0.25]);
        let nan = convert(PcmEncoding::F32, &f32::NAN.to_le_bytes());
        assert_eq!(nan, vec![0.0], "non-finite samples must not reach the DSP");
    }

    #[test]
    fn a_partial_trailing_sample_is_ignored() {
        let samples = convert(PcmEncoding::S16, &[0x00, 0x40, 0x7F]);
        assert_eq!(samples, vec![0.5]);
    }

    #[test]
    fn direct_usb_is_only_excluded_when_not_proven_clear() {
        assert!(excluded_without_direct_usb(true).is_empty());
        let excluded = excluded_without_direct_usb(false);
        assert!(excluded.contains(&super::super::strategy::OutputStrategy::UsbDirect));
        assert!(excluded.contains(&super::super::strategy::OutputStrategy::UsbDsdNative));
        assert!(excluded.contains(&super::super::strategy::OutputStrategy::DsdDoP));
        assert!(!excluded.contains(&super::super::strategy::OutputStrategy::MixerBitPerfect));
    }

    #[test]
    fn a_full_feed_asks_the_caller_to_retry_instead_of_dropping() {
        let (tx, _rx) = bounded(1);
        let feed = ExternalPcmFeed {
            tx,
            stop: Arc::new(AtomicBool::new(false)),
        };
        assert!(feed.push(vec![0.1]));
        assert!(!feed.push(vec![0.2]), "a full queue must not accept");
        assert!(feed.push(Vec::new()), "an empty push is always accepted");
    }
}
