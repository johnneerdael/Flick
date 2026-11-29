import 'dart:async';

import 'package:flutter/services.dart';

import '../../models/drm_descriptor.dart';

/// The native DRM player, behind a seam so engine routing can be tested without
/// Android. Events are non-secret facts only: trust, route, position, errors.
abstract class DrmPlaybackChannel {
  Future<void> start(
    DrmDescriptor descriptor, {
    required bool allowDirectUsb,
    int startPositionMs = 0,
    bool autoPlay = true,
  });

  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume);
  Future<void> setAllowDirectUsb(bool allowDirectUsb);

  Stream<Map<String, Object?>> get events;
}

class MethodChannelDrmPlaybackChannel implements DrmPlaybackChannel {
  MethodChannelDrmPlaybackChannel({MethodChannel? methods})
    : _methods = methods ?? const MethodChannel('com.mossapps.flick/drm') {
    _installEventHandler();
  }

  final MethodChannel _methods;

  /// Native events are process-lifetime, like the player. One handler for the
  /// app, not one per engine: a new routing wrapper is created before the old
  /// engine is disposed, so a per-instance handler would be cleared by the
  /// outgoing engine.
  static final StreamController<Map<String, Object?>> _events =
      StreamController<Map<String, Object?>>.broadcast();
  static bool _handlerInstalled = false;

  static void _installEventHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    const MethodChannel('com.mossapps.flick/drm_events').setMethodCallHandler((
      call,
    ) async {
      if (call.method != 'event') return;
      final arguments = call.arguments;
      if (arguments is Map) {
        _events.add(arguments.cast<String, Object?>());
      }
    });
  }

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  @override
  Future<void> start(
    DrmDescriptor descriptor, {
    required bool allowDirectUsb,
    int startPositionMs = 0,
    bool autoPlay = true,
  }) async {
    await _methods.invokeMethod<void>(
      'start',
      descriptor.toChannelArguments(
        allowDirectUsb: allowDirectUsb,
        startPositionMs: startPositionMs,
        autoPlay: autoPlay,
      ),
    );
  }

  @override
  Future<void> play() => _methods.invokeMethod<void>('play');

  @override
  Future<void> pause() => _methods.invokeMethod<void>('pause');

  @override
  Future<void> stop() => _methods.invokeMethod<void>('stop');

  @override
  Future<void> seek(Duration position) => _methods.invokeMethod<void>('seek', {
    'positionMs': position.inMilliseconds,
  });

  @override
  Future<void> setVolume(double volume) =>
      _methods.invokeMethod<void>('setVolume', {'volume': volume});

  @override
  Future<void> setAllowDirectUsb(bool allowDirectUsb) =>
      _methods.invokeMethod<void>('setAllowDirectUsb', {
        'allowDirectUsb': allowDirectUsb,
      });

  /// The channel holds no per-instance native state; events are shared and the
  /// handler stays installed for the process.
  void dispose() {}
}
