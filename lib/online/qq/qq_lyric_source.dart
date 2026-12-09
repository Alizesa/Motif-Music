import 'dart:isolate';

import '../../audio/controlled_pcm.dart';
import '../../lyrics/lyric_disk_cache.dart';
import '../../lyrics/timed_lyrics.dart';
import '../domain/online_error.dart';
import '../network/qq_http_transport.dart';
import 'qq_lyric_parser.dart';
import 'qq_qrc_codec.dart';
import 'qq_response_parser.dart';
import 'qq_track.dart';

/// Public catalog lyrics for the exact original song, independent of the
/// chosen media script/platform. No title guesses or account cookies.
final class QqLyricSource {
  QqLyricSource(this.read, this.now, {this.disk});
  final LyricDiskCache? disk;
  final Future<Map<String, Object?>> Function(QqHttpRequest, String?) read;
  final DateTime Function() now;
  final _cache = <String, LyricCacheEntry>{};
  void _remember(String key, LyricCacheEntry entry) {
    _cache.remove(key);
    if (_cache.length >= 32) _cache.remove(_cache.keys.first);
    _cache[key] = entry;
  }

  static const _referer = 'https://y.qq.com/portal/player.html';
  static const _agent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120.0.0.0 Safari/537.36';
  final _pending = <String, _LyricFetch>{};
  void clear() {
    _cache.clear();
    for (final job in _pending.values) {
      job.owner.cancel();
    }
    _pending.clear();
  }

  Future<TimedLyrics> load(QqTrack track, PcmCancellation owner) async {
    owner.check();
    if (!validQqMid(track.mid)) throw ArgumentError('Invalid song identity');
    // Hydrating the optional numeric ID does not change the catalog song.
    final key = track.identity;
    final cached = _cache.remove(key);
    if (cached != null && cached.until.isAfter(now())) {
      _cache[key] = cached;
      return cached.lyrics;
    }
    var job = _pending[key];
    if (job == null) {
      if (_pending.length >= 16) {
        throw const OnlineException(OnlineErrorKind.queueFull);
      }
      final fresh = _LyricFetch();
      _pending[key] = fresh;
      fresh.result = Future.microtask(() => _fetch(track, key, fresh.owner))
          .whenComplete(() {
            if (identical(_pending[key], fresh)) _pending.remove(key);
          });
      job = fresh;
    }
    final shared = job;
    shared.readers++;
    var released = false;
    void release() {
      if (released) return;
      released = true;
      if (--shared.readers == 0 && identical(_pending[key], shared)) {
        _pending.remove(key);
        shared.owner.cancel();
      }
    }

    final unbind = owner.listen(release);
    try {
      return await owner.until(shared.result);
    } finally {
      unbind();
      release();
    }
  }

  Future<TimedLyrics> _fetch(
    QqTrack track,
    String key,
    PcmCancellation owner,
  ) async {
    owner.check();
    if (disk case final store?) {
      final hit = await owner.until(store.read(key, now(), owner));
      owner.check();
      if (hit != null) {
        _remember(key, hit);
        return hit.lyrics;
      }
    }
    final data = await read(
      QqHttpRequest(
        uri: Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg'),
        cancellation: owner,
        referer: _referer,
        userAgent: _agent,
        jsonBody: {
          'comm': {'ct': 19, 'cv': 0, 'tmeAppID': 'qqmusiclight'},
          'lyric': {
            'module': 'music.musichallSong.PlayLyricInfo',
            'method': 'GetPlayLyricInfo',
            'param': {
              'songMID': track.mid,
              'songID': (track.songId ?? 0) > 0 ? track.songId : 0,
              'platform': 0,
              'needNew': 1,
              'crypt': 0,
              'qrc': 1,
              'roma': 1,
              'trans': 1,
            },
          },
        },
      ),
      'lyric',
    );
    owner.check();
    var lyrics = await owner.until(_parseFields(data));
    owner.check();
    final fallback = lyrics.lines.isEmpty && lyrics.notice == null;
    // Only a successful but unusable primary response permits the public LRC
    // fallback. Rejection, throttling, cancellation and transport errors stop.
    if (fallback) {
      final web = await read(
        QqHttpRequest(
          uri: Uri.https(
            'c.y.qq.com',
            '/lyric/fcgi-bin/fcg_query_lyric_new.fcg',
            {'songmid': track.mid, 'format': 'json', 'nobase64': '1'},
          ),
          cancellation: owner,
          referer: _referer,
          userAgent: _agent,
        ),
        null,
      );
      owner.check();
      lyrics = await owner.until(_parseFields(web));
      if (lyrics.lines.isEmpty && lyrics.notice == null) {
        final raw = web['lyric'];
        if (raw != null && (raw is! String || raw.trim().isNotEmpty)) {
          // Do not remember an unreadable nonempty reply as 'no lyrics'.
          throw const OnlineException(OnlineErrorKind.malformedResponse);
        }
        lyrics = TimedLyrics.noLyrics();
      }
      owner.check();
    }
    final retention = lyrics.instrumental || lyrics.hasWordTiming
        ? const Duration(days: 30)
        : lyrics.lines.isNotEmpty
        ? const Duration(days: 7)
        : const Duration(hours: 6);
    final fetched = now();
    final entry = (until: fetched.add(retention), lyrics: lyrics);
    // A fully validated result is immediately reusable while its atomic write
    // finishes. Once published, leaving the page must not discard that write.
    _remember(key, entry);
    if (disk case final store?) {
      await owner.until(store.write(key, entry, fetched));
      owner.check();
    }
    return lyrics;
  }
}

Future<TimedLyrics> _parseFields(Map<String, Object?> data) async {
  final fields = <String, Object?>{
    for (final key in ['lyric', 'qrc', 'trans', 'roma'])
      if (data[key] case final String s when s.length <= qqLyricFieldLimit)
        key: s,
  };
  if (fields.values.whereType<String>().any(
    (s) => s.length > 8192 || isPackedQqLyric(s.trim()),
  )) {
    return Isolate.run(() => parseQqLyrics(fields));
  }
  return parseQqLyrics(fields);
}

class _LyricFetch {
  final owner = PcmCancellation();
  late final Future<TimedLyrics> result;
  int readers = 0;
}
