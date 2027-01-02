import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_platform_catalog.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/lx/lx_selection_failure.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_store.dart';

import '../support/lx_catalog_fixture.dart';
import '../support/lx_encoded_fixture.dart';
import 'playback_fakes.dart';

void main() {
  late Directory root;
  late MusicSourceRegistry registry;
  late LxSourceManager manager;
  late CatalogFixture catalog;
  late Map<String, String> ids, addresses;
  late Map<String, Uint8List> media;
  late List<String> requests, opens;
  late Set<String> misses, timeouts;
  late List<EncodedFixtureTransport> transports;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('motif-recovery-');
    registry = MusicSourceRegistry(qq: FakePlaybackSource('qq'));
    catalog = CatalogFixture()
      ..rows[LxPlatform.kw] = [
        kwRow({'DURATION': '12'}),
      ]
      ..rows[LxPlatform.kg] = [];
    ids = {};
    addresses = {};
    requests = [];
    opens = [];
    misses = {};
    timeouts = {};
    transports = [];
    media = {
      'full': mp3Fixture(timing: true),
      'high': mp3Fixture(timing: true, kbps: 320),
      'clip': mp3Fixture(timing: true, frames: 100),
    };
    manager = LxSourceManager(
      registry: registry,
      store: LxSourceStore(() async => root),
      catalog: LxPlatformCatalog(open: catalog.open),
      run: (_, {required info, event, required onRequest, required cancellation}) async {
        if (event == null) {
          return {
            'capabilities': {
              'sources': {
                for (final p in ['tx', 'kw', 'kg'])
                  p: {
                    'type': 'music',
                    'actions': ['musicUrl'],
                    'qualitys': ['128k', '320k', 'flac'],
                  },
              },
            },
          };
        }
        final key =
            '${event['source']}/${info['name']}/${(event['info'] as Map)['type']}';
        requests.add(key);
        if (timeouts.contains(key)) return {'error': 'timeout'};
        if (misses.contains(key)) return {'error': 'unavailable'};
        return {
          'url': 'https://audio.fixture.invalid/${addresses[key] ?? 'full'}',
        };
      },
      mediaOpen: (uri, _, scope) async {
        final name = uri.pathSegments.single;
        opens.add(name);
        if (name == 'private') {
          throw const LxRequestException(LxRequestFailure.privateAddress);
        }
        final transport = EncodedFixtureTransport(media[name]!);
        transports.add(transport);
        return transport.open(0, null, scope);
      },
    );
    for (final name in ['B', 'A']) {
      expect(
        await manager.import(utf8.encode('/*\n * @name $name\n */')),
        isTrue,
      );
      ids[name] = manager.sources.last.id;
    }
  });

  tearDown(() async {
    manager.dispose();
    registry.close();
    await manager.store.urls.flush();
    await root.delete(recursive: true);
  });

  Future<ControlledOnlineStream> play({
    String source = 'A',
    List<String> backups = const [],
    OnlineQuality quality = OnlineQuality.standard,
    bool retry = false,
    PlaybackRecovery? recovery,
  }) async => await registry.resolve(
    catalogTrack(duration: 12000),
    quality,
    preferredSourceId: ids[source]!,
    fallbackOrder: [for (final name in backups) ids[name]!],
    cancellation: PcmCancellation(),
    manualRetry: retry,
    recovery: recovery,
  ) as ControlledOnlineStream;

  Future<ControlledOnlineStream?> warm({List<String> backups = const []}) =>
      registry.preload(
        catalogTrack(duration: 12000),
        OnlineQuality.standard,
        preferredSourceId: ids['A']!,
        fallbackOrder: [for (final name in backups) ids[name]!],
        scriptOrder: const [],
        cancellation: PcmCancellation(),
        mayUseOnline: () async => true,
      );

  for (final preload in [false, true]) {
    test('a broken KW page leaves KG eligible (preload=$preload)', () async {
      catalog.rows.remove(LxPlatform.kw);
      catalog.rows[LxPlatform.kg] = [
        kgRow({'Duration': 12}),
      ];
      misses.addAll(['tx/A/128k', 'tx/B/128k']);
      final stream = preload
          ? (await warm(backups: ['B']))!
          : await play(backups: ['B']);
      expect(stream.sourceId, ids['A']);
      expect(requests, ['tx/A/128k', 'tx/B/128k', 'kg/A/128k']);
      expect(catalog.queries, [LxPlatform.kw, LxPlatform.kg]);
      expect(catalog.bodies.every((b) => b.closed), isTrue);
      stream.input.close();
    });
  }

  test(
    'a timed-out script leaves time for a different selected script',
    () async {
      timeouts.add('tx/A/320k');
      addresses['tx/B/320k'] = 'high';
      final stream = await play(quality: OnlineQuality.high, backups: ['B']);
      expect(stream.sourceId, ids['B']);
      expect(requests, ['tx/A/320k', 'tx/B/320k']);
      expect(opens, ['high']);
      stream.input.close();
    },
  );

  test('a decoder rejection refreshes once without replaying the exhausted script or old URL', () async {
    final selection = PlaybackRecovery();
    misses.add('tx/A/128k');
    final first = await play(backups: ['B'], recovery: selection);
    expect(first.sourceId, ids['B']);
    selection.reject(first);
    first.input.close();
    media['replacement'] = media['full']!;
    addresses['tx/B/128k'] = 'replacement';
    final next = await play(backups: ['B'], recovery: selection);
    expect(next.sourceId, ids['B']);
    expect(requests, ['tx/A/128k', 'tx/B/128k', 'tx/B/128k']);
    expect(opens, ['full', 'replacement']);
    expect(first.media!.matches(next.media!.contains), isFalse);
    next.input.close();
  });

  test(
    'a failed warm input cannot be reopened under another controlled identity',
    () async {
      final warmed = (await warm())!;
      final selection = PlaybackRecovery()..reject(warmed);
      warmed.input.close();
      media['other'] = media['full']!;
      addresses['tx/B/128k'] = 'other';
      final next = await play(backups: ['B'], recovery: selection);
      expect(next.sourceId, ids['B']);
      expect(requests, ['tx/A/128k', 'tx/A/128k', 'tx/B/128k']);
      expect(opens, ['full', 'other']);
      next.input.close();
    },
  );

  test('a refused media peer retires that script even after a clip', () async {
    addresses['tx/A/flac'] = 'clip';
    addresses['tx/A/320k'] = 'private';
    for (final tier in ['flac', '320k', '128k']) {
      misses.add('tx/B/$tier');
    }
    media['lossless'] = flacFixture();
    addresses['kw/B/flac'] = 'lossless';
    final stream = await play(quality: OnlineQuality.lossless, backups: ['B']);
    expect(stream.sourceId, ids['B']);
    expect(requests, [
      'tx/A/flac',
      'tx/A/320k',
      'tx/B/flac',
      'tx/B/320k',
      'tx/B/128k',
      'kw/B/flac',
    ]);
    expect(opens, ['clip', 'private', 'lossless']);
    stream.input.close();
  });

  test('a cached clip and failed refresh both reach the summary', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    (await play()).input.close();
    media['full'] = media['clip']!;
    timeouts.add('tx/A/128k');
    await expectLater(
      play(),
      throwsA(
        isA<LxPlaybackSelectionFailure>()
            .having((e) => e.timedOut, 'refresh timeout', isTrue)
            .having(
              (e) => e.audio?.issue,
              'cached clip',
              LxAudioCheckIssue.wrongDuration,
            ),
      ),
    );
    expect(requests, ['tx/A/128k', 'tx/A/128k']);
    expect(opens, ['full', 'full']);
  });

  for (final invalid in ['format', 'tier']) {
    test('a cached $invalid failure can refresh before descending', () async {
      addresses['tx/A/320k'] = 'high';
      (await play(quality: OnlineQuality.high)).input.close();
      media['replacement'] = media['high']!;
      addresses['tx/A/320k'] = 'replacement';
      media['high'] = invalid == 'format' ? Uint8List(128) : media['full']!;
      final stream = await play(quality: OnlineQuality.high);
      expect(stream.effectiveQuality, OnlineQuality.high);
      expect(requests, ['tx/A/320k', 'tx/A/320k']);
      expect(opens, ['high', 'high', 'replacement']);
      stream.input.close();
    });
  }

  test('preload reports mixed failures and leaves fresh foreground lookup eligible', () async {
    for (final id in ids.values) {
      expect(await manager.selectPlatform(id, LxPlatform.tx), isTrue);
    }
    addresses['tx/A/128k'] = 'clip';
    timeouts.add('tx/B/128k');
    await expectLater(
      warm(backups: ['B']),
      throwsA(
        isA<LxPlaybackSelectionFailure>()
            .having((e) => e.timedOut, 'timeout', isTrue)
            .having(
              (e) => e.audio?.issue,
              'clip',
              LxAudioCheckIssue.wrongDuration,
            ),
      ),
    );
    addresses['tx/A/128k'] = 'full';
    (await play()).input.close();
    expect(requests, ['tx/A/128k', 'tx/B/128k', 'tx/A/128k']);
    expect(opens, ['clip', 'full']);
  });

  test(
    'a rejected high-tier candidate can reach full standard audio',
    () async {
      addresses['tx/A/320k'] = 'clip';
      final stream = await play(quality: OnlineQuality.high, backups: ['B']);
      expect(stream.sourceId, ids['A']);
      expect(stream.requestedQuality, OnlineQuality.high);
      expect(stream.effectiveQuality, OnlineQuality.standard);
      expect(requests, ['tx/A/320k', 'tx/A/128k']);
      expect(opens, ['clip', 'full']);
      stream.input.close();
      expect(transports.every((t) => t.readers.every((r) => r.closed)), isTrue);
    },
  );

  test(
    'KW media rejection visits its lower tier using one catalog page',
    () async {
      for (final tier in ['flac', '320k', '128k']) {
        misses.add('tx/A/$tier');
      }
      addresses['kw/A/flac'] = 'clip';
      catalog.rows[LxPlatform.kw] = [
        kwRow({
          'DURATION': '12',
          'N_MINFO': 'level:ff,bitrate:2000,format:flac,size:24.2M;level:mp3,bitrate:320,format:mp3,size:4.2M',
        }),
      ];
      addresses['kw/A/320k'] = 'high';
      final stream = await play(quality: OnlineQuality.lossless);
      expect(stream.effectiveQuality, OnlineQuality.high);
      expect(requests, [
        'tx/A/flac',
        'tx/A/320k',
        'tx/A/128k',
        'kw/A/flac',
        'kw/A/320k',
      ]);
      expect(catalog.queries, [LxPlatform.kw]);
      expect(opens, ['clip', 'high']);
      stream.input.close();
    },
  );

  for (final (failure, retry) in [
    ('clip', false),
    ('clip', true),
    ('format', false),
    ('tier', false),
  ]) {
    test(
      'a peer rejecting a cached $failure leaves the other script eligible (retry=$retry)',
      () async {
        expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
        expect(await manager.selectPlatform(ids['B']!, LxPlatform.tx), isTrue);
        // Only B has a verified binding. A later discovers that the shared
        // URL has changed. B can issue a fresh address during this same run.
        (await play(source: 'B')).input.close();
        requests.clear();
        opens.clear();
        media['full'] = switch (failure) {
          'tier' => media['high']!,
          'format' => Uint8List(128),
          _ => media['clip']!,
        };
        addresses['tx/B/128k'] = 'recovered';
        media['recovered'] = mp3Fixture(timing: true);
        final stream = await play(backups: ['B'], retry: retry);
        expect(stream.sourceId, ids['B']);
        expect(requests, ['tx/A/128k', 'tx/B/128k']);
        expect(opens, ['full', 'recovered']);
        stream.input.close();
      },
    );
  }

  for (final legacy in [false, true]) {
    test(
      'single/legacy source exhaustion retains mixed evidence (legacy=$legacy)',
      () async {
        addresses['tx/A/128k'] = 'clip';
        catalog.rows[LxPlatform.kw] = [];
        final pending = registry.resolve(
          catalogTrack(duration: 12000),
          OnlineQuality.standard,
          preferredSourceId: ids['A']!,
          fallbackOrder: legacy ? null : const [],
        );
        await expectLater(
          pending,
          throwsA(
            isA<LxPlaybackSelectionFailure>()
                .having((e) => e.kind, 'kind', OnlineErrorKind.unavailable)
                .having(
                  (e) => e.audio?.measuredMs,
                  'measurement',
                  lessThan(3000),
                )
                .having((e) => e.toString(), 'message', contains('已选音源均未能播放')),
          ),
        );
        expect(requests, ['tx/A/128k']);
        expect(catalog.queries, [LxPlatform.kw, LxPlatform.kg]);
        expect(opens, ['clip']);
      },
    );
  }

  test('a preload discovering a peer-cooled binding leaves foreground resolution eligible', () async {
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    expect(await manager.selectPlatform(ids['B']!, LxPlatform.tx), isTrue);
    (await play(source: 'B')).input.close();
    requests.clear();
    opens.clear();
    media['full'] = media['clip']!;
    addresses['tx/B/128k'] = 'recovered';
    media['recovered'] = mp3Fixture(timing: true);
    await expectLater(
      registry.preload(
        catalogTrack(duration: 12000),
        OnlineQuality.standard,
        preferredSourceId: ids['A']!,
        fallbackOrder: [ids['B']!],
        scriptOrder: const [],
        cancellation: PcmCancellation(),
        mayUseOnline: () async => true,
      ),
      throwsA(isA<OnlineException>()),
    );
    expect(opens, ['full']);
    final stream = await play(source: 'B');
    expect(requests, ['tx/A/128k', 'tx/B/128k']);
    expect(opens, ['full', 'recovered']);
    stream.input.close();
  });

  test('download never descends after high-tier duration rejection', () async {
    addresses['tx/A/320k'] = 'clip';
    expect(await manager.selectPlatform(ids['A']!, LxPlatform.tx), isTrue);
    var writes = 0;
    await expectLater(
      registry.download(
        ids['A']!,
        catalogTrack(duration: 12000),
        OnlineQuality.high,
        cancellation: PcmCancellation(),
        write: (_) async {
          writes++;
        },
        onTotal: (_) {},
      ),
      throwsA(isA<OnlineException>()),
    );
    expect(writes, 0);
    expect(requests, ['tx/A/320k']);
    expect(opens, ['clip']);
  });
}
