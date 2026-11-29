import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/utils/app_log.dart';
import '../../models/audio_engine_type.dart';
import '../../models/drm_descriptor.dart';
import '../../models/playback_state.dart';
import '../../models/song.dart';
import '../audio_engine.dart';
import 'drm_playback_channel.dart';
import 'drm_playback_resolver.dart';

/// What one DRM attempt decided, for logs and the player UI.
@immutable
class DrmRouteState {
  const DrmRouteState({
    this.trust = 'unknown',
    this.direct = false,
    this.reason,
    this.level = 0,
  });

  /// `unknown` (treated as protected), `clear` or `secure`.
  final String trust;
  final bool direct;
  final String? reason;

  /// `MediaDrm` security level of the session, 0 when unknown.
  final int level;

  bool get isClear => trust == 'clear';

  @override
  String toString() =>
      'trust=$trust level=$level direct=$direct'
      '${reason == null ? '' : ' reason=$reason'}';
}

/// A DRM-protected track played natively, presented through [AudioEngine].
///
/// Resolution, the Widevine session and decoding live in Android; this class
/// only knows the non-secret facts the UI and queue need (state, position,
/// route). Keys, PSSH, license responses and tokens never cross this boundary.
class DrmPlaybackController implements AudioEngine {
  DrmPlaybackController({
    required DrmPlaybackChannel channel,
    required DrmDescriptorResolver resolver,
    required AudioEngineType engineType,
    bool allowDirectUsb = true,
  }) : _channel = channel,
       _resolver = resolver,
       _engineType = engineType,
       _allowDirectUsb = allowDirectUsb {
    _events = _channel.events.listen(_onEvent);
  }

  final DrmPlaybackChannel _channel;
  final DrmDescriptorResolver _resolver;
  final AudioEngineType _engineType;

  final StreamController<PlaybackState> _controller =
      StreamController<PlaybackState>.broadcast();
  final ValueNotifier<DrmRouteState> routeNotifier = ValueNotifier(
    const DrmRouteState(),
  );
  final ValueNotifier<String?> errorNotifier = ValueNotifier(null);

  StreamSubscription<Map<String, Object?>>? _events;
  Song? _song;
  DrmDescriptor? _descriptor;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _buffered = Duration.zero;
  bool _playing = false;
  bool _allowDirectUsb;
  bool _disposed = false;

  /// Called when the native player reports the track ended.
  VoidCallback? onTrackEnded;

  bool get isDrmActive => _descriptor != null;

  DrmRouteState get route => routeNotifier.value;

  /// The user's direct-USB preference for the next (or current) configure.
  bool get allowDirectUsb => _allowDirectUsb;
  set allowDirectUsb(bool value) {
    if (_allowDirectUsb == value) return;
    _allowDirectUsb = value;
    unawaited(_channel.setAllowDirectUsb(value).catchError((Object _) {}));
  }

  @override
  Stream<PlaybackState> get playbackStateStream => _controller.stream;

  /// Resolve and prepare a song without starting it. Throws when the song is
  /// not DRM or its server's descriptor is unusable, so the routing engine can
  /// fall back to normal playback.
  Future<void> loadWithDescriptor(Song song, DrmDescriptor descriptor) async {
    if (!descriptor.isSupported) {
      throw StateError('Unsupported DRM system ${descriptor.system.name}');
    }
    _song = song;
    _descriptor = descriptor;
    _position = Duration.zero;
    _buffered = Duration.zero;
    _duration = song.duration;
    _playing = false;
    errorNotifier.value = null;
    routeNotifier.value = const DrmRouteState();
    try {
      await _channel.start(
        descriptor,
        allowDirectUsb: _allowDirectUsb,
        autoPlay: false,
      );
    } catch (_) {
      // A native start failure must not leave the routing engine believing a
      // DRM track is active.
      _descriptor = null;
      rethrow;
    }
    _emitState();
  }

  @override
  Future<void> load(Song track) async {
    final descriptor = await _resolver.resolve(track);
    if (descriptor == null) {
      throw StateError('Song ${track.id} has no DRM descriptor');
    }
    await loadWithDescriptor(track, descriptor);
  }

  @override
  Future<void> play() async {
    if (_descriptor == null) return;
    _playing = true;
    await _channel.play();
    _emitState();
  }

  @override
  Future<void> pause() async {
    if (_descriptor == null) return;
    _playing = false;
    await _channel.pause();
    _emitState();
  }

  @override
  Future<void> stop() async {
    if (_descriptor == null) return;
    _playing = false;
    await _channel.stop();
    _descriptor = null;
    _position = Duration.zero;
    _duration = Duration.zero;
    _buffered = Duration.zero;
    routeNotifier.value = const DrmRouteState();
    _emitState();
  }

  @override
  Future<void> seek(Duration position) async {
    if (_descriptor == null) return;
    _position = position;
    await _channel.seek(position);
    _emitState();
  }

  /// One volume authority for the Media3 mixer fallback. The engine path keeps
  /// using the engine's own volume. Values above 1.0 are applied by the caller.
  Future<void> setVolume(double volume) async {
    if (_descriptor == null) return;
    await _channel.setVolume(volume.clamp(0.0, 1.0));
  }

  @override
  void updateTrack(Song track) {
    _song = track;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _events?.cancel();
    _events = null;
    try {
      await _channel.stop();
    } catch (_) {
      // Teardown must not fail on an already-stopped native player.
    }
    if (_channel is MethodChannelDrmPlaybackChannel) {
      _channel.dispose();
    }
    _descriptor = null;
    await _controller.close();
    routeNotifier.dispose();
    errorNotifier.dispose();
  }

  void _onEvent(Map<String, Object?> event) {
    switch (event['event']) {
      case 'started':
        routeNotifier.value = DrmRouteState(
          trust: '${event['trust'] ?? 'unknown'}',
          direct: false,
          level: _int(event['level']),
        );
        break;
      case 'trust':
        routeNotifier.value = DrmRouteState(
          trust: '${event['trust'] ?? 'unknown'}',
          direct: routeNotifier.value.direct,
          level: _int(event['level']),
          reason: routeNotifier.value.reason,
        );
        AppLog.instance.add(
          'DRM session: trust=${routeNotifier.value.trust} '
          'level=${routeNotifier.value.level}',
        );
        break;
      case 'route':
        final direct = event['direct'] == true;
        routeNotifier.value = DrmRouteState(
          trust: '${event['trust'] ?? 'unknown'}',
          direct: direct,
          level: _int(event['level']),
          reason: event['reason'] as String?,
        );
        AppLog.instance.add(
          'DRM route: ${direct ? 'direct USB' : 'mixer'}'
          ' trust=${routeNotifier.value.trust}'
          '${routeNotifier.value.reason == null ? '' : ' (${routeNotifier.value.reason})'}',
        );
        break;
      case 'position':
        _position = Duration(milliseconds: _int(event['positionMs']));
        final durationMs = _int(event['durationMs'], fallback: -1);
        if (durationMs > 0) _duration = Duration(milliseconds: durationMs);
        final bufferedMs = _int(event['bufferedMs'], fallback: -1);
        if (bufferedMs > 0) _buffered = Duration(milliseconds: bufferedMs);
        _emitState();
        break;
      case 'playing':
        _playing = event['playing'] == true;
        _emitState();
        break;
      case 'state':
        final state = '${event['state'] ?? ''}';
        if (state == 'ended') {
          _playing = false;
          _emitState();
          onTrackEnded?.call();
        } else if (state == 'buffering') {
          _playing = false;
          _emitState();
        } else if (state == 'ready') {
          _emitState();
        }
        break;
      case 'error':
        final message = '${event['message'] ?? 'DRM playback failed'}';
        errorNotifier.value = message;
        _playing = false;
        AppLog.instance.add(
          'DRM playback result=failed code=${event['code']} '
          'trust=${event['trust']} level=${event['level']}',
        );
        _emitState();
        break;
      case 'stopped':
        _playing = false;
        break;
    }
  }

  void _emitState() {
    _emit(
      PlaybackState(
        currentTrack: _song,
        isPlaying: _playing,
        position: _position,
        bufferedPosition: _buffered,
        duration: _duration,
        engine: _engineType,
      ),
    );
  }

  void _emit(PlaybackState state) {
    if (!_controller.isClosed) _controller.add(state);
  }

  static int _int(Object? value, {int fallback = 0}) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value) ?? fallback;
    return fallback;
  }
}

/// Routes each `load` to the DRM player or the normal engine.
///
/// The DRM decision is per song and per attempt: a song whose server publishes
/// no descriptor plays exactly as before, and a DRM song never lends its state
/// to the next normal track.
class DrmRoutingAudioEngine implements AudioEngine {
  DrmRoutingAudioEngine({
    required AudioEngine delegate,
    required DrmPlaybackController drm,
    required DrmDescriptorResolver resolver,
  }) : _delegate = delegate,
       _drm = drm,
       _resolver = resolver {
    _delegateEvents = _delegate.playbackStateStream.listen((state) {
      if (!_drmActive) _controller.add(state);
    });
    _drmEvents = _drm.playbackStateStream.listen((state) {
      if (_drmActive) _controller.add(state);
    });
  }

  final AudioEngine _delegate;
  final DrmPlaybackController _drm;
  final DrmDescriptorResolver _resolver;
  final StreamController<PlaybackState> _controller =
      StreamController<PlaybackState>.broadcast();
  late final StreamSubscription<PlaybackState> _delegateEvents;
  late final StreamSubscription<PlaybackState> _drmEvents;
  bool _drmActive = false;
  bool _disposed = false;

  bool get isDrmActive => _drmActive;

  /// Forwarded to the DRM player; the normal engine has its own callback.
  set onTrackEnded(VoidCallback? callback) {
    _drm.onTrackEnded = callback;
  }

  DrmPlaybackController get drm => _drm;

  @override
  Stream<PlaybackState> get playbackStateStream => _controller.stream;

  @override
  Future<void> load(Song track) async {
    final descriptor = await _resolver.resolve(track);
    if (descriptor != null) {
      _drmActive = true;
      try {
        await _drm.loadWithDescriptor(track, descriptor);
      } catch (_) {
        _drmActive = false;
        rethrow;
      }
      return;
    }
    _drmActive = false;
    await _delegate.load(track);
  }

  @override
  Future<void> play() => _drmActive ? _drm.play() : _delegate.play();

  @override
  Future<void> pause() => _drmActive ? _drm.pause() : _delegate.pause();

  @override
  Future<void> stop() => _drmActive ? _drm.stop() : _delegate.stop();

  @override
  Future<void> seek(Duration position) =>
      _drmActive ? _drm.seek(position) : _delegate.seek(position);

  @override
  void updateTrack(Song track) {
    if (_drmActive) {
      _drm.updateTrack(track);
    } else {
      _delegate.updateTrack(track);
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _delegateEvents.cancel();
    await _drmEvents.cancel();
    await _drm.dispose();
    await _delegate.dispose();
    await _controller.close();
  }
}
