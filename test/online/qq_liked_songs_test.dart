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
  late TestClock clock;
  late QqSessionManager sessions;
  late FakeQqAccountTransport http;
  late QqAccountApi api;
  setUp(() async {
    clock = TestClock();
    sessions = await signedSession(MemoryQqVault());
    http = FakeQqAccountTransport();
    api = QqAccountApi(
      sessions: sessions,
      transport: http,
      coordinator: clock.coordinator(),
      now: clock.now,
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

  final song = QqTrack(
    mid: 'mixed',
    songId: 12003,
    songType: 2,
    title: 'Mixed',
    artists: const ['Singer'],
    album: '',
  );
  Future<void> change(bool liked, {QqTrack? track}) => api.likes.setLiked(
    track ?? song,
    liked: liked,
    session: sessions.snapshot,
  );
  Future<void> loadEmpty() async {
    http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
    await api.likes.refresh();
    expect(api.likes.tracks, isEmpty);
  }

  test('preloading once per login retains aliases through renewal but not re-login', () async {
    await sessions.logout();
    api.likes.startPreloading();
    await Future<void>.delayed(Duration.zero);
    expect(http.requests, isEmpty);

    http.reply = (r) async => accountModuleResponse(r, {
      'songlist': [songJson(mid: 'alias')..['id'] = song.songId],
    });
    await sessions.completeLogin(await sessions.beginLogin(), testCredential());
    await Future<void>.delayed(Duration.zero);
    expect(api.likes.isLiked(song), isTrue);
    expect(http.requests, hasLength(1));
    await sessions.renew(sessions.snapshot, testCredential(key: 'renewed'));
    api.likes.refreshIfStale();
    expect(api.likes.isLiked(song), isTrue);
    expect(http.requests, hasLength(1));

    final response = Completer<QqAccountResponse>();
    http.reply = (_) => response.future;
    await sessions.completeLogin(await sessions.beginLogin(), testCredential());
    await Future<void>.delayed(Duration.zero);
    expect(api.likes.tracks, isNull);
    expect(api.likes.isLiked(song), isFalse);
    expect(http.requests, hasLength(2));
    response.complete(
      accountModuleResponse(http.requests.last, {'songlist': []}),
    );
    await api.likes.refresh();
    expect(api.likes.tracks, isEmpty);
    expect(http.requests, hasLength(2));
  });

  test(
    'a cold 1,000-song preload reads ten serial pages without fixed waits',
    () async {
      var active = 0, peak = 0;
      http.reply = (r) async {
        final offset = params(r)['song_begin'] as int;
        active++;
        if (active > peak) peak = active;
        clock.advance(const Duration(milliseconds: 100));
        await Future<void>.delayed(Duration.zero);
        active--;
        return accountModuleResponse(r, {
          'total_song_num': 1000,
          'songlist': [
            for (var i = offset; i < offset + 100; i++)
              songJson(mid: 's$i')..['id'] = 1000 + i,
          ],
        });
      };
      final start = clock.now();
      api.likes.startPreloading();
      await api.likes.refresh();
      expect(api.likes.tracks, hasLength(1000));
      expect(peak, 1);
      expect(clock.now().difference(start), const Duration(seconds: 1));
      expect(clock.waits, isEmpty);
      expect(
        api.likes.isLiked(
          QqTrack(mid: 's999', title: '', artists: [], album: ''),
        ),
        isTrue,
      );
      expect(api.likes.isLiked(song), isFalse);
      expect(http.requests, hasLength(10));
    },
  );

  test(
    'background reads leave challenges and login expiry to an explicit request',
    () async {
      var prompts = 0;
      api.verify = (_) async {
        prompts++;
        return null;
      };
      http.reply = (r) async => accountModuleResponse(r, {
        'feedbackURL': 'https://ssl.captcha.qq.com/verify',
      }, code: 2001);
      api.likes.startPreloading();
      await api.likes.refresh();
      expect(prompts, 0);
      expect(api.likes.tracks, isNull);
      http.reply = (r) async => accountModuleResponse(r, {}, code: 1000);
      await api.likes.refresh(background: true);
      expect(sessions.status, QqSessionStatus.signedIn);
      await api.likes.refresh();
      expect(sessions.status, QqSessionStatus.expired);
      expect(http.requests, hasLength(3));
    },
  );

  test('mobile favorite writes send the exact directory and never reuse a cached add', () async {
    await loadEmpty();
    http.reply = (r) async => accountModuleResponse(r, {'retCode': 0});
    for (final liked in [true, false, true]) {
      await change(liked);
      final r = http.requests.last;
      expect(r.uri.toString(), 'https://u.y.qq.com/cgi-bin/musicu.fcg');
      expect(r.userAgent, 'QQMusic 14090008(android 14)');
      expect(r.referer, 'https://y.qq.com/');
      expect(r.cookie, contains('musickey=fixture-key'));
      expect(r.jsonBody, {
        'comm': {
          'ct': 11,
          'cv': 14090008,
          'v': 14090008,
          'chid': '10003505',
          'qq': '42',
          'authst': 'fixture-key',
          'tmeAppID': 'qqmusic',
          'tmeLoginType': 2,
          'format': 'json',
        },
        'req_0': {
          'module': 'music.musicasset.PlaylistDetailWrite',
          'method': liked ? 'AddSonglist' : 'DelSonglist',
          'param': {
            'dirId': 201,
            'tid': 0,
            'bFmtUtf8': true,
            'source': 'normal',
            'v_songInfo': [
              {'songId': 12003, 'songType': 2},
            ],
          },
        },
      });
      expect(api.likes.isLiked(song), liked);
      expect(api.likes.tracks, liked ? [song] : isEmpty);
    }
    expect(http.requests, hasLength(4));
  });

  test('the full collection matches by numeric ID or MID and removes the stored version', () async {
    http.reply = (r) async => accountModuleResponse(r, {
      'total_song_num': 2,
      'songlist': [
        if (params(r)['song_begin'] == 0)
          songJson(mid: 'other')
        else
          songJson(mid: 'alias')..addAll({'id': 12003, 'type': 5}),
      ],
    });
    await api.likes.refresh();
    expect(api.likes.isLiked(song), isTrue);
    expect(
      api.likes.isLiked(
        QqTrack(mid: 'alias', title: 'X', artists: [], album: ''),
      ),
      isTrue,
    );
    http.reply = (r) async => accountModuleResponse(r, {'retCode': '0'});
    await change(false);
    final write = http.requests.last.jsonBody!['req_0'] as Map;
    expect((write['param'] as Map)['v_songInfo'], [
      {'songId': 12003, 'songType': 5},
    ]);
    expect(api.likes.tracks!.single.mid, 'other');
  });

  test(
    'missing IDs are resolved only by a matching QQ detail before writing',
    () async {
      await loadEmpty();
      final partial = QqTrack(
        mid: 'partial',
        title: 'Partial',
        artists: [],
        album: '',
      );
      http.reply = (r) async =>
          accountModuleResponse(r, {'track_info': songJson(mid: 'wrong')});
      await expectLater(
        change(true, track: partial),
        failure(OnlineErrorKind.malformedResponse),
      );
      expect(http.requests.last.jsonBody!['req_1'], isNotNull);
      expect(http.requests, hasLength(2));
      expect(api.likes.tracks, isEmpty);
      http.reply = (r) async => accountModuleResponse(
        r,
        r.jsonBody!.containsKey('req_1')
            ? {'track_info': songJson(mid: 'partial')}
            : {'retCode': 0},
      );
      await change(true, track: partial);
      expect(api.likes.tracks!.single.songId, 42);
      expect(http.requests, hasLength(4));
    },
  );

  test(
    'missing codes and explicit rejections never publish a successful change',
    () async {
      await loadEmpty();
      for (final (payload, failureKind) in [
        (
          {
            'data': {'retCode': 0},
          },
          OnlineErrorKind.malformedResponse,
        ),
        (
          {
            'code': 0,
            'data': {'retcode': 0},
          },
          OnlineErrorKind.malformedResponse,
        ),
        (
          {
            'code': 0,
            'data': {'retCode': 'NaN'},
          },
          OnlineErrorKind.malformedResponse,
        ),
        (
          {
            'code': -300,
            'data': {'retCode': 0},
          },
          OnlineErrorKind.operationRejected,
        ),
        (
          {
            'code': 0,
            'data': {'retCode': -300},
          },
          OnlineErrorKind.operationRejected,
        ),
        (
          {
            'code': 0,
            'data': {'retCode': 1000},
          },
          OnlineErrorKind.operationRejected,
        ),
      ]) {
        http.reply = (_) async =>
            accountResponse({'code': 0, 'req_0': payload});
        await expectLater(change(true), failure(failureKind));
        expect(api.likes.tracks, isEmpty);
        expect(api.likes.saving, isFalse);
      }
      expect(http.requests, hasLength(7));
      expect(sessions.status, QqSessionStatus.signedIn);
      http.reply = (r) async =>
          accountModuleResponse(r, {'retCode': 0}, code: 104401);
      await expectLater(change(true), failure(OnlineErrorKind.sessionExpired));
      expect(sessions.status, QqSessionStatus.expired);
      expect(api.likes.tracks, isNull);
      await expectLater(
        change(true),
        failure(OnlineErrorKind.authenticationRequired),
      );
      expect(http.requests, hasLength(8));
    },
  );

  test(
    'a late write cannot affect a new login even with the same account ID',
    () async {
      await loadEmpty();
      final old = sessions.snapshot;
      final started = Completer<void>();
      final response = Completer<QqAccountResponse>();
      http.reply = (request) {
        started.complete();
        return response.future;
      };
      final pending = expectLater(
        change(true),
        throwsA(
          anyOf(
            isA<PcmCancelled>(),
            isA<OnlineException>().having(
              (e) => e.kind,
              'kind',
              OnlineErrorKind.sessionChanged,
            ),
          ),
        ),
      );
      await started.future;
      final writing = http.requests.last;
      await change(true);
      await api.likes.refresh();
      expect(http.requests, hasLength(2));
      await sessions.completeLogin(
        await sessions.beginLogin(),
        testCredential(key: 'replacement'),
      );
      response.complete(accountModuleResponse(writing, {'retCode': 0}));
      await pending;
      expect(writing.cancellation!.cancelled, isTrue);
      expect(api.likes.tracks, isNull);
      await loadEmpty();
      await expectLater(
        api.likes.setLiked(song, liked: true, session: old),
        failure(OnlineErrorKind.sessionChanged),
      );
      expect(api.likes.tracks, isEmpty);
      expect(http.requests, hasLength(3));
    },
  );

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
