import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/network/qq_account_transport.dart';
import 'package:motif/online/qq/auth/qq_auth_error.dart';
import 'package:motif/online/qq/auth/qq_credential.dart';
import 'package:motif/online/qq/auth/qq_login_protocol.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';

import 'online_fakes.dart';
import 'playback_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  test(
    'nested account nicknames outrank generic names and survive renewal',
    () {
      final login = QqCredential.fromLoginData({
        ...loginData(),
        'nick': 'QQ 用户',
        'name': 'Login',
        'userInfo': [
          {'uin': '84', 'nick': 'Someone else'},
          {'uin': 'o00042', 'str_nickName': '  小梦 &amp; 风 🎵  '},
        ],
      });
      final restored = QqCredential.fromSecretJson(login.toSecretJson());
      expect(restored.account.name, '小梦 & 风 🎵');
      final renewed = QqCredential.fromLoginData({
        ...loginData(),
        'nick': 'QQ用户',
      }, previousAccount: restored.account);
      expect(renewed.account.name, restored.account.name);
      final other = QqCredential.fromLoginData({
        ...loginData(id: '84'),
        'nick': null,
      }, previousAccount: renewed.account);
      expect(other.account.name, 'QQ 用户');
    },
  );

  test(
    'old fallback names recover only the current account’s cookie nickname',
    () {
      const cookie = 'uin=o00042; nickname=%E5%B0%8F%E6%A2%A6';
      final login = QqCredential.fromLoginData({
        ...loginData(),
        'nick': null,
      }, cookie: cookie);
      expect(login.account.name, '小梦');
      final restored = QqCredential.fromSecretJson(
        login.toSecretJson()..['name'] = 'QQ 音乐账号',
      );
      expect(restored.account.name, '小梦');
      final next = QqCredential.fromLoginData({
        ...loginData(id: '84'),
        'nick': null,
      }, cookie: cookie);
      expect(
        QqCredential.fromSecretJson(next.toSecretJson()).account.name,
        'QQ 用户',
      );
    },
  );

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

  Future<QqAccount> loginWithoutNickname() async {
    final attempt = await sessions.beginLogin();
    await sessions.completeLogin(
      attempt,
      QqCredential.fromLoginData({...loginData(), 'nick': null}),
    );
    return sessions.account!;
  }

  test(
    'web creator nickname and avatar share one request and ignore playlists',
    () async {
      final account = await loginWithoutNickname();
      transport.reply = (_) async => accountResponse({
        'code': 0,
        'data': {
          'creator': {
            'uin': 0,
            'hostname': '  看海  ',
            'logo': '//images.example/me',
          },
          'disslist': [
            {'nick': 'Other', 'logo': '//images.example/list'},
          ],
        },
      });
      final nickname = api.profileNickname(account);
      final avatar = api.profileAvatar(account);
      expect(await nickname, '看海');
      expect(await avatar, Uri.https('images.example', '/me'));
      expect(api.profileNickname(account), same(nickname));
      expect(transport.requests, hasLength(1));
    },
  );

  for (final code in [0, 1000, 403]) {
    test(
      'app nickname lookup retains the web avatar and leaves playback alone (code $code)',
      () async {
        final account = await loginWithoutNickname();
        final snapshot = sessions.snapshot;
        transport.reply = (r) async {
          if (r.jsonBody == null) {
            return accountResponse({
              'code': 0,
              'data': {
                'user': {
                  'uin': 42,
                  'logo': '//images.example/me',
                  'nick': '  ',
                },
              },
            });
          }
          if (r.jsonBody!.containsKey('userInfo')) {
            expect(
              (r.jsonBody!['userInfo'] as Map)['method'],
              'GetLoginUserInfo',
            );
            return accountModuleResponse(r, {
              'userInfo': [
                {'uin': 84, 'nick': 'Other'},
                {'uin': 42, 'display_name': '星月'},
              ],
            }, code: code);
          }
          return ticket(r);
        };
        expect(await api.profileNickname(account), code == 0 ? '星月' : null);
        expect(
          await api.profileAvatar(account),
          Uri.https('images.example', '/me'),
        );
        expect(sessions.isCurrent(snapshot), isTrue);
        await api.playbackTicket(playbackTrack(1), OnlineQuality.standard);
        expect(transport.requests, hasLength(3));
        expect(clock.waits, isEmpty);
      },
    );
  }

  for (final failure in ['http', 'business', 'json', 'transport']) {
    test(
      'app nickname lookup survives a failed web profile ($failure)',
      () async {
        final account = await loginWithoutNickname();
        final snapshot = sessions.snapshot;
        transport.reply = (r) async {
          if (r.jsonBody == null) {
            return switch (failure) {
              'http' => accountResponse('', status: 403),
              'business' => accountResponse({'code': 1000}),
              'json' => accountResponse('callback({broken})'),
              _ => throw const QqAuthException(QqAuthErrorKind.transport),
            };
          }
          return accountModuleResponse(r, {
            'userInfo': {'uin': 42, 'nick': '小梦'},
          });
        };
        final nickname = api.profileNickname(account);
        final avatar = api.profileAvatar(account);
        expect(await nickname, '小梦');
        expect(await avatar, isNull);
        expect(transport.requests, hasLength(2));
        expect(clock.waits, isEmpty);
        expect(sessions.isCurrent(snapshot), isTrue);
      },
    );
  }

  for (final app in [false, true]) {
    testWidgets('profile lookups share a five-second deadline (app=$app)', (
      tester,
    ) async {
      final account = (await tester.runAsync(loginWithoutNickname))!;
      final web = Completer<QqAccountResponse>();
      final pending = Completer<QqAccountResponse>();
      transport.reply = (r) => r.jsonBody == null ? web.future : pending.future;
      final nickname = api.profileNickname(account);
      final avatar = api.profileAvatar(account);
      await tester.pump();
      expect(transport.requests, hasLength(1));
      final response = accountResponse({
        'code': 0,
        'data': {'headpic': '//images.example/me'},
      });
      if (app) {
        await tester.pump(const Duration(seconds: 3));
        web.complete(response);
        await tester.pump();
        expect(transport.requests, hasLength(2));
        await tester.pump(const Duration(seconds: 2));
      } else {
        await tester.pump(const Duration(seconds: 5));
      }
      expect(await nickname, isNull);
      expect(await avatar, app ? Uri.https('images.example', '/me') : isNull);
      expect(transport.requests.last.cancellation!.cancelled, isTrue);
      if (app) {
        pending.complete(
          accountModuleResponse(transport.requests.last, {'nick': 'Late'}),
        );
      } else {
        web.complete(response);
      }
      await tester.pump();
      expect(await api.profileNickname(account), isNull);
      expect(transport.requests, hasLength(app ? 2 : 1));
    });
  }

  for (final close in [false, true]) {
    test(
      'ending a session cancels a pending app nickname lookup (close=$close)',
      () async {
        final account = await loginWithoutNickname();
        final started = Completer<void>();
        final pending = Completer<QqAccountResponse>();
        transport.reply = (r) async {
          if (r.jsonBody == null) {
            return accountResponse({'code': 0, 'data': {}});
          }
          started.complete();
          return pending.future;
        };
        final nickname = api.profileNickname(account);
        await started.future;
        if (close) {
          api.close();
        } else {
          await sessions.logout();
        }
        expect(await nickname, isNull);
        expect(transport.requests.last.cancellation!.cancelled, isTrue);
        pending.complete(
          accountModuleResponse(transport.requests.last, {'nick': 'Old'}),
        );
        expect(await api.profileNickname(account), isNull);
      },
    );
  }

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
        'user': {
          'uin': 84,
          'headpic': '//images.example/other',
          'nick': 'Other',
        },
      },
    });
    final snapshot = sessions.snapshot;
    expect(await api.profileAvatar(sessions.account!), isNull);
    expect(await api.profileNickname(sessions.account!), isNull);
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
      final nickname = api.profileNickname(old);
      await started.future;
      final attempt = await sessions.beginLogin();
      await sessions.completeLogin(attempt, testCredential(id: '84'));
      pending.complete(
        accountResponse({
          'code': 0,
          'data': {'headpic': '//images.example/old', 'nick': 'Old'},
        }),
      );
      expect(await lookup, isNull);
      expect(await nickname, isNull);
      expect(transport.requests.single.cancellation!.cancelled, isTrue);
      expect(await api.profileAvatar(old), isNull);
      transport.reply = (_) async => accountResponse({
        'code': 0,
        'data': {'headpic': '//images.example/new', 'nickname': 'New'},
      });
      expect(
        await api.profileAvatar(sessions.account!),
        Uri.https('images.example', '/new'),
      );
      expect(await api.profileNickname(sessions.account!), 'New');
      expect(transport.requests, hasLength(2));
    },
  );
}
