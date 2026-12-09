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

  test('uses only the signed TrackRelationServer radar contract, retaining first-seen MIDs and playable metadata', () async {
    http.reply = (r) async {
      final page = http.requests.length;
      expect(r.uri.toString(), 'https://u.y.qq.com/cgi-bin/musicu.fcg');
      expect(r.cookie, contains('musickey=fixture-key'));
      expect(r.userAgent, 'QQMusic 14090008(android 14)');
      expect(r.origin, 'https://y.qq.com');
      expect(r.referer, 'https://y.qq.com/');
      expect(r.jsonBody, {
        'comm': {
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
        },
        'req_0': {
          'module': 'music.recommend.TrackRelationServer',
          'method': 'GetRadarSong',
          'param': {
            'Page': page,
            'ReqType': 0,
            'FavSongs': [],
            'EntranceSongs': [],
          },
        },
      });
      return accountModuleResponse(
        r,
        page == 1
            ? {
                'HasMore': 1,
                'VecSongs': [
                  null,
                  {'Track': songJson(mid: 'first')},
                ],
              }
            : {
                'HasMore': false,
                'VecSongs': [
                  {'Track': songJson(mid: 'first')..['type'] = 1},
                  {
                    'Track': {'songInfo': songJson(mid: 'second')},
                  },
                  {
                    'Track': {
                      'track_info': {'song_mid': 'third', 'name': 'Song 3'},
                    },
                  },
                ],
              },
      );
    };
    final songs = await radar();
    expect(songs.map((t) => t.mid), ['first', 'second', 'third']);
    expect(songs.first.mediaMid, 'media001');
    expect(songs.first.songType, 0);
    expect(http.requests, hasLength(2));
  });

  test('valid new-account empty replies stop immediately, even when HasMore is true with an empty list', () async {
    for (final data in <Map<String, Object?>>[
      {},
      {'HasMore': 0},
      {'HasMore': true, 'VecSongs': []},
      {'code': 0, 'VecSongs': null},
    ]) {
      http.reply = (r) async => accountModuleResponse(r, data);
      final before = http.requests.length;
      expect(await radar(), isEmpty);
      expect(http.requests.length, before + 1);
    }
  });
  test('only a successful named radar module may omit its data', () async {
    http.reply = (_) async => accountResponse({
      'code': 0,
      'req_0': {'code': 0},
    });
    expect(await radar(), isEmpty);
    http.reply = (_) async => accountResponse({
      'code': 0,
      'req_0': {'code': 403},
    });
    await expectLater(radar(), failure(OnlineErrorKind.rejected));
  });
  test(
    'an invalid list or a business failure is not a successful empty result',
    () async {
      for (final data in <Map<String, Object?>>[
        {'VecSongs': 'oops'},
        {
          'VecSongs': [
            {
              'Track': {'id': 45, 'name': 'No MID'},
            },
          ],
        },
        {'HasMore': true},
      ]) {
        http.reply = (r) async => accountModuleResponse(r, data);
        await expectLater(radar(), failure(OnlineErrorKind.malformedResponse));
      }
      http.reply = (r) async =>
          accountModuleResponse(r, {'code': -300, 'VecSongs': []});
      await expectLater(radar(), failure(OnlineErrorKind.operationRejected));
      expect(http.requests, hasLength(4));
    },
  );
  test('duplicate page stops without fallback, and page/count budgets are independent', () async {
    http.reply = (r) async => accountModuleResponse(r, {
      'VecSongs': [songJson(mid: 'same')],
    });
    expect((await radar()).map((t) => t.mid), ['same']);
    expect(http.requests, hasLength(2));
    http.reply = (r) async => accountModuleResponse(r, {
      'VecSongs': [songJson(mid: 'r${http.requests.length}')],
      'HasMore': true,
    });
    expect(await radar(), hasLength(5));
    expect(http.requests, hasLength(7));
    http.reply = (r) async => accountModuleResponse(r, {
      'VecSongs': List.generate(
        30,
        (i) => songJson(mid: 'p${http.requests.length}r$i'),
      ),
      'HasMore': true,
    });
    expect(await radar(), hasLength(50));
    expect(http.requests, hasLength(9));
  });
  test('no anonymous fallback on logout or throttling', () async {
    http.reply = (_) async => accountResponse({}, status: 429);
    await expectLater(radar(), failure(OnlineErrorKind.rateLimited));
    expect(sessions.account?.id, '42');
    await sessions.logout();
    await expectLater(radar(), failure(OnlineErrorKind.authenticationRequired));
    expect(http.requests, hasLength(1));
  });
  for (final logout in [true, false]) {
    test(
      '${logout ? 'logout' : 'leaving the route'} drops the partial list and does not fetch another page',
      () async {
        final started = Completer<void>(),
            pending = Completer<QqAccountResponse>();
        final owner = PcmCancellation();
        http.reply = (r) async {
          if (http.requests.length == 1) {
            return accountModuleResponse(r, {
              'VecSongs': [songJson(mid: 'first')],
              'HasMore': true,
            });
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
          accountModuleResponse(http.requests.last, {
            'VecSongs': [songJson(mid: 'late')],
            'HasMore': true,
          }),
        );
        await result;
        await Future<void>.delayed(Duration.zero);
        expect(http.requests, hasLength(2));
      },
    );
  }
}
