import '../../audio/controlled_pcm.dart';
import '../../lyrics/timed_lyrics.dart';
import '../network/qq_http_transport.dart';
import 'qq_lyric_parser.dart';
import 'qq_response_parser.dart';
import 'qq_track.dart';

/// Public catalog lyrics for the exact original song, independent of the
/// chosen media script/platform. No cookies, search by title, or disk cache.
final class QqLyricSource {
  QqLyricSource(this.read, this.now);
  final Future<Map<String, Object?>> Function(QqHttpRequest, String?) read;
  final DateTime Function() now;
  final _cache = <(String, int?), ({DateTime until, TimedLyrics lyrics})>{};
  static const _referer = 'https://y.qq.com/portal/player.html';
  static const _agent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120.0.0.0 Safari/537.36';
  void clear() => _cache.clear();
  Future<TimedLyrics> load(QqTrack track, PcmCancellation owner) async {
    owner.check();
    if (!validQqMid(track.mid)) throw ArgumentError('Invalid song identity');
    final key = (track.identity, track.songId);
    final cached = _cache.remove(key);
    if (cached != null && cached.until.isAfter(now())) {
      _cache[key] = cached;
      return cached.lyrics;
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
    var lyrics = parseQqLyrics(data);
    final fallback = lyrics.lines.isEmpty;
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
      lyrics = parseQqLyrics(web);
    }
    if (_cache.length >= 8) _cache.remove(_cache.keys.first);
    _cache[key] = (
      until: now().add(
        fallback ? const Duration(minutes: 1) : const Duration(minutes: 10),
      ),
      lyrics: lyrics,
    );
    return lyrics;
  }
}
