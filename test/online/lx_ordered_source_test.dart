import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/online/qq/qq_response_parser.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_ordered_source.dart';
import 'package:motif/online/lx/lx_platform_catalog.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_store.dart';

import '../support/lx_catalog_fixture.dart';
import '../support/lx_encoded_fixture.dart';
import 'playback_fakes.dart';

Uint8List _highMp3() {
  final frame = Uint8List(1044)..setAll(0, [255, 251, 224, 0]);
  return (BytesBuilder()
        ..add([73, 68, 51, 4, 0, 0, 0, 0, 0, 3, 1, 2, 3])
        ..add(Uint8List.fromList([for (var i = 0; i < 460; i++) ...frame])))
      .takeBytes();
}

void main() {
  late Directory temp;
  late MusicSourceRegistry registry;
  late LxSourceManager manager;
  late CatalogFixture catalog;
  late FakePlaybackSource qq;
  late Map<String, String> ids, addresses;
  late List<String> order, attempts, opens;
  late Map<String, Uint8List> media;
  late Map<String, int> status;
  late Map<String, String> redirects;
  late List<EncodedFixtureTransport> bodies;
  late List<PcmCancellation> mediaScopes;
  late Set<String> unavailable;
  late Set<String> brokenScripts;
  late PcmCancellation owner;
  late BytesBuilder saved;
  late List<int> totals;
  late int? duration, detailDuration;
  late int detailCalls, scriptRequests, admittedRequests;
  Future<Directory> Function()? directory;
  late Map<String, int> requestsForSource;
  late Set<String> privateApiScripts;
  bool truncate = false;
  Future<void> Function(PcmCancellation)? beforeMedia;

  void resetFixtures() {
    catalog = CatalogFixture()
      ..rows[LxPlatform.kw] = [
        kwRow({'DURATION': '12'}),
      ];
    ids = {};
    addresses = {};
    attempts = [];
    opens = [];
    unavailable = {};
    brokenScripts = {};
    status = {};
    redirects = {};
    bodies = [];
    mediaScopes = [];
    duration = 12000;
    detailDuration = null;
    detailCalls = 0;
    scriptRequests = admittedRequests = 0;
    requestsForSource = {};
    privateApiScripts = {};
    saved = BytesBuilder();
    totals = [];
    truncate = false;
    beforeMedia = null;
    directory = null;
    media = {
      for (final name in ['A', 'B', 'C']) name: mp3Fixture(timing: true),
    };
  }

  void startSources() {
    owner = PcmCancellation();
    qq = FakePlaybackSource('qq');
    registry = MusicSourceRegistry(qq: qq);
    manager = LxSourceManager(
      store: LxSourceStore(() => directory?.call() ?? Future.value(temp)),
      registry: registry,
      catalog: LxPlatformCatalog(open: catalog.open),
      publicDetail: (_, {required songType}) async {
        detailCalls++;
        return catalogTrack(duration: detailDuration);
      },
      fetch: (request, _) async {
        admittedRequests++;
        if (request.uri.path == '/private-script') {
          throw const LxRequestException(LxRequestFailure.privateAddress);
        }
        return {'statusCode': 200};
      },
      run: (_, {required info, event, required onRequest, required cancellation}) async {
        if (event == null) {
          return {
            'capabilities': {
              'sources': {
                for (final p in ['tx', 'kw'])
                  p: {
                    'type': 'music',
                    'actions': ['musicUrl'],
                    'qualitys': ['128k', '320k', 'flac'],
                  },
              },
            },
          };
        }
        final name = info['name']!;
        final p = event['source'];
        final tier = (event['info'] as Map)['type'];
        attempts.add('$p/$name/$tier');
        if (brokenScripts.contains(name)) return {'error': 'script'};
        if (privateApiScripts.contains(name)) {
          await onRequest({
            'url': 'https://api.fixture.invalid/private-script',
            'options': <String, Object?>{},
          }, cancellation);
          // A late apparent success cannot override the transport refusal.
          return {'url': 'https://media.fixture.invalid/$name'};
        }
        for (var i = 0; i < (requestsForSource[name] ?? scriptRequests); i++) {
          await onRequest({
            'url': 'https://api.fixture.invalid/candidate-$i',
            'options': <String, Object?>{},
          }, cancellation);
        }
        if (unavailable.contains('$p/$name')) {
          return {'error': 'unavailable'};
        }
        return {
          'url':
              'https://media.fixture.invalid/${addresses['$p/$name'] ?? name}',
        };
      },
      mediaOpen: (uri, headers, scope) async {
        final name = uri.pathSegments.single;
        opens.add(name);
        mediaScopes.add(scope);
        await beforeMedia?.call(scope);
        scope.check();
        final bytes = media[name]!;
        final transport = EncodedFixtureTransport(bytes)
          ..ranges = false
          ..fault = status[name]?.toString();
        bodies.add(transport);
        final reply = await transport.open(0, null, scope);
        if (redirects[name] case final destination?) {
          return FixtureRangeResponse(
            status: 302,
            headers: {
              'location': ['/$destination'],
            },
            body: reply.body,
          );
        }
        return truncate
            ? FixtureRangeResponse(
                status: 200,
                headers: {
                  ...reply.headers,
                  'content-length': ['${bytes.length + 200}'],
                },
                body: reply.body,
              )
            : reply;
      },
    );
  }

  Future<void> closeSources() async {
    owner.cancel();
    manager.dispose();
    registry.close();
    await manager.store.urls.flush();
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('motif-order-');
    resetFixtures();
    startSources();
    for (final name in ['C', 'B', 'A']) {
      expect(
        await manager.import(utf8.encode('/*\n * @name $name\n */')),
        isTrue,
      );
      ids[name] = manager.sources.last.id;
    }
    order = [ids['A']!, ids['B']!];
  });
  tearDown(() async {
    await closeSources();
    await temp.delete(recursive: true);
  });

  Future<void> restart() async {
    await closeSources();
    startSources();
    await manager.initialize();
    expect(manager.ready, isTrue);
  }

  Future<ControlledOnlineStream> play([
    OnlineQuality quality = OnlineQuality.standard,
  ]) async => await registry.resolve(
    catalogTrack(duration: duration),
    quality,
    preferredSourceId: lxOrderedSourceId,
    fallbackSourceId: 'qq',
    scriptOrder: order,
    cancellation: owner,
  ) as ControlledOnlineStream;
  Future<OnlineStream> playOne({String? fallback, QqTrack? track}) =>
      registry.resolve(
        track ?? catalogTrack(duration: duration),
        OnlineQuality.standard,
        preferredSourceId: ids['A']!,
        fallbackSourceId: fallback,
        fallbackOrder: fallback == null ? const [] : null,
        cancellation: owner,
      );
  Future<String> download({
    OnlineQuality quality = OnlineQuality.standard,
    Future<void> Function(Uint8List)? write,
    String source = lxOrderedSourceId,
  }) => registry.download(
    source,
    catalogTrack(duration: duration),
    quality,
    scriptOrder: order,
    cancellation: owner,
    onTotal: totals.add,
    write: write ?? (chunk) async => saved.add(chunk),
  );

  Future<ControlledOnlineStream?> preload({
    String? primary,
    List<String>? backups,
    QqTrack? track,
  }) => registry.preload(
    track ?? catalogTrack(duration: duration),
    OnlineQuality.standard,
    preferredSourceId: primary ?? ids['A']!,
    fallbackOrder: backups ?? [ids['B']!],
    scriptOrder: const [],
    cancellation: owner,
    mayUseOnline: () async => true,
  );

  test('a private-address refusal retires its script and permits the independent selected script', () async {
    privateApiScripts.add('A');
    final stream = await play();
    try {
      expect(stream.sourceId, ids['B']);
      expect(attempts, ['tx/A/128k', 'tx/B/128k']);
      expect(admittedRequests, 1);
      expect(opens, ['B']);
      expect(catalog.queries, isEmpty);
      expect(qq.calls, isEmpty);
    } finally {
      stream.input.close();
      stream.owner.cancel();
    }
  });

  test('pending persistence and a warm URL hit leave the script file off the playback path', () async {
    final waiting = Completer<Directory>();
    var reads = 0;
    beforeMedia = (_) async {
      directory = () {
        reads++;
        return waiting.future;
      };
    };
    try {
      (await play().timeout(const Duration(seconds: 2))).input.close();
      (await play().timeout(const Duration(seconds: 2))).input.close();
      expect(reads, 1, reason: 'only the pending URL write needs the store');
      expect(attempts, ['tx/A/128k']);
      expect(opens, ['A', 'A']);
    } finally {
      waiting.complete(temp);
    }
    await manager.store.urls.flush();
    expect(await File('${temp.path}/playback-urls.json').exists(), isTrue);
  });

  for (final expired in [true, false]) {
    test(
      'blocked invalidation cannot delay a cached backup (expired: $expired)',
      () async {
        (await play()).input.close();
        order = [ids['B']!];
        (await play()).input.close();
        order = [ids['A']!, ids['B']!];
        await manager.store.urls.flush();
        final gate = Completer<Directory>();
        directory = () => gate.future;
        if (expired) {
          status['A'] = 410;
        } else {
          media['A'] = mp3Fixture(frames: 220, timing: true);
        }
        try {
          final stream = (await preload().timeout(const Duration(seconds: 2)))!;
          expect(stream.sourceId, ids['B']);
          stream.input.close();
          expect(opens, ['A', 'B', 'A', 'B']);
          expect(attempts, ['tx/A/128k', 'tx/B/128k']);
        } finally {
          gate.complete(temp);
        }
        await manager.store.urls.flush();
        final rows = jsonDecode(
          await File('${temp.path}/playback-urls.json').readAsString(),
        ) as List;
        expect(rows.single['url'], endsWith('/B'));
      },
    );
  }

  test(
    'a modified script is never run and cannot block a verified backup',
    () async {
      final digest = manager.sources.firstWhere((s) => s.id == ids['A']).digest;
      await File('${temp.path}/$digest.js').writeAsString('/* changed */');
      final stream = await play();
      stream.input.close();
      expect(stream.sourceId, ids['B']);
      expect(attempts, ['tx/B/128k']);
    },
  );

  for (final warm in [false, true]) {
    test(
      'one detail enrichment rejects a different media ID across all TX scripts (warm=$warm)',
      () async {
        unavailable.add('tx/A');
        final track = QqTrack(
          mid: 'originalQQ',
          songType: 7,
          songId: 456,
          mediaMid: 'otherRecording',
          title: '曲目',
          artists: const ['甲', '乙'],
          album: '专辑',
          durationMs: 12000,
        );
        final stream = warm
            ? (await registry.preload(
                track,
                OnlineQuality.high,
                preferredSourceId: ids['A']!,
                fallbackOrder: [ids['B']!],
                scriptOrder: const [],
                cancellation: owner,
                mayUseOnline: () async => true,
              ))!
            : await registry.resolve(
                track,
                OnlineQuality.high,
                preferredSourceId: ids['A']!,
                fallbackOrder: [ids['B']!],
                cancellation: owner,
              ) as ControlledOnlineStream;
        stream.input.close();
        expect(detailCalls, 1);
        expect(attempts, ['tx/A/128k', 'tx/B/128k']);
      },
    );
  }

  test('a media timeout is shared within one preload but leaves the verified foreground URL eligible', () async {
    for (final name in ['A', 'B']) {
      await manager.selectPlatform(ids[name]!, LxPlatform.tx);
    }
    addresses['tx/B'] = 'A';
    (await play()).input.close();
    beforeMedia = (_) async =>
        throw const LxRequestException(LxRequestFailure.timeout);
    await expectLater(preload(), throwsA(isA<LxRequestException>()));
    expect(opens, ['A', 'A']);
    beforeMedia = null;
    final next = await play();
    next.input.close();
    expect(next.sourceId, ids['A']);
    expect(attempts, ['tx/A/128k', 'tx/B/128k']);
    expect(opens, ['A', 'A', 'A']);
  });

  test('a new foreground attempt after restart can obtain a fresh URL '
      'when the old CDN keeps returning 503', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    (await playOne() as ControlledOnlineStream).input.close();
    status['A'] = 503;
    await expectLater(
      playOne(),
      throwsA(
        isA<OnlineException>().having(
          (error) => error.kind,
          'kind',
          OnlineErrorKind.transport,
        ),
      ),
    );
    expect(attempts, ['tx/A/128k', 'tx/A/128k']);
    expect(opens, ['A', 'A']);

    await restart();
    addresses['tx/A'] = 'B';
    (await playOne() as ControlledOnlineStream).input.close();
    await restart();
    (await playOne() as ControlledOnlineStream).input.close();
    expect(attempts, ['tx/A/128k', 'tx/A/128k', 'tx/A/128k']);
    expect(opens, ['A', 'A', 'B', 'B']);
    expect(bodies.every((t) => t.readers.single.closed), isTrue);
  });

  test('a cached relay refreshes only in the foreground after 503', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    redirects['A'] = 'B';
    (await playOne() as ControlledOnlineStream).input.close();
    status['B'] = 503;
    addresses['tx/A'] = 'C';
    await expectLater(
      preload(backups: const []),
      throwsA(isA<LxMediaServerFailure>()),
    );
    expect(attempts, ['tx/A/128k']);
    expect(opens, ['A', 'B', 'A', 'B']);

    (await playOne() as ControlledOnlineStream).input.close();
    expect(attempts, ['tx/A/128k', 'tx/A/128k']);
    expect(opens, ['A', 'B', 'A', 'B', 'A', 'B', 'C']);
  });

  test(
    'playback rechecks cached media and downloads resolve independently',
    () async {
      (await play()).input.close();
      (await play()).input.close();
      expect(attempts, ['tx/A/128k']);
      expect(opens, ['A', 'A']);
      await download();
      expect(attempts, ['tx/A/128k', 'tx/A/128k']);
      expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
      (await play()).input.close();
      expect(attempts, hasLength(3));
    },
  );

  for (final ordered in [false, true]) {
    test(
      'single source refreshes cached 410 once (ordered: $ordered)',
      () async {
        expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
        order = [ids['A']!];
        Future<void> open() async {
          final stream = ordered
              ? await play()
              : await playOne() as ControlledOnlineStream;
          stream.input.close();
          stream.owner.cancel();
        }

        await open();
        status['A'] = 410;
        addresses['tx/A'] = 'B';
        await open();
        await open();
        expect(attempts, ['tx/A/128k', 'tx/A/128k']);
        expect(opens, ['A', 'A', 'B', 'B']);
        expect(bodies.every((t) => t.readers.single.closed), isTrue);
      },
    );
  }

  test('a late failed probe leaves the concurrent winner playable', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    final started = Completer<void>(), release = Completer<void>();
    beforeMedia = (_) async {
      beforeMedia = null;
      started.complete();
      await release.future;
    };
    status['A'] = 410;
    final failed = expectLater(
      playOne(),
      throwsA(isA<LxExpiredMediaAddress>()),
    );
    await started.future;
    addresses['tx/A'] = 'B';
    try {
      (await playOne() as ControlledOnlineStream).input.close();
    } finally {
      release.complete();
    }
    await failed;
    (await playOne() as ControlledOnlineStream).input.close();
    expect(attempts, ['tx/A/128k', 'tx/A/128k']);
    expect(opens, ['A', 'B', 'B']);
  });

  test('only the failed CDN is cooled when a relay changes paths', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    redirects['A'] = 'B';
    status['B'] = 410;
    await expectLater(playOne(), throwsA(isA<LxExpiredMediaAddress>()));
    await expectLater(playOne(), throwsA(isA<LxExpiredMediaAddress>()));
    expect(opens, ['A', 'B', 'A']);
    redirects['A'] = 'C';
    (await playOne() as ControlledOnlineStream).input.close();
    expect(opens, ['A', 'B', 'A', 'A', 'C']);
    expect(bodies.every((t) => t.readers.single.closed), isTrue);
  });

  test('refreshing a cached relay still cools a bad replacement', () async {
    for (final name in ['A', 'C']) {
      expect(await manager.selectPlatform(ids[name]!, LxPlatform.tx), isTrue);
    }
    redirects['A'] = 'B';
    (await playOne() as ControlledOnlineStream).input.close();
    status['B'] = 410;
    addresses['tx/A'] = 'C';
    status['C'] = 404;
    await expectLater(playOne(), throwsA(isA<LxExpiredMediaAddress>()));
    order = [ids['C']!];
    await expectLater(play(), throwsA(isA<LxExpiredMediaAddress>()));
    expect(opens, ['A', 'B', 'A', 'B', 'C']);
  });

  test('a refresh returning the same expired URL honors cooldown', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    (await playOne() as ControlledOnlineStream).input.close();
    status['A'] = 410;
    await expectLater(playOne(), throwsA(isA<LxExpiredMediaAddress>()));
    await expectLater(playOne(), throwsA(isA<LxExpiredMediaAddress>()));
    expect(attempts, ['tx/A/128k', 'tx/A/128k']);
    expect(opens, ['A', 'A']);
  });

  test('a second 410 does not trigger another refresh', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    (await playOne() as ControlledOnlineStream).input.close();
    status['A'] = status['B'] = 410;
    addresses['tx/A'] = 'B';
    await expectLater(playOne(), throwsA(isA<LxExpiredMediaAddress>()));
    expect(attempts, ['tx/A/128k', 'tx/A/128k']);
    expect(opens, ['A', 'A', 'B']);
  });

  for (final code in [404, 410]) {
    for (final relay in [false, true]) {
      test(
        'preload of cached $code leaves a single source eligible (relay: $relay)',
        () async {
          expect(
            await manager.selectPlatform(ids['A']!, LxPlatform.tx),
            isTrue,
          );
          if (relay) redirects['A'] = 'B';
          (await playOne() as ControlledOnlineStream).input.close();
          status[relay ? 'B' : 'A'] = code;
          addresses['tx/A'] = 'C';

          await expectLater(
            preload(backups: const []),
            throwsA(isA<LxExpiredMediaAddress>()),
          );
          expect(attempts, ['tx/A/128k']);
          final expiredOpens = relay ? ['A', 'B', 'A', 'B'] : ['A', 'A'];
          expect(opens, expiredOpens);

          for (var i = 0; i < 2; i++) {
            final stream = await playOne() as ControlledOnlineStream;
            expect(stream.sourceId, ids['A']);
            stream.input.close();
            stream.owner.cancel();
          }
          expect(attempts, ['tx/A/128k', 'tx/A/128k']);
          expect(opens, [...expiredOpens, 'C', 'C']);
          expect(bodies.every((t) => t.readers.single.closed), isTrue);
        },
      );
    }

    test('a fresh preload $code still cools the failing source', () async {
      expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
      status['A'] = code;
      await expectLater(
        preload(backups: const []),
        throwsA(isA<LxExpiredMediaAddress>()),
      );
      addresses['tx/A'] = 'C';
      await expectLater(playOne(), throwsA(isA<LxExpiredMediaAddress>()));
      expect(attempts, ['tx/A/128k']);
      expect(opens, ['A']);
    });

    for (final ordered in [true, false]) {
      test('refresh cached $code before fallback (ordered $ordered)', () async {
        Future<void> open() async {
          final stream = ordered
              ? await play()
              : await playOne(fallback: ids['B']) as ControlledOnlineStream;
          expect(stream.sourceId, ids['A']);
          stream.input.close();
        }

        await open();
        status['A'] = code;
        addresses['tx/A'] = 'C';
        await open();
        await open();
        expect(attempts, ['tx/A/128k', 'tx/A/128k']);
        expect(opens, ['A', 'A', 'C', 'C']);
      });
    }
  }

  for (final code in [404, 410]) {
    test(
      'preload skips cached $code without demoting the foreground primary',
      () async {
        (await play()).input.close();
        status['A'] = code;
        addresses['tx/A'] = 'C';
        final stream = (await preload())!;
        expect(stream.sourceId, ids['B']);
        stream.input.close();
        expect(attempts, ['tx/A/128k', 'tx/B/128k']);
        expect(opens, ['A', 'A', 'B']);

        final foreground = await play();
        expect(foreground.sourceId, ids['A']);
        foreground.input.close();
        expect(attempts, ['tx/A/128k', 'tx/B/128k', 'tx/A/128k']);
        expect(opens, ['A', 'A', 'B', 'C']);
      },
    );
  }

  test('two expired cached sources share one foreground refresh', () async {
    for (final name in ['A', 'B']) {
      expect(await manager.selectPlatform(ids[name]!, LxPlatform.tx), isTrue);
      order = [ids[name]!];
      (await play()).input.close();
    }
    order = [ids['A']!, ids['B']!, ids['C']!];
    status['A'] = 404;
    status['B'] = 410;
    final stream = await play();
    expect(stream.sourceId, ids['C']);
    stream.input.close();
    expect(attempts, ['tx/A/128k', 'tx/B/128k', 'tx/A/128k', 'tx/C/128k']);
    expect(opens, ['A', 'B', 'A', 'B', 'C']);
  });

  test(
    'an expired shared URL leaves an untried peer free to issue a new one',
    () async {
      for (final name in ['A', 'B']) {
        expect(await manager.selectPlatform(ids[name]!, LxPlatform.tx), isTrue);
      }
      order = [ids['B']!];
      addresses['tx/B'] = 'A';
      (await play()).input.close();
      order = [ids['A']!, ids['B']!];
      status['A'] = 410;
      addresses['tx/B'] = 'C';
      final next = await play();
      expect(next.sourceId, ids['B']);
      next.input.close();
      expect(attempts, ['tx/B/128k', 'tx/A/128k', 'tx/B/128k']);
      expect(opens, ['A', 'A', 'C']);
    },
  );

  test(
    'an expired cached address cools its source and identical URLs',
    () async {
      (await play()).input.close();
      status['A'] = 410;
      addresses['tx/B'] = 'A';
      order.add(ids['C']!);
      final next = await play();
      next.input.close();
      expect(next.sourceId, ids['C']);
      (await play()).input.close();
      expect(attempts, ['tx/A/128k', 'tx/A/128k', 'tx/B/128k', 'tx/C/128k']);
      expect(opens, ['A', 'A', 'C', 'C']);
    },
  );

  test(
    'a duration mismatch preserves a cached URL for corrected metadata',
    () async {
      expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
      (await playOne() as ControlledOnlineStream).input.close();
      duration = 60000;
      await expectLater(playOne(), throwsA(isA<LxAudioCheckFailure>()));
      await expectLater(playOne(), throwsA(isA<LxAudioCheckFailure>()));
      duration = 12000;
      (await playOne() as ControlledOnlineStream).input.close();
      expect(attempts, ['tx/A/128k', 'tx/A/128k']);
      expect(opens, ['A', 'A', 'A']);
    },
  );

  for (final warm in [false, true]) {
    for (final relay in [false, true]) {
      test(
        'a cached recording replaced by a clip can obtain a new URL (warm=$warm relay=$relay)',
        () async {
          expect(
            await manager.selectPlatform(ids['A']!, LxPlatform.tx),
            isTrue,
          );
          if (relay) redirects['A'] = 'B';
          (await play()).input.close();
          media[relay ? 'B' : 'A'] = mp3Fixture(frames: 200, timing: true);
          addresses['tx/A'] = 'C';
          if (warm) {
            await expectLater(
              preload(backups: const []),
              throwsA(isA<LxAudioCheckFailure>()),
            );
            expect(attempts, ['tx/A/128k']);
          }
          final result = await play();
          expect(result.sourceId, ids['A']);
          result.input.close();
          (await play()).input.close();
          expect(attempts, ['tx/A/128k', 'tx/A/128k']);
          expect(opens, ['A', if (relay) 'B', 'A', if (relay) 'B', 'C', 'C']);
          expect(bodies.every((t) => t.readers.single.closed), isTrue);
        },
      );
    }
  }
  test(
    'refreshing a clip once cannot re-open the same URL via another script',
    () async {
      (await play()).input.close();
      media['A'] = mp3Fixture(frames: 100, timing: true);
      addresses['tx/B'] = 'A';
      order.add(ids['C']!);
      final result = await play();
      expect(result.sourceId, ids['C']);
      result.input.close();
      expect(attempts, ['tx/A/128k', 'tx/A/128k', 'tx/B/128k', 'tx/C/128k']);
      expect(opens, ['A', 'A', 'C']);
    },
  );

  test(
    'an inconclusive Info size during preload cannot cool foreground playback',
    () async {
      final bytes = media['A']!;
      ByteData.sublistView(bytes).setUint32(74 + 48, bytes.length + 365);
      await expectLater(preload(), throwsA(isA<LxPreloadLimit>()));
      expect(attempts, ['tx/A/128k']);
      final stream = await play();
      expect(stream.sourceId, ids['A']);
      stream.input.close();
      expect(attempts, ['tx/A/128k', 'tx/A/128k']);
      expect(opens, ['A', 'A']);
      expect(bodies.every((t) => t.readers.single.closed), isTrue);
    },
  );
  for (final warm in [false, true]) {
    test(
      'a clip with the original Info count and updated size advances to B (warm=$warm)',
      () async {
        final clip = media['A'] = mp3Fixture(frames: 230, timing: true);
        ByteData.sublistView(clip).setUint32(74 + 44, 460);
        final stream = warm ? (await preload())! : await play();
        expect(stream.sourceId, ids['B']);
        expect(opens, ['A', 'B']);
        expect(bodies.first.readers.single.closed, isTrue);
        stream.input.close();
      },
    );
  }

  test('a cached TX format failure still allows KW on the next play', () async {
    media['A'] = Uint8List(64);
    addresses['kw/A'] = 'B';
    for (var i = 0; i < 2; i++) {
      final stream = await playOne() as ControlledOnlineStream;
      stream.input.close();
      stream.owner.cancel();
    }
    expect(attempts, ['tx/A/128k', 'kw/A/128k']);
    expect(opens, ['A', 'B', 'B']);
  });

  test(
    'a high tier mismatch leaves the standard cached URL playable',
    () async {
      media['B'] = _highMp3();
      (await play()).input.close();
      (await play(OnlineQuality.high)).input.close();
      (await play()).input.close();
      (await play(OnlineQuality.high)).input.close();
      expect(attempts, ['tx/A/128k', 'tx/A/320k']);
      expect(opens, ['A', 'A', 'A', 'A', 'A']);
    },
  );

  test('a script miss cools only that source and platform', () async {
    unavailable.add('tx/A');
    (await play()).input.close();
    unavailable.clear();
    (await play()).input.close();
    expect(attempts, ['tx/A/128k', 'tx/B/128k']);
    expect(opens, ['B', 'B']);
  });

  test(
    'QQ first limits KW to the original track even after both TX scripts miss',
    () async {
      final track = QqTrack(
        mid: 'originalQQ',
        mediaMid: 'originalMedia',
        title: '曲目',
        artists: const ['甲', '乙'],
        album: '专辑',
        durationMs: 12000,
        qualityCatalogKnown: true,
        qualitySizes: const {OnlineQuality.standard: 250},
      );
      qq.reply = (_, _) async =>
          throw const OnlineException(OnlineErrorKind.unavailable);
      unavailable.addAll(['tx/A', 'tx/B']);
      final stream = await registry.resolve(
        track,
        OnlineQuality.lossless,
        preferredSourceId: 'qq',
        fallbackOrder: [ids['A']!, ids['B']!],
        cancellation: owner,
      ) as ControlledOnlineStream;
      addTearDown(stream.input.close);
      expect(qq.calls.single.$2, OnlineQuality.standard);
      expect(stream.requestedQuality, OnlineQuality.lossless);
      expect(stream.effectiveQuality, OnlineQuality.standard);
      expect(attempts, ['tx/A/128k', 'tx/B/128k', 'kw/A/128k']);
      expect(detailCalls, 0);
    },
  );

  test('script first still allows KW lossless playback and preload on a standard-only QQ row', () async {
    final track = QqTrack(
      mid: 'originalQQ',
      mediaMid: 'originalMedia',
      title: '曲目',
      artists: const ['甲', '乙'],
      album: '专辑',
      durationMs: 12000,
      qualityCatalogKnown: true,
      qualitySizes: const {OnlineQuality.standard: 250},
    );
    unavailable.addAll(['tx/A', 'tx/B']);
    media['A'] = flacFixture();
    final warm = await registry.preload(
      track,
      OnlineQuality.lossless,
      preferredSourceId: ids['A']!,
      fallbackOrder: [ids['B']!],
      scriptOrder: const [],
      cancellation: owner,
      mayUseOnline: () async => true,
    );
    expect(warm?.effectiveQuality, OnlineQuality.lossless);
    warm!.input.close();
    warm.owner.cancel();
    final cold = await registry.resolve(
      track,
      OnlineQuality.lossless,
      preferredSourceId: ids['A']!,
      fallbackOrder: [ids['B']!],
      cancellation: owner,
    ) as ControlledOnlineStream;
    expect(cold.effectiveQuality, OnlineQuality.lossless);
    cold.input.close();
    cold.owner.cancel();
    const expected = ['tx/A/128k', 'tx/B/128k', 'kw/A/flac'];
    expect(attempts, expected);
    expect(detailCalls, 0);
  });

  test('TX uses QQ tiers for playback and keeps downloads exact', () async {
    final t = QqTrack(
      mid: 'originalQQ',
      mediaMid: 'originalMedia',
      songType: 7,
      songId: 456,
      durationMs: 12000,
      title: 'T',
      album: 'A',
      artists: const ['A'],
      qualityCatalogKnown: true,
      qualitySizes: const {
        OnlineQuality.high: 500,
        OnlineQuality.standard: 250,
      },
    );
    media['A'] = mp3Fixture(kbps: 320, timing: true);
    final warm = await registry.preload(
      t,
      OnlineQuality.hiRes,
      preferredSourceId: ids['A']!,
      fallbackOrder: [ids['B']!],
      scriptOrder: const [],
      cancellation: owner,
      mayUseOnline: () async => true,
    );
    expect(warm?.effectiveQuality, OnlineQuality.high);
    expect(warm?.requestedQuality, OnlineQuality.hiRes);
    warm!.input.close();
    warm.owner.cancel();
    final cold = await registry.resolve(
      t,
      OnlineQuality.hiRes,
      preferredSourceId: ids['A']!,
      fallbackOrder: [ids['B']!],
      cancellation: owner,
    ) as ControlledOnlineStream;
    expect(cold.effectiveQuality, OnlineQuality.high);
    expect(cold.requestedQuality, OnlineQuality.hiRes);
    cold.input.close();
    cold.owner.cancel();
    expect(attempts, ['tx/A/320k']);
    final direct = await registry.resolve(
      t,
      OnlineQuality.high,
      preferredSourceId: ids['A']!,
      fallbackOrder: [ids['B']!],
      cancellation: owner,
    ) as ControlledOnlineStream;
    expect(direct.effectiveQuality, OnlineQuality.high);
    direct.input.close();
    direct.owner.cancel();
    expect(attempts, hasLength(1));
    addresses['tx/A'] = 'C';
    final standard = await registry.resolve(
      t,
      OnlineQuality.standard,
      preferredSourceId: ids['A']!,
      fallbackOrder: [ids['B']!],
      cancellation: owner,
    ) as ControlledOnlineStream;
    expect(standard.effectiveQuality, OnlineQuality.standard);
    standard.input.close();
    standard.owner.cancel();
    expect(attempts, ['tx/A/320k', 'tx/A/128k']);
    expect(opens, ['A', 'A', 'A', 'C']);
    expect(qq.calls, isEmpty);
    await expectLater(
      download(quality: OnlineQuality.hiRes),
      throwsA(
        isA<OnlineException>().having(
          (e) => e.kind,
          'kind',
          OnlineErrorKind.unsupportedQuality,
        ),
      ),
    );
    expect(attempts, hasLength(2));
  });

  test(
    'sparse TX preload obtains public quality metadata before choosing a tier',
    () async {
      media['A'] = mp3Fixture(kbps: 320, timing: true);
      final stream = (await registry.preload(
        QqTrack(
          mid: 'originalQQ',
          songId: 456,
          songType: 7,
          title: '曲目',
          artists: const ['甲', '乙'],
          album: '专辑',
          durationMs: 12000,
        ),
        OnlineQuality.high,
        preferredSourceId: ids['A']!,
        fallbackOrder: [ids['B']!],
        scriptOrder: const [],
        cancellation: owner,
        mayUseOnline: () async => true,
      ))!;
      expect(stream.effectiveQuality, OnlineQuality.high);
      expect(detailCalls, 1);
      expect(attempts, ['tx/A/320k']);
      stream.input.close();
      stream.owner.cancel();
    },
  );

  for (final warm in [false, true]) {
    test(
      'QQ detail enrichment keeps the original name for KW fallback (warm=$warm)',
      () async {
        final track = parseQqTrack({
          'mid': 'originalQQ',
          'id': 456,
          'type': 7,
          'name': '曲目',
          'title': '译名',
          'singer': [
            {'name': '甲'},
            {'name': '乙'},
          ],
          'album': {'name': '专辑'},
          'interval': 12,
        });
        unavailable.add('tx/A');
        final stream = warm
            ? (await preload(track: track, backups: const []))!
            : await playOne(track: track) as ControlledOnlineStream;
        stream.input.close();
        stream.owner.cancel();
        expect(detailCalls, 1);
        expect(attempts, ['tx/A/128k', 'kw/A/128k']);
        expect(catalog.requests.single.queryParameters['all'], '曲目 甲、乙');
        expect(track.title, '译名');
      },
    );
  }

  test('managed preload reads a bounded verified MP3 head and consumes the same body', () async {
    scriptRequests = 6;
    final stream = (await preload())!;
    final input = stream.input as ControlledEncodedInput;
    try {
      expect(attempts, ['tx/A/128k']);
      expect(admittedRequests, 6);
      expect(detailCalls, 0);
      expect(opens, ['A']);
      expect(bodies.single.readers.single.offset, 74 + lxPreloadHeadBytes);
      final reader = await input.openAt(0, PcmCancellation());
      expect(await reader.read(8192), media['A']!.sublist(74, 74 + 8192));
      expect(opens, ['A']);
      reader.close();
    } finally {
      input.close();
    }
    final next = await playOne() as ControlledOnlineStream;
    next.input.close();
    expect(
      admittedRequests,
      6,
      reason: 'foreground rechecks the warm URL without rerunning the script',
    );
    expect(opens, ['A', 'A']);
  });

  test(
    'a preview advances to the enabled, selected backup on the same platform',
    () async {
      media['A'] = mp3Fixture(frames: 250, timing: true);
      final stream = (await preload())!;
      expect(stream.sourceId, ids['B']);
      expect(attempts, ['tx/A/128k', 'tx/B/128k']);
      expect(opens, ['A', 'B']);
      expect(bodies.first.readers.single.closed, isTrue);
      expect(catalog.queries, isEmpty);
      expect(qq.calls, isEmpty);
      stream.input.close();
    },
  );

  test('a speculative byte limit does not promote the backup over a playable primary', () async {
    const size = 192 * 1024;
    final tag = Uint8List(size)
      ..setAll(0, [84, 73, 84, 50, 0, 0, 0, 2, 0, 0, 3, 65]);
    media['A'] = Uint8List.fromList([
      73,
      68,
      51,
      4,
      0,
      0,
      0,
      size >> 14 & 127,
      size >> 7 & 127,
      size & 127,
      ...tag,
      ...mp3Fixture(id3: false),
    ]);
    (await play()).input.close(); // Seed the checked foreground URL.
    await expectLater(
      preload(),
      throwsA(
        isA<OnlineException>().having(
          (e) => e.kind,
          'reason',
          OnlineErrorKind.operationRejected,
        ),
      ),
    );
    expect(opens, ['A', 'A']);
    expect(bodies.last.readers.single.closed, isTrue);
    final result = await play();
    expect(result.sourceId, ids['A']);
    result.input.close();
    expect(opens, ['A', 'A', 'A']);
    expect(attempts, ['tx/A/128k']);
  });
  test(
    'preload skips the same failed scripts as foreground playback',
    () async {
      brokenScripts.add('A');
      unavailable.add('tx/B');
      for (final warm in [true, false]) {
        attempts.clear();
        final stream = warm ? (await preload())! : await play();
        expect(stream.sourceId, ids['B']);
        expect(
          attempts,
          warm ? ['tx/A/128k', 'tx/B/128k', 'kw/B/128k'] : isEmpty,
        );
        stream.input.close();
      }
    },
  );

  test(
    'each selected source gets its own warm script request budget',
    () async {
      requestsForSource = {
        'A': LxPreloadBudget.maxScriptRequests,
        'B': LxPreloadBudget.maxScriptRequests,
      };
      unavailable.add('tx/A');
      final stream = (await preload())!;
      expect(stream.sourceId, ids['B']);
      expect(attempts, ['tx/A/128k', 'tx/B/128k']);
      expect(admittedRequests, LxPreloadBudget.maxScriptRequests * 2);
      expect(opens, ['B']);
      stream.input.close();
    },
  );

  test('exhausting the speculative script budget leaves foreground resolution eligible', () async {
    scriptRequests = LxPreloadBudget.maxScriptRequests + 1;
    await expectLater(preload(), throwsA(isA<LxPreloadLimit>()));
    expect(admittedRequests, LxPreloadBudget.maxScriptRequests);
    expect(attempts, ['tx/A/128k']);
    expect(opens, isEmpty);
    final stream = await play();
    expect(stream.sourceId, ids['A']);
    expect(attempts, ['tx/A/128k', 'tx/A/128k']);
    expect(
      admittedRequests,
      LxPreloadBudget.maxScriptRequests + scriptRequests,
    );
    stream.input.close();
    stream.owner.cancel();
  });

  test(
    'preload can reach a checked candidate beyond the old three-attempt prefix',
    () async {
      unavailable.addAll(['tx/A', 'tx/B', 'tx/C', 'kw/A']);
      final stream = (await preload(backups: [ids['B']!, ids['C']!]))!;
      expect(stream.sourceId, ids['B']);
      expect(attempts, [
        'tx/A/128k',
        'tx/B/128k',
        'tx/C/128k',
        'kw/A/128k',
        'kw/B/128k',
      ]);
      expect(opens, ['B']);
      stream.input.close();
      stream.owner.cancel();
    },
  );

  test(
    'discarded candidates count toward the same media byte budget',
    () async {
      const tag = 120 * 1024;
      media['A'] = Uint8List.fromList([
        73,
        68,
        51,
        4,
        0,
        0,
        0,
        tag >> 14 & 127,
        tag >> 7 & 127,
        tag & 127,
        ...Uint8List(tag),
        ...mp3Fixture(id3: false, frames: 250, timing: true),
      ]);
      final stream = (await preload())!;
      expect(stream.sourceId, ids['B']);
      expect(opens, ['A', 'B']);
      final used = bodies.fold(
        0,
        (count, body) => count + body.readers.single.offset,
      );
      expect(used, LxPreloadBudget.maxMediaBytes);
      final input = stream.input as ControlledEncodedInput;
      final reader = await input.openAt(0, PcmCancellation());
      expect(await reader.read(8192), media['B']!.sublist(74, 74 + 8192));
      reader.close();
      input.close();
    },
  );

  test(
    'does not cross the real foreground QQ boundary to preload a later script',
    () async {
      media['A'] = mp3Fixture(frames: 250, timing: true);
      await expectLater(
        preload(backups: ['qq', ids['B']!]),
        throwsA(isA<LxAudioCheckFailure>()),
      );
      expect(attempts, ['tx/A/128k', 'kw/A/128k']);
      expect(opens, [
        'A',
      ]); // The shared URL's proven preview is not fetched again.
      expect(catalog.queries, [LxPlatform.kw]);
      expect(qq.calls, isEmpty);
    },
  );

  for (final code in [401, 403]) {
    test(
      'refused media HTTP $code closes before preloading the selected backup',
      () async {
        status['A'] = code;
        final stream = (await preload())!;
        try {
          expect(stream.sourceId, ids['B']);
          expect(attempts, ['tx/A/128k', 'tx/B/128k']);
          expect(opens, ['A', 'B']);
          expect(bodies.first.readers.single.closed, isTrue);
          expect(qq.calls, isEmpty);
        } finally {
          stream.input.close();
          stream.owner.cancel();
        }
      },
    );
  }
  for (final code in [429]) {
    test(
      'terminal media HTTP $code stops preloading instead of contacting the backup',
      () async {
        status['A'] = code;
        await expectLater(preload(), throwsA(isA<OnlineException>()));
        expect(attempts, ['tx/A/128k']);
        expect(opens, ['A']);
        expect(bodies.single.readers.single.closed, isTrue);
      },
    );
  }

  test(
    'a non-tx primary can preload by itself while missing duration does not',
    () async {
      expect(await manager.selectPlatform(ids['A']!, LxPlatform.kw), isTrue);
      final stream = (await preload(backups: const []))!;
      expect(stream.sourceId, ids['A']);
      expect(stream.requestedQuality, OnlineQuality.standard);
      stream.input.close();
      stream.owner.cancel();
      expect(attempts, ['kw/A/128k']);
      expect(opens, ['A']);
      expect(detailCalls, 0);
      expect(catalog.queries, [LxPlatform.kw]);
      duration = null;
      expect(await preload(), isNull);
      expect(attempts, ['kw/A/128k']);
      expect(opens, ['A']);
      expect(detailCalls, 0);
      expect(catalog.queries, [LxPlatform.kw]);
    },
  );

  test('one selected script preloads with the same album evidence as the foreground', () async {
    final track = QqTrack(
      mid: 'originalQQ',
      songId: 456,
      songType: 7,
      title: '曲目',
      artists: const ['甲', '乙'],
      album: '',
      durationMs: 12000,
    );
    unavailable.add('tx/A');
    catalog.rows[LxPlatform.kw] = [
      kwRow({'DURATION': '12', 'ALBUM': '另一张专辑'}),
    ];
    final noMatch = throwsA(
      isA<OnlineException>().having(
        (error) => error.kind,
        'kind',
        OnlineErrorKind.unavailable,
      ),
    );
    await expectLater(playOne(track: track), noMatch);
    expect(detailCalls, 1);
    await restart();
    await expectLater(preload(track: track, backups: const []), noMatch);
    expect(detailCalls, 2);
    expect(catalog.queries, [LxPlatform.kw, LxPlatform.kw]);
    expect(attempts, ['tx/A/128k', 'tx/A/128k']);
    expect(opens, isEmpty);
  });

  for (final legacy in [true, false]) {
    test(
      'warm all platforms of one selected script before a legacy backup (legacy=$legacy)',
      () async {
        unavailable.add('tx/A');
        Future<ControlledOnlineStream?> warm() => registry.preload(
          catalogTrack(duration: duration),
          OnlineQuality.standard,
          preferredSourceId: ids['A']!,
          fallbackSourceId: ids['B'],
          fallbackOrder: legacy ? null : const [],
          scriptOrder: [ids['C']!],
          cancellation: owner,
          mayUseOnline: () async => true,
        );
        final stream = (await warm())!;
        expect(attempts, ['tx/A/128k', 'kw/A/128k']);
        expect(stream.sourceId, ids['A']);
        stream.input.close();
        stream.owner.cancel();
        status['A'] = 410;
        if (legacy) {
          final backup = (await warm())!;
          expect(backup.sourceId, ids['B']);
          backup.input.close();
          backup.owner.cancel();
          expect(attempts.last, 'tx/B/128k');
        } else {
          await expectLater(warm(), throwsA(isA<LxExpiredMediaAddress>()));
          expect(attempts, ['tx/A/128k', 'kw/A/128k']);
        }
        expect(qq.calls, isEmpty);
      },
    );
  }

  test('a selected tx candidate can precede a different-platform primary in the real order', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.kw), isTrue);
    final stream = (await preload())!;
    expect(stream.sourceId, ids['B']);
    expect(attempts, ['tx/B/128k']);
    expect(catalog.queries, isEmpty);
    stream.input.close();
  });

  test('backup selection drives playback in its saved order without selecting a mode', () async {
    Future<OnlineStream> run(List<String> back) => registry.resolve(
      catalogTrack(duration: duration),
      OnlineQuality.standard,
      fallbackOrder: back,
      cancellation: owner,
    );
    expect((await run(order)).sourceId, 'qq');
    expect(opens, isEmpty);
    qq.reply = (_, _) async =>
        throw const OnlineException(OnlineErrorKind.unavailable);
    media['A'] = Uint8List.sublistView(mp3Fixture(), 0, 74 + 417 * 100);
    final first =
        await run([ids['A']!, ids['B']!, ids['B']!]) as ControlledOnlineStream;
    expect(first.sourceId, ids['B']);
    expect(opens, ['A', 'B']);
    expect(bodies.first.readers.single.closed, isTrue);
    first.input.close();
    opens.clear();
    final next = await run([ids['B']!, ids['A']!]) as ControlledOnlineStream;
    expect(opens, ['B']);
    next.input.close();
    expect(registry.downloadDefault('qq', order), lxOrderedSourceId);
    expect(registry.downloadDefault(ids['A']!, ['qq']), ids['A']);
  });

  test('temporarily disabling a checked backup does not discard download validation', () async {
    await manager.configure(ids['B']!, enable: false);
    expect(registry.downloadDefault(ids['A']!, [ids['B']!]), lxOrderedSourceId);
    expect(registry.orderedQualities([ids['A']!, ids['B']!]), isNotEmpty);
  });

  test(
    'an explicitly placed QQ backup is a boundary between script groups',
    () async {
      unavailable.addAll(['tx/A', 'kw/A']);
      final stream = await registry.resolve(
        catalogTrack(duration: duration),
        OnlineQuality.standard,
        preferredSourceId: ids['A']!,
        fallbackOrder: ['qq', ids['B']!],
        cancellation: owner,
      );
      expect(stream.sourceId, 'qq');
      expect(attempts, ['tx/A/128k', 'kw/A/128k']);
      expect(qq.calls.length, 1);
      expect(opens, isEmpty);
    },
  );

  test(
    'a missing primary never inserts unselected QQ in a user-edited order',
    () async {
      final stream = await registry.resolve(
        catalogTrack(duration: duration),
        OnlineQuality.standard,
        preferredSourceId: 'gone',
        fallbackOrder: ['also-gone', ids['B']!],
        cancellation: owner,
      ) as ControlledOnlineStream;
      expect(stream.sourceId, ids['B']);
      stream.input.close();
      for (final back in [
        <String>[],
        ['disabled'],
      ]) {
        await expectLater(
          registry.resolve(
            catalogTrack(duration: duration),
            OnlineQuality.standard,
            preferredSourceId: 'gone',
            fallbackOrder: back,
          ),
          throwsA(isA<OnlineException>()),
        );
      }
      expect(qq.calls, isEmpty);
      expect(opens, ['B']);
    },
  );

  test('QQ throttling or refusal does not invoke checked backups', () async {
    for (final kind in [
      OnlineErrorKind.rateLimited,
      OnlineErrorKind.rejected,
      OnlineErrorKind.authenticationRequired,
    ]) {
      qq.reply = (_, _) async => throw OnlineException(kind);
      await expectLater(
        registry.resolve(
          catalogTrack(duration: duration),
          OnlineQuality.standard,
          fallbackOrder: order,
          cancellation: owner,
        ),
        throwsA(isA<OnlineException>().having((e) => e.kind, 'kind', kind)),
      );
    }
    expect(opens, isEmpty);
    expect(attempts, isEmpty);
  });

  test('short preview is closed before B is played; a validated stream remains readable', () async {
    media['A'] = Uint8List.sublistView(mp3Fixture(), 0, 74 + 417 * 100);
    final stream = await play();
    expect(stream.sourceId, ids['B']);
    expect(opens, ['A', 'B']);
    expect(bodies.first.readers.single.closed, isTrue);
    final input = stream.input as ControlledEncodedInput;
    final reader = await input.openAt(0, PcmCancellation());
    expect((await reader.read(4)).take(2), [255, 251]);
    reader.close();
    input.close();
    expect(qq.calls, isEmpty);
  });
  test('one selected script advances after a preview without enrolling other scripts', () async {
    media['A'] = mp3Fixture(frames: 250, timing: true);
    // A timed stream leaves the winning response open after validation.
    media['A-kw'] = mp3Fixture(timing: true);
    addresses['kw/A'] = 'A-kw';
    final stream = await playOne() as ControlledOnlineStream;
    final input = stream.input as ControlledEncodedInput;
    try {
      expect(stream.sourceId, ids['A']);
      expect(attempts, ['tx/A/128k', 'kw/A/128k']);
      expect(opens, ['A', 'A-kw']);
      expect(bodies.first.readers.single.closed, isTrue);
      expect(bodies.last.readers.single.closed, isFalse);
      expect(mediaScopes.last.cancelled, isFalse);
      final reader = await input.openAt(0, PcmCancellation());
      expect(await reader.read(4), [255, 251, 144, 0]);
      reader.close();
      expect(qq.calls, isEmpty);
    } finally {
      input.close();
    }
  });

  test(
    'a fixed platform rejects the preview without trying another platform',
    () async {
      media['A'] = mp3Fixture(frames: 250, timing: true);
      expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
      await expectLater(playOne(), throwsA(isA<LxAudioCheckFailure>()));
      expect(attempts, ['tx/A/128k']);
      expect(opens, ['A']);
      expect(bodies.first.readers.single.closed, isTrue);
      expect(catalog.queries, isEmpty);
      expect(qq.calls, isEmpty);
    },
  );

  test(
    'one selected script can recover an expired address in another platform',
    () async {
      status['A'] = 410;
      media['A-kw'] = mp3Fixture();
      addresses['kw/A'] = 'A-kw';
      final stream = await playOne() as ControlledOnlineStream;
      stream.input.close();
      expect(attempts, ['tx/A/128k', 'kw/A/128k']);
      expect(opens, ['A', 'A-kw']);
      expect(bodies.every((t) => t.readers.single.closed), isTrue);
    },
  );

  test(
    'a zero original duration can be completed from the same QQ catalog entry',
    () async {
      duration = 0;
      detailDuration = 12000;
      final stream = await playOne() as ControlledOnlineStream;
      stream.input.close();
      expect(detailCalls, 1);
      expect(attempts, ['tx/A/128k']);
      expect(opens, ['A']);
    },
  );

  test(
    'missing original duration stops single-source playback before probing',
    () async {
      duration = null;
      await expectLater(playOne(), throwsA(isA<LxAudioCheckFailure>()));
      expect(detailCalls, 1);
      expect(attempts, isEmpty);
      expect(opens, isEmpty);
    },
  );

  test('a truncated FLAC with the right advertised duration loses to the checked backup', () async {
    final short = media['A'] = flacFixture(
      samples: 11 * 44100,
      frameSizes: false,
    );
    final fields = ByteData.sublistView(short);
    fields.setUint64(18, (44100 << 44) | (1 << 41) | (15 << 36) | (12 * 44100));
    media['B'] = flacFixture();
    final stream = await play(OnlineQuality.lossless);
    stream.input.close();
    expect(stream.sourceId, ids['B']);
    expect(attempts, ['tx/A/flac', 'tx/A/320k', 'tx/A/128k', 'tx/B/flac']);
    expect(opens, ['A', 'B']);
    expect(bodies.every((body) => body.readers.single.closed), isTrue);
  });

  for (final code in [401, 403]) {
    test(
      'single-source media status $code permits an explicitly selected backup',
      () async {
        status['A'] = code;
        expect((await playOne(fallback: 'qq')).sourceId, 'qq');
        expect(attempts, ['tx/A/128k', 'kw/A/128k']);
        expect(opens, ['A']);
        expect(bodies.single.readers.single.closed, isTrue);
        expect(qq.calls, hasLength(1));
      },
    );
    test('download media status $code still stops before writing', () async {
      status['A'] = code;
      await expectLater(
        download(source: ids['A']!),
        throwsA(
          isA<OnlineException>().having(
            (e) => e.kind,
            'kind',
            OnlineErrorKind.operationRejected,
          ),
        ),
      );
      expect(saved.length, 0);
      expect(totals, isEmpty);
      expect(opens, ['A']);
      expect(qq.calls, isEmpty);
    });
  }
  for (final code in [429]) {
    test(
      'single-source media status $code retains its protective stop',
      () async {
        status['A'] = code;
        await expectLater(
          playOne(fallback: 'qq'),
          throwsA(isA<OnlineException>()),
        );
        expect(attempts, ['tx/A/128k']);
        expect(opens, ['A']);
        expect(qq.calls, isEmpty);
      },
    );
  }

  test('untrusted media is refused; only an explicitly selected legacy backup is eligible', () async {
    beforeMedia = (_) async =>
        throw const LxRequestException(LxRequestFailure.tls);
    await expectLater(playOne(), throwsA(isA<LxRequestException>()));
    expect(qq.calls, isEmpty);
    expect((await playOne(fallback: 'qq')).sourceId, 'qq');
    expect(qq.calls, hasLength(1));
    expect(opens, isNotEmpty);
    expect(opens, everyElement('A'));
  });

  test(
    'cancelled single-source media does not try another platform or backup',
    () async {
      final entered = Completer<void>();
      beforeMedia = (scope) async {
        entered.complete();
        await scope.until(Completer<void>().future);
      };
      final rejected = expectLater(
        playOne(fallback: 'qq'),
        throwsA(isA<PcmCancelled>()),
      );
      await entered.future;
      owner.cancel();
      await rejected;
      expect(attempts, ['tx/A/128k']);
      expect(opens, ['A']);
      expect(qq.calls, isEmpty);

      owner = PcmCancellation();
      beforeMedia = null;
      (await playOne() as ControlledOnlineStream).input.close();
      expect(attempts, ['tx/A/128k', 'tx/A/128k']);
      expect(opens, ['A', 'A']);
    },
  );

  test('wrong actual bitrate is discarded before downloading B in the original tier', () async {
    final high = media['B'] = _highMp3();
    order = [ids['A']!, ids['A']!, ids['B']!];
    expect(await download(quality: OnlineQuality.high), 'mp3');
    expect(attempts, ['tx/A/320k', 'tx/B/320k']);
    expect(totals, [high.length]);
    expect(saved.takeBytes(), high);
    expect(opens, ['A', 'B']);
    expect(bodies.every((t) => t.readers.single.closed), isTrue);
  });
  test(
    'all responses rejected: no bytes or progress, no lower tier or QQ',
    () async {
      media['A'] = Uint8List.fromList(utf8.encode('<html>not audio</html>'));
      media['B'] = flacFixture();
      await expectLater(
        download(quality: OnlineQuality.high),
        throwsA(isA<OnlineException>()),
      );
      expect(saved.length, 0);
      expect(totals, isEmpty);
      expect(attempts.every((s) => s.endsWith('/320k')), isTrue);
      expect(qq.calls, isEmpty);
    },
  );
  test('playback validates each lower tier before accepting it', () async {
    media['B'] = flacFixture();
    final stream = await play(OnlineQuality.hiRes);
    expect(stream.sourceId, ids['A']);
    expect(stream.requestedQuality, OnlineQuality.hiRes);
    expect(stream.effectiveQuality, OnlineQuality.standard);
    expect(attempts, ['tx/A/flac', 'tx/A/320k', 'tx/A/128k']);
    expect(opens, ['A', 'A', 'A']);
    stream.input.close();
    stream.owner.cancel();
  });
  test('playback selects a tier per platform without widening a pin', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    unavailable.addAll(['tx/A', 'tx/B']);
    catalog.rows[LxPlatform.kw] = [
      kwRow({
        'DURATION': '12',
        'N_MINFO': 'level:mp3,bitrate:128,format:mp3,size:4.2M',
      }),
    ];
    final stream = await play(OnlineQuality.hiRes);
    expect(stream.requestedQuality, OnlineQuality.hiRes);
    expect(stream.effectiveQuality, OnlineQuality.standard);
    expect(attempts, [
      'tx/A/flac',
      'tx/A/320k',
      'tx/A/128k',
      'tx/B/flac',
      'tx/B/320k',
      'tx/B/128k',
      'kw/B/128k',
    ]);
    expect(catalog.queries, [LxPlatform.kw]);
    expect(qq.calls, isEmpty);
    stream.input.close();
    stream.owner.cancel();
  });
  test('all original-platform scripts precede matching a different platform; pins stay exact', () async {
    unavailable.addAll(['tx/A', 'tx/B']);
    media['B'] = flacFixture();
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    expect(await download(quality: OnlineQuality.lossless), 'flac');
    expect(attempts, ['tx/A/flac', 'tx/B/flac', 'kw/B/flac']);
    expect(catalog.queries, [LxPlatform.kw]);
    expect(opens, ['B']);
  });
  test('unchecked, disabled and duplicate IDs do not produce extra attempts; empty never asks QQ', () async {
    expect(await manager.configure(ids['A']!, enable: false), isTrue);
    order = ['qq', 'gone', ids['A']!, ids['B']!, ids['B']!];
    expect(await download(), 'mp3');
    expect(opens, ['B']);
    order = [];
    await expectLater(play(), throwsA(isA<OnlineException>()));
    expect(attempts, ['tx/B/128k']);
    expect(qq.calls, isEmpty);
  });
  test(
    'missing original duration cannot validate a full song or initiate media',
    () async {
      duration = null;
      await expectLater(play(), throwsA(isA<OnlineException>()));
      expect(opens, isEmpty);
      expect(attempts, isEmpty);
    },
  );
  for (final code in [401, 403, 429]) {
    test(
      'HTTP $code stops rather than rotating credentials or scripts',
      () async {
        status['A'] = code;
        await expectLater(download(), throwsA(isA<OnlineException>()));
        expect(opens, ['A']);
        expect(totals, isEmpty);
      },
    );
  }
  test('every selected candidate must pass its own media handshake', () async {
    beforeMedia = (_) async =>
        throw const LxRequestException(LxRequestFailure.certificate);
    await expectLater(play(), throwsA(isA<LxRequestException>()));
    expect(opens, ['A', 'B', 'A', 'B']);
    expect(qq.calls, isEmpty);
  });
  for (final revoke in [false, true]) {
    test(
      'pending probe is stopped by ${revoke ? 'revocation' : 'cancellation'}',
      () async {
        final entered = Completer<void>();
        beforeMedia = (scope) async {
          entered.complete();
          await scope.until(Completer<void>().future);
        };
        final stopped = expectLater(
          download(),
          throwsA(
            revoke
                ? isA<OnlineException>().having(
                    (e) => e.kind,
                    'kind',
                    OnlineErrorKind.closed,
                  )
                : isA<PcmCancelled>(),
          ),
        );
        await entered.future;
        if (revoke) {
          await manager.configure(ids['A']!, enable: false);
        } else {
          owner.cancel();
        }
        await stopped;
        expect(opens, ['A']);
        expect(totals, isEmpty);
      },
    );
  }
  test(
    'partial body or destination failure never appends a second file',
    () async {
      truncate = true;
      await expectLater(download(), throwsA(isA<OnlineException>()));
      expect(saved.length, greaterThan(0));
      expect(opens, ['A']);
      truncate = false;
      opens.clear();
      await expectLater(
        download(
          write: (_) async =>
              throw const OnlineException(OnlineErrorKind.transport),
        ),
        throwsA(isA<OnlineException>()),
      );
      expect(opens, ['A']);
    },
  );
  for (final frames in [518, 1600]) {
    test(
      'wrong ADTS tier falls back before publishing $frames frames',
      () async {
        duration = (frames * 1024 * 1000 / 44100).round();
        media['A'] = aacFixture(frames: frames, payloadBytes: 365);
        media['B'] = aacFixture(frames: frames, payloadBytes: 920);
        expect(await download(quality: OnlineQuality.high), 'aac');
        expect(attempts, ['tx/A/320k', 'tx/B/320k']);
        expect(opens, ['A', 'B']);
        expect(totals, [media['B']!.length]);
        expect(saved.takeBytes(), media['B']);
      },
    );
  }

  test(
    'an ADTS candidate leaves the lossless download open for FLAC',
    () async {
      media['A'] = aacFixture();
      media['B'] = flacFixture();
      expect(await download(quality: OnlineQuality.lossless), 'flac');
      expect(attempts, ['tx/A/flac', 'tx/B/flac']);
      expect(opens, ['A', 'B']);
      expect(totals, [media['B']!.length]);
      expect(saved.takeBytes(), media['B']);
    },
  );

  for (final preview in [true, false]) {
    test(
      'manual LX download checks ${preview ? "duration" : "quality"} before writing',
      () async {
        if (preview) {
          media['A'] = Uint8List.sublistView(
            mp3Fixture(id3: false),
            0,
            417 * 100,
          );
        }
        await expectLater(
          download(
            source: ids['A']!,
            quality: preview ? OnlineQuality.standard : OnlineQuality.lossless,
          ),
          throwsA(
            isA<LxAudioCheckFailure>().having(
              (e) => e.issue,
              'issue',
              preview
                  ? LxAudioCheckIssue.wrongDuration
                  : LxAudioCheckIssue.wrongQuality,
            ),
          ),
        );
        expect(totals, isEmpty);
        expect(saved.length, 0);
        expect(opens, ['A']);
        expect(bodies.single.readers.single.closed, isTrue);
      },
    );
  }
  test(
    'manual LX download refuses missing duration before fetching media',
    () async {
      duration = null;
      detailDuration = null;
      await expectLater(
        download(source: ids['A']!),
        throwsA(isA<LxAudioCheckFailure>()),
      );
      expect(opens, isEmpty);
      expect(saved.length, 0);
    },
  );
  test('an ordered download with a bad last FLAC frame never appends or retries a backup after writing', () async {
    final bytes = media['A'] = flacFixture(withVerbatimFrames: true);
    bytes[bytes.length - 1] ^= 1;
    media['B'] = flacFixture();
    await expectLater(
      download(quality: OnlineQuality.lossless),
      throwsA(
        isA<LxAudioCheckFailure>().having(
          (e) => e.issue,
          'issue',
          LxAudioCheckIssue.incompleteFlac,
        ),
      ),
    );
    expect(totals, [bytes.length]);
    expect(opens, ['A']);
    expect(saved.length, bytes.length); // temporary destination only
  });
  test('manual single source does not inherit the ordered scripts', () async {
    unavailable.addAll(['tx/A', 'kw/A']);
    await expectLater(
      download(source: ids['A']!),
      throwsA(isA<OnlineException>()),
    );
    expect(attempts.every((s) => s.contains('/A/')), isTrue);
    expect(opens, isEmpty);
  });
}
