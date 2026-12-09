import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/qq/qq_lyric_parser.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/network/qq_http_transport.dart';

import 'online_fakes.dart';

void main() {
  test(
    'LRC orders repeated time tags, handles offset and decimal precision',
    () {
      final doc = parseQqLyrics({
        'lyric': '[ar:Demo]\r\n[offset:100]\r\n[01:00:125][00:02.2]Same [edit]\n[00:01.01]First\n[00:01.010]Duplicate\n[00:62]bad',
      });
      expect(doc.lines.map((l) => l.startMs), [910, 2100, 60025]);
      expect(doc.lines.map((l) => l.text), [
        'First',
        'Same [edit]',
        'Same [edit]',
      ]);
      expect(
        [doc.lineAt(909), doc.lineAt(910), doc.lineAt(4000), doc.lineAt(70000)],
        [-1, 0, 1, 2],
      );
    },
  );
  test('base64 XML QRC preserves words and decodes text rather than rendering markup', () {
    final data = base64Encode(
      utf8.encode(
        '<LyricInfo><Lyric_1 LyricContent="[1000,2000]风(1000,500) &amp; 海(1500,1500)&#10;[5000,500]帆(5000,500)"/></LyricInfo>',
      ),
    );
    final doc = parseQqLyrics({
      'qrc': data,
      'trans': '[00:01.2]Wind and sea\n[00:05]//',
      'roma': '[00:01]feng yu hai\n[00:07]too far',
    });
    final first = doc.lines.first;
    expect(first.text, '风 & 海');
    expect(first.words.last.text, ' & 海');
    expect(first.words.last.endMs, 3000);
    expect(
      [first.wordAt(999), first.wordAt(1499), first.wordAt(1500)],
      [-1, 0, 1],
    );
    expect(first.translation, 'Wind and sea');
    expect(first.romanization, 'feng yu hai');
    expect(doc.lines.last.translation, isNull);
    expect(doc.lines.last.romanization, isNull);
  });
  test('public QRC packed field and packed auxiliary text decode with real word durations', () {
    // Independently encoded synthetic UTF-8 + zlib QRC fixtures (no catalog lyrics).
    final doc = parseQqLyrics({
      'qrc': 1,
      'lyric': 'd6a2be95d644737268cec1f0e28a566b502f145c3a273f9474ae53284c12eaeddc5364f7888b77e6f6409efec74ea2ac34c9f5c027fd285079fb8ddc602adf2b',
      'trans': '32dabb4c5e9846fa08e07fcdb7a8990b012099de680ece3c',
    });
    expect(doc.lines.map((l) => l.text), ['风起', '走']);
    expect(doc.hasWordTiming, isTrue);
    final w = doc.lines.first.words.first;
    expect([w.startMs, w.endMs, w.progressAt(1200)], [1000, 1400, .5]);
    expect(doc.lines.first.translation, 'Wind');
    expect(
      parseQqLyrics({
        'lyric':
            '6335a7ee6200586db72dec74eba3e0d036b1974196768c2ca27b02aa779bf226a27b02aa779bf226'
            'a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226'
            'a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226'
            'a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226'
            'a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226'
            'a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226a27b02aa779bf226'
            'a27b02aa779bf226a27b02aa779bf226a27b02aa779bf2260b157eaa0bec72959a8990018a6ae7ad',
      }).lines,
      isEmpty,
    );
  });
  test('word timing in either payload outranks LRC; literal XML quotes and nominal line-end drift keep the timing', () {
    for (final field in ['qrc', 'lyric']) {
      final doc = parseQqLyrics({
        field: '<Lyric_1 LyricContent="[100,300]a"(100,100)b(200,220)" />',
        field == 'qrc' ? 'lyric' : 'qrc': '[00:00.1]other',
      });
      expect(doc.lines.single.text, 'a"b');
      expect(doc.lines.single.words.last.endMs, 420);
    }
    expect(parseQqLyrics({'lyric': '[00:00]LRC only'}).hasWordTiming, isFalse);
  });
  test('explicit instrumental and missing notices are states, not seekable lyric lines or title guesses', () {
    for (final v in [
      '纯音乐，无歌词',
      '[99:00.00]纯音乐，请欣赏。',
      base64Encode(utf8.encode('[00:00]此歌曲为没有填词的纯音乐，请您欣赏')),
      '[00:00]Instrumental',
    ]) {
      final doc = parseQqLyrics({'lyric': v});
      expect(doc.instrumental, isTrue);
      expect(doc.lines, isEmpty);
    }
    expect(parseQqLyrics({'lyric': '[00:00]暂无歌词'}).lines, isEmpty);
    expect(
      parseQqLyrics({'lyric': '', 'songName': 'Instrumental'}).instrumental,
      isFalse,
    );
    final song = parseQqLyrics({
      'lyric': '[00:00]Instrumental\n[00:02]Then we sing',
    });
    expect(song.instrumental, isFalse);
    expect(song.lines, hasLength(2));
  });
  test('broken word times degrade to line text and opaque payloads do not become lyrics', () {
    final doc = parseQqLyrics({'lyric': '[5000,100]前(5100,30)后(5000,30)'});
    expect(doc.lines.single.text, '前后');
    expect(doc.lines.single.words, isEmpty);
    for (final v in [
      '',
      'aa34bc00',
      '<html>not an audio catalog</html>',
      '[00:03]///',
      '[00:00]${'z' * 300000}',
    ]) {
      expect(parseQqLyrics({'lyric': v}).lines, isEmpty);
    }
  });
  test(
    'auxiliary timestamp matches one nearest original and drops identical text',
    () {
      final doc = parseQqLyrics({
        'lyric': '[00:01.0]a\n[00:01.8]b\n[00:05]c',
        'trans': '[00:01.6]B\n[00:01.79]closer\n[00:05]c',
      });
      expect(doc.lines.map((l) => l.translation), [null, 'closer', null]);
    },
  );
  test('too many timestamped rows have a bounded representation', () {
    final doc = parseQqLyrics({
      'lyric': List.generate(1600, (i) => '[$i,1]x($i,1)').join('\n'),
    });
    expect(doc.lines.length, 1500);
    expect(doc.lines.last.startMs, 1499);
  });
  group('public catalog lyric requests', () {
    late FakeQqTransport http;
    late TestClock clock;
    late QqMusicClient api;
    final track = QqTrack(
      mid: 'songA',
      title: '测试',
      artists: ['歌手'],
      album: '',
      mediaMid: 'notTheSongMid',
    );
    QqHttpResponse primary(Map<String, Object?> data) => jsonResponse({
      'code': 0,
      'lyric': {'code': 0, 'data': data},
    });
    setUp(() {
      http = FakeQqTransport();
      clock = TestClock();
      api = testClient(http, clock);
    });
    tearDown(() => api.close());
    test('uses the song MID without a detail or vkey request, no fallback for missing translation', () async {
      http.reply = (_) async => primary({'lyric': '[00:01]A'});
      final lyrics = await api.lyrics(track, PcmCancellation());
      expect(lyrics.lines.single.text, 'A');
      expect(await api.lyrics(track, PcmCancellation()), same(lyrics));
      final r = http.requests.single;
      expect(r.uri.host, 'u.y.qq.com');
      expect(r.jsonBody!['comm'], {
        'ct': 19,
        'cv': 0,
        'tmeAppID': 'qqmusiclight',
      });
      final module = r.jsonBody!['lyric'] as Map;
      expect(module['module'], 'music.musichallSong.PlayLyricInfo');
      expect(module['method'], 'GetPlayLyricInfo');
      expect(module['param'], {
        'songID': 0,
        'songMID': 'songA',
        'platform': 0,
        'needNew': 1,
        'crypt': 0,
        'qrc': 1,
        'roma': 1,
        'trans': 1,
      });
      expect(r.referer, 'https://y.qq.com/portal/player.html');
    });
    test('unusable primary falls back once to plain web LRC and shares the rate limit', () async {
      http.reply = (r) async => r.jsonBody == null
          ? jsonResponse({
              'code': 0,
              'lyric': '[00:01]Fallback',
              'trans': '[00:01]译文',
            })
          : primary({'qrc': 'opaque'});
      final doc = await api.lyrics(track, PcmCancellation());
      expect(doc.lines.single.translation, '译文');
      expect(http.requests.length, 2);
      expect(clock.waits, isNotEmpty);
      expect(http.requests.last.uri.queryParameters, {
        'format': 'json',
        'nobase64': '1',
        'songmid': 'songA',
      });
      clock.advance(const Duration(minutes: 2));
      http.reply = (_) async => primary({'lyric': '[00:01]Better'});
      expect(
        (await api.lyrics(track, PcmCancellation())).lines.single.text,
        'Fallback',
      );
      expect(http.requests, hasLength(2));
      clock.advance(const Duration(days: 7));
      expect(
        (await api.lyrics(track, PcmCancellation())).lines.single.text,
        'Better',
      );
    });
    for (final status in [401, 403, 429, 503]) {
      test('HTTP $status stops without a secondary endpoint', () async {
        http.reply = (_) async => jsonResponse({}, status: status);
        await expectLater(
          api.lyrics(track, PcmCancellation()),
          throwsA(isA<OnlineException>()),
        );
        expect(http.requests.length, 1);
        await expectLater(
          api.publicDetail('songA'),
          throwsA(isA<OnlineException>()),
        );
        expect(http.requests.length, 1);
      });
    }
    test(
      'application-level lyric refusal also applies cooldown to other requests',
      () async {
        http.reply = (_) async => jsonResponse({
          'code': 0,
          'lyric': {'code': 2000},
        });
        await expectLater(
          api.lyrics(track, PcmCancellation()),
          throwsA(isA<OnlineException>()),
        );
        await expectLater(
          api.publicDetail(track.mid),
          throwsA(isA<OnlineException>()),
        );
        expect(http.requests.length, 1);
      },
    );
    test('cancelled late reply cannot fallback or poison the next request for the same song', () async {
      final entered = Completer<void>();
      final stalled = Completer<QqHttpResponse>();
      http.reply = (_) {
        entered.complete();
        return stalled.future;
      };
      final cancel = PcmCancellation();
      final old = expectLater(
        api.lyrics(track, cancel),
        throwsA(isA<PcmCancelled>()),
      );
      await entered.future;
      cancel.cancel();
      await old;
      http.reply = (_) async => primary({'lyric': '[00:01]new'});
      final result = await api.lyrics(track, PcmCancellation());
      stalled.complete(primary({}));
      await Future<void>.delayed(Duration.zero);
      expect(result.lines.single.text, 'new');
      expect(http.requests, hasLength(2));
      expect(http.requests.first.cancellation!.cancelled, isTrue);
    });
    test(
      'cancelled lyric behind another foreground job sends no lyric request',
      () async {
        final entered = Completer<void>();
        final pending = Completer<QqHttpResponse>();
        http.reply = (_) {
          entered.complete();
          return pending.future;
        };
        final search = api.search('fixture');
        await entered.future;
        final cancel = PcmCancellation();
        final retired = expectLater(
          api.lyrics(track, cancel),
          throwsA(isA<PcmCancelled>()),
        );
        cancel.cancel();
        await retired;
        pending.complete(searchResponse());
        await search;
        expect(http.requests, hasLength(1));
      },
    );
  });
}
