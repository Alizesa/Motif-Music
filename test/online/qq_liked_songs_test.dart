import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/qq_account_transport.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_track.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  late QqSessionManager sessions;
  late FakeQqAccountTransport http;
  late QqAccountApi api;
  setUp(() async {
    sessions = await signedSession(MemoryQqVault());
    http = FakeQqAccountTransport();
    api = QqAccountApi(
      sessions: sessions,
      transport: http,
      coordinator: TestClock().coordinator(),
    );
  });
  tearDown(() async {
    api.close();
    await sessions.close();
  });

  Future<List<QqTrack>> liked([PcmCancellation? owner]) => api.likedSongs(
    session: sessions.snapshot,
    cancellation: owner ?? PcmCancellation(),
  );
  Matcher failure(OnlineErrorKind kind) =>
      throwsA(isA<OnlineException>().having((e) => e.kind, 'kind', kind));
  Map params(QqAccountRequest request) =>
      (request.jsonBody!['playlist'] as Map)['param'] as Map;

  test(
    'web-profile virtual likes keep authentication and raw row cursors',
    () async {
      http.reply = (r) async {
        expect(r.uri.toString(), 'https://u.y.qq.com/cgi-bin/musicu.fcg');
        expect(r.cookie, contains('musickey=fixture-key'));
        expect(r.userAgent, 'QQMusic 2005000982(android 14)');
        expect(r.referer, 'https://y.qq.com/');
        expect(r.origin, isNull);
        expect(r.jsonBody!['comm'], {
          'ct': 19,
          'cv': 0,
          'chid': '10003505',
          'qq': '42',
          'authst': 'fixture-key',
          'tmeAppID': 'qqmusic',
          'tmeLoginType': 2,
          'format': 'json',
        });
        final offset = params(r)['song_begin'] as int;
        expect(r.jsonBody!['playlist'], {
          'module': 'music.srfDissInfo.DissInfo',
          'method': 'CgiGetDiss',
          'param': {
            'disstid': 0,
            'dirid': 201,
            'song_begin': offset,
            'song_num': 100,
            'tag': true,
            'userinfo': true,
            'orderlist': true,
            'onlysonglist': false,
          },
        });
        return accountModuleResponse(r, {
          'total_song_num': 6,
          'songlist': switch (offset) {
            0 => [
              songJson(mid: 'a')
                ..['type'] = 2
                ..['album'] = {'name': 'Album', 'pmid': 'album001'},
              {},
              songJson(mid: 'a'),
            ],
            3 => [
              {
                'Track': {'track_info': songJson(mid: 'b')},
              },
              songJson(mid: 'c', legacy: true),
            ],
            5 => [songJson(mid: 'c')],
            _ => throw StateError('Unexpected cursor $offset'),
          },
        });
      };
      final tracks = await liked();
      expect(tracks.map((t) => t.mid), ['a', 'b', 'c']);
      expect(tracks.first.artists, ['Artist']);
      expect(tracks.first.songId, 42);
      expect(tracks.first.albumMid, 'album001');
      expect(tracks.first.artwork?.scheme, 'https');
      expect(tracks.first.mediaMid, 'media001');
      expect(tracks.first.songType, 2);
      expect(tracks.first.durationMs, 180000);
      expect(http.requests.map((r) => params(r)['song_begin']), [0, 3, 5]);
    },
  );

  test('without a total, a full page continues until a short page', () async {
    http.reply = (r) async => accountModuleResponse(r, {
      'songlist': [
        for (var i = 0; i < (params(r)['song_begin'] == 0 ? 100 : 1); i++)
          songJson(mid: 's${params(r)['song_begin']}x$i'),
      ],
    });
    expect(await liked(), hasLength(101));
    expect(http.requests.map((r) => params(r)['song_begin']), [0, 100]);
  });

  test(
    'an explicit empty list succeeds; malformed or stalled pages fail',
    () async {
      http.reply = (r) async =>
          accountModuleResponse(r, {'songlist': [], 'total_song_num': 0});
      expect(await liked(), isEmpty);
      for (final data in [
        <String, Object?>{},
        {'songlist': 'invalid'},
        {'songlist': 'invalid', 'total_song_num': 0},
        {'songlist': [], 'total_song_num': 1},
        {'songlist': [], 'hasmore': 1},
        {
          'songlist': [songJson(mid: 'repeat')],
          'hasmore': true,
        },
      ]) {
        http.reply = (r) async => accountModuleResponse(r, data);
        final before = http.requests.length;
        await expectLater(liked(), failure(OnlineErrorKind.malformedResponse));
        expect(http.requests.length - before, data['hasmore'] == true ? 2 : 1);
      }
      expect(sessions.account?.id, '42');
    },
  );

  test('a zero-total first page can omit or null its song list', () async {
    for (final data in [
      {'total_song_num': 0},
      {'songlist': null, 'total_song_num': '0'},
    ]) {
      http.reply = (r) async => accountModuleResponse(r, data);
      final before = http.requests.length;
      expect(await liked(), isEmpty);
      expect(http.requests.length - before, 1);
    }
  });

  test(
    'a later missing list cannot masquerade as a zero-total first page',
    () async {
      http.reply = (r) async => accountModuleResponse(r, {
        if (params(r)['song_begin'] == 0) 'songlist': [songJson()],
        'total_song_num': params(r)['song_begin'] == 0 ? 2 : 0,
      });
      await expectLater(liked(), failure(OnlineErrorKind.malformedResponse));
      expect(http.requests.map((r) => params(r)['song_begin']), [0, 1]);
    },
  );

  test(
    'payload code and subcode failures are rejected before list parsing',
    () async {
      for (final field in ['code', 'subcode']) {
        http.reply = (r) async =>
            accountModuleResponse(r, {field: -300, 'total_song_num': 0});
        await expectLater(liked(), failure(OnlineErrorKind.operationRejected));
        expect(sessions.account?.id, '42');
      }
      expect(http.requests, hasLength(2));
    },
  );

  test(
    'a later page failure rejects the whole read without public fallback',
    () async {
      http.reply = (r) async => accountModuleResponse(r, {
        'songlist': [songJson(mid: 'first')],
        'total_song_num': 2,
      }, code: params(r)['song_begin'] == 0 ? 0 : -300);
      await expectLater(liked(), failure(OnlineErrorKind.operationRejected));
      expect(http.requests.map((r) => params(r)['song_begin']), [0, 1]);
      expect(sessions.account?.id, '42');
    },
  );

  test(
    'throttling remains an explicit failure without retry or fallback',
    () async {
      http.reply = (_) async => accountResponse({}, status: 429);
      await expectLater(liked(), failure(OnlineErrorKind.rateLimited));
      expect(http.requests, hasLength(1));
      expect(sessions.account?.id, '42');
    },
  );

  test('expired credentials fail and clear the signed-in session', () async {
    http.reply = (r) async => accountModuleResponse(r, {}, code: 1000);
    await expectLater(liked(), failure(OnlineErrorKind.sessionExpired));
    expect(sessions.status, QqSessionStatus.expired);
    expect(http.requests, hasLength(1));
  });

  test('anonymous reads require login without making a request', () async {
    await sessions.logout();
    await expectLater(liked(), failure(OnlineErrorKind.authenticationRequired));
    expect(http.requests, isEmpty);
  });

  for (final logout in [false, true]) {
    test(
      '${logout ? 'logout' : 'route cancellation'} on page two discards late rows and stops paging',
      () async {
        final started = Completer<void>();
        final pending = Completer<QqAccountResponse>();
        final owner = PcmCancellation();
        http.reply = (r) async {
          if (params(r)['song_begin'] == 0) {
            return accountModuleResponse(r, {
              'songlist': [songJson(mid: 'first')],
              'total_song_num': 3,
            });
          }
          started.complete();
          return pending.future;
        };
        final result = expectLater(
          liked(owner),
          logout
              ? failure(OnlineErrorKind.sessionChanged)
              : throwsA(isA<PcmCancelled>()),
        );
        await started.future;
        if (logout) {
          await sessions.logout();
        } else {
          owner.cancel();
        }
        pending.complete(
          accountModuleResponse(http.requests.last, {
            'songlist': [songJson(mid: 'late')],
            'total_song_num': 3,
          }),
        );
        await result;
        await Future<void>.delayed(Duration.zero);
        expect(http.requests.map((r) => params(r)['song_begin']), [0, 1]);
      },
    );
  }
}
