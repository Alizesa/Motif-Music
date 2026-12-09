import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/application/recommendation_queue.dart';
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
  late TestClock clock;
  setUp(() async {
    sessions = await signedSession(MemoryQqVault());
    http = FakeQqAccountTransport();
    clock = TestClock();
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
  Future<List<QqTrack>> batch({
    Set<String> seen = const {},
    PcmCancellation? owner,
  }) => api.radioBatch(
    session: sessions.snapshot,
    cancellation: owner ?? PcmCancellation(),
    existingMids: seen,
  );
  List<Object?> rows(int first, int count, {String wrapper = 'track'}) =>
      List.generate(count, (i) => {wrapper: songJson(mid: 'r${first + i}')});
  QqAccountResponse reply(
    List<Object?> tracks, {
    String slot = 'songlist',
    String field = 'tracks',
  }) => accountResponse({
    'code': 0,
    slot: {
      'code': 0,
      'data': {field: tracks},
    },
  });
  test('matches the MusicOne signed POST envelope and accepts four five-track replies in order', () async {
    var round = 0;
    http.reply = (request) async {
      expect(request.uri.toString(), 'https://u.y.qq.com/cgi-bin/musicu.fcg');
      expect(request.form, isNull);
      expect(request.jsonBody, {
        'comm': {
          'uin': '42',
          'format': 'json',
          'ct': 19,
          'cv': 0,
          'authst': 'fixture-key',
        },
        'songlist': {
          'module': 'music.radioProxy.MbTrackRadioSvr',
          'method': 'get_radio_track',
          'param': {'id': 99, 'num': 20, 'from': 0, 'scene': 0, 'song_ids': []},
        },
      });
      expect(request.referer, 'https://y.qq.com/');
      expect(request.origin, 'https://y.qq.com');
      expect(
        request.userAgent,
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
      );
      expect(request.cookie, contains('musickey=fixture-key'));
      final n = round++;
      return n.isEven
          ? reply(rows(5 * n, 5))
          : reply(
              rows(5 * n, 5, wrapper: 'Track'),
              slot: 'request',
              field: 'track_list',
            );
    };
    expect((await batch()).map((t) => t.mid), [
      for (var i = 0; i < 20; i++) 'r$i',
    ]);
    expect(http.requests.length, 4);
    expect(clock.waits, hasLength(3));
  });
  test('one complete page needs no second draw and counts valid unique tracks, not raw rows', () async {
    http.reply = (_) async =>
        reply([null, ...rows(0, 8), ...rows(0, 4), ...rows(8, 14)]);
    expect((await batch()).map((t) => t.mid), [
      for (var i = 0; i < 20; i++) 'r$i',
    ]);
    expect(http.requests.length, 1);
  });
  test('alternate data slot is usable, but never hides a refusal', () async {
    final alt = {
      'code': 0,
      'data': {
        'track_list': [
          {'Track': songJson(mid: 'good')},
        ],
      },
    };
    http.reply = (_) async => accountResponse({
      'code': 0,
      'songlist': {'code': 0},
      'request': alt,
    });
    expect((await api.radio()).single.mid, 'good');
    http.reply = (_) async => accountResponse({
      'code': 0,
      'songlist': {'code': 403},
      'request': alt,
    });
    await expectLater(
      api.radio(),
      throwsA(
        isA<OnlineException>().having(
          (e) => e.kind,
          'kind',
          OnlineErrorKind.rejected,
        ),
      ),
    );
  });
  test(
    'radio identity is the song MID, not the wrapper or the returned song type',
    () async {
      http.reply = (_) async => reply([
        {'track': songJson(mid: 'same')},
        {'Track': songJson(mid: 'same')..['type'] = 1},
      ]);
      expect((await batch()).map((t) => t.mid), ['same']);
      expect(http.requests.length, 4);
    },
  );
  test(
    'a repeated upstream page is not padded or tried more than four times',
    () async {
      http.reply = (_) async => reply(rows(0, 5));
      expect((await batch()).length, 5);
      expect(http.requests.length, 4);
    },
  );
  test('continuation excludes seen and repeated tracks, without changing wire song_ids', () async {
    final pages = [rows(0, 5), rows(0, 5), rows(3, 15), rows(16, 12)];
    var i = 0;
    http.reply = (r) async {
      expect(
        ((r.jsonBody!['songlist'] as Map)['param'] as Map)['song_ids'],
        isEmpty,
      );
      return reply(pages[i++]);
    };
    expect(
      (await batch(seen: {for (var i = 0; i < 5; i++) 'r$i'}))
          .map((t) => t.mid),
      [for (var i = 5; i < 25; i++) 'r$i'],
    );
    expect(i, 4);
  });
  test('no tracks is an empty list, not an automatic retry loop', () async {
    http.reply = (_) async => reply([]);
    expect(await batch(), isEmpty);
    expect(http.requests.length, 1);
  });
  test('a refusal while collecting stops and retains the signed coordinator cooldown', () async {
    http.reply = (_) async => http.requests.length == 1
        ? reply(rows(0, 5))
        : accountResponse({}, status: 429);
    final limited = throwsA(
      isA<OnlineException>().having(
        (e) => e.kind,
        'kind',
        OnlineErrorKind.rateLimited,
      ),
    );
    await expectLater(batch(), limited);
    await expectLater(batch(), limited);
    expect(http.requests.length, 2);
  });
  test(
    'changing account discards the partial batch and a late response',
    () async {
      final start = Completer<void>();
      final stalled = Completer<QqAccountResponse>();
      http.reply = (_) {
        if (http.requests.length == 1) return Future.value(reply(rows(0, 5)));
        start.complete();
        return stalled.future;
      };
      final pending = expectLater(
        batch(),
        throwsA(
          isA<OnlineException>().having(
            (e) => e.kind,
            'kind',
            OnlineErrorKind.sessionChanged,
          ),
        ),
      );
      await start.future;
      await sessions.logout();
      await pending;
      expect(http.requests.last.cancellation!.cancelled, isTrue);
      stalled.complete(reply(rows(5, 5)));
      await Future<void>.delayed(Duration.zero);
      expect(http.requests.length, 2);
    },
  );
  test('replacing a recommendation queue cancels the live draw and does not spend a further round', () async {
    final start = Completer<void>();
    final stalled = Completer<QqAccountResponse>();
    http.reply = (_) {
      if (http.requests.length == 1) return Future.value(reply(rows(0, 5)));
      start.complete();
      return stalled.future;
    };
    final q = RecommendationQueue()
      ..replace([QqTrack(mid: 'r0', title: 'first', artists: [], album: '')]);
    final c = RecommendationContinuation(queue: q, onChanged: () {});
    c.begin((seen, owner) {
      expect(seen, {'r0'});
      return batch(seen: seen, owner: owner);
    });
    final pending = c.check();
    await start.future;
    c.stop();
    await pending;
    expect(http.requests.last.cancellation!.cancelled, isTrue);
    stalled.complete(reply(rows(5, 5)));
    await Future<void>.delayed(Duration.zero);
    expect(http.requests.length, 2);
    expect(q.tracks.length, 1);
  });
}
