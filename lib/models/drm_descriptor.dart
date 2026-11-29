/// What the app needs to start a DRM-protected stream: the encrypted container
/// and the license endpoint. Keys, PSSH and license bytes never appear here.
///
/// Subsonic has no DRM field of its own, so a server that proxies protected
/// content opts in with an extension object on the song:
///
/// ```json
/// "drm": {
///   "system": "widevine",
///   "manifest": "https://host/manifest.mpd",
///   "license": "https://host/license",
///   "mimeType": "application/dash+xml",
///   "codec": "flac",
///   "bitDepth": 24,
///   "sampleRate": 96000,
///   "headers": { "Authorization": "Bearer ..." },
///   "licenseHeaders": { "X-Playback-Session-Id": "..." },
///   "multiSession": false,
///   "serviceCertificate": "<base64>"
/// }
/// ```
///
/// Flat `drmManifest`/`drmLicense` aliases are accepted too, because a proxy may
/// expose the fields at the song's top level. See `docs/DRM_PLAYBACK.md`.
library;

/// The DRM systems Flick can hand to Android's platform CDM.
enum DrmSystem {
  widevine;

  static DrmSystem? parse(Object? value) {
    if (value is! String) return null;
    switch (value.trim().toLowerCase()) {
      case 'widevine':
      case 'com.widevine.alpha':
        return DrmSystem.widevine;
      default:
        return null;
    }
  }
}

class DrmDescriptor {
  const DrmDescriptor({
    required this.system,
    required this.manifestUrl,
    required this.licenseUrl,
    required this.audioMime,
    this.manifestMime,
    this.title,
    this.sourceBitDepth,
    this.sourceSampleRate,
    this.sourceChannels,
    this.headers = const {},
    this.licenseHeaders = const {},
    this.serviceCertificate,
    this.multiSession = false,
  });

  final DrmSystem system;
  final String manifestUrl;
  final String licenseUrl;

  /// MIME of the manifest when the server states it. Null lets Media3 infer it
  /// from the URL (`DefaultMediaSourceFactory`), which is usually right.
  final String? manifestMime;

  /// MIME of the decoded audio, used for `requiresSecureDecoder`.
  final String audioMime;
  final String? title;
  final int? sourceBitDepth;
  final int? sourceSampleRate;
  final int? sourceChannels;

  /// Applied to both the manifest and the license request.
  final Map<String, String> headers;

  /// Applied to the license request only (session ids and similar).
  final Map<String, String> licenseHeaders;
  final String? serviceCertificate;
  final bool multiSession;

  bool get isSupported => system == DrmSystem.widevine;

  /// Resolve relative manifest/license URLs against the server's base URL.
  /// Absolute URLs are returned unchanged.
  DrmDescriptor resolvedAgainst(String baseUrl) {
    final parsed = Uri.tryParse(baseUrl);
    // A server root is a directory even without its trailing slash
    // ("/subsonic" + "media/x" = "/subsonic/media/x").
    final base = parsed?.replace(
      path: parsed.path.endsWith('/') ? parsed.path : '${parsed.path}/',
    );
    String resolve(String value) {
      final uri = Uri.tryParse(value);
      if (uri == null || base == null) return value;
      if (uri.hasScheme) return value;
      return base.resolveUri(uri).toString();
    }

    return DrmDescriptor(
      system: system,
      manifestUrl: resolve(manifestUrl),
      licenseUrl: resolve(licenseUrl),
      manifestMime: manifestMime,
      audioMime: audioMime,
      title: title,
      sourceBitDepth: sourceBitDepth,
      sourceSampleRate: sourceSampleRate,
      sourceChannels: sourceChannels,
      headers: headers,
      licenseHeaders: licenseHeaders,
      serviceCertificate: serviceCertificate,
      multiSession: multiSession,
    );
  }

  /// Parse the server's `drm` object. Returns null when the song carries no
  /// usable descriptor (no manifest or no license): the caller then plays the
  /// song normally instead of guessing.
  ///
  /// [fallbackManifest] covers servers that expose the protected stream as a
  /// `.mpd`/`.m3u8` URL without repeating it in the `drm` object.
  static DrmDescriptor? fromJson(
    Map<String, dynamic> json, {
    String? fallbackManifest,
  }) {
    final drm = _object(json['drm']) ?? json;
    final rawSystem = drm['system'] ?? drm['drmSystem'] ?? json['drmSystem'];
    final system = rawSystem == null
        ? DrmSystem.widevine
        : DrmSystem.parse(rawSystem);
    if (system == null) return null;
    final manifest = _string(
      drm['manifest'] ??
          drm['manifestUrl'] ??
          drm['streamUrl'] ??
          json['drmManifestUrl'] ??
          json['drmManifest'] ??
          fallbackManifest,
    );
    final license = _string(
      drm['license'] ??
          drm['licenseUrl'] ??
          json['drmLicenseUrl'] ??
          json['drmLicense'],
    );
    if (manifest == null || license == null) return null;
    if (system != DrmSystem.widevine) return null;

    final mime = _string(drm['mimeType'] ?? drm['manifestMimeType']);
    final codec = _string(drm['codec'] ?? drm['audioCodec']);
    return DrmDescriptor(
      system: system,
      manifestUrl: manifest,
      licenseUrl: license,
      manifestMime: mime ?? manifestMimeFor(manifest),
      audioMime: audioMimeFor(codec),
      title: _string(drm['title'] ?? json['title']),
      sourceBitDepth: _int(
        drm['bitDepth'] ?? drm['bitsPerSample'] ?? json['bitDepth'],
      ),
      sourceSampleRate: _int(drm['sampleRate'] ?? json['sampleRate']),
      sourceChannels: _int(drm['channels'] ?? json['channels']),
      headers: _stringMap(drm['headers']),
      licenseHeaders: _stringMap(drm['licenseHeaders'] ?? drm['header']),
      serviceCertificate: _string(drm['serviceCertificate']),
      multiSession: drm['multiSession'] == true,
    );
  }

  /// `application/dash+xml` or `application/vnd.apple.mpegurl` when the URL
  /// says so; null otherwise.
  static String? manifestMimeFor(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    if (path.endsWith('.mpd')) return 'application/dash+xml';
    if (path.endsWith('.m3u8')) return 'application/vnd.apple.mpegurl';
    return null;
  }

  /// Map a server codec/suffix to the MIME the CDM is asked about. Only the
  /// codec, never the container, decides whether a secure decoder is required.
  static String audioMimeFor(String? codec) {
    switch (codec?.trim().toLowerCase()) {
      case 'flac':
        return 'audio/flac';
      case 'alac':
        return 'audio/alac';
      case 'aac':
      case 'm4a':
      case 'mp4a':
        return 'audio/mp4a-latm';
      case 'opus':
        return 'audio/opus';
      case 'vorbis':
      case 'ogg':
        return 'audio/vorbis';
      case 'eac3':
      case 'ec-3':
        return 'audio/eac3';
      case 'ac3':
        return 'audio/ac3';
      case 'mp3':
        return 'audio/mpeg';
      default:
        return 'audio/flac';
    }
  }

  Map<String, Object?> toChannelArguments({
    required bool allowDirectUsb,
    int startPositionMs = 0,
    bool autoPlay = true,
  }) => {
    'manifestUrl': manifestUrl,
    'licenseUrl': licenseUrl,
    'manifestMime': manifestMime,
    'audioMime': audioMime,
    'title': title,
    'sourceBitDepth': sourceBitDepth,
    'headers': headers,
    'licenseHeaders': licenseHeaders,
    'serviceCertificate': serviceCertificate,
    'multiSession': multiSession,
    'allowDirectUsb': allowDirectUsb,
    'startPositionMs': startPositionMs,
    'autoPlay': autoPlay,
  };

  static Map<String, dynamic>? _object(Object? value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) {
      return value.map((key, entry) => MapEntry('$key', entry));
    }
    return null;
  }

  static String? _string(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static int? _int(Object? value) {
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  static Map<String, String> _stringMap(Object? value) {
    if (value is! Map) return const {};
    final result = <String, String>{};
    value.forEach((key, entry) {
      if (key is String && entry is String && entry.isNotEmpty) {
        result[key] = entry;
      }
    });
    return result;
  }
}
