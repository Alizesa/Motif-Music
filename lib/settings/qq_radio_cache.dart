import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../online/qq/qq_home_parser.dart' show qqRadioBatchSize;
import '../online/qq/qq_track.dart';
import 'json_settings_file.dart';
import 'playback_session_store.dart';

/// A single dated batch per account. Reuse the queue's catalog-only encoding
/// so the cache contains no login data, playback URLs or raw QQ responses.
class QqRadioCache {
  const QqRadioCache(this.directory);
  final Future<Directory> Function() directory;

  Future<File> _file(String accountId) async {
    final key = sha256.convert(utf8.encode(accountId));
    return File.fromUri((await directory()).uri.resolve('qq-radio-$key.json'));
  }

  Future<List<QqTrack>?> read(String accountId, DateTime day) async {
    try {
      final json = await readSettingsJson(await _file(accountId), 512 * 1024);
      if (json == null || json['day'] != day.toIso8601String()) return null;
      final tracks = PlaybackSession.fromJson(json).tracks;
      if (tracks.isEmpty ||
          tracks.length > qqRadioBatchSize ||
          tracks.map((track) => track.mid).toSet().length != tracks.length) {
        return null;
      }
      return tracks;
    } catch (_) {
      // Missing, corrupt or incompatible cache entries are ordinary misses.
      return null;
    }
  }

  Future<void> write(
    String accountId,
    DateTime day,
    List<QqTrack> tracks,
  ) async {
    try {
      await writeSettingsJson(await _file(accountId), {
        ...PlaybackSession(tracks: tracks).toJson(),
        'day': day.toIso8601String(),
      });
    } on Exception {
      // The in-memory batch remains usable without a writable cache directory.
    }
  }
}
