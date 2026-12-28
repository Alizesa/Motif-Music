import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/network/qq_account_transport.dart';
import 'package:motif/online/qq/auth/qq_credential.dart';
import 'package:motif/online/qq/auth/qq_login_protocol.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';

import 'online_fakes.dart';
import 'playback_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  test('nested login head pictures outrank generic logos and retain the supplied size', () {
    final login = QqCredential.fromLoginData({
      ...loginData(),
      'logo': 'https://images.example/logo',
      'headpic': 'file:///bad',
      'userInfo': [
        {'uin': '84', 'headpic': 'https://images.example/other'},
        {
          'uin': 'o00042',
          'head_pic-URL': ' //thirdqq.qlogo.cn/qqapp/face/100 ',
        },
      ],
    });
    final restored = QqCredential.fromSecretJson(login.toSecretJson());
    expect(
      restored.account.avatar.toString(),
      'https://thirdqq.qlogo.cn/qqapp/face/100',
    );
    expect(
      restored.account.fallbackAvatar.toString(),
      'https://q1.qlogo.cn/g?b=qq&nk=42&s=640',
    );
    expect(const QqAccount(id: 'o000', name: '').fallbackAvatar, isNull);
    expect(const QqAccount(id: 'unknown', name: '').fallbackAvatar, isNull);
  });

  test('old sessions can recover an avatar from a cookie without crossing accounts', () {
    const cookie =
        'uin=o00042; avatar=%zz; headpic=http%3A%2F%2Fimages.example%2Fface';
    final login = QqCredential.fromLoginData(loginData(), cookie: cookie);
    expect(login.account.avatar, Uri.https('images.example', '/face'));
    final restored = QqCredential.fromSecretJson(
      login.toSecretJson()..remove('avatar'),
    );
    expect(restored.account.avatar, login.account.avatar);
    final other = QqCredential.fromLoginData(
      loginData(id: '84'),
      cookie: cookie,
      previousAccount: restored.account,
    );
    expect(
      QqCredential.fromSecretJson(other.toSecretJson()).account.avatar,
      isNull,
    );
  });

  late QqSessionManager sessions;
  late FakeQqAccountTransport transport;
  late QqAccountApi api;
  late TestClock clock;
  setUp(() async {
    sessions = await signedSession(MemoryQqVault());
    transport = FakeQqAccountTransport();
    clock = TestClock();
    api = QqAccountApi(
      sessions: sessions,
      transport: transport,
      coordinator: clock.coordinator(),
    );
  });
  tearDown(() async {
    api.close();
    await sessions.close();
  });

  test(
    'web profile accepts wrapped creator data and shares a single request',
    () async {
      transport.reply = (_) async => accountResponse(
        'callback({"code":0,"data":{"creator":{"uin":0,"logo":"http://images.example/face"}}})',
      );
      final snapshot = sessions.snapshot;
      final avatar = api.profileAvatar(sessions.account!);
      expect(api.profileAvatar(sessions.account!), same(avatar));
      expect(await avatar, Uri.https('images.example', '/face'));
      final r = transport.requests.single;
      expect(r.uri.host, 'c6.y.qq.com');
      expect(IoQqAccountTransport.hosts, contains(r.uri.host));
      expect(r.uri.path, '/rsc/fcgi-bin/fcg_get_profile_homepage.fcg');
      expect(r.uri.queryParameters['userid'], '42');
      expect(r.uri.queryParameters['loginUin'], '42');
      expect(
        r.uri.queryParameters['g_tk'],
        qqQrToken('fixture-key', seed: 5381).toString(),
      );
      expect(r.uri.toString(), isNot(contains('fixture-key')));
      expect(r.cookie, snapshot.credential!.cookie);
      expect(r.referer, 'https://y.qq.com/');
      expect(r.origin, 'https://y.qq.com');
      expect(r.userAgent, qqWebUserAgent);
      expect(sessions.isCurrent(snapshot), isTrue);
    },
  );

  QqAccountResponse ticket(QqAccountRequest request) =>
      accountModuleResponse(request, {
        'midurlinfo': [
          {'result': 0, 'songmid': 'songMid1', 'purl': 'M500mediaMid1.mp3'},
        ],
        'sip': ['https://audio.example/'],
      });

  for (final code in [1000, 403]) {
    test(
      'web profile code $code leaves the next playback ticket available immediately',
      () async {
        transport.reply = (r) async {
          if (r.jsonBody == null) return accountResponse({'code': code});
          if (r.jsonBody!.containsKey('userInfo')) {
            return accountModuleResponse(r, {}, code: 403);
          }
          return ticket(r);
        };
        final snapshot = sessions.snapshot;
        expect(await api.profileAvatar(sessions.account!), isNull);
        final result = await api.playbackTicket(
          playbackTrack(1),
          OnlineQuality.standard,
        );
        expect(result.uri, Uri.https('audio.example', '/M500mediaMid1.mp3'));
        expect(transport.requests, hasLength(2));
        expect(transport.requests.last.jsonBody, contains('req_1'));
        expect(clock.waits, isEmpty);
        expect(sessions.isCurrent(snapshot), isTrue);
      },
    );
  }

  test('a pending avatar request never occupies the playback queue', () async {
    final pending = Completer<QqAccountResponse>();
    transport.reply = (r) async {
      if (r.jsonBody == null) return pending.future;
      return ticket(r);
    };
    final avatar = api.profileAvatar(sessions.account!);
    final result = await api.playbackTicket(
      playbackTrack(1),
      OnlineQuality.standard,
    );
    expect(result.uri, Uri.https('audio.example', '/M500mediaMid1.mp3'));
    expect(transport.requests.first.cancellation!.cancelled, isFalse);
    pending.complete(accountResponse('', status: 403));
    expect(await avatar, isNull);
    expect(transport.requests, hasLength(2));
  });

  test(
    'a playlist logo on the profile page is never the account avatar',
    () async {
      transport.reply = (_) async => accountResponse({
        'code': 0,
        'data': {
          'disslist': [
            {'logo': 'https://images.example/playlist'},
          ],
        },
      });
      expect(await api.profileAvatar(sessions.account!), isNull);
      expect(transport.requests, hasLength(1));
    },
  );

  test('a foreign profile cannot change the signed-in user', () async {
    transport.reply = (_) async => accountResponse({
      'code': 0,
      'data': {
        'user': {'uin': 84, 'headpic': '//images.example/other'},
      },
    });
    final snapshot = sessions.snapshot;
    expect(await api.profileAvatar(sessions.account!), isNull);
    expect(transport.requests, hasLength(1));
    expect(sessions.isCurrent(snapshot), isTrue);
  });

  test(
    'changing account cancels lookup and discards late profile responses',
    () async {
      final started = Completer<void>();
      final pending = Completer<QqAccountResponse>();
      transport.reply = (r) {
        started.complete();
        return pending.future;
      };
      final old = sessions.account!;
      final lookup = api.profileAvatar(old);
      await started.future;
      final attempt = await sessions.beginLogin();
      await sessions.completeLogin(attempt, testCredential(id: '84'));
      pending.complete(
        accountResponse({
          'code': 0,
          'data': {'headpic': '//images.example/old'},
        }),
      );
      expect(await lookup, isNull);
      expect(transport.requests.single.cancellation!.cancelled, isTrue);
      expect(await api.profileAvatar(old), isNull);
      transport.reply = (_) async => accountResponse({
        'code': 0,
        'data': {'headpic': '//images.example/new'},
      });
      expect(
        await api.profileAvatar(sessions.account!),
        Uri.https('images.example', '/new'),
      );
      expect(transport.requests, hasLength(2));
    },
  );
}
