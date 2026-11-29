# DRM-protected playback (Widevine → PCM → USB DAC)

**Status:** implemented, unit-tested, compiled for Android. Hardware verification
(Widevine L3 session against a real license server + USB DAC) still needs the
phone and the server.

This is Flick's equivalent of Aurora's Widevine clear-PCM router
(`../Aurora/docs/generic-widevine-pcm-router.md`). Flick is Flutter + Rust, so
the split is:

- **Kotlin/Media3** owns the Widevine session and the decoder — the platform CDM
  is the only thing that can decrypt CENC, and its keys never leave it.
- **Rust** owns the output decision and the USB DAC transport, exactly as it does
  for local files.

The decoded PCM is pushed into a normal `AudioSource`
(`rust/src/audio/external_pcm.rs`), so strategy selection, the isochronous USB
path, the bit-perfect policy, the mixer fallback, volume and diagnostics are the
ones the rest of the app already uses. There is no second USB transport and no
second decoder for "DRM songs".

---

## 1. The one rule

> The actual playback DRM session decides whether PCM is readable — not a
> `pssh`/`tenc` box, not a codec name, and not a separate probe.

A protected source is normal. What matters is whether the CDM opened a session
that still requires a **secure decoder**. If it does, decoded samples stay in
protected memory and the DAC path cannot read them. If it does not, the codec
decrypts CENC into ordinary memory and the sink receives normal PCM.

The trust object starts `unknown` (treated as protected), is written only from
the real `ExoMediaDrm.openSession()` result, and is reset for every attempt.

| Trust | Route |
|---|---|
| `unknown` (session not open yet, or no answer) | Android/Media3 mixer |
| `secure` (`requiresSecureDecoder == true`, e.g. L1 policy) | Android/Media3 mixer |
| `clear` + exact rate/depth/channels | Flick engine → USB DAC (direct) |
| `clear` + format the DAC cannot carry exactly | Android/Media3 mixer, with a reason |

A wrong bit-perfect badge is worse than a mixer fallback: every refusal is
logged with its reason.

---

## 2. Server contract (Subsonic / OpenSubsonic-compatible)

Flick asks the server for one song (`getSong`) and looks for a `drm` object.
Nothing is inferred from a `pssh` box or a file extension alone.

```json
"drm": {
  "system": "widevine",
  "manifest": "https://host/path/manifest.mpd",
  "license": "https://host/path/license",
  "mimeType": "application/dash+xml",
  "codec": "flac",
  "bitDepth": 24,
  "sampleRate": 96000,
  "headers":       { "Authorization": "Bearer ..." },
  "licenseHeaders": { "X-Playback-Session-Id": "..." },
  "multiSession": false,
  "serviceCertificate": "<base64>"
}
```

- `manifest` and `license` are required. `system` defaults to `widevine`; any
  other system is ignored (normal playback).
- `manifest`/`license` may be relative to the server's `baseUrl`.
- Flat aliases are accepted: `drmManifestUrl`, `drmLicenseUrl`, `drmSystem`.
- If the `drm` object has a license but no manifest, and the song's `suffix` is
  `mpd`/`m3u8`, the server's `stream` URL is used as the manifest.
- `mimeType`/`codec` are hints; the manifest MIME is inferred from the URL when
  absent (`application/dash+xml`, `application/vnd.apple.mpegurl`).
- `bitDepth` is the **source** depth. If the decoder produces narrower PCM
  (e.g. 16-bit for a 24-bit source), direct USB is refused and the mixer plays
  the track instead of claiming bit-perfect.

A server that publishes no `drm` object keeps the existing behaviour: the song
plays from the normal HTTP/file path, with no extra state.

Tidal: `TidalService.songMetadata` exposes
`/tracks/{id}/playbackinfopostpaywall`, but this client has no license endpoint
for encrypted BTS/DASH yet, so `DrmDescriptor.fromJson` returns null and the
existing "encrypted track" message is unchanged. Wiring a license URL there is a
server/partner decision, not a code change.

---

## 3. Architecture

```mermaid
flowchart TB
    Dart["Dart: DrmPlaybackResolver\n(getSong → drm object)"]
    Route["Dart: DrmRoutingAudioEngine\n(per-song decision)"]
    Exo["Media3 ExoPlayer\n(HLS/DASH + CENC)"]
    CDM["Widevine CDM\n(L3 requested per playback)"]
    Trust["WidevineSessionTrust\n(actual openSession result)"]
    Sink["DrmPcmSink\n(clear + exact only)"]
    Mixer["Media3 DefaultAudioSink\n(AudioTrack / Android mixer)"]
    JNI["DrmPcmBridge (JNI)"]
    Ext["Rust: external_pcm\n(AudioSource)"]
    Strat["Rust: strategy + bit-perfect policy"]
    USB["usbdac-core: UAC2 isochronous OUT"]
    DAC["USB DAC"]

    Dart --> Route --> Exo
    CDM --> Exo
    Exo --> Sink
    CDM --> Trust --> Sink
    Sink -->|"clear + exact"| JNI --> Ext --> Strat --> USB --> DAC
    Sink -->|"secure / unknown / unsupported"| Mixer
```

Files:

| Concern | File |
|---|---|
| Descriptor model + parsing | `lib/models/drm_descriptor.dart` |
| Per-song resolution (`getSong`) | `lib/services/drm/drm_playback_resolver.dart` |
| Dart engine routing | `lib/services/drm/drm_playback_controller.dart` |
| MethodChannel seam | `lib/services/drm/drm_playback_channel.dart` |
| Widevine player + session wrapper | `android/.../drm/DrmPlayer.kt` |
| Trust object | `android/.../drm/WidevineSessionTrust.kt` |
| Route decision (pure, tested) | `android/.../drm/DrmRoutePolicy.kt` |
| Decoder→output sink | `android/.../drm/DrmPcmSink.kt` |
| Channel host | `android/.../drm/DrmPlaybackHost.kt` |
| JNI declarations | `android/.../drm/DrmPcmBridge.kt` |
| PCM → engine | `rust/src/audio/external_pcm.rs` |
| JNI exports | `rust/src/drm_jni.rs` |

---

## 4. Routing details

- The L3 request is **per playback** (`setPropertyString("securityLevel","L3")`
  inside a wrapper around `FrameworkMediaDrm`). It is never set at app start, so
  video and other Widevine users are unaffected.
- The service certificate, PSSH handling, multi-session and license headers are
  passed through unchanged.
- `DrmPcmSink.getFormatSupport` answers `SUPPORTED_DIRECTLY` for PCM and
  `SUPPORTED_WITH_TRANSCODING` for compressed input, so Media3 decodes FLAC and
  can hand over float PCM.
- The engine is opened lazily on the **first decoded buffer**, on the playback
  thread. There is no CDM probe and no `MediaDrm` work on the UI thread.
- `allowDirectUsb` comes from the engine mode: only `USB_DAC_EXPERIMENTAL`
  requests direct output. Every other mode keeps Media3's mixer.
- If the engine opens at a different rate or channel count than the source, the
  sink stops the direct attempt and replays the buffer on the mixer. No
  resampling is invented.
- Seeking flushes the sink and restarts the engine source at the new position.
  Position reported to Media3 is anchored to the first buffer after the restart,
  so end-of-stream and the progress bar stay correct after a seek.
- If the engine stops consuming (DAC unplugged, engine failure), a queue that is
  still full after 3 s with no progress reports an audio-sink error instead of
  hanging silently.
- **Not supported for DRM tracks:** gapless queueing and crossfade. A DRM
  successor is loaded normally at handoff instead of being queued as a file
  (the Rust engine cannot decode a protected manifest).

---

## 5. Security

- Keys, PSSH, license responses and tokens never reach Dart, logs or the Rust
  engine. Only `manifestUrl`, `licenseUrl`, headers and non-secret format facts
  cross the channel.
- Diagnostics log the CDM's answer and the route, never secret bytes:

```text
DRM session: trust=clear level=3
DRM route: direct USB trust=clear
```

- No `AudioPlaybackCapture`, no key extraction, no software CDM. Decryption
  happens in the platform CDM; decryption output is not stored.

---

## 6. Tests

Run:

```text
flutter test test/services/drm_playback_test.dart
cd android && ./gradlew :app:testFullDebugUnitTest --tests "com.mossapps.flick.drm.*"
cd rust && cargo test --lib external_pcm
```

Covered:

- Descriptor parsing: documented shape, flat aliases, relative URLs, missing
  manifest/license, non-Widevine systems, MIME inference, codec→MIME.
- Resolver: local songs never asked, caching, streaming-container fallback,
  server failure does not fail playback.
- Routing: DRM song → native player, normal song → existing engine, state
  streams do not cross, pause/seek/play routing.
- Trust: unknown → protected, record, reset per attempt.
- Route table: clear/exact → direct; secure/unknown → mixer; USB preference;
  encoded passthrough; channel remap; unsupported encoding/rate; decoder
  narrower than source; unknown source depth.
- PCM conversion: 16/24/32/float, sign extension, partial trailing sample,
  non-finite samples, full-queue backpressure.

### Device matrix (not yet run — needs the phone and a license server)

| Case | Expected |
|---|---|
| Protected 16/44.1 FLAC, L3 allowed | Direct USB, exact 16/44.1, no AudioTrack |
| Protected 24/96 FLAC, L3 allowed | Direct USB, exact 24/96 |
| Protected 24/192, 96k DAC | Mixer with a rate reason |
| License forces L1 / `requiresSecureDecoder=true` | Mixer, one log line, no direct attempt |
| License denied | Playback error (no keys → no PCM); no direct attempt |
| Detach/attach mid-track | Stop, fall back, trust reset |
| Seek | Audio after the seek, correct end-of-stream |
| Plain local FLAC | Unchanged (no resolver hit) |

---

## 7. Deliberate non-goals

- Extracting `KID:KEY` with a software CDM (legal/policy review, and not needed
  for L3 clear PCM).
- Resampling to satisfy a DAC. Unsupported format → mixer, never a silent
  quality change.
- Claiming bit-perfect when the decoder output is narrower than the source.
- Gapless/crossfade for protected tracks (see §4).
