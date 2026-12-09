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
  Future<List<QqTrack>> radar([PcmCancellation? owner]) => api.heartRadar(
    session: sessions.snapshot,
    cancellation: owner ?? PcmCancellation(),
  );
  Matcher failure(OnlineErrorKind kind) =>
      throwsA(isA<OnlineException>().having((e) => e.kind, 'kind', kind));

  const recentMethod = 'GetPlayRecentlyInfo';
  const recentParams = {'type': 4, 'updateTime': 0, 'requestCnt': 500};
  const match = {'name': '红心雷达', 'id': '7933'};
  Map<String, Object?> recent(List<Object?> entries) => {
    'data': {'geDanList': entries},
  };
  String method(QqAccountRequest request) =>
      (request.jsonBody!.entries.firstWhere((e) => e.key != 'comm').value
              as Map)['method']
          as String;

  test('signed recent playlists select the latest radar, then read only its fixed first 50 tracks', () async {
    http.reply = (r) async {
      expect(r.uri.toString(), 'https://u.y.qq.com/cgi-bin/musicu.fcg');
      expect(r.cookie, contains('musickey=fixture-key'));
      expect(r.userAgent, 'QQMusic 14090008(android 14)');
      expect(r.origin, 'https://y.qq.com');
      expect(r.referer, 'https://y.qq.com/');
      expect(r.jsonBody!['comm'], {
        'ct': 11,
        'cv': 14090008,
        'v': 14090008,
        'chid': '10003505',
        'qq': '42',
        'uin': '42',
        'authst': 'fixture-key',
        'tmeAppID': 'qqmusic',
        'tmeLoginType': 2,
        'format': 'json',
      });
      if (method(r) == recentMethod) {
        expect(r.jsonBody!['req_0'], {
          'module': 'music.musicasset.PlayRecentlyRead',
          'method': recentMethod,
          'param': recentParams,
        });
        return accountModuleResponse(
          r,
          recent([
            {'name': '我喜欢', 'dirid': 201, 'index': 0},
            {'name': '我整理的红心雷达', 'id': 888, 'index': 0},
            {'name': '红心雷达', 'id': 'bad-id', 'index': 0},
            {'name': '红心雷达', 'id': 5678, 'index': 5, 'lastTime': 100},
            {'name': '红心雷达', 'id': 1234, 'index': 1, 'lastTime': 1},
            {'name': '紅 心 雷 達', 'id': '7933', 'index': '1', 'last_time': '9'},
          ]),
        );
      }
      expect(r.jsonBody!['playlist'], {
        'module': 'music.srfDissInfo.DissInfo',
        'method': 'CgiGetDiss',
        'param': {
          'disstid': 7933,
          'dirid': 0,
          'song_begin': 0,
          'song_num': 50,
          'tag': true,
          'userinfo': true,
          'orderlist': true,
          'onlysonglist': false,
        },
      });
      return accountModuleResponse(r, {
        'total_song_num': 60,
        'songlist': [for (var i = 0; i < 60; i++) songJson(mid: 's$i')],
      });
    };
    final tracks = await radar();
    expect(tracks.map((s) => s.mid), [for (var i = 0; i < 50; i++) 's$i']);
    expect(tracks.first.mediaMid, 'media001');
    expect(http.requests.map(method), [recentMethod, 'CgiGetDiss']);
  });

  test('a directory locator wins over disstid, short pages use raw row offsets and do not pad with other songs', () async {
    http.reply = (r) async {
      if (method(r) == recentMethod) {
        return accountModuleResponse(r, {
          'geDanList': [
            {...match, 'name': '今天的紅心雷達', 'dirId': '731'},
          ],
        });
      }
      final params = (r.jsonBody!['playlist'] as Map)['param'] as Map;
      expect(params['dirid'], 731);
      expect(params['disstid'], 0);
      if (params['song_begin'] == 0) {
        return accountModuleResponse(r, {
          'songlist': [
            songJson(mid: 'a'),
            songJson(mid: 'a')..['type'] = 1,
            songJson(mid: 'b'),
          ],
          'total_song_num': 4,
        });
      }
      expect(params['song_begin'], 3);
      expect(params['song_num'], 47);
      return accountModuleResponse(r, {
        'songlist': [
          {
            'Track': {'track_info': songJson(mid: 'c')},
          },
        ],
        'total_song_num': 4,
      });
    };
    expect((await radar()).map((s) => s.mid), ['a', 'b', 'c']);
    expect(http.requests.map(method), [
      recentMethod,
      'CgiGetDiss',
      'CgiGetDiss',
    ]);
  });

  test('a new account or history without radar needs just one successful recent read', () async {
    for (final data in [
      recent([]),
      {'code': -300, ...recent([])},
      {'code': '-300', 'geDanList': []},
      recent([
        {'id': 123, 'name': '我喜欢'},
        {'dirid': 202, 'name': '每日推荐'},
        {'dirId': 201, 'name': '红心雷达'},
      ]),
    ]) {
      http.reply = (r) async => accountModuleResponse(r, data);
      final before = http.requests.length;
      expect(await radar(), isEmpty);
      expect(http.requests.skip(before).map(method), [recentMethod]);
    }
    expect(sessions.account?.id, '42');
  });
  test(
    'a real empty radar playlist is empty without another source or picker',
    () async {
      http.reply = (r) async => accountModuleResponse(
        r,
        method(r) == recentMethod
            ? recent([
                {'name': '红心雷达', 'dirid': 123},
              ])
            : {'songlist': []},
      );
      expect(await radar(), isEmpty);
      expect(http.requests.map(method), [recentMethod, 'CgiGetDiss']);
      expect(
        ((http.requests.last.jsonBody!['playlist'] as Map)['param']
            as Map)['dirid'],
        123,
      );
    },
  );
  test('only payload -300 with an explicit empty history may become empty; failures remain errors', () async {
    for (final (data, kind) in [
      (
        {
          'data': {'geDanList': 'invalid'},
        },
        OnlineErrorKind.malformedResponse,
      ),
      ({'songs': []}, OnlineErrorKind.malformedResponse),
      (
        recent([
          {'id': '0x123', 'name': '红心雷达'},
        ]),
        OnlineErrorKind.malformedResponse,
      ),
      ({'code': -300}, OnlineErrorKind.operationRejected),
      (
        {
          'code': -300,
          ...recent([match]),
        },
        OnlineErrorKind.operationRejected,
      ),
      (
        {'code': -300, 'subcode': -500, ...recent([])},
        OnlineErrorKind.operationRejected,
      ),
    ]) {
      http.reply = (r) async => accountModuleResponse(r, data);
      await expectLater(radar(), failure(kind));
    }
    http.reply = (r) async => accountModuleResponse(r, recent([]), code: -300);
    await expectLater(radar(), failure(OnlineErrorKind.operationRejected));
    expect(http.requests.map(method), everyElement(recentMethod));
    http.reply = (r) async => accountModuleResponse(
      r,
      method(r) == recentMethod
          ? recent([match])
          : {'code': -300, 'songlist': []},
    );
    await expectLater(radar(), failure(OnlineErrorKind.operationRejected));
    expect(http.requests.last.jsonBody, contains('playlist'));
  });
  test('an overlapping page with no new MID ends this radar; no third detail or unrelated requests', () async {
    http.reply = (r) async => accountModuleResponse(
      r,
      method(r) == recentMethod
          ? recent([match])
          : {
              'songlist': [songJson(mid: 'repeat')],
              'hasmore': true,
            },
    );
    expect((await radar()).map((t) => t.mid), ['repeat']);
    expect(http.requests.map(method), [
      recentMethod,
      'CgiGetDiss',
      'CgiGetDiss',
    ]);
  });
  test('no anonymous fallback on logout or throttling', () async {
    http.reply = (_) async => accountResponse({}, status: 429);
    await expectLater(radar(), failure(OnlineErrorKind.rateLimited));
    expect(sessions.account?.id, '42');
    await sessions.logout();
    await expectLater(radar(), failure(OnlineErrorKind.authenticationRequired));
    expect(http.requests, hasLength(1));
  });
  for (final atDetail in [false, true]) {
    for (final logout in [true, false]) {
      test(
        '${logout ? 'logout' : 'route cancellation'} during ${atDetail ? 'playlist' : 'history'} drops late results and stops next request',
        () async {
          final started = Completer<void>(),
              pending = Completer<QqAccountResponse>();
          final owner = PcmCancellation();
          http.reply = (r) async {
            if (atDetail && method(r) == recentMethod) {
              return accountModuleResponse(r, recent([match]));
            }
            started.complete();
            return pending.future;
          };
          final result = expectLater(
            radar(owner),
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
            accountModuleResponse(
              http.requests.last,
              atDetail
                  ? {
                      'songlist': [songJson(mid: 'late')],
                      'total_song_num': 50,
                    }
                  : recent([match]),
            ),
          );
          await result;
          await Future<void>.delayed(Duration.zero);
          expect(http.requests.map(method), [
            recentMethod,
            if (atDetail) 'CgiGetDiss',
          ]);
        },
      );
    }
  }
}
