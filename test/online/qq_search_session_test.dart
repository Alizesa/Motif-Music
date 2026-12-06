import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_music_client.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  late _DeferredVault vault;
  late QqSessionManager sessions;
  late TestClock clock;
  late FakeQqTransport anonymous;
  late FakeQqAccountTransport signed;
  late QqAccountApi account;
  late QqMusicClient music;

  Matcher failure(OnlineErrorKind kind) =>
      throwsA(isA<OnlineException>().having((e) => e.kind, 'kind', kind));

  setUp(() {
    vault = _DeferredVault();
    sessions = QqSessionManager(vault: vault);
    clock = TestClock();
    anonymous = FakeQqTransport()..reply = (_) async => searchResponse();
    signed = FakeQqAccountTransport()
      ..reply = (_) async =>
          accountResponse(jsonDecode(searchResponse(module: 'SONG').body));
    account = QqAccountApi(
      sessions: sessions,
      transport: signed,
      coordinator: clock.coordinator(),
    );
    music = QqMusicClient(
      accountApi: account,
      transport: anonymous,
      coordinator: clock.coordinator(),
      now: clock.now,
    );
  });

  tearDown(() async {
    music.close();
    account.close();
    await sessions.close();
  });

  test('a startup search waits for restoration instead of sending an anonymous request', () async {
    final saved = await signedSession(vault);
    await saved.close();
    final gate = vault.nextRead = Completer<void>();
    final pending = music.search('Song');
    await Future<void>.delayed(Duration.zero);
    expect(anonymous.requests, isEmpty);
    expect(signed.requests, isEmpty);
    gate.complete();
    expect((await pending).tracks.single.mid, 'songMid001');
    expect(anonymous.requests, isEmpty);
    expect(signed.requests.single.cookie, contains('fixture-key'));
  });

  test('anonymous search remains usable without signing in', () async {
    expect((await music.search('Song')).tracks.single.mid, 'songMid001');
    expect(sessions.status, QqSessionStatus.anonymous);
    expect(signed.requests, isEmpty);
    expect(anonymous.requests, hasLength(1));
  });

  test('module 2001 keeps anonymous cooldown; a signed search uses the signed queue', () async {
    anonymous.reply = (_) async => jsonResponse({
      'code': 0,
      qqPublicSearchModule: {'code': 2001},
    });
    final rejected = throwsA(
      isA<QqAnonymousSearchRejected>().having(
        (e) => e.retryAt,
        'retryAt',
        clock.now().add(const Duration(minutes: 1)),
      ),
    );
    await expectLater(music.search('Song'), rejected);
    await expectLater(music.search('Another song'), rejected);
    expect(anonymous.requests, hasLength(1));
    expect(signed.requests, isEmpty);

    final attempt = await sessions.beginLogin();
    await sessions.completeLogin(attempt, testCredential());
    expect((await music.search('Song')).tracks.single.mid, 'songMid001');
    expect(anonymous.requests, hasLength(1));
    expect(signed.requests.single.cookie, contains('fixture-key'));
  });

  for (final field in ['code', 'subcode']) {
    test(
      'a nested $field limit is not a prompt to log in or retry immediately',
      () async {
        anonymous.reply = (_) async => jsonResponse({
          'code': 0,
          qqPublicSearchModule: {
            'code': 0,
            'data': {field: 104604},
          },
        });
        await expectLater(
          music.search('Song'),
          failure(OnlineErrorKind.rateLimited),
        );
        await expectLater(
          music.search('Another song'),
          failure(OnlineErrorKind.rateLimited),
        );
        expect(anonymous.requests, hasLength(1));
        expect(signed.requests, isEmpty);
      },
    );
  }

  test(
    'signed refusal keeps its HTTP cause and does not fall back to anonymous',
    () async {
      final attempt = await sessions.beginLogin();
      await sessions.completeLogin(attempt, testCredential());
      signed.reply = (_) async => accountResponse({}, status: 403);
      await expectLater(
        music.search('Song'),
        throwsA(
          isA<OnlineException>()
              .having((e) => e.kind, 'kind', OnlineErrorKind.rejected)
              .having((e) => e.toString(), 'message', contains('HTTP 403')),
        ),
      );
      expect(sessions.account, isNotNull);
      expect(signed.requests, hasLength(1));
      expect(anonymous.requests, isEmpty);
    },
  );

  test('signed expiry is reported; a new explicit search can still use the public catalog', () async {
    final attempt = await sessions.beginLogin();
    await sessions.completeLogin(attempt, testCredential());
    signed.reply = (_) async => accountResponse({}, status: 401);
    await expectLater(
      music.search('Song'),
      failure(OnlineErrorKind.sessionExpired),
    );
    expect(sessions.status, QqSessionStatus.expired);
    expect(anonymous.requests, isEmpty);
    expect((await music.search('Song')).tracks.single.mid, 'songMid001');
    expect(signed.requests, hasLength(1));
    expect(anonymous.requests, hasLength(1));
  });

  test(
    'a stale anonymous result cannot publish after the user signs in',
    () async {
      final entered = Completer<void>();
      final body = Completer<QqHttpResponse>();
      anonymous.reply = (_) {
        entered.complete();
        return body.future;
      };
      final discarded = expectLater(
        music.search('Song'),
        failure(OnlineErrorKind.sessionChanged),
      );
      await entered.future;
      final attempt = await sessions.beginLogin();
      await sessions.completeLogin(attempt, testCredential());
      body.complete(searchResponse());
      await discarded;
      await music.search('Song');
      expect(signed.requests, hasLength(1));
    },
  );

  test('returning to anonymous search does not join pending work from before login', () async {
    final entered = Completer<void>();
    final body = Completer<QqHttpResponse>();
    anonymous.reply = (_) {
      if (anonymous.requests.length == 1) {
        entered.complete();
        return body.future;
      }
      return Future.value(searchResponse());
    };
    final discarded = expectLater(
      music.search('Song'),
      failure(OnlineErrorKind.sessionChanged),
    );
    await entered.future;
    await sessions.cancelLogin(await sessions.beginLogin());
    final next = music.search('Song');
    body.complete(searchResponse());
    await discarded;
    expect((await next).tracks.single.mid, 'songMid001');
    expect(anonymous.requests, hasLength(2));
    expect(signed.requests, isEmpty);
  });

  test(
    'closing the client while restoring prevents a late signed search',
    () async {
      final saved = await signedSession(vault);
      await saved.close();
      final gate = vault.nextRead = Completer<void>();
      final closed = expectLater(
        music.search('Song'),
        failure(OnlineErrorKind.closed),
      );
      await Future<void>.delayed(Duration.zero);
      music.close();
      gate.complete();
      await closed;
      expect(anonymous.requests, isEmpty);
      expect(signed.requests, isEmpty);
    },
  );
}

class _DeferredVault extends MemoryQqVault {
  Completer<void>? nextRead;

  @override
  Future<String?> read() async {
    final gate = nextRead;
    nextRead = null;
    if (gate != null) await gate.future;
    return super.read();
  }
}
