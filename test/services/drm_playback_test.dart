import 'dart:async';
import 'dart:convert';

import 'package:flick/data/database.dart';
import 'package:flick/models/audio_engine_type.dart';
import 'package:flick/models/drm_descriptor.dart';
import 'package:flick/models/playback_state.dart';
import 'package:flick/models/song.dart';
import 'package:flick/services/audio_engine.dart';
import 'package:flick/services/drm/drm_playback_channel.dart';
import 'package:flick/services/drm/drm_playback_controller.dart';
import 'package:flick/services/drm/drm_playback_resolver.dart';
import 'package:flick/services/library_scanner_service.dart' show ScanProgress;
import 'package:flick/services/sources/network_source_service.dart';
import 'package:flick/services/sources/subsonic_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _FakeChannel implements DrmPlaybackChannel {
  final StreamController<Map<String, Object?>> _events =
      StreamController<Map<String, Object?>>.broadcast();

  final List<String> calls = [];
  DrmDescriptor? lastDescriptor;
  bool? lastAllowDirectUsb;
  bool? lastAutoPlay;

  void emit(Map<String, Object?> event) => _events.add(event);

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  @override
  Future<void> start(
    DrmDescriptor descriptor, {
    required bool allowDirectUsb,
    int startPositionMs = 0,
    bool autoPlay = true,
  }) async {
    calls.add('start');
    lastDescriptor = descriptor;
    lastAllowDirectUsb = allowDirectUsb;
    lastAutoPlay = autoPlay;
  }

  @override
  Future<void> play() async => calls.add('play');

  @override
  Future<void> pause() async => calls.add('pause');

  @override
  Future<void> stop() async => calls.add('stop');

  @override
  Future<void> seek(Duration position) async =>
      calls.add('seek:${position.inMilliseconds}');

  @override
  Future<void> setVolume(double volume) async => calls.add('volume:$volume');

  @override
  Future<void> setAllowDirectUsb(bool allowDirectUsb) async =>
      calls.add('allowDirect:$allowDirectUsb');
}

class _FakeDelegateEngine implements AudioEngine {
  final StreamController<PlaybackState> controller =
      StreamController<PlaybackState>.broadcast();
  final List<String> calls = [];

  @override
  Stream<PlaybackState> get playbackStateStream => controller.stream;

  @override
  Future<void> load(Song track) async => calls.add('load:${track.id}');

  @override
  Future<void> play() async => calls.add('play');

  @override
  Future<void> pause() async => calls.add('pause');

  @override
  Future<void> stop() async => calls.add('stop');

  @override
  Future<void> seek(Duration position) async =>
      calls.add('seek:${position.inMilliseconds}');

  @override
  void updateTrack(Song track) => calls.add('update:${track.id}');

  @override
  Future<void> dispose() async => calls.add('dispose');

  void emit(PlaybackState state) => controller.add(state);
}

class _FakeResolver implements DrmDescriptorResolver {
  _FakeResolver(this.descriptor);

  final DrmDescriptor? descriptor;
  final List<String> calls = [];

  @override
  Future<DrmDescriptor?> resolve(Song song) async {
    calls.add(song.id);
    // Like a real server: only network songs can carry a descriptor.
    return song.isNetworkSource ? descriptor : null;
  }
}

class _FakeSourceService implements NetworkSourceService {
  _FakeSourceService({this.metadata, this.streamUrl});

  final Map<String, dynamic>? metadata;
  final String? streamUrl;
  int metadataCalls = 0;

  @override
  String get protocol => 'subsonic';

  @override
  String get coverScheme => 'subsonic-cover://';

  @override
  Future<String?> resolveToken(
    NetworkServerEntity server,
    String password,
  ) async => null;

  @override
  Future<bool> ping(NetworkServerEntity server) async => true;

  @override
  String? get lastPingError => null;

  @override
  Future<List<int>> getCoverArt(
    NetworkServerEntity server,
    String marker,
  ) async => const [];

  @override
  Future<String> stream(
    NetworkServerEntity server,
    String remoteId, {
    String? extension,
    void Function(double progress)? onProgress,
  }) async => '/tmp/audio';

  @override
  Future<({String url, Map<String, String> headers})?> streamDescriptor(
    NetworkServerEntity server,
    String remoteId, {
    String? extension,
  }) async => streamUrl == null
      ? null
      : (url: streamUrl!, headers: const <String, String>{});

  @override
  Future<Map<String, dynamic>?> songMetadata(
    NetworkServerEntity server,
    String remoteId,
  ) async {
    metadataCalls++;
    return metadata;
  }

  @override
  Stream<ScanProgress> syncLibrary(NetworkServerEntity server) =>
      const Stream<ScanProgress>.empty();
}

Song _song({
  String id = 'song-1',
  String? sourceType,
  int? bitDepth,
  String fileType = 'flac',
}) {
  return Song(
    id: id,
    title: 'Track $id',
    artist: 'Artist',
    duration: const Duration(minutes: 3),
    fileType: fileType,
    bitDepth: bitDepth,
    filePath: sourceType == null ? '/music/$id.flac' : 'subsonic://1/$id',
    sourceType: sourceType,
    remoteId: sourceType == null ? null : id,
    remoteServerId: sourceType == null ? null : 1,
  );
}

DrmDescriptor _descriptor({int? sourceBitDepth = 24}) => DrmDescriptor(
  system: DrmSystem.widevine,
  manifestUrl: 'https://cdn.example.com/manifest.mpd',
  licenseUrl: 'https://drm.example.com/license',
  manifestMime: 'application/dash+xml',
  audioMime: 'audio/flac',
  title: 'Track',
  sourceBitDepth: sourceBitDepth,
);

NetworkServerEntity _server() => NetworkServerEntity()
  ..id = 1
  ..label = 'Test'
  ..protocol = 'subsonic'
  ..baseUrl = 'https://music.example.com/subsonic'
  ..username = 'demo'
  ..token = 'salt:hash';

void main() {
  group('DrmDescriptor', () {
    test('parses the documented Subsonic drm extension', () {
      final descriptor = DrmDescriptor.fromJson({
        'title': 'Song',
        'bitDepth': 24,
        'sampleRate': 96000,
        'drm': {
          'system': 'widevine',
          'manifest': 'https://cdn/manifest.mpd',
          'license': 'https://drm/license',
          'codec': 'flac',
          'bitDepth': 24,
          'headers': {'Authorization': 'Bearer x'},
          'licenseHeaders': {'X-Session': '1'},
          'multiSession': true,
          'serviceCertificate': 'AAAA',
        },
      });

      expect(descriptor, isNotNull);
      expect(descriptor!.system, DrmSystem.widevine);
      expect(descriptor.manifestUrl, 'https://cdn/manifest.mpd');
      expect(descriptor.licenseUrl, 'https://drm/license');
      expect(descriptor.manifestMime, 'application/dash+xml');
      expect(descriptor.audioMime, 'audio/flac');
      expect(descriptor.sourceBitDepth, 24);
      expect(descriptor.headers['Authorization'], 'Bearer x');
      expect(descriptor.licenseHeaders['X-Session'], '1');
      expect(descriptor.multiSession, isTrue);
      expect(descriptor.serviceCertificate, 'AAAA');
    });

    test('accepts flat aliases and infers an HLS manifest', () {
      final descriptor = DrmDescriptor.fromJson({
        'drmSystem': 'widevine',
        'drmManifestUrl': 'https://cdn/x.m3u8',
        'drmLicenseUrl': 'https://drm/license',
      });
      expect(descriptor, isNotNull);
      expect(descriptor!.manifestMime, 'application/vnd.apple.mpegurl');
    });

    test('needs both a manifest and a license', () {
      expect(
        DrmDescriptor.fromJson({
          'drm': {'manifest': 'https://cdn/manifest.mpd'},
        }),
        isNull,
      );
      expect(
        DrmDescriptor.fromJson({
          'drm': {'license': 'https://drm/license'},
        }),
        isNull,
      );
    });

    test('ignores unsupported DRM systems and plain songs', () {
      expect(
        DrmDescriptor.fromJson({
          'drm': {
            'system': 'fairplay',
            'manifest': 'https://cdn/manifest.mpd',
            'license': 'https://drm/license',
          },
        }),
        isNull,
      );
      expect(DrmDescriptor.fromJson({'title': 'plain'}), isNull);
    });

    test('a fallback manifest is only used with an explicit license', () {
      final descriptor = DrmDescriptor.fromJson({
        'drm': {'license': 'https://drm/license'},
      }, fallbackManifest: 'https://cdn/stream.mpd');
      expect(descriptor?.manifestUrl, 'https://cdn/stream.mpd');
      expect(
        DrmDescriptor.fromJson({}, fallbackManifest: 'https://cdn/stream.mpd'),
        isNull,
      );
    });

    test('relative URLs resolve against the server base', () {
      final resolved = DrmDescriptor.fromJson({
        'drm': {'manifest': 'media/manifest.mpd', 'license': 'rest/license'},
      })!.resolvedAgainst('https://music.example.com/subsonic/');
      expect(
        resolved.manifestUrl,
        'https://music.example.com/subsonic/media/manifest.mpd',
      );
      expect(
        resolved.licenseUrl,
        'https://music.example.com/subsonic/rest/license',
      );
    });

    test('codec maps to the MIME the CDM is asked about', () {
      expect(DrmDescriptor.audioMimeFor('flac'), 'audio/flac');
      expect(DrmDescriptor.audioMimeFor('ALAC'), 'audio/alac');
      expect(DrmDescriptor.audioMimeFor('aac'), 'audio/mp4a-latm');
      expect(DrmDescriptor.audioMimeFor('eac3'), 'audio/eac3');
      expect(DrmDescriptor.audioMimeFor(null), 'audio/flac');
    });

    test('channel arguments carry no secret material', () {
      final arguments = _descriptor().toChannelArguments(allowDirectUsb: true);
      expect(arguments['serviceCertificate'], isNull);
      expect(arguments['manifestUrl'], 'https://cdn.example.com/manifest.mpd');
      expect(arguments['allowDirectUsb'], isTrue);
    });
  });

  group('DrmPlaybackResolver', () {
    test('local songs are never DRM', () async {
      final service = _FakeSourceService(metadata: {'title': 'x'});
      final resolver = DrmPlaybackResolver(
        serverLookup: (_) async => _server(),
        serviceLookup: (_) => service,
      );

      expect(await resolver.resolve(_song()), isNull);
      expect(service.metadataCalls, 0);
    });

    test('parses a server descriptor and caches the answer', () async {
      final service = _FakeSourceService(
        metadata: {
          'drm': {
            'manifest': 'media/manifest.mpd',
            'license': 'rest/license',
            'codec': 'flac',
          },
        },
      );
      final resolver = DrmPlaybackResolver(
        serverLookup: (_) async => _server(),
        serviceLookup: (_) => service,
      );
      final song = _song(sourceType: 'subsonic', bitDepth: 24);

      final first = await resolver.resolve(song);
      final second = await resolver.resolve(song);

      expect(first, isNotNull);
      expect(
        first!.manifestUrl,
        'https://music.example.com/subsonic/media/manifest.mpd',
      );
      expect(second, same(first));
      expect(service.metadataCalls, 1, reason: 'the answer is cached');
    });

    test(
      'a streaming container is used as the manifest when the dm object omits it',
      () async {
        final service = _FakeSourceService(
          metadata: {
            'drm': {'license': 'https://drm/license', 'codec': 'flac'},
          },
          streamUrl: 'https://cdn/stream.mpd',
        );
        final resolver = DrmPlaybackResolver(
          serverLookup: (_) async => _server(),
          serviceLookup: (_) => service,
        );

        final descriptor = await resolver.resolve(
          _song(sourceType: 'subsonic', fileType: 'mpd'),
        );

        expect(descriptor?.manifestUrl, 'https://cdn/stream.mpd');
      },
    );

    test('metadata without a license keeps the normal path', () async {
      final service = _FakeSourceService(
        metadata: {'title': 'plain', 'suffix': 'flac'},
      );
      final resolver = DrmPlaybackResolver(
        serverLookup: (_) async => _server(),
        serviceLookup: (_) => service,
      );

      expect(await resolver.resolve(_song(sourceType: 'subsonic')), isNull);
    });

    test('a server lookup failure is not a playback failure', () async {
      final resolver = DrmPlaybackResolver(
        serverLookup: (_) async => throw StateError('db down'),
        serviceLookup: (_) => _FakeSourceService(),
      );
      expect(await resolver.resolve(_song(sourceType: 'subsonic')), isNull);
    });
  });

  group('Subsonic DRM extension', () {
    test(
      'getSong is read with the auth params and yields a descriptor',
      () async {
        late Uri captured;
        final client = MockClient((request) async {
          captured = request.url;
          return http.Response(
            jsonEncode({
              'subsonic-response': {
                'status': 'ok',
                'version': '1.16.1',
                'song': {
                  'id': '42',
                  'title': 'Protected',
                  'suffix': 'flac',
                  'bitDepth': 24,
                  'sampleRate': 96000,
                  'drm': {
                    'system': 'widevine',
                    'manifest': 'media/manifest.mpd',
                    'license': 'rest/license',
                    'codec': 'flac',
                    'bitDepth': 24,
                  },
                },
              },
            }),
            200,
          );
        });
        final service = SubsonicService.create(client: client);

        final metadata = await service.songMetadata(_server(), '42');
        expect(captured.path, '/subsonic/rest/getSong.view');
        expect(captured.queryParameters['id'], '42');
        expect(captured.queryParameters['t'], 'hash');
        expect(captured.queryParameters['s'], 'salt');

        final descriptor = DrmDescriptor.fromJson(
          metadata!,
        )!.resolvedAgainst('https://music.example.com/subsonic');
        expect(
          descriptor.manifestUrl,
          'https://music.example.com/subsonic/media/manifest.mpd',
        );
        expect(
          descriptor.licenseUrl,
          'https://music.example.com/subsonic/rest/license',
        );
        expect(descriptor.sourceBitDepth, 24);
        expect(descriptor.sourceSampleRate, 96000);
      },
    );

    test('a failed getSong keeps the normal playback path', () async {
      final client = MockClient((request) async => http.Response('nope', 500));
      final service = SubsonicService.create(client: client);
      expect(await service.songMetadata(_server(), '42'), isNull);
    });

    test('a server without a drm object resolves no descriptor', () async {
      final client = MockClient(
        (request) async => http.Response(
          jsonEncode({
            'subsonic-response': {
              'status': 'ok',
              'song': {'id': '42', 'title': 'Plain', 'suffix': 'flac'},
            },
          }),
          200,
        ),
      );
      final service = SubsonicService.create(client: client);
      final metadata = await service.songMetadata(_server(), '42');
      expect(DrmDescriptor.fromJson(metadata!), isNull);
    });
  });

  group('DrmPlaybackController', () {
    test(
      'a route event is published and a secure session keeps the mixer',
      () async {
        final channel = _FakeChannel();
        final controller = DrmPlaybackController(
          channel: channel,
          resolver: _FakeResolver(_descriptor()),
          engineType: AudioEngineType.usbDacExperimental,
        );
        await controller.loadWithDescriptor(
          _song(sourceType: 'subsonic'),
          _descriptor(),
        );

        channel.emit({'event': 'trust', 'trust': 'secure', 'level': 1});
        channel.emit({
          'event': 'route',
          'trust': 'secure',
          'direct': false,
          'level': 1,
          'reason': 'Widevine session is secure; keeping the mixer',
        });
        await Future<void>.delayed(Duration.zero);

        expect(controller.route.trust, 'secure');
        expect(controller.route.direct, isFalse);
        expect(controller.route.reason, contains('mixer'));

        channel.emit({
          'event': 'route',
          'trust': 'clear',
          'direct': true,
          'level': 3,
        });
        await Future<void>.delayed(Duration.zero);
        expect(controller.route.trust, 'clear');
        expect(controller.route.direct, isTrue);
        await controller.dispose();
      },
    );

    test('position, playing and end events drive the engine state', () async {
      final channel = _FakeChannel();
      final controller = DrmPlaybackController(
        channel: channel,
        resolver: _FakeResolver(_descriptor()),
        engineType: AudioEngineType.normalAndroid,
      );
      final states = <PlaybackState>[];
      final sub = controller.playbackStateStream.listen(states.add);
      final song = _song(sourceType: 'subsonic');
      await controller.loadWithDescriptor(song, _descriptor());
      await controller.play();

      channel.emit({'event': 'playing', 'playing': true, 'positionMs': 0});
      channel.emit({
        'event': 'position',
        'positionMs': 12_000,
        'durationMs': 180_000,
        'bufferedMs': 30_000,
      });
      await Future<void>.delayed(Duration.zero);

      final latest = states.last;
      expect(latest.isPlaying, isTrue);
      expect(latest.position, const Duration(seconds: 12));
      expect(latest.duration, const Duration(seconds: 180));

      var ended = 0;
      controller.onTrackEnded = () => ended++;
      channel.emit({'event': 'state', 'state': 'ended'});
      await Future<void>.delayed(Duration.zero);
      expect(ended, 1);

      await sub.cancel();
      await controller.dispose();
    });

    test('an error event is surfaced without killing the controller', () async {
      final channel = _FakeChannel();
      final controller = DrmPlaybackController(
        channel: channel,
        resolver: _FakeResolver(_descriptor()),
        engineType: AudioEngineType.normalAndroid,
      );
      await controller.loadWithDescriptor(
        _song(sourceType: 'subsonic'),
        _descriptor(),
      );
      channel.emit({
        'event': 'error',
        'code': 'ERROR_CODE_DRM_LICENSE_ACQUISITION_FAILED',
        'message': 'license refused',
        'trust': 'unknown',
        'level': 0,
      });
      await Future<void>.delayed(Duration.zero);

      expect(controller.errorNotifier.value, 'license refused');
      await controller.dispose();
    });

    test('starts paused so the queue can seek before playing', () async {
      final channel = _FakeChannel();
      final controller = DrmPlaybackController(
        channel: channel,
        resolver: _FakeResolver(_descriptor()),
        engineType: AudioEngineType.usbDacExperimental,
      );
      await controller.loadWithDescriptor(
        _song(sourceType: 'subsonic'),
        _descriptor(),
      );
      expect(channel.calls, contains('start'));
      expect(channel.lastAutoPlay, isFalse);
      expect(channel.lastAllowDirectUsb, isTrue);
      await controller.dispose();
    });
  });

  group('DrmRoutingAudioEngine', () {
    test(
      'a DRM song goes to the native player, a normal song to the delegate',
      () async {
        final channel = _FakeChannel();
        final delegate = _FakeDelegateEngine();
        final descriptor = _descriptor();
        final drm = DrmPlaybackController(
          channel: channel,
          resolver: _FakeResolver(descriptor),
          engineType: AudioEngineType.usbDacExperimental,
        );
        final routed = DrmRoutingAudioEngine(
          delegate: delegate,
          drm: drm,
          resolver: _FakeResolver(descriptor),
        );

        await routed.load(_song(sourceType: 'subsonic'));
        expect(channel.calls, contains('start'));
        expect(delegate.calls, isEmpty);
        expect(routed.isDrmActive, isTrue);

        await routed.play();
        await routed.seek(const Duration(seconds: 5));
        await routed.pause();
        expect(channel.calls, containsAll(['play', 'seek:5000', 'pause']));
        expect(delegate.calls, isEmpty);

        await routed.load(_song());
        expect(delegate.calls, contains('load:song-1'));
        expect(routed.isDrmActive, isFalse);

        await routed.dispose();
      },
    );

    test('state events come from the active engine only', () async {
      final channel = _FakeChannel();
      final delegate = _FakeDelegateEngine();
      final descriptor = _descriptor();
      final drm = DrmPlaybackController(
        channel: channel,
        resolver: _FakeResolver(descriptor),
        engineType: AudioEngineType.usbDacExperimental,
        allowDirectUsb: true,
      );
      final routed = DrmRoutingAudioEngine(
        delegate: delegate,
        drm: drm,
        resolver: _FakeResolver(descriptor),
      );
      final states = <PlaybackState>[];
      final sub = routed.playbackStateStream.listen(states.add);

      await routed.load(_song(sourceType: 'subsonic'));
      channel.emit({'event': 'playing', 'playing': true, 'positionMs': 0});
      delegate.emit(PlaybackState.empty(AudioEngineType.usbDacExperimental));
      await Future<void>.delayed(Duration.zero);

      expect(states.where((s) => s.isPlaying), isNotEmpty);
      expect(
        states.length,
        2,
        reason: 'the delegate is muted while DRM is active',
      );

      await sub.cancel();
      await routed.dispose();
    });

    test('a song with no descriptor leaves playback unchanged', () async {
      final channel = _FakeChannel();
      final delegate = _FakeDelegateEngine();
      final drm = DrmPlaybackController(
        channel: channel,
        resolver: _FakeResolver(null),
        engineType: AudioEngineType.normalAndroid,
      );
      final routed = DrmRoutingAudioEngine(
        delegate: delegate,
        drm: drm,
        resolver: _FakeResolver(null),
      );

      await routed.load(_song());
      expect(delegate.calls, contains('load:song-1'));
      expect(channel.calls, isEmpty);

      await routed.dispose();
    });
  });
}
