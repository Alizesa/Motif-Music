import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_membership.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_track.dart';

import '../support/lx_encoded_fixture.dart';
import 'online_fakes.dart';
import 'playback_fakes.dart';
import 'qq_auth_fakes.dart';

QqTrack _song(
  Map<OnlineQuality, int> sizes, {
  bool known = true,
  String media = 'media1',
}) => QqTrack(
  mid: 'song1',
  mediaMid: media,
  songId: 42,
  songType: 7,
  title: 'Fixture',
  artists: const ['A'],
  album: 'A',
  durationMs: 12000,
  qualitySizes: sizes,
  qualityCatalogKnown: known,
);
void main() {
  const std = OnlineQuality.standard,
      high = OnlineQuality.high,
      sq = OnlineQuality.lossless,
      hires = OnlineQuality.hiRes;
  test('a missing QQ file below the ceiling only restricts the QQ ticket', () {
    final song = _song({std: 500, sq: 900});
    expect(song.qqPlaybackQuality(high), std);
    expect(song.capPlaybackQuality(high), high);
    expect(song.capPlaybackQuality(hires), sq);
    expect(song.capPlaybackQuality(std), std);
    expect(_song({}, known: false).capPlaybackQuality(hires), hires);
  });
  test('partial catalog sizes cannot lower a requested quality', () {
    final song = _song({std: 500}, known: false);
    for (final quality in OnlineQuality.values) {
      expect(song.capPlaybackQuality(quality), quality);
      expect(song.qqPlaybackQuality(quality), quality);
    }
  });

  test('membership is tri-state, considers all music membership flags and uses the end of a Shanghai date', () {
    final now = DateTime.utc(2026, 12, 10, 15, 59, 59);
    QqMembership? parse(
      Map<String, Object?> identity, {
      Map<String, Object?> extra = const {},
    }) => parseQqMembership({'identity': identity, ...extra}, now);
    expect(parse({}), isNull);
    expect(parse({'vip': 0, 'HugeVip': '?'}), isNull);
    expect(parse({'vip': '0'})?.vip, false);
    expect(parse({'vip': 1, 'overdate': '2026-02-31'}), isNull);
    expect(
      parse({'vip': 1, 'overdate': '20261210'})?.until,
      DateTime.utc(2026, 12, 10, 16),
    );
    expect(parse({'vip': 1, 'overdate': '2026-12-09'})?.vip, false);
    expect(parse({'vip': 0}, extra: {'svip': 1})?.vip, true);
    expect(parse({'HugeVip': 1})?.vip, true);
    expect(parseQqMembership({}, now), isNull);
  });
  test('standard QQ playback only needs the signed ticket, including a cold membership cache', () async {
    final clock = TestClock();
    final sessions = await signedSession(MemoryQqVault());
    final signed = FakeQqAccountTransport();
    final tickets = <String>[];
    signed.reply = (request) async {
      expect(request.cookie, contains('fixture-key'));
      expect(request.jsonBody!, isNot(contains('membership')));
      final param = (request.jsonBody!['req_1'] as Map)['param'] as Map;
      final file = (param['filename'] as List).first as String;
      tickets.add(file);
      return accountModuleResponse(request, {
        'midurlinfo': [
          {'result': 0, 'purl': file},
        ],
        'sip': ['https://audio.fixture.invalid/'],
      });
    };
    final api = QqAccountApi(
      sessions: sessions,
      transport: signed,
      coordinator: clock.coordinator(),
      monitorMembership: true,
      now: clock.now,
    );
    final public = FakeQqTransport();
    final client = QqMusicClient(
      accountApi: api,
      transport: public,
      mediaOpen: (_, _, s) =>
          EncodedFixtureTransport(mp3Fixture(timing: true)).open(0, null, s),
    );
    addTearDown(() async {
      client.close();
      api.close();
      await sessions.close();
    });
    final track = _song({std: 100});
    final cold = await client.resolve(track, std) as ControlledOnlineStream;
    expect(cold.effectiveQuality, std);
    cold.input.close();
    cold.owner.cancel();
    final warm = await client.preload(
      track,
      hires,
      PcmCancellation(),
      budget: LxPreloadBudget(),
    );
    expect(warm.requestedQuality, hires);
    expect(warm.effectiveQuality, std);
    warm.input.close();
    warm.owner.cancel();
    expect(api.membership, isNull);
    expect(tickets, ['M500media1.mp3']);
    expect(signed.requests, hasLength(1));
    expect(public.requests, isEmpty);
  });

  for (final vip in [false, true, null]) {
    test(
      'only confirmed non-members lose an available high tier, warm and cold: $vip',
      () async {
        final clock = TestClock();
        final sessions = await signedSession(MemoryQqVault());
        final signed = FakeQqAccountTransport();
        var checks = 0;
        final tickets = <String>[];
        signed.reply = (r) async {
          if (r.jsonBody!.containsKey('membership')) {
            checks++;
            expect(
              (r.jsonBody!['membership'] as Map)['method'],
              'vip_login_base',
            );
            expect(r.cookie, contains('fixture-key'));
            return accountModuleResponse(r, {
              'identity': {if (vip != null) 'vip': vip ? 1 : 0},
            });
          }
          final p = (r.jsonBody!['req_1'] as Map)['param'] as Map;
          final file = (p['filename'] as List).first as String;
          tickets.add(file);
          return accountModuleResponse(r, {
            'midurlinfo': [
              {'result': 0, 'purl': file},
            ],
            'sip': ['https://audio.fixture.invalid/'],
          });
        };
        final account = QqAccountApi(
          sessions: sessions,
          transport: signed,
          coordinator: clock.coordinator(),
          monitorMembership: true,
          now: clock.now,
        );
        final client = QqMusicClient(
          accountApi: account,
          transport: FakeQqTransport(),
          mediaOpen: (u, h, s) => EncodedFixtureTransport(
            mp3Fixture(kbps: vip == false ? 128 : 320, timing: true),
          ).open(0, null, s),
        );
        addTearDown(() async {
          client.close();
          account.close();
          await sessions.close();
        });
        final track = _song({std: 123, high: 456});
        final cold =
            await client.resolve(track, high) as ControlledOnlineStream;
        expect(cold.requestedQuality, high);
        expect(cold.effectiveQuality, vip == false ? std : high);
        expect(cold.accountStandardOnly, vip == false);
        cold.input.close();
        cold.owner.cancel();
        if (vip != null) {
          final warm = await client.preload(
            track,
            high,
            PcmCancellation(),
            budget: LxPreloadBudget(),
          );
          expect(warm.effectiveQuality, cold.effectiveQuality);
          warm.input.close();
          warm.owner.cancel();
        } else {
          await expectLater(
            client.preload(
              track,
              high,
              PcmCancellation(),
              budget: LxPreloadBudget(),
            ),
            throwsA(isA<LxPreloadLimit>()),
          );
        }
        expect(checks, 1);
        expect(tickets, [vip == false ? 'M500media1.mp3' : 'M800media1.mp3']);
      },
    );
  }
  test('an obsolete member result or an unsuccessful lookup never downgrades a different account', () async {
    final clock = TestClock();
    final sessions = await signedSession(MemoryQqVault());
    final signed = FakeQqAccountTransport();
    final gate = Completer<void>(), sent = Completer<void>();
    signed.reply = (r) async {
      sent.complete();
      await gate.future;
      return accountModuleResponse(r, {
        'identity': {'vip': 0},
      });
    };
    final api = QqAccountApi(
      sessions: sessions,
      transport: signed,
      coordinator: clock.coordinator(),
      now: clock.now,
    );
    addTearDown(() async {
      api.close();
      await sessions.close();
    });
    final first = api.refreshMembership();
    await sent.future;
    await sessions.logout();
    await sessions.completeLogin(
      await sessions.beginLogin(),
      testCredential(id: '43'),
    );
    gate.complete();
    await first;
    expect(api.membership, isNull);
    signed.reply = (r) async => accountResponse({}, status: 401);
    await api.refreshMembership(force: true);
    expect(api.membership, isNull);
    expect(sessions.account, isNotNull);
    expect(api.officialQuality(hires), hires);
  });
  test('script recomputes from original preference even after a non-member official ticket miss', () async {
    final clock = TestClock();
    final sessions = await signedSession(MemoryQqVault());
    final signed = FakeQqAccountTransport();
    final attempted = <String>[];
    signed.reply = (r) async {
      if (r.jsonBody!.containsKey('membership')) {
        return accountModuleResponse(r, {
          'identity': {'vip': 0},
        });
      }
      final p = (r.jsonBody!['req_1'] as Map)['param'] as Map;
      attempted.add((p['filename'] as List).first as String);
      return accountModuleResponse(r, {'midurlinfo': []});
    };
    final api = QqAccountApi(
      sessions: sessions,
      transport: signed,
      now: clock.now,
      coordinator: clock.coordinator(),
      monitorMembership: true,
    );
    final qq = QqMusicClient(accountApi: api, transport: FakeQqTransport());
    final script = FakePlaybackSource('script');
    final registry = MusicSourceRegistry(
      qq: qq,
      thirdPartySources: [
        MusicSourceRegistration(name: 'Script', resolver: script),
      ],
    );
    addTearDown(() async {
      registry.close();
      qq.close();
      api.close();
      await sessions.close();
    });
    final t = _song({sq: 123, std: 10});
    final stream = await registry.resolve(t, hires, fallbackOrder: ['script']);
    expect(stream.sourceId, 'script');
    expect(script.calls.single.$2, sq);
    expect(attempted, ['M500media1.mp3', 'M500media1.mp3']);
    expect(
      (await registry.resolve(
        t,
        high,
        preferredSourceId: 'script',
        fallbackOrder: [],
      )).effectiveQuality,
      high,
    );
  });
  test('a cold non-member downgrade keeps backups eligible after a decoder failure', () async {
    final sessions = await signedSession(MemoryQqVault());
    final signed = FakeQqAccountTransport()
      ..reply = (request) async {
        if (request.jsonBody!.containsKey('membership')) {
          return accountModuleResponse(request, {
            'identity': {'vip': 0},
          });
        }
        return accountModuleResponse(request, {
          'midurlinfo': [
            {'result': 0, 'purl': 'M500media1.mp3'},
          ],
          'sip': ['https://audio.fixture.invalid/'],
        });
      };
    final clock = TestClock();
    final api = QqAccountApi(
      sessions: sessions,
      transport: signed,
      now: clock.now,
      coordinator: clock.coordinator(),
      monitorMembership: true,
    );
    final qq = QqMusicClient(
      accountApi: api,
      transport: FakeQqTransport(),
      mediaOpen: (_, _, scope) =>
          EncodedFixtureTransport(mp3Fixture(timing: true))
              .open(0, null, scope),
    );
    final backup = FakePlaybackSource('backup');
    final registry = MusicSourceRegistry(
      qq: qq,
      policyChanges: api.membershipChanges,
      thirdPartySources: [
        MusicSourceRegistration(name: 'Backup', resolver: backup),
      ],
    );
    addTearDown(() async {
      registry.close();
      qq.close();
      api.close();
      await sessions.close();
    });
    var changes = 0;
    registry.changes.addListener(() => changes++);
    final track = _song({std: 123, high: 456});
    final recovery = PlaybackRecovery();
    Future<OnlineStream> resolve() => registry.resolve(
      track,
      high,
      fallbackOrder: ['backup'],
      recovery: recovery,
    );
    final first = await resolve() as ControlledOnlineStream;
    expect(first.effectiveQuality, std);
    expect(first.accountStandardOnly, isTrue);
    expect(changes, 1);
    first.owner.cancel();
    first.input.close();
    recovery.reject(first);
    expect((await resolve()).sourceId, 'backup');
    expect(backup.calls.single.$2, high);
  });

  test(
    'revoking a registered source still invalidates decoder recovery',
    () async {
      final registry = MusicSourceRegistry(qq: FakePlaybackSource('qq'));
      addTearDown(registry.close);
      registry.registerManaged(
        MusicSourceRegistration(
          name: 'Script',
          resolver: FakePlaybackSource('script'),
        ),
      );
      final recovery = PlaybackRecovery();
      Future<OnlineStream> resolve() => registry.resolve(
        _song({std: 123}),
        std,
        fallbackOrder: ['script'],
        recovery: recovery,
      );
      recovery.reject(await resolve());
      registry.revokeManaged('script');
      await expectLater(
        resolve(),
        throwsA(
          isA<OnlineException>().having(
            (e) => e.kind,
            'kind',
            OnlineErrorKind.closed,
          ),
        ),
      );
    },
  );

  for (final detail in [
    'lossless',
    'absent',
    'partial',
    'different',
    'timeout',
    'refused',
  ]) {
    test('lazy same-recording metadata probe: $detail', () async {
      final script = FakePlaybackSource('script');
      var calls = 0;
      final registry = MusicSourceRegistry(
        qq: FakePlaybackSource('qq'),
        thirdPartySources: [
          MusicSourceRegistration(name: 'Script', resolver: script),
        ],
        publicDetail: (mid, {int songType = 0}) async {
          calls++;
          expect(mid, 'song1');
          expect(songType, 7);
          if (detail == 'timeout') throw TimeoutException('fixture');
          if (detail == 'refused') {
            throw const OnlineException(OnlineErrorKind.rejected);
          }
          return _song(
            {
              if (detail == 'partial') std: 100,
              if (detail != 'absent' && detail != 'partial') sq: 200,
            },
            known: detail != 'partial',
            media: detail == 'different' ? 'other' : 'media1',
          );
        },
      );
      addTearDown(registry.close);
      final t = _song({std: 100}, known: false);
      await registry.resolve(
        t,
        hires,
        preferredSourceId: 'qq',
        fallbackOrder: ['script'],
      );
      expect(calls, 0);
      final future = registry.resolve(
        t,
        hires,
        preferredSourceId: 'script',
        fallbackOrder: [],
      );
      if (detail == 'refused') {
        await expectLater(future, throwsA(isA<OnlineException>()));
        expect(script.calls, isEmpty);
      } else {
        expect(
          (await future).effectiveQuality,
          detail == 'lossless' ? sq : hires,
        );
      }
      expect(calls, 1);
    });
  }
}
