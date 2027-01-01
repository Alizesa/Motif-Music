import 'dart:io';

import '../online/application/recommendation_queue.dart';
import '../online/domain/playback_source.dart';
import '../online/qq/qq_response_parser.dart' show validQqMid;
import '../online/qq/qq_track.dart';
import 'json_settings_file.dart';

/// Local selections use a library ID and revision, never a file path. Catalog
/// entries can be queued behind a local song with none selected yet.
class PlaybackSession {
  const PlaybackSession({
    required this.tracks,
    this.currentIndex,
    this.localFileId,
    this.localFileRevision,
    this.shuffleOrder = const [],
    this.position = Duration.zero,
    this.duration = Duration.zero,
  });

  final List<QqTrack> tracks;
  final int? currentIndex;
  final int? localFileId;
  final int? localFileRevision;
  final List<String> shuffleOrder;
  final Duration position;
  final Duration duration;

  Map<String, Object?> toJson() => {
    'version': 1,
    'tracks': tracks.map(_encodeTrack).toList(),
    'currentIndex': ?currentIndex,
    'localFileId': ?localFileId,
    'localFileRevision': ?localFileRevision,
    if (shuffleOrder.isNotEmpty) 'shuffleOrder': shuffleOrder,
    if (position > Duration.zero) ...{
      'positionMs': position.inMilliseconds,
      'durationMs': duration.inMilliseconds,
    },
  };

  factory PlaybackSession.fromJson(Map<String, Object?> json) {
    final rows = json['tracks'];
    final index = json['currentIndex'] as int?;
    final local = json['localFileId'] as int?;
    final revision = json['localFileRevision'];
    if (json['version'] != 1 ||
        rows is! List ||
        rows.length > RecommendationQueue.catalogMaxTracks ||
        (index != null && (index < 0 || index >= rows.length)) ||
        (local != null && (local <= 0 || index != null))) {
      throw const FormatException('Invalid playback queue');
    }
    final tracks = rows.cast<Map<String, Object?>>().map(_decodeTrack).toList();
    final ids = tracks.map((t) => t.identity).toSet();
    if (ids.length != tracks.length) {
      throw const FormatException('Duplicate playback entry');
    }
    final order = json['shuffleOrder'];
    return PlaybackSession(
      tracks: List.unmodifiable(tracks),
      currentIndex: index,
      localFileId: local,
      localFileRevision: local != null && revision is int && revision > 0
          ? revision
          : null,
      position: Duration(milliseconds: _milliseconds(json['positionMs']) ?? 0),
      duration: Duration(milliseconds: _milliseconds(json['durationMs']) ?? 0),
      shuffleOrder:
          order is List && order.length == ids.length && order.every(ids.remove)
          ? List.unmodifiable(order.cast<String>())
          : const [],
    );
  }

  static int? _milliseconds(Object? ms) =>
      ms is int &&
          ms > 0 &&
          ms <= 0x7fffffffffffffff ~/ Duration.microsecondsPerMillisecond
      ? ms
      : null;

  static Map<String, Object?> _encodeTrack(QqTrack track) => {
    'mid': track.mid,
    'songType': track.songType,
    'songId': ?track.songId,
    'mediaMid': ?track.mediaMid,
    'title': track.title,
    'originalTitle': ?track.originalTitle,
    'artists': track.artists,
    'artistMids': track.artistMids,
    'album': track.album,
    'albumMid': ?track.albumMid,
    'durationMs': ?track.durationMs,
    'qualityCatalogKnown': track.qualityCatalogKnown,
    'qualitySizes': {
      for (final size in track.qualitySizes.entries) size.key.name: size.value,
    },
  };

  static QqTrack _decodeTrack(Map<String, Object?> row) {
    final mid = row['mid'] as String;
    final title = row['title'] as String;
    final sizes = row['qualitySizes'] as Map<String, Object?>;
    if (!validQqMid(mid) || title.trim().isEmpty) {
      throw const FormatException('Invalid playback entry');
    }
    return QqTrack(
      mid: mid,
      songType: row['songType'] as int,
      songId: row['songId'] as int?,
      mediaMid: row['mediaMid'] as String?,
      title: title,
      originalTitle: row['originalTitle'] as String?,
      artists: (row['artists'] as List).cast<String>(),
      artistMids: (row['artistMids'] as Map).cast<String, String>(),
      album: row['album'] as String,
      albumMid: row['albumMid'] as String?,
      durationMs: _milliseconds(row['durationMs']),
      qualityCatalogKnown: row['qualityCatalogKnown'] as bool,
      qualitySizes: {
        for (final quality in OnlineQuality.values)
          if (sizes[quality.name] case final int bytes) quality: bytes,
      },
    );
  }
}

abstract interface class PlaybackSessionStore {
  Future<PlaybackSession?> load();
  Future<void> save(PlaybackSession session);
}

class FilePlaybackSessionStore implements PlaybackSessionStore {
  const FilePlaybackSessionStore(this.directory);
  final Future<Directory> Function() directory;

  Future<File> _file() async =>
      File.fromUri((await directory()).uri.resolve('playback-session.json'));

  @override
  Future<PlaybackSession?> load() async {
    final json = await readSettingsJson(await _file(), 16 * 1024 * 1024);
    return json == null ? null : PlaybackSession.fromJson(json);
  }

  @override
  Future<void> save(PlaybackSession session) async =>
      writeSettingsJson(await _file(), session.toJson());
}
