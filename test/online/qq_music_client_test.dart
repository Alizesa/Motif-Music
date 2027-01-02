import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/qq_public_search.dart'
    show qqPublicSearchRequest;
import 'package:motif/online/qq/qq_response_parser.dart';

import 'online_fakes.dart';
import 'request_coordinator_test.dart' show kind;

void main() {
  late FakeQqTransport http;
  late TestClock clock;
  setUp(() {
    http = FakeQqTransport();
    clock = TestClock();
  });

  test('public request body and checksum match both original LX clients', () {
    // Fixed vectors from the original desktop v2.12.7 and mobile v1.9.4.
    const id = '0123456789ABCDEF0123456789ABCDEF00042';
    for (final (query, page, count, sign, digest) in [
      (
        '周杰伦 稻香',
        2,
        30,
        'zzcd5baad4fdnvk1soy6qqqjam0tka8htl1via5f5428c',
        '62097a43c293c83984f6b07371235c15722136918e6240b06011ed6997b34ef5',
      ),
      (
        r'A & "B" \ C',
        1,
        3,
        'zzc61bf47by8eiitspyopxzfdukwj5e4jjs84265bceb',
        '2708595a348946af7b73cb6c14b90555bffd8b971acda805f329c390ccbb103b',
      ),
    ]) {
      final request = qqPublicSearchRequest(query, page, count, searchId: id);
      expect(request.uri.path, '/cgi-bin/musics.fcg');
      expect(request.uri.queryParameters, {'sign': sign});
      expect(
        sha256.convert(utf8.encode(jsonEncode(request.jsonBody))).toString(),
        digest,
      );
      final comm = request.jsonBody!['comm'] as Map;
      expect(comm['uin'], '0');
      expect(comm['tmeLoginType'], 0);
      expect(comm['psrf_qqaccess_token'], isEmpty);
      expect(comm.containsKey('authst'), isFalse);
    }
  });

  test(
    'startup does no network and identical normalized searches coalesce',
    () async {
      http.reply = (_) async => searchResponse();
      final api = testClient(http, clock);
      addTearDown(api.close);
      expect(http.requests, isEmpty);
      final pages = await Future.wait([
        api.search('  周杰伦   稻香 '),
        api.search('周杰伦 稻香'),
      ]);
      expect(http.requests.length, 1);
      expect(pages.first.tracks.single.mid, 'songMid001');
      final uri = http.requests.single.uri;
      expect(uri.host, 'u.y.qq.com');
      expect(uri.scheme, 'https');
      expect(uri.path, '/cgi-bin/musics.fcg');
      expect(uri.queryParameters['sign'], matches(r'^zzc[a-z0-9]+$'));
      expect((http.requests.single.jsonBody!['comm'] as Map)['uin'], '0');
      final module =
          http.requests.single.jsonBody![qqPublicSearchModule] as Map;
      expect(module['module'], 'music.search.SearchCgiService');
      expect(module['method'], 'DoSearchForQQMusicDesktop');
      expect((module['param'] as Map)['query'], '周杰伦 稻香');
      expect(
        (module['param'] as Map)['searchid'],
        matches(r'^[0-9A-F]{32}[0-9]{5}$'),
      );
      expect(http.requests.single.userAgent, 'QQMusic 14090508(android 12)');
    },
  );

  test('pagination is explicit and search results never trigger detail or URL probes', () async {
    http.reply = (_) async => searchResponse(total: 45);
    final api = testClient(http, clock);
    addTearDown(api.close);
    final page = await api.search('Song');
    expect(page.hasMore, isTrue);
    expect(http.requests.length, 1);
    await api.search('Song', page: 2);
    expect(http.requests.length, 2);
    final module = http.requests.last.jsonBody![qqPublicSearchModule] as Map;
    expect((module['param'] as Map)['page_num'], 2);
    expect(
      http.requests.every((r) => r.jsonBody!.containsKey(qqPublicSearchModule)),
      isTrue,
    );
  });

  test('anonymous search accepts the upstream req response and preserves an actual empty result', () async {
    http.reply = (_) async =>
        searchResponse(module: 'req', tracks: [], total: 0);
    final api = testClient(http, clock);
    addTearDown(api.close);
    final page = await api.search('No results');
    expect(page.tracks, isEmpty);
    expect(page.total, 0);
    expect(page.hasMore, isFalse);
    expect(http.requests, hasLength(1));
  });

  test('invalid search input is rejected before queueing anything', () {
    final api = testClient(http, clock);
    addTearDown(api.close);
    expect(() => api.search('  '), throwsArgumentError);
    expect(() => api.search('Song', pageSize: 31), throwsArgumentError);
    expect(() => api.search('Song', page: 0), throwsArgumentError);
    expect(() => api.detail('../secret'), throwsArgumentError);
    expect(http.requests, isEmpty);
  });

  test('legacy and current QQ fields preserve identity, duration and version words', () {
    for (final legacy in [true, false]) {
      final track = parseQqTrack({
        ...songJson(legacy: legacy),
        'subtitle': 'Live',
      });
      expect(track.title, 'Song (Live)');
      expect(track.songId, 42);
      expect(track.mediaMid, 'media001');
      expect(track.metadata.artist, 'Artist');
      expect(track.durationMs, 180000);
      expect(track.qualitySizes[OnlineQuality.high], greaterThan(0));
      expect(track.metadata.quality.hasKnownMetric, isFalse);
    }
  });

  test('missing values stay unknown and encoded titles are decoded without guessing', () {
    final json = songJson()
      ..remove('interval')
      ..remove('singer')
      ..remove('file');
    json['name'] = 'Song &amp; Remix &#x4e00;';
    final track = parseQqTrack(json);
    expect(track.title, 'Song & Remix 一');
    expect(track.durationMs, isNull);
    expect(track.artists, isEmpty);
    expect(track.mediaMid, isNull);
    expect(track.qualitySizes, isEmpty);
    expect(track.metadata.quality.hasKnownMetric, isFalse);
  });

  test('display translations preserve decoded original names and version markers for matching', () {
    for (final legacy in [true, false]) {
      final track = parseQqTrack({
        ...songJson(legacy: legacy),
        if (legacy) 'songname': 'Song &amp; Remix',
        if (!legacy) 'name': 'Song &amp; Remix',
        'title': '译名',
        'subtitle': 'Live',
      });
      expect(track.title, '译名 (Live)');
      expect(track.metadata.title, 'Song & Remix (Live)');
      final detail = parseQqTrack({
        ...songJson(),
        'title': '另一译名',
        'subtitle': 'Live',
      }, detail: true);
      expect(track.withDetail(detail).metadata.title, 'Song & Remix (Live)');
      final displayOnly = parseQqTrack({'mid': track.mid, 'title': '译名'});
      expect(displayOnly.metadata.title, '译名');
      expect(
        displayOnly.withDetail(track).metadata.title,
        'Song & Remix (Live)',
      );
    }
  });

  test(
    'invalid siblings are dropped and duplicate mids do not create duplicates',
    () async {
      http.reply = (_) async => searchResponse(
        tracks: [
          songJson(),
          {'mid': 'bad'},
          songJson(),
        ],
      );
      final api = testClient(http, clock);
      addTearDown(api.close);
      expect((await api.search('Song')).tracks.length, 1);
      expect(http.requests.length, 1);
    },
  );

  test(
    'malformed success is negative cached instead of cached as an empty result',
    () async {
      http.reply = (_) async => jsonResponse({'code': 0, 'data': {}});
      final api = testClient(http, clock);
      addTearDown(api.close);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          api.search('Song'),
          throwsA(kind(OnlineErrorKind.malformedResponse)),
        );
      }
      expect(http.requests.length, 1);
    },
  );

  test(
    'search and detail TTLs are independent with no background refresh',
    () async {
      http.reply = (r) async => r.jsonBody!.containsKey(qqPublicSearchModule)
          ? searchResponse()
          : moduleResponse({'track_info': songJson()});
      final api = testClient(http, clock);
      addTearDown(api.close);
      await api.search('Song');
      await api.detail('songMid001');
      clock.advance(const Duration(minutes: 11));
      await api.detail('songMid001');
      await api.search('Song');
      expect(http.requests.length, 3);
      clock.advance(const Duration(hours: 24));
      await api.detail('songMid001');
      expect(http.requests.length, 4);
    },
  );

  test(
    'detail checks returned identity and makes only one module call',
    () async {
      http.reply = (_) async =>
          moduleResponse({'track_info': songJson(mid: 'wrongMid')});
      final api = testClient(http, clock);
      addTearDown(api.close);
      await expectLater(
        api.detail('songMid001'),
        throwsA(kind(OnlineErrorKind.malformedResponse)),
      );
      expect(http.requests.length, 1);
      final req = http.requests.single.jsonBody!['req_1'] as Map;
      expect(req['module'], 'music.pf_song_detail_svr');
      expect(req['method'], 'get_song_detail_yqq');
    },
  );

  test(
    'one chosen tier makes one ticket request and caches its URL briefly',
    () async {
      http.reply = (_) async => moduleResponse({
        'midurlinfo': [
          {
            'result': 0,
            'songmid': 'songMid001',
            'purl': 'M800media001.mp3?vkey=example',
          },
        ],
        'sip': ['http://media.example/', 'https://media.example/'],
      });
      final api = testClient(http, clock);
      addTearDown(api.close);
      final track = parseQqTrack(songJson());
      final first = await api.resolve(track, OnlineQuality.high);
      await api.resolve(track, OnlineQuality.high);
      expect(http.requests.length, 1);
      expect(first.uri.scheme, 'https');
      expect(first.requestedQuality, OnlineQuality.high);
      expect(first.reportedQuality, isNull);
      final params =
          (http.requests.single.jsonBody!['req_1'] as Map)['param'] as Map;
      expect(params['filename'], [
        'M800media001.mp3',
        'M800media001media001.mp3',
      ]);
      expect(params['songmid'], ['songMid001', 'songMid001']);
      expect(params['songtype'], [0, 0]);
      expect(params['uin'], '0');
      expect(params['guid'], '1234567890');
      expect(params['platform'], '23');
      expect(params['quality'], 'M800');
      expect(params['h5queryversion'], 1);
      expect(params['firstlogin'], 1);
      expect(params['newver'], 1);
      expect(params['nohash'], 0);
      clock.advance(const Duration(seconds: 31));
      await api.resolve(track, OnlineQuality.high);
      expect(http.requests.length, 2);
      final again =
          (http.requests.last.jsonBody!['req_1'] as Map)['param'] as Map;
      expect(again['guid'], params['guid']);
    },
  );

  void expectPublicTickets(List<String> tiers) {
    expect(http.requests, hasLength(tiers.length));
    for (final (i, request) in http.requests.indexed) {
      expect(request.uri, Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg'));
      final rpc = request.jsonBody!['req_1'] as Map;
      final params = rpc['param'] as Map;
      expect(rpc['method'], 'UrlGetVkey');
      expect(params['platform'], '23');
      expect(params['uin'], '0');
      expect(params['quality'], tiers[i]);
      expect((params['filename'] as List).first, startsWith(tiers[i]));
    }
  }

  test(
    'a lower file needs its own matching ticket and verified tier',
    () async {
      http.reply = (_) async => moduleResponse({
        'midurlinfo': [
          {'result': 0, 'purl': 'M500media001.mp3'},
        ],
        'sip': ['https://media.example/'],
      });
      final api = testClient(http, clock);
      addTearDown(api.close);
      final stream = await api.resolve(
        parseQqTrack(songJson()),
        OnlineQuality.high,
      );
      expectPublicTickets(['M800', 'M500']);
      expect(stream.requestedQuality, OnlineQuality.high);
      expect(stream.effectiveQuality, OnlineQuality.standard);
    },
  );

  for (final filename in ['C400media001.m4a', 'M800wrongMid.mp3']) {
    test(
      'rejects the trial or wrong recording on every tier: $filename',
      () async {
        http.reply = (_) async => moduleResponse({
          'midurlinfo': [
            {'result': 0, 'purl': filename},
          ],
          'sip': ['https://media.example/'],
        });
        final api = testClient(http, clock);
        addTearDown(api.close);
        await expectLater(
          api.resolve(parseQqTrack(songJson()), OnlineQuality.high),
          throwsA(kind(OnlineErrorKind.unavailable)),
        );
        expectPublicTickets(['M800', 'M500']);
      },
    );
  }

  test('empty public tickets only advance through allowed App tiers', () async {
    http.reply = (_) async => moduleResponse({
      'midurlinfo': [
        {'result': 0, 'purl': ''},
      ],
    });
    final api = testClient(http, clock);
    addTearDown(api.close);
    await expectLater(
      api.resolve(parseQqTrack(songJson()), OnlineQuality.lossless),
      throwsA(kind(OnlineErrorKind.unavailable)),
    );
    expectPublicTickets(['F000', 'M800', 'M500']);
  });

  test('failed vkey rows are rejected without probing another tier', () async {
    http.reply = (_) async => moduleResponse({
      'midurlinfo': [
        {
          'result': 1,
          'songmid': 'songMid001',
          'purl': 'M800media001.mp3?vkey=trial',
        },
      ],
      'sip': ['https://media.example/'],
    });
    final api = testClient(http, clock);
    addTearDown(api.close);
    await expectLater(
      api.resolve(parseQqTrack(songJson()), OnlineQuality.high),
      throwsA(kind(OnlineErrorKind.operationRejected)),
    );
    expect(http.requests.length, 1);
  });

  for (final retryAfter in [
    '300',
    HttpDate.format(DateTime.utc(2026, 11, 21, 0, 5)),
  ]) {
    test(
      'HTTP retry-after stops cross-operation traffic: $retryAfter',
      () async {
        http.reply = (_) async =>
            jsonResponse({}, status: 429, retryAfter: retryAfter);
        final api = testClient(http, clock);
        addTearDown(api.close);
        await expectLater(
          api.search('Song'),
          throwsA(kind(OnlineErrorKind.rateLimited)),
        );
        clock.advance(const Duration(minutes: 4));
        await expectLater(
          api.detail('songMid001'),
          throwsA(kind(OnlineErrorKind.rateLimited)),
        );
        expect(http.requests.length, 1);
      },
    );
  }

  test(
    'provider rejection halts queue without trying a compatibility API',
    () async {
      http.reply = (_) async => moduleResponse({}, code: 2000);
      final api = testClient(http, clock);
      addTearDown(api.close);
      await expectLater(
        api.detail('songMid001'),
        throwsA(kind(OnlineErrorKind.rejected)),
      );
      await expectLater(
        api.search('Other'),
        throwsA(kind(OnlineErrorKind.rejected)),
      );
      expect(http.requests.length, 1);
    },
  );

  test(
    'an HTML challenge pauses source-wide requests even with status 200',
    () async {
      http.reply = (_) async =>
          QqHttpResponse(statusCode: 200, body: '<html>challenge</html>');
      final api = testClient(http, clock);
      addTearDown(api.close);
      await expectLater(
        api.search('Song'),
        throwsA(kind(OnlineErrorKind.rejected)),
      );
      await expectLater(
        api.search('Other'),
        throwsA(kind(OnlineErrorKind.rejected)),
      );
      expect(http.requests.length, 1);
    },
  );

  test(
    'close prevents further requests and sanitized failures reveal no URL',
    () async {
      http.reply = (_) async => throw StateError('secret cookie or URL');
      final api = testClient(http, clock);
      try {
        await api.search('Song');
        fail('Expected request failure');
      } on OnlineException catch (error) {
        expect('$error', isNot(contains('secret')));
      }
      api.close();
      expect(http.closed, isTrue);
      await expectLater(
        api.search('Later'),
        throwsA(kind(OnlineErrorKind.closed)),
      );
      expect(http.requests.length, 1);
    },
  );
}
