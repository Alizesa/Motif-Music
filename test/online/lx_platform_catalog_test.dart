import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_platform_catalog.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/online/qq/qq_response_parser.dart';

import '../support/lx_catalog_fixture.dart';

void main() {
  late CatalogFixture wire;
  late LxPlatformCatalog catalog;
  late DateTime now;
  setUp(() {
    wire = CatalogFixture();
    now = DateTime.utc(2026);
    catalog = LxPlatformCatalog(open: wire.open, now: () => now);
  });
  Future<Map<String, Object?>?> match(
    LxPlatform p, [
    OnlineQuality q = OnlineQuality.lossless,
  ]) async =>
      (await catalog.match(p, catalogTrack(), q, PcmCancellation())).music;

  for (final platform in [LxPlatform.kw, LxPlatform.kg]) {
    for (final subtitle in ['', 'Live']) {
      test(
        'translated QQ titles match original ${platform.name} songs with subtitle=$subtitle',
        () async {
          final title = subtitle.isEmpty ? '曲目' : '曲目 (Live)';
          wire.rows[platform] = [
            if (platform == LxPlatform.kw) kwRow({'SONGNAME': title}),
            if (platform == LxPlatform.kg)
              kgRow({'Suffix': subtitle.isEmpty ? '' : '(Live)'}),
          ];
          final track = parseQqTrack({
            'mid': 'song1',
            'name': '曲目',
            'title': '译名',
            'subtitle': subtitle,
            'singer': [
              {'name': '甲'},
              {'name': '乙'},
            ],
            'album': {'name': '专辑'},
            'interval': 180,
          });
          final result = await catalog.match(
            platform,
            track,
            OnlineQuality.lossless,
            PcmCancellation(),
          );
          expect(result.reason, LxMatchReason.matched);
          final key = platform == LxPlatform.kw ? 'all' : 'keyword';
          expect(wire.requests.single.queryParameters[key], '$title 甲、乙');
          expect(track.title, subtitle.isEmpty ? '译名' : '译名 (Live)');
        },
      );
    }
  }

  test('KW builds the anonymous first page and sends native RID, specs and sanitized LX fields', () async {
    wire.rows[LxPlatform.kw] = [
      kwRow({'secret': 'not part of musicInfo', 'url': 'ignored'}),
    ];
    final info = (await match(LxPlatform.kw))!;
    final params = wire.requests.single.queryParameters;
    expect(params['all'], '曲目 甲、乙');
    expect(params['rn'], '8');
    expect(params['pn'], '0');
    expect(info['source'], 'kw');
    expect(info['songmid'], '731');
    expect(info['albumId'], '76');
    expect(info['interval'], '03:01');
    expect(info['singer'], '乙、甲');
    expect(info['types'], [
      {'type': '128k', 'size': '4.2M'},
      {'type': 'flac', 'size': '24.2M'},
    ]);
    expect(info['_types'], {
      '128k': {'size': '4.2M'},
      'flac': {'size': '24.2M'},
    });
    for (final field in ['secret', 'url', 'strMediaMid', 'songId', 'hash']) {
      expect(info.containsKey(field), isFalse);
    }
    expect(wire.bodies.single.closed, isTrue);
  });
  test('KG checks the grouped child itself and keeps base and tier hashes distinct', () async {
    wire.rows[LxPlatform.kg] = [
      kgRow({
        'Suffix': '(Live)',
        'Grp': [kgRow(), kgRow()],
      }),
    ];
    final info = (await match(LxPlatform.kg))!;
    expect(wire.requests.single.queryParameters['keyword'], '曲目 甲、乙');
    expect(wire.requests.single.queryParameters['page'], '1');
    expect(info['songmid'], 912);
    expect(info['hash'], baseHash);
    expect(info['_types'], {
      '128k': {'size': '64.00K', 'hash': baseHash},
      'flac': {'size': '10.00M', 'hash': losslessHash},
    });
    expect(info['interval'], '03:00');
  });
  test('fallback caches the selected tier separately from strict and restricted matches', () async {
    Future<LxPlatformMatch> lookup({
      bool fallback = true,
      Set<OnlineQuality>? supported,
    }) => catalog.match(
      LxPlatform.kg,
      catalogTrack(),
      OnlineQuality.hiRes,
      PcmCancellation(),
      allowQualityFallback: fallback,
      supportedQualities: supported,
    );
    final first = await lookup();
    expect(first.quality, OnlineQuality.lossless);
    expect(first.music, isNotNull);
    final strict = await lookup(fallback: false);
    expect(strict.reason, LxMatchReason.missingQuality);
    expect(strict.quality, isNull);
    final restricted = await lookup(
      supported: {OnlineQuality.high, OnlineQuality.standard},
    );
    expect(restricted.quality, OnlineQuality.standard);
    final cached = await lookup();
    expect(cached.cached, isTrue);
    expect(cached.quality, OnlineQuality.lossless);
    expect(wire.queries, hasLength(3));
  });
  test('one selection reuses a page across different script tiers', () async {
    final order = LxCatalogSelection();
    Future<LxPlatformMatch> lookup(OnlineQuality tier) => catalog.match(
      LxPlatform.kg,
      catalogTrack(),
      OnlineQuality.hiRes,
      PcmCancellation(),
      allowQualityFallback: true,
      supportedQualities: {tier},
      selection: order,
    );
    final high = await lookup(OnlineQuality.high);
    expect(high.music, isNull);
    final lossless = await lookup(OnlineQuality.lossless);
    expect(lossless.quality, OnlineQuality.lossless);
    expect(lossless.cached, isTrue);
    expect(wire.queries, [LxPlatform.kg]);
  });

  test(
    'a failed page is not fetched by every script or kept across selections',
    () async {
      final order = LxCatalogSelection();
      Future<LxPlatformMatch> lookup(LxCatalogSelection scope) => catalog.match(
        LxPlatform.kw,
        catalogTrack(),
        OnlineQuality.lossless,
        PcmCancellation(),
        selection: scope,
      );
      wire.status = 503;
      await expectLater(lookup(order), throwsA(isA<OnlineException>()));
      wire.status = 200;
      await expectLater(lookup(order), throwsA(isA<OnlineException>()));
      expect((await lookup(LxCatalogSelection())).music, isNotNull);
      expect(wire.queries, [LxPlatform.kw, LxPlatform.kw]);
    },
  );

  testWidgets('a timed out detail has one five-second budget per traversal', (
    tester,
  ) async {
    final order = LxCatalogSelection();
    var calls = 0;
    Future<QqTrack> load() {
      calls++;
      return Completer<QqTrack>().future;
    }

    final first = expectLater(
      order.detail(catalogTrack(), load),
      throwsA(isA<TimeoutException>()),
    );
    await tester.pump(const Duration(seconds: 5));
    await first;
    await expectLater(
      order.detail(catalogTrack(), load),
      throwsA(isA<TimeoutException>()),
    );
    expect(calls, 1);
  });

  test('zero-size entry is not an available quality', () async {
    wire.rows[LxPlatform.kw] = [
      kwRow({'N_MINFO': 'level:ff,bitrate:2000,format:flac,size:0.0M'}),
    ];
    final result = await catalog.match(
      LxPlatform.kw,
      catalogTrack(),
      OnlineQuality.lossless,
      PcmCancellation(),
    );
    expect(result.reason, LxMatchReason.missingQuality);
    expect(result.music, isNull);
  });
  for (final (reason, rows) in [
    (
      'different title version',
      [
        kwRow({'SONGNAME': '曲目 (伴奏)'}),
      ],
    ),
    (
      'missing artist',
      [
        kwRow({'ARTIST': '甲'}),
      ],
    ),
    (
      'other album',
      [
        kwRow({'ALBUM': '其它专辑'}),
      ],
    ),
    (
      'missing duration',
      [
        kwRow({'DURATION': '0'}),
      ],
    ),
    (
      'six second difference',
      [
        kwRow({'DURATION': '186'}),
      ],
    ),
    (
      'ambiguous platform identities',
      [
        kwRow(),
        kwRow({'MUSICRID': 'MUSIC_732'}),
      ],
    ),
    (
      'requested tier missing',
      [
        kwRow({'N_MINFO': 'level:mp3,bitrate:128,format:mp3,size:4.2M'}),
      ],
    ),
  ]) {
    test('KW rejects $reason', () async {
      wire.rows[LxPlatform.kw] = rows;
      expect(await match(LxPlatform.kw), isNull);
    });
  }
  test('KG does not substitute a base hash for a missing tier hash', () async {
    wire.rows[LxPlatform.kg] = [
      kgRow({'SQFileHash': ''}),
    ];
    expect(await match(LxPlatform.kg), isNull);
  });
  test(
    'only a unique best album is selected, inclusive five-second boundary',
    () async {
      wire.rows[LxPlatform.kw] = [
        kwRow({'ALBUM': '', 'MUSICRID': '732'}),
        kwRow({'DURATION': 175}),
      ];
      expect((await match(LxPlatform.kw))?['songmid'], '731');
    },
  );
  test('insufficient original metadata sends no queries', () async {
    for (final track in [
      catalogTrack(duration: null),
      catalogTrack(artists: []),
      catalogTrack(title: ''),
    ]) {
      expect(
        (await catalog.match(
          LxPlatform.kw,
          track,
          OnlineQuality.standard,
          PcmCancellation(),
        )).reason,
        LxMatchReason.insufficientMetadata,
      );
    }
    expect(wire.queries, isEmpty);
  });
  test(
    'misses expire, successful matches cache metadata only and are tier scoped',
    () async {
      wire.rows[LxPlatform.kw] = [];
      expect(await match(LxPlatform.kw), isNull);
      wire.rows[LxPlatform.kw] = [kwRow()];
      expect(await match(LxPlatform.kw), isNull);
      now = now.add(const Duration(seconds: 31));
      expect(await match(LxPlatform.kw), isNotNull);
      wire.rows[LxPlatform.kw] = [];
      expect(await match(LxPlatform.kw), isNotNull);
      expect(await match(LxPlatform.kw, OnlineQuality.standard), isNull);
      expect(wire.queries.length, 3);
    },
  );
  test(
    'explicit retry refreshes a miss but reuses a successful match',
    () async {
      Future<LxPlatformMatch> retry() => catalog.match(
        LxPlatform.kw,
        catalogTrack(),
        OnlineQuality.lossless,
        PcmCancellation(),
        refreshMiss: true,
      );
      wire.rows[LxPlatform.kw] = [];
      expect(await match(LxPlatform.kw), isNull);
      wire.rows[LxPlatform.kw] = [kwRow()];
      expect((await retry()).reason, LxMatchReason.matched);
      expect((await retry()).cached, isTrue);
      expect(wire.requests, hasLength(2));
    },
  );
  test('rate limit is terminal and a repeated lookup does not go to the network during cooldown', () async {
    wire.status = 429;
    final limited = isA<OnlineException>().having(
      (e) => e.kind,
      'kind',
      OnlineErrorKind.rateLimited,
    );
    for (var i = 0; i < 2; i++) {
      await expectLater(match(LxPlatform.kw), throwsA(limited));
    }
    await expectLater(
      catalog.match(
        LxPlatform.kw,
        catalogTrack(),
        OnlineQuality.lossless,
        PcmCancellation(),
        refreshMiss: true,
      ),
      throwsA(limited),
    );
    expect(wire.requests.length, 1);
    now = now.add(const Duration(seconds: 31));
    wire.status = 200;
    expect(await match(LxPlatform.kw), isNotNull);
  });
  test('playback skips a limited catalog while retaining its cooldown across retries', () async {
    Future<LxPlatformMatch> lookup(
      LxPlatform platform, {
      bool refresh = false,
    }) => catalog.match(
      platform,
      catalogTrack(),
      OnlineQuality.lossless,
      PcmCancellation(),
      playback: true,
      refreshMiss: refresh,
    );
    final limited = isA<LxPlatformCatalogFailure>()
        .having((e) => e.platform, 'platform', LxPlatform.kw)
        .having((e) => e.kind, 'kind', OnlineErrorKind.rateLimited)
        .having(canTryNextSource, 'can advance', isTrue);
    wire.status = 429;
    await expectLater(lookup(LxPlatform.kw), throwsA(limited));
    wire.status = 200;
    expect((await lookup(LxPlatform.kg)).music, isNotNull);
    await expectLater(lookup(LxPlatform.kw, refresh: true), throwsA(limited));
    expect(wire.queries, [LxPlatform.kw, LxPlatform.kg]);
    now = now.add(const Duration(seconds: 31));
    expect((await lookup(LxPlatform.kw)).music, isNotNull);
    expect(wire.queries, [LxPlatform.kw, LxPlatform.kg, LxPlatform.kw]);
  });
  test(
    'playback shares a refused catalog page without disabling another platform',
    () async {
      final selection = LxCatalogSelection();
      Future<LxPlatformMatch> lookup(LxPlatform platform) => catalog.match(
        platform,
        catalogTrack(),
        OnlineQuality.lossless,
        PcmCancellation(),
        playback: true,
        selection: selection,
      );
      final refused = isA<LxPlatformCatalogFailure>()
          .having((e) => e.platform, 'platform', LxPlatform.kw)
          .having((e) => e.kind, 'kind', OnlineErrorKind.rejected);
      wire.status = 403;
      await expectLater(lookup(LxPlatform.kw), throwsA(refused));
      wire.status = 200;
      await expectLater(lookup(LxPlatform.kw), throwsA(refused));
      expect((await lookup(LxPlatform.kg)).music, isNotNull);
      expect(wire.queries, [LxPlatform.kw, LxPlatform.kg]);
      expect(
        canTryNextSource(const OnlineException(OnlineErrorKind.rejected)),
        isFalse,
      );
      expect(
        canTryNextSource(const OnlineException(OnlineErrorKind.rateLimited)),
        isFalse,
      );
    },
  );
  test('malformed search results only retire the playback platform', () async {
    wire.rows.remove(LxPlatform.kw);
    final selection = LxCatalogSelection();
    Future<LxPlatformMatch> lookup({required bool playback}) => catalog.match(
      LxPlatform.kw,
      catalogTrack(),
      OnlineQuality.high,
      PcmCancellation(),
      playback: playback,
      selection: selection,
    );
    await expectLater(
      lookup(playback: true),
      throwsA(
        isA<LxPlatformCatalogFailure>()
            .having((e) => e.kind, 'failure', OnlineErrorKind.malformedResponse)
            .having(canTryNextSource, 'can advance', isTrue),
      ),
    );
    await expectLater(
      lookup(playback: false),
      throwsA(
        isA<OnlineException>()
            .having((e) => e.kind, 'failure', OnlineErrorKind.malformedResponse)
            .having(canTryNextSource, 'can advance', isFalse),
      ),
    );
    expect(wire.queries, [LxPlatform.kw]);
    expect(wire.bodies.single.closed, isTrue);
  });
  test(
    'oversized reply and group truncation fail closed and close the body',
    () async {
      wire.headers = {
        'content-length': ['262145'],
      };
      await expectLater(match(LxPlatform.kg), throwsA(isA<OnlineException>()));
      wire.headers = {};
      wire.rows[LxPlatform.kg] = [
        kgRow({'Grp': List.filled(65, kgRow())}),
      ];
      await expectLater(match(LxPlatform.kg), throwsA(isA<OnlineException>()));
      expect(wire.bodies.every((b) => b.closed), isTrue);
    },
  );
}
