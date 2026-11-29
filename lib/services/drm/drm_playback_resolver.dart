import 'dart:async';

import '../../core/utils/app_log.dart';
import '../../data/database.dart';
import '../../models/drm_descriptor.dart';
import '../../models/song.dart';
import '../sources/network_source_service.dart';

/// Resolves a song's DRM descriptor. Implemented by [DrmPlaybackResolver] in
/// production; a fake answers without the database in tests.
abstract class DrmDescriptorResolver {
  Future<DrmDescriptor?> resolve(Song song);
}

/// Finds a song's DRM descriptor, if its server publishes one.
///
/// Only network sources are asked. A protocol that cannot answer returns null,
/// which keeps the normal playback path untouched. Positive and negative answers
/// are cached for the session: the answer cannot change while the app runs,
/// and playback should not pay a round-trip per tap.
class DrmPlaybackResolver implements DrmDescriptorResolver {
  DrmPlaybackResolver({
    Future<NetworkServerEntity?> Function(int serverId)? serverLookup,
    NetworkSourceService Function(String protocol)? serviceLookup,
  }) : _serverLookup = serverLookup ?? Database.networkServers.get,
       _serviceLookup = serviceLookup ?? networkSourceServiceFor;

  final Future<NetworkServerEntity?> Function(int serverId) _serverLookup;
  final NetworkSourceService Function(String protocol) _serviceLookup;

  final Map<String, DrmDescriptor?> _cache = {};

  /// Resolve a descriptor for [song], or null when it is not DRM-protected.
  @override
  Future<DrmDescriptor?> resolve(Song song) async {
    if (!song.isNetworkSource) return null;
    final sourceType = song.sourceType;
    final remoteId = song.remoteId;
    final serverId = song.remoteServerId;
    if (sourceType == null || remoteId == null || serverId == null) return null;

    final key = '$sourceType/$serverId/$remoteId';
    if (_cache.containsKey(key)) return _cache[key];

    DrmDescriptor? descriptor;
    var cacheable = true;
    try {
      final server = await _serverLookup(serverId);
      if (server == null) return null;
      final service = _serviceLookup(sourceType);
      final metadata = await service.songMetadata(server, remoteId);
      if (metadata != null) {
        descriptor = DrmDescriptor.fromJson(metadata);
        // A server may publish a manifest/playback descriptor without a
        // top-level `drm` object; only an explicit license opts in.
        final streamingContainer = _isStreamingContainer(song.fileType);
        if (descriptor == null && streamingContainer) {
          final stream = await service.streamDescriptor(
            server,
            remoteId,
            extension: song.fileType,
          );
          descriptor = DrmDescriptor.fromJson(
            metadata,
            fallbackManifest: stream?.url,
          );
        }
      }
      descriptor = descriptor?.resolvedAgainst(server.baseUrl);
    } catch (error) {
      // A transient failure must not pin this song to the non-DRM path for the
      // rest of the session.
      AppLog.instance.add('DRM resolve result=failed song=${song.id}: $error');
      cacheable = false;
      descriptor = null;
    }
    if (cacheable) {
      if (_cache.length >= _cacheLimit) _cache.clear();
      _cache[key] = descriptor;
    }
    return descriptor;
  }

  /// One entry per played song; a long shuffle must not grow without bound.
  static const int _cacheLimit = 512;

  static bool _isStreamingContainer(String? fileType) {
    switch (fileType?.toLowerCase()) {
      case 'mpd':
      case 'm3u8':
      case 'dash':
      case 'hls':
        return true;
      default:
        return false;
    }
  }
}
