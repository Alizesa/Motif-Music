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

  test(
    'public search does not wait for an outstanding stored account restore',
    () async {
      final saved = await signedSession(vault);
      await saved.close();
      final gate = vault.nextRead = Completer<void>();
      final restoring = sessions.initialize();
      final search = music.search('Song');
      await Future<void>.delayed(Duration.zero);
      final started = anonymous.requests.length;
      gate.complete();
      await restoring;
      expect((await search).tracks.single.mid, 'songMid001');
      expect(started, 1);
      expect(signed.requests, isEmpty);
      expect(sessions.account, isNotNull);
    },
  );
  test('search does not initialize storage or require a login', () async {
    expect((await music.search('Song')).tracks.single.mid, 'songMid001');
    expect(sessions.status, QqSessionStatus.loading);
    expect(anonymous.requests, hasLength(1));
    expect(signed.requests, isEmpty);
  });
  test('signing in cannot interrupt an anonymous refusal cooldown or cause a signed retry', () async {
    anonymous.reply = (_) async => jsonResponse({
      'code': 0,
      qqPublicSearchModule: {'code': 2001},
    });
    await expectLater(music.search('Song'), failure(OnlineErrorKind.rejected));
    final attempt = await sessions.beginLogin();
    await sessions.completeLogin(attempt, testCredential());
    await expectLater(
      music.search('different'),
      failure(OnlineErrorKind.rejected),
    );
    expect(anonymous.requests, hasLength(1));
    expect(signed.requests, isEmpty);
    expect(sessions.account, isNotNull);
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

  for (final status in [401, 403]) {
    test(
      'public HTTP $status never rejects the saved session or switches to the private transport',
      () async {
        final attempt = await sessions.beginLogin();
        await sessions.completeLogin(attempt, testCredential());
        anonymous.reply = (_) async => jsonResponse({}, status: status);
        await expectLater(
          music.search('Song'),
          throwsA(
            isA<OnlineException>()
                .having((e) => e.kind, 'kind', OnlineErrorKind.rejected)
                .having(
                  (e) => e.toString(),
                  'status',
                  contains('HTTP $status'),
                ),
          ),
        );
        expect(sessions.account?.id, '42');
        expect(anonymous.requests, hasLength(1));
        expect(signed.requests, isEmpty);
      },
    );
  }
  test(
    'public in-flight work and cached pages are shared across login and logout',
    () async {
      final entered = Completer<void>(), pending = Completer<QqHttpResponse>();
      anonymous.reply = (_) {
        entered.complete();
        return pending.future;
      };
      final first = music.search('Song');
      await entered.future;
      final attempt = await sessions.beginLogin();
      await sessions.completeLogin(attempt, testCredential());
      final joining = music.search('Song');
      pending.complete(searchResponse());
      final page = await first;
      expect(await joining, same(page));
      await sessions.logout();
      expect(await music.search('Song'), same(page));
      expect(anonymous.requests, hasLength(1));
      expect(signed.requests, isEmpty);
    },
  );
  test('close discards a pending public search and never opens the account transport', () async {
    final started = Completer<void>(), pending = Completer<QqHttpResponse>();
    anonymous.reply = (_) {
      started.complete();
      return pending.future;
    };
    final result = expectLater(
      music.search('Song'),
      failure(OnlineErrorKind.closed),
    );
    await started.future;
    music.close();
    pending.complete(searchResponse());
    await result;
    expect(signed.requests, isEmpty);
  });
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
