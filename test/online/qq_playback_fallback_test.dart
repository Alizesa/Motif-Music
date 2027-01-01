import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/next_track_preloader.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_backend_selection.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_ordered_source.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_rpc_error.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_preferences.dart';

import '../support/lx_catalog_fixture.dart';
import '../support/ordered_script_stub.dart';
import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  final track = catalogTrack(duration: 12000);
  const quality = OnlineQuality.high;
  late QqSessionManager sessions;
  late QqAccountApi account;
  late FakeQqAccountTransport signed;
  late FakeQqTransport public;
  late MusicSourceRegistry registry;
  late List<String> attempts;
  late List<_BackupSource> backups;
  late PcmCancellation cancellation;
  late DiagnosticRecorder diagnostics;

  setUp(() async {
    attempts = [];
    cancellation = PcmCancellation();
    diagnostics = DiagnosticRecorder()..setEnabled(true);
    sessions = await signedSession(MemoryQqVault());
    signed = FakeQqAccountTransport()
      ..reply = (request) async {
        attempts.add('qq');
        return accountModuleResponse(request, {}, code: 104003);
      };
    public = FakeQqTransport()
      ..reply = (_) async => throw StateError('Unexpected public request');
    account = QqAccountApi(
      sessions: sessions,
      transport: signed,
      coordinator: TestClock().coordinator(),
    );
    final qq = QqMusicClient(
      accountApi: account,
      transport: public,
      mediaOpen: (_, _, _) async =>
          throw StateError('A refused ticket must not open media'),
    );
    backups = [
      for (final id in ['A', 'B', 'C']) _BackupSource(id, attempts),
    ];
    registry = MusicSourceRegistry(qq: qq, publicDetail: qq.publicDetail);
    for (final source in backups) {
      registry.registerManaged(
        MusicSourceRegistration(name: source.sourceId, resolver: source),
      );
    }
  });

  tearDown(() async {
    cancellation.cancel();
    registry.close();
    account.close();
    await sessions.close();
    diagnostics.dispose();
  });

  Future<OnlineStream?> select({
    bool warm = false,
    QqTrack? song,
    OnlineQuality preferred = quality,
    List<String>? order = const ['A', 'B', 'C'],
  }) {
    final trace = diagnostics.begin(
      warm ? DiagnosticOperation.preload : DiagnosticOperation.playback,
    );
    if (warm) {
      return registry.preload(
        song ?? track,
        preferred,
        preferredSourceId: 'qq',
        fallbackSourceId: order == null ? 'B' : null,
        fallbackOrder: order,
        scriptOrder: const [],
        cancellation: cancellation,
        mayUseOnline: () async => true,
        trace: trace,
      );
    }
    return registry.resolve(
      song ?? track,
      preferred,
      preferredSourceId: 'qq',
      fallbackSourceId: order == null ? 'B' : null,
      fallbackOrder: order,
      cancellation: cancellation,
      trace: trace,
    );
  }

  void closeStream(OnlineStream? stream) {
    if (stream is ControlledOnlineStream) {
      stream.input.close();
      stream.owner.cancel();
    }
  }

  List<dynamic> events() =>
      jsonDecode(utf8.decode(diagnostics.export({}).bytes))['events'] as List;

  for (final warm in [false, true]) {
    for (final legacy in [false, true]) {
      test(
        'QQ first caps tickets and backups at 320k (warm=$warm, legacy=$legacy)',
        () async {
          final song = QqTrack(
            mid: track.mid,
            mediaMid: track.mediaMid,
            durationMs: track.durationMs,
            title: track.title,
            artists: track.artists,
            album: track.album,
            qualityCatalogKnown: true,
            qualitySizes: const {
              OnlineQuality.high: 900,
              OnlineQuality.hiRes: 0,
            },
          );
          backups.first.failure = const OnlineException(
            OnlineErrorKind.unavailable,
          );
          final stream = await select(
            song: song,
            warm: warm,
            preferred: OnlineQuality.hiRes,
            order: legacy ? null : ['A', 'B'],
          );
          addTearDown(() => closeStream(stream));
          expect(attempts, ['qq', if (!legacy) 'A', 'B']);
          final request = signed.requests.single.jsonBody!['req_1'] as Map;
          expect(
            (request['param'] as Map)['filename'].first,
            startsWith('M800'),
          );
          expect(public.requests, isEmpty);
          expect(
            backups.expand((s) => s.tiers),
            everyElement(OnlineQuality.high),
          );
          expect(stream?.requestedQuality, OnlineQuality.hiRes);
          expect(stream?.effectiveQuality, OnlineQuality.high);
          expect(stream?.accountStandardOnly, isFalse);
        },
      );
    }

    test(
      'sparse QQ row shares one matching detail across backups (warm=$warm)',
      () async {
        final song = QqTrack(
          mid: track.mid,
          mediaMid: track.mediaMid,
          durationMs: track.durationMs,
          title: track.title,
          artists: track.artists,
          album: track.album,
        );
        public.reply = (_) async => moduleResponse({
          'track_info': {
            'mid': song.mid,
            'name': song.title,
            'file': {'media_mid': song.mediaMid, 'size_320mp3': 900},
          },
        });
        backups.first.failure = const OnlineException(
          OnlineErrorKind.unavailable,
        );
        final stream = await select(
          song: song,
          warm: warm,
          preferred: OnlineQuality.lossless,
        );
        addTearDown(() => closeStream(stream));
        expect(public.requests, hasLength(1));
        expect(attempts, ['qq', 'A', 'B']);
        expect(backups.expand((s) => s.tiers), [
          OnlineQuality.high,
          OnlineQuality.high,
        ]);
        expect(stream?.requestedQuality, OnlineQuality.lossless);
        expect(stream?.effectiveQuality, OnlineQuality.high);
        expect(song.qualitySizes, isEmpty);
      },
    );

    for (final level in QqRpcLevel.values) {
      test(
        'QQ 104003 at ${level.name} advances in order (warm=$warm)',
        () async {
          signed.reply = (request) async {
            attempts.add('qq');
            return switch (level) {
              QqRpcLevel.root => accountResponse({'code': 104003}),
              QqRpcLevel.module => accountModuleResponse(
                request,
                {},
                code: 104003,
              ),
              QqRpcLevel.payload => accountModuleResponse(request, {
                'code': 104003,
              }),
              QqRpcLevel.item => accountModuleResponse(request, {
                'midurlinfo': [
                  {'result': 104003, 'purl': ''},
                ],
              }),
            };
          };
          backups.first.failure = const OnlineException(
            OnlineErrorKind.unavailable,
          );
          final stream = await select(warm: warm);
          addTearDown(() => closeStream(stream));
          expect(stream?.sourceId, 'B');
          expect(stream?.requestedQuality, quality);
          expect(stream?.effectiveQuality, quality);
          expect(attempts, ['qq', 'A', 'B']);
          expect(signed.requests, hasLength(1));
          expect(public.requests, isEmpty);
          expect(sessions.account?.id, '42');
          final failure = events().firstWhere(
            (event) => event['event'] == 'sourceFailure',
          );
          expect(failure['reason'], 'unavailable');
          expect(failure['code'], 104003);
          expect(failure['status'], 200);
          expect(
            events()
                .where((event) => event['event'] == 'sourceFallback')
                .map((event) => event['sourceIndex']),
            [2, 3],
          );
        },
      );
    }

    test(
      'QQ refusal reports failure after all backups fail (warm=$warm)',
      () async {
        for (final source in backups) {
          source.failure = const OnlineException(OnlineErrorKind.unavailable);
        }
        await expectLater(
          select(warm: warm),
          throwsA(
            isA<OnlineException>().having(
              (error) => error.kind,
              'kind',
              OnlineErrorKind.unavailable,
            ),
          ),
        );
        expect(attempts, ['qq', 'A', 'B', 'C']);
        expect(
          events().where((event) => event['event'] == 'sourceReady'),
          isEmpty,
        );
      },
    );

    test('cancelling QQ resolution prevents backups (warm=$warm)', () async {
      final sent = Completer<void>();
      final release = Completer<void>();
      signed.reply = (request) async {
        attempts.add('qq');
        sent.complete();
        await release.future;
        return accountModuleResponse(request, {}, code: 104003);
      };
      final result = expectLater(
        select(warm: warm),
        throwsA(isA<PcmCancelled>()),
      );
      await sent.future;
      cancellation.cancel();
      release.complete();
      await result;
      expect(attempts, ['qq']);
    });
  }

  test(
    'legacy QQ 104003 prepares only the configured single playback backup',
    () async {
      final resolver = TrackPlaybackResolver(
        sources: registry,
        matchLocal: (_, _) async => LocalPlaybackResolution(
          status: LocalPlaybackStatus.noMatch,
          reason: LocalPlaybackReason.noCandidates,
          candidates: [],
        ),
        prepareLocal: (_) => throw StateError('No local selection'),
      );
      final stream = await resolver.preload(
        track,
        const OnlinePlaybackPreferences(
          quality: quality,
          fallbackSourceId: 'B',
          scriptOrder: ['A', 'C'],
        ),
        cancellation,
        null,
      );
      addTearDown(() => closeStream(stream));
      expect(stream?.sourceId, 'B');
      expect(attempts, ['qq', 'B']);
    },
  );

  test('QQ-only selection preserves the ticket failure evidence', () async {
    await expectLater(
      select(order: const []),
      throwsA(
        isA<QqRpcException>()
            .having((error) => error.kind, 'kind', OnlineErrorKind.unavailable)
            .having((error) => error.apiCode, 'apiCode', 104003)
            .having((error) => error.level, 'level', QqRpcLevel.module),
      ),
    );
    expect(attempts, ['qq']);
  });

  test(
    'QQ refusal also advances through the legacy single backup setting',
    () async {
      final stream = await registry.resolve(
        track,
        quality,
        fallbackSourceId: 'B',
        cancellation: cancellation,
      );
      addTearDown(() => closeStream(stream));
      expect(stream.sourceId, 'B');
      expect(attempts, ['qq', 'B']);
    },
  );

  test(
    'a preload handed to playback continues past the QQ refusal once',
    () async {
      const preferences = OnlinePlaybackPreferences(
        preferredSourceId: 'qq',
        fallbackOrder: ['A'],
      );
      final preloader = NextTrackPreloader(
        diagnostics: diagnostics,
        prepare: (song, settings, work, trace) => registry.preload(
          song,
          quality,
          preferredSourceId: settings.preferredSourceId,
          fallbackOrder: settings.fallbackOrder,
          scriptOrder: settings.scriptOrder,
          cancellation: work,
          mayUseOnline: () async => true,
          trace: trace,
        ),
      );
      addTearDown(preloader.cancel);
      preloader.onEligibleProgress(track, preferences);
      final stream = await preloader.take(track, preferences, cancellation);
      addTearDown(() => closeStream(stream));
      expect(stream?.sourceId, 'A');
      expect(attempts, ['qq', 'A']);
      expect(
        events().map((event) => event['event']),
        containsAllInOrder([
          'preloadHandoffWaiting',
          'sourceFailure',
          'sourceFallback',
          'preloadReady',
          'preloadUsed',
        ]),
      );
    },
  );

  for (final (code, kind) in [
    (98765, OnlineErrorKind.operationRejected),
    (104009, OnlineErrorKind.rejected),
    (104604, OnlineErrorKind.rateLimited),
    (104401, OnlineErrorKind.sessionExpired),
  ]) {
    test(
      'unrelated QQ refusal $code keeps its existing stopping behavior',
      () async {
        signed.reply = (request) async {
          attempts.add('qq');
          return accountModuleResponse(request, {}, code: code);
        };
        await expectLater(
          select(),
          throwsA(
            isA<OnlineException>().having((error) => error.kind, 'kind', kind),
          ),
        );
        expect(attempts, ['qq']);
      },
    );
  }

  test(
    '104003 on a non-playback account request keeps its original meaning',
    () async {
      await expectLater(
        account.daily(),
        throwsA(
          isA<QqRpcException>().having(
            (error) => error.kind,
            'kind',
            OnlineErrorKind.operationRejected,
          ),
        ),
      );
      expect(attempts, ['qq']);
    },
  );
}

class _BackupSource extends OrderedScriptStub implements LxPreloadSource {
  _BackupSource(super.sourceId, this.attempts);

  final List<String> attempts;
  final tiers = <OnlineQuality>[];
  OnlineException? failure;

  ControlledOnlineStream _select(
    OnlineQuality quality,
    PcmCancellation cancellation,
  ) {
    cancellation.check();
    attempts.add(sourceId);
    tiers.add(quality);
    if (failure case final error?) throw error;
    return ControlledOnlineStream(
      uri: Uri(scheme: 'motif-controlled', path: sourceId),
      sourceId: sourceId,
      requestedQuality: quality,
      input: _Input(),
      owner: PcmCancellation(),
    );
  }

  @override
  Future<OnlineStream> resolve(QqTrack track, OnlineQuality quality) =>
      resolveCancellable(track, quality, PcmCancellation());

  @override
  Future<OnlineStream> resolveCancellable(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
    LxBackendSelection? backends,
  }) async => _select(quality, cancellation);

  @override
  Future<ControlledOnlineStream> preload(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    required LxPreloadBudget budget,
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
  }) async => _select(quality, cancellation);
}

class _Input extends Fake implements ControlledAudioInput {
  @override
  void close() {}
}
