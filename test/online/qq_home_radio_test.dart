import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/network/qq_account_transport.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_home_controller.dart';
import 'package:motif/online/qq/qq_response_parser.dart';
import 'package:motif/settings/qq_radio_cache.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  late QqSessionManager sessions;
  late FakeQqAccountTransport http;
  late QqAccountApi api;
  late QqHomeController home;
  late DateTime now;
  late Future<QqAccountResponse> Function(QqAccountRequest) draw;

  QqHomeController controller([QqRadioCache? cache]) => QqHomeController(
    sessions: sessions,
    api: api,
    radioCache: cache,
    now: () => now,
  );

  Iterable<QqAccountRequest> draws() =>
      http.requests.where((r) => r.jsonBody!.containsKey('songlist'));
  QqAccountResponse batch(QqAccountRequest r, String prefix) =>
      accountModuleResponse(r, {
        'tracks': [
          for (var i = 0; i < 20; i++)
            songJson(mid: '$prefix$i')..['name'] = '$prefix $i',
        ],
      });

  setUp(() async {
    now = DateTime(2026, 12, 31, 23, 59, 59);
    final clock = TestClock();
    sessions = await signedSession(MemoryQqVault());
    http = FakeQqAccountTransport()
      ..reply = (r) async {
        if (r.jsonBody!.containsKey('songlist')) return draw(r);
        if (r.jsonBody!.containsKey('req_1')) {
          return accountModuleResponse(r, {
            'midurlinfo': [
              {
                'result': 0,
                'songmid': 'songMid001',
                'purl': 'M500media001.mp3',
              },
            ],
            'sip': ['https://audio.example/'],
          });
        }
        return accountModuleResponse(r, {'songlist': [], 'v_shelf': []});
      };
    api = QqAccountApi(
      sessions: sessions,
      transport: http,
      coordinator: clock.coordinator(),
      now: clock.now,
    );
    home = controller();
  });
  tearDown(() async {
    home.dispose();
    api.close();
    await sessions.close();
  });

  test(
    'one batch per local day and account survives renewal and restart',
    () async {
      final directory = await Directory.systemTemp.createTemp('motif-radio-');
      addTearDown(() => directory.delete(recursive: true));
      final disk = QqRadioCache(() async => directory);
      home.dispose();
      home = controller(disk);
      draw = (r) async => batch(r, 'first');
      await home.initialize();
      final first = home.radio;
      expect(first, hasLength(20));
      await sessions.renew(sessions.snapshot, testCredential(key: 'renewed'));
      await home.refresh(force: true);
      expect(home.radio, same(first));
      expect(draws(), hasLength(1));
      home.dispose();
      home = controller(disk);
      await home.initialize();
      expect(draws(), hasLength(1));
      expect(home.radio.map((t) => t.mid), first.map((t) => t.mid));
      expect(home.radio.first.artwork, first.first.artwork);
      expect(home.radio.first.qualitySizes, first.first.qualitySizes);
      final file = directory.listSync().single as File;
      expect(await file.readAsString(), isNot(contains('fixture-key')));

      draw = (r) async => batch(r, 'other');
      await sessions.completeLogin(
        await sessions.beginLogin(),
        testCredential(id: '84'),
      );
      expect(home.radio, isEmpty);
      await home.refresh();
      expect(home.loading('radio'), isFalse);
      expect(home.error('radio'), isNull);
      expect(draws(), hasLength(2));
      expect(home.radio.first.mid, 'other0');
      await sessions.completeLogin(
        await sessions.beginLogin(),
        testCredential(),
      );
      await home.refresh();
      expect(home.radio.first.mid, 'first0');
      expect(draws(), hasLength(2));

      now = DateTime(2027, 1, 1, 10);
      expect(home.radio, isEmpty);
      draw = (r) async => batch(r, 'today');
      await home.refreshRadio();
      expect(home.radio.first.mid, 'today0');
      expect(draws(), hasLength(3));
      await file.writeAsString('{broken');
      home.dispose();
      home = controller(disk);
      await home.initialize();
      expect(home.radio.first.mid, 'today0');
      expect(draws(), hasLength(4));
    },
  );

  testWidgets('midnight refreshes an open home and joins a simultaneous tap', (
    t,
  ) async {
    // Use the widget clock for the timer and its owner.
    final pending = Completer<QqAccountResponse>();
    draw = (r) async => batch(r, 'old');
    try {
      await home.refreshRadio();
      expect(home.radio.first.mid, 'old0');
      draw = (_) => pending.future;
      now = now.add(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      expect(home.radio, isEmpty);
      expect(home.loading('radio'), isTrue);
      expect(draws(), hasLength(2));
      final tap = home.refreshRadio(interactive: true);
      expect(home.refreshRadio(), same(tap));
      pending.complete(batch(draws().last, 'fresh'));
      await tap;
      expect(home.radio.first.mid, 'fresh0');
      expect(draws(), hasLength(2));
    } finally {
      home.dispose();
    }
  });

  test(
    'a stalled daily radio draw leaves the playback queue available',
    () async {
      final pending = Completer<QqAccountResponse>();
      draw = (_) => pending.future;
      final preview = home.refreshRadio();
      await Future<void>.delayed(Duration.zero);
      final request = draws().single;
      final ticket = api.playbackTicket(
        parseQqTrack(songJson()),
        OnlineQuality.standard,
      );
      await Future<void>.delayed(Duration.zero);
      expect(http.requests.last.jsonBody, contains('req_1'));
      expect((await ticket).uri.path, '/M500media001.mp3');
      pending.complete(batch(request, 'late'));
      await preview;
      expect(home.radio.first.mid, 'late0');
    },
  );

  test('a new day cancels an old fill and discards its late result', () async {
    final pending = Completer<QqAccountResponse>();
    draw = (_) => pending.future;
    final yesterday = home.refreshRadio();
    await Future<void>.delayed(Duration.zero);
    final request = draws().single;
    now = DateTime(2027, 1, 1);
    draw = (r) async => batch(r, 'fresh');
    await home.refreshRadio();
    expect(request.cancellation!.cancelled, isTrue);
    pending.complete(batch(request, 'old'));
    await yesterday;
    expect(home.radio.first.mid, 'fresh0');
    expect(draws(), hasLength(2));
  });

  test(
    'automatic radio never prompts or expires login, and a tap can retry',
    () async {
      var prompts = 0;
      api.verify = (_) async {
        prompts++;
        return null;
      };
      draw = (r) async => accountModuleResponse(r, {
        'feedbackURL': 'https://ssl.captcha.qq.com/verify',
      }, code: 2001);
      await home.refreshRadio();
      expect(home.error('radio'), isNotNull);
      expect(home.radio, isEmpty);
      expect(prompts, 0);
      draw = (_) async => accountResponse({}, status: 401);
      await home.refreshRadio();
      expect(sessions.status, QqSessionStatus.signedIn);
      draw = (r) async => accountModuleResponse(r, {'tracks': []});
      await home.refreshRadio();
      expect(home.radio, isEmpty);
      expect(home.error('radio'), isNull);
      draw = (r) async => batch(r, 'ok');
      await home.refreshRadio(interactive: true);
      expect(home.radio.first.mid, 'ok0');
      expect(draws(), hasLength(4));
    },
  );
}
