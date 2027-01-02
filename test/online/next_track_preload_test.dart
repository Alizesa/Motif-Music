import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/next_track_preloader.dart';
import 'package:motif/online/application/preload_disk_cache.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/download_source.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_backend_selection.dart';
import 'package:motif/online/lx/lx_ordered_source.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../support/library_fixtures.dart';
import '../support/lx_encoded_fixture.dart';
import 'playback_fakes.dart';

void main() {
  late _WarmEngine engine;
  late PreloadDiskCache cache;
  Directory? cacheDir;
  Future<void> Function(RandomAccessFile, Uint8List)? writeChunk;
  late OnlinePlaybackSettingsController settings;
  late MusicSourceRegistry registry;
  late OnlinePlaybackController playback;
  late FakePlaybackSource qq;
  late _WarmSource source, backup;
  late bool localFound;
  late int localChecks, confirmations;
  final tracks = List.generate(3, (i) => playbackTrack(i + 1));

  setUp(() async {
    engine = _WarmEngine();
    cacheDir = null;
    writeChunk = null;
    cache = PreloadDiskCache(
      () async => cacheDir ??= await Directory.systemTemp.createTemp(
        'motif-pause-cache-',
      ),
      writeChunk: (file, bytes) async {
        if (writeChunk case final write?) {
          await write(file, bytes);
        } else {
          await file.writeFrom(bytes);
        }
      },
    );
    qq = FakePlaybackSource('qq');
    source = _WarmSource('lx-A');
    backup = _WarmSource('lx-B');
    registry = MusicSourceRegistry(qq: qq);
    for (final item in [source, backup]) {
      registry.registerManaged(
        MusicSourceRegistration(name: item.sourceId, resolver: item),
      );
    }
    final store = MemoryPlaybackPreferencesStore()
      ..value = const OnlinePlaybackPreferences(
        // These lease tests use a prefix-only input. Disk cases use real bytes.
        preloadCacheMiB: 0,
        preferredSourceId: 'lx-A',
        fallbackOrder: ['lx-B'],
      );
    settings = OnlinePlaybackSettingsController(store);
    await settings.initialize();
    localFound = false;
    localChecks = 0;
    confirmations = 0;
    playback = OnlinePlaybackController(
      engine: engine,
      preloadCache: cache,
      resolver: TrackPlaybackResolver(
        sources: registry,
        matchLocal: (track, _) async {
          localChecks++;
          if (track == tracks[1] && localFound) {
            final file = playbackFile(11);
            return LocalPlaybackResolution(
              status: LocalPlaybackStatus.selected,
              reason: LocalPlaybackReason.uniqueVersion,
              candidates: [file],
              selected: file,
            );
          }
          return LocalPlaybackResolution(
            status: LocalPlaybackStatus.noMatch,
            reason: LocalPlaybackReason.noCandidates,
            candidates: [],
          );
        },
        prepareLocal: (file) async => file,
      ),
      settings: settings,
      confirmLocal: (_, _) async {
        confirmations++;
        return null;
      },
    );
  });

  tearDown(() async {
    playback.dispose();
    registry.close();
    settings.dispose();
    await engine.dispose();
    await cache.close();
    if (cacheDir case final dir?) {
      await deleteTestDirectory(dir);
    }
  });

  Future<void> start() async {
    expect(await playback.playQueue(tracks), isTrue);
    await _flush();
  }

  Future<void> progress({
    int first = 0,
    int last = 6,
    int buffered = 180,
  }) async {
    for (var s = first; s <= last; s++) {
      engine.tick(s, buffered: buffered);
    }
    await _flush();
  }

  test('manual next early in a long song adopts the checked input without reopening the source', () async {
    await start();
    expect(settings.value.preloadNext, isTrue);
    await progress(last: 2);
    expect(source.warmed, isEmpty);
    await progress(first: 3, last: 5, buffered: 12); // <10 s ahead.
    expect(source.warmed, isEmpty);
    engine.tick(6, buffered: 16); // Exactly 10 s ahead, nowhere near EOF.
    await _flush();
    expect(source.warmed, [tracks[1]]);
    expect(source.warmPlatforms, [LxPlatform.tx]);
    expect(playback.currentTrack, tracks[0]);
    expect(engine.openCount, 1);
    final ready = source.lastWarm!;
    expect(await playback.next(), isTrue);
    expect(playback.currentTrack, tracks[1]);
    expect(engine.controlled, same(ready.input));
    expect(ready.owner.cancelled, isFalse);
    expect(engine.openCount, 2);
    expect(source.played, [tracks[0]]);
    expect(backup.warmed, isEmpty);
    expect(qq.calls, isEmpty);
  });

  test('a failed preload handoff releases its owner and opens only the selected backup', () async {
    await start();
    await progress();
    final ready = source.lastWarm!;
    final gate = Completer<void>();
    engine.openWait = gate.future;
    final next = playback.next();
    await _flush();
    expect(engine.controlled, same(ready.input));
    engine.reportError('decoder rejected the warm input');
    await _flush();
    gate.complete();
    expect(await next, isTrue);
    expect(ready.owner.cancelled, isTrue);
    expect(source.played, [tracks.first]);
    expect(backup.played, [tracks[1]]);
    expect(engine.controlled, same(backup.lastForeground!.input));
    expect(playback.currentTrack, tracks[1]);
    expect(qq.calls, isEmpty);
    expect(localChecks, 3);
  });

  test('manual skip before stable playback uses foreground immediately, then starts fresh', () async {
    await start();
    await progress(last: 2);
    expect(await playback.next(), isTrue);
    expect(source.warmed, isEmpty);
    expect(source.played, tracks.take(2));
    await progress(last: 2);
    expect(source.warmed, isEmpty);
    await progress(first: 3, last: 3);
    expect(source.warmed, [tracks[2]]);
  });

  test('unknown duration requires ten seconds ahead, not an implicit buffered-to-end', () async {
    engine.mediaDuration = Duration.zero;
    await start();
    await progress(last: 3, buffered: 8);
    expect(source.warmed, isEmpty);
    await progress(first: 4, last: 6, buffered: 16);
    expect(source.warmed, [tracks[1]]);
  });

  test('short track within half a second of fully buffered is eligible with less than ten seconds ahead', () async {
    engine.mediaDuration = const Duration(milliseconds: 9500);
    await start();
    await progress(last: 3, buffered: 8);
    expect(source.warmed, isEmpty);
    await progress(first: 4, last: 6, buffered: 9);
    expect(source.warmed, [tracks[1]]);
  });

  test(
    'natural EOF still adopts the same input prepared near the beginning',
    () async {
      await start();
      await progress(last: 3);
      expect(source.warmed, [tracks[1]]);
      await progress(first: 4, last: 179);
      expect(engine.openCount, 1);
      engine.completeTrack();
      await _flush();
      expect(playback.currentTrack, tracks[1]);
      expect(engine.controlled, same(source.lastWarm!.input));
      expect(source.warmed, [tracks[1]]);
      expect(source.played, [tracks[0]]);
    },
  );

  testWidgets(
    'eligible progress for three minutes retains one lease; repeated checks never fetch again',
    (tester) async {
      final stream = source.create(OnlineQuality.standard);
      var prepares = 0;
      final preload = NextTrackPreloader(
        prepare: (_, _, _, _) async {
          prepares++;
          return stream;
        },
      );
      for (var second = 0; second < 180; second += 3) {
        preload.onEligibleProgress(tracks[1], settings.value);
        await tester.pump(const Duration(seconds: 3));
      }
      expect(prepares, 1);
      expect(
        await preload.take(tracks[1], settings.value, PcmCancellation()),
        same(stream),
      );
      stream.input.close();
      preload.reset();
    },
  );

  test('changing modes cancels the old preload; shuffle EOF opens the exact warmed identity', () async {
    await start();
    await progress();
    final old = source.lastWarm!;
    await playback.cycleMode();
    expect(old.owner.cancelled, isTrue);
    await progress();
    expect(source.warmed, hasLength(1));
    await playback.cycleMode();
    await progress();
    expect(source.warmed, hasLength(2));
    final planned = source.warmed.last;
    expect(planned, isNot(playback.currentTrack));
    final ready = source.lastWarm!;
    engine.completeTrack();
    await _flush();
    expect(playback.currentTrack, planned);
    expect(engine.controlled, same(ready.input));
  });
  test('an explicit off never runs speculation', () async {
    expect(
      await settings.save(settings.value.copyWith(preloadNext: false)),
      isTrue,
    );
    await start();
    await progress();
    expect(source.warmed, isEmpty);
    expect(await playback.next(), isTrue);
    expect(source.played, tracks.take(2));
  });

  EncodedFixtureTransport warmCheckedMp3() {
    final wire = EncodedFixtureTransport(mp3Fixture(id3: false, timing: true))
      ..ranges = false;
    source.warm = (track, quality, work) async => ControlledOnlineStream(
      uri: Uri.parse('motif-controlled:test/next'),
      sourceId: source.sourceId,
      requestedQuality: quality,
      owner: PcmCancellation(),
      input: await openLxAudio(
        wire,
        work,
        check: const LxAudioCheck(12000),
        preload: LxPreloadBudget(),
      ),
    );
    return wire;
  }

  test('default disk budget warms a real checked MP3 at song start and manual next reuses it', () async {
    await settings.save(
      const OnlinePlaybackPreferences(preferredSourceId: 'lx-A'),
    );
    final wire = warmCheckedMp3();
    final filled = Completer<void>();
    cache.addListener(() {
      if (!filled.isCompleted && cache.bytes == wire.bytes.length) {
        filled.complete();
      }
    });
    await start();
    await progress(last: 3, buffered: 13);
    await filled.future.timeout(const Duration(seconds: 4));
    expect(playback.currentTrack, tracks.first);
    expect(await playback.next(), isTrue);
    final input = engine.controlled! as CachedPreloadInput;
    expect(input.complete, isTrue);
    final reader = await input.openAt(input.size - 8, PcmCancellation());
    expect(await reader.read(8), wire.bytes.sublist(input.size - 8));
    reader.close();
    expect(source.played, [tracks.first]);
    expect(wire.opens, hasLength(1));
  });

  for (final eof in [false, true]) {
    test(
      'ready disk fill after native not-playing ${eof ? "hands off at EOF" : "retires on a sustained pause"}',
      () async {
        await settings.save(settings.value.copyWith(preloadCacheMiB: 16));
        final entered = Completer<void>();
        final resume = Completer<void>();
        var writes = 0;
        writeChunk = (file, bytes) async {
          if (++writes == 1) {
            entered.complete();
            await resume.future;
          }
          await file.writeFrom(bytes);
        };
        final wire = warmCheckedMp3();
        await start();
        await progress();
        try {
          await entered.future.timeout(const Duration(seconds: 3));
          if (eof) {
            engine.completeTrack();
          } else {
            await engine.pause();
          }
          await Future<void>.delayed(const Duration(milliseconds: 320));
          if (eof) {
            expect(playback.currentTrack, tracks[1]);
            expect(engine.controlled, isA<CachedPreloadInput>());
            expect(source.lastWarm!.owner.cancelled, isFalse);
          } else {
            expect(playback.isPlaying, isFalse);
            expect(source.lastWarm!.owner.cancelled, isTrue);
            expect(wire.readers.single.closed, isTrue);
          }
        } finally {
          resume.complete();
        }
        await cache.clearUnused();
        expect(writes, 1);
        if (!eof) expect(cache.bytes, 0);
      },
    );
  }
  test('position memory changes preserve a failed preload attempt', () async {
    source.warm = backup.warm = (_, _, _) async =>
        throw const OnlineException(OnlineErrorKind.unavailable);
    await start();
    await progress();
    final attempts = (source.warmed.length, backup.warmed.length);
    expect(attempts.$1, isPositive);
    await settings.save(settings.value.copyWith(rememberPosition: false));
    await progress(first: 7, last: 15);
    expect((source.warmed.length, backup.warmed.length), attempts);
    await playback.togglePlay();
    await _flush();
    await playback.togglePlay();
    await _flush();
    await progress(first: 16, last: 21);
    await playback.seek(const Duration(seconds: 40));
    await progress(first: 40, last: 50);
    expect((source.warmed.length, backup.warmed.length), attempts);
  });

  testWidgets(
    'live position without UI events can start one preload and renew its lease',
    (tester) async {
      // Create engine subscriptions and the serialization queue on the fake clock.
      final silent = _WarmEngine();
      final controller = OnlinePlaybackController(
        engine: silent,
        resolver: playback.resolver,
        settings: settings,
        confirmLocal: (_, _) async => null,
      );
      try {
        expect(await controller.playQueue(tracks), isTrue);
        await tester.pump();
        await tester.pump(const Duration(seconds: 3));
        expect(source.warmed, isEmpty);
        for (var i = 3; i <= 30; i += 3) {
          silent.livePosition = Duration(seconds: i);
          await tester.pump(const Duration(seconds: 3));
          expect(source.warmed, [tracks[1]]);
        }
        expect(await controller.next(), isTrue);
        expect(silent.controlled, same(source.lastWarm!.input));
        expect(source.played, [tracks[0]]);
      } finally {
        controller.dispose();
        await silent.dispose();
      }
    },
  );

  testWidgets(
    'a stalled native snapshot recovers without a UI or buffering event',
    (tester) async {
      final silent = _WarmEngine();
      final controller = OnlinePlaybackController(
        engine: silent,
        resolver: playback.resolver,
        settings: settings,
        confirmLocal: (_, _) async => null,
      );
      try {
        expect(await controller.playQueue(tracks), isTrue);
        await tester.pump();
        silent._waiting = true;
        await tester.pump(const Duration(seconds: 6));
        expect(source.warmed, isEmpty);
        silent._waiting = false;
        await tester.pump(const Duration(seconds: 3));
        expect(source.warmed, isEmpty);
        silent.livePosition = const Duration(seconds: 3);
        await tester.pump(const Duration(seconds: 3));
        expect(source.warmed, [tracks[1]]);
      } finally {
        controller.dispose();
        await silent.dispose();
      }
    },
  );

  test(
    'three-second progress events and low buffer keep the playback gate',
    () async {
      await start();
      engine.tick(0);
      engine.tick(3, buffered: 12);
      await _flush();
      expect(source.warmed, isEmpty);
      engine.tick(6, buffered: 16);
      await _flush();
      expect(source.warmed, [tracks[1]]);
    },
  );

  test('failed primary warms the selected backup once, not on every progress event', () async {
    source.warm = (_, _, _) async =>
        throw const OnlineException(OnlineErrorKind.unavailable);
    await start();
    await progress();
    await progress(first: 7, last: 12);
    expect(source.warmed, [tracks[1]]);
    expect(backup.warmed, [tracks[1]]);
    expect(playback.error, isNull);
    expect(await playback.next(), isTrue);
    expect(engine.controlled, same(backup.lastWarm!.input));
    expect(source.played, [tracks[0]]);
    expect(backup.played, isEmpty);
  });

  for (final natural in [false, true]) {
    test(
      '${natural ? 'natural EOF' : 'manual next'} adopts an in-flight matching attempt',
      () async {
        final gate = Completer<ControlledOnlineStream>();
        source.warm = (_, _, _) => gate.future;
        await start();
        await progress();
        expect(source.warmed, [tracks[1]]);
        Future<bool>? moving;
        if (natural) {
          engine.completeTrack();
        } else {
          moving = playback.next();
        }
        await _flush();
        expect(playback.isLoading, isTrue);
        expect(source.warmScope!.cancelled, isFalse);
        expect(source.played, [tracks[0]]);
        final ready = source.create(OnlineQuality.standard);
        gate.complete(ready);
        if (moving != null) expect(await moving, isTrue);
        await _flush();
        expect(playback.currentTrack, tracks[1]);
        expect(engine.controlled, same(ready.input));
        expect(source.played, [tracks[0]]);
        expect(ready.owner.cancelled, isFalse);
      },
    );
  }

  test(
    'manual next adopts an in-flight matching attempt without resolving again',
    () async {
      final gate = Completer<ControlledOnlineStream>();
      source.warm = (_, _, _) => gate.future;
      await start();
      await progress();
      expect(source.warmed, [tracks[1]]);
      final moving = playback.next();
      await Future<void>.delayed(const Duration(milliseconds: 650));
      expect(source.warmScope!.cancelled, isFalse);
      expect(source.played, [tracks[0]]);
      final ready = source.create(OnlineQuality.standard);
      gate.complete(ready);
      expect(await moving.timeout(const Duration(seconds: 2)), isTrue);
      await _flush();
      expect(playback.currentTrack, tracks[1]);
      expect(engine.controlled, same(ready.input));
      expect(source.played, [tracks[0]]);
      expect(ready.owner.cancelled, isFalse);
    },
  );

  test(
    'replacing a selection during handoff cancels its pending speculative work',
    () async {
      final gate = Completer<ControlledOnlineStream>();
      source.warm = (_, _, _) => gate.future;
      await start();
      await progress();
      final stale = playback.next();
      await _flush();
      expect(await playback.select(2), isTrue);
      expect(await stale, isFalse);
      final late = source.create(OnlineQuality.standard);
      gate.complete(late);
      await _flush();
      expect(late.owner.cancelled, isTrue);
      expect((late.input as _WarmInput).closed, isTrue);
      expect(playback.currentTrack, tracks[2]);
      expect(source.played, [tracks[0], tracks[2]]);
    },
  );

  test(
    'rebuffering cancels in-flight warm work even with no more position events',
    () async {
      final gate = Completer<ControlledOnlineStream>();
      source.warm = (_, _, _) => gate.future;
      await start();
      await progress();
      engine.stall();
      await _flush();
      expect(source.warmScope!.cancelled, isTrue);
      final late = source.create(OnlineQuality.standard);
      gate.complete(late);
      await _flush();
      expect((late.input as _WarmInput).closed, isTrue);
      expect(playback.currentTrack, tracks[0]);
      expect(playback.error, isNull);
    },
  );

  test('foreground rechecks local availability and releases the unused prefetched input', () async {
    await start();
    await progress();
    final warmed = source.lastWarm!;
    final before = localChecks;
    localFound = true;
    expect(await playback.next(), isTrue);
    expect(localChecks, before + 1);
    expect(confirmations, 0);
    expect(engine.opened.single.uri, playbackFile(11).location.locator);
    expect((warmed.input as _WarmInput).closed, isTrue);
    expect(source.played, [tracks[0]]);
  });

  for (final action in [
    'disable',
    'quality',
    'revoke',
    'seek',
    'pause',
    'replace',
    'release',
  ]) {
    test(
      '$action invalidates the ready resource without disturbing current playback',
      () async {
        await start();
        await progress();
        final warmed = source.lastWarm!;
        switch (action) {
          case 'disable':
            await settings.save(settings.value.copyWith(preloadNext: false));
          case 'quality':
            await settings.save(
              settings.value.copyWith(quality: OnlineQuality.high),
            );
          case 'revoke':
            registry.revokeManaged(source.sourceId);
          case 'seek':
            await playback.seek(const Duration(seconds: 15));
          case 'pause':
            await playback.togglePlay();
          case 'replace':
            await playback.playQueue([tracks[1]]);
          case 'release':
            playback.releaseCatalogQueue();
        }
        expect((warmed.input as _WarmInput).closed, isTrue);
        expect(warmed.owner.cancelled, isTrue);
        if (action == 'quality') {
          expect(await playback.next(), isTrue);
          expect(source.lastForeground!.requestedQuality, OnlineQuality.high);
        }
        if (action == 'replace') expect(source.played, tracks.take(2));
      },
    );
  }

  for (final seek in [false, true]) {
    test(
      '${seek ? "seeking" : "resuming"} permits a fresh preload only after playback is stable again',
      () async {
        await start();
        await progress(last: 3);
        final old = source.lastWarm!;
        final from = seek ? 40 : 3;
        if (seek) {
          await playback.seek(Duration(seconds: from));
        } else {
          await playback.togglePlay();
          await _flush();
          expect(playback.isPlaying, isFalse);
          await playback.togglePlay();
          await _flush();
        }
        expect(old.owner.cancelled, isTrue);
        await progress(first: from, last: from + 2);
        expect(source.warmed, [tracks[1]]);
        await progress(first: from + 3, last: from + 3);
        expect(source.warmed, [tracks[1], tracks[1]]);
        expect(await playback.next(), isTrue);
        expect(engine.controlled, same(source.lastWarm!.input));
        expect(source.played, [tracks[0]]);
      },
    );
  }

  for (final kind in [
    OnlineErrorKind.unavailable,
    OnlineErrorKind.rateLimited,
  ]) {
    test(
      'QQ preload $kind respects fallback order without retrying QQ',
      () async {
        final primary = _FailingQqPreload(kind);
        final selected = MusicSourceRegistry(qq: primary);
        addTearDown(selected.close);
        final lx = _WarmSource('lx-selected');
        selected.registerManaged(
          MusicSourceRegistration(name: 'LX', resolver: lx),
        );
        final pending = selected.preload(
          tracks[1],
          OnlineQuality.standard,
          preferredSourceId: 'qq',
          fallbackOrder: [lx.sourceId],
          scriptOrder: const [],
          cancellation: PcmCancellation(),
          mayUseOnline: () async => true,
        );
        if (kind == OnlineErrorKind.unavailable) {
          final stream = (await pending)!;
          expect(stream.sourceId, lx.sourceId);
          expect(lx.warmed, [tracks[1]]);
          stream.input.close();
          stream.owner.cancel();
        } else {
          await expectLater(pending, throwsA(isA<OnlineException>()));
          expect(lx.warmed, isEmpty);
        }
        expect(primary.attempts, 1);
      },
    );
  }

  test('does not promote a selected LX backup past the QQ primary', () async {
    await settings.save(
      settings.value.copyWith(preferredSourceId: 'qq', fallbackOrder: ['lx-A']),
    );
    await start();
    await progress();
    expect(qq.calls, hasLength(1));
    expect(localChecks, 1);
    expect(source.warmed, isEmpty);
    expect(backup.warmed, isEmpty);
  });

  testWidgets('the unused ready representation expires after twenty seconds', (
    tester,
  ) async {
    final stream = source.create(OnlineQuality.standard);
    final preload = NextTrackPreloader(prepare: (_, _, _, _) async => stream);
    preload.onEligibleProgress(tracks[1], settings.value);
    await tester.pump();
    await tester.pump(const Duration(seconds: 20));
    expect((stream.input as _WarmInput).closed, isTrue);
    expect(
      await preload.take(tracks[1], settings.value, PcmCancellation()),
      isNull,
    );
    preload.reset();
  });

  testWidgets(
    'matching foreground local lookup reserves an equivalent ready row past idle expiry',
    (tester) async {
      final ready = source.create(OnlineQuality.standard);
      var attempts = 0;
      final preload = NextTrackPreloader(
        prepare: (_, _, _, _) async {
          attempts++;
          return ready;
        },
      );
      preload.onEligibleProgress(tracks[1], settings.value);
      await tester.pump();
      await tester.pump(const Duration(seconds: 19));
      final row = playbackTrack(2);
      preload.onEligibleProgress(row, settings.value);
      preload.keepFor(row);
      await tester.pump(const Duration(seconds: 21));
      expect(
        await preload.take(row, settings.value, PcmCancellation()),
        same(ready),
      );
      expect(attempts, 1);
      ready.input.close();
      ready.owner.cancel();
      preload.reset();
    },
  );

  for (final change in ['duration', 'originalTitle']) {
    test(
      'a changed $change for the same ID invalidates the ready representation',
      () async {
        final ready = source.create(OnlineQuality.standard);
        final preload = NextTrackPreloader(
          prepare: (_, _, _, _) async => ready,
        );
        preload.onEligibleProgress(tracks[1], settings.value);
        await _flush();
        final row = QqTrack(
          mid: tracks[1].mid,
          title: tracks[1].title,
          originalTitle: change == 'originalTitle' ? 'Other recording' : null,
          artists: tracks[1].artists,
          album: tracks[1].album,
          mediaMid: tracks[1].mediaMid,
          durationMs: change == 'duration' ? 30000 : tracks[1].durationMs,
        );
        preload.keepFor(row);
        expect(ready.owner.cancelled, isTrue);
        expect(
          await preload.take(row, settings.value, PcmCancellation()),
          isNull,
        );
        preload.reset();
      },
    );
  }

  testWidgets('a matching handoff adopts an in-flight task beyond any grace', (
    tester,
  ) async {
    final gate = Completer<ControlledOnlineStream>();
    final preload = NextTrackPreloader(prepare: (_, _, _, _) => gate.future);
    preload.onEligibleProgress(tracks[1], settings.value);
    var done = false;
    final claimed = preload
        .take(tracks[1], settings.value, PcmCancellation())
        .whenComplete(() => done = true);
    await tester.pump(const Duration(seconds: 15));
    expect(done, isFalse);
    expect(preload.hasUnclaimedTask, isFalse);
    final ready = source.create(OnlineQuality.standard);
    gate.complete(ready);
    await tester.pump();
    expect(done, isTrue);
    expect(await claimed, same(ready));
    expect(ready.owner.cancelled, isFalse);
    expect(
      await preload.take(tracks[1], settings.value, PcmCancellation()),
      isNull,
    );
    ready.input.close();
    ready.owner.cancel();
    preload.reset();
  });

  for (final handoff in [false, true]) {
    testWidgets(
      'the total preparation deadline survives progress and handoff=$handoff without retrying',
      (tester) async {
        final gate = Completer<ControlledOnlineStream>();
        PcmCancellation? scope;
        var attempts = 0;
        final preload = NextTrackPreloader(
          prepare: (_, _, work, _) {
            attempts++;
            scope = work;
            return gate.future;
          },
        );
        preload.onEligibleProgress(tracks[1], settings.value);
        for (var second = 0; second < 59; second++) {
          preload.onEligibleProgress(tracks[1], settings.value);
          await tester.pump(const Duration(seconds: 1));
        }
        final claiming = handoff
            ? preload.take(tracks[1], settings.value, PcmCancellation())
            : null;
        expect(scope!.cancelled, isFalse);
        await tester.pump(const Duration(seconds: 1));
        expect(scope!.cancelled, isTrue);
        if (claiming != null) expect(await claiming, isNull);
        preload.onEligibleProgress(tracks[1], settings.value);
        await tester.pump(const Duration(seconds: 61));
        expect(attempts, 1);
        final late = source.create(OnlineQuality.standard);
        gate.complete(late);
        await tester.pump();
        expect(late.owner.cancelled, isTrue);
        expect((late.input as _WarmInput).closed, isTrue);
        preload.reset();
      },
    );
  }

  testWidgets(
    'cancelling an adopted handoff stops upstream work and closes its late result',
    (tester) async {
      final gate = Completer<ControlledOnlineStream>();
      PcmCancellation? scope;
      final preload = NextTrackPreloader(
        prepare: (_, _, work, _) {
          scope = work;
          return gate.future;
        },
      );
      preload.onEligibleProgress(tracks[1], settings.value);
      await tester.pump(const Duration(seconds: 10));
      expect(scope!.cancelled, isFalse);
      final cancel = PcmCancellation();
      final claimed = expectLater(
        preload.take(tracks[1], settings.value, cancel),
        throwsA(isA<PcmCancelled>()),
      );
      await tester.pump();
      cancel.cancel();
      await claimed;
      expect(scope!.cancelled, isTrue);
      final late = source.create(OnlineQuality.standard);
      gate.complete(late);
      await tester.pump();
      expect((late.input as _WarmInput).closed, isTrue);
      preload.reset();
    },
  );
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

class _WarmEngine extends FakeAudioEngine
    implements LiveBufferedAudioEngine, ControlledEncodedAudioEngine {
  final _positions = StreamController<Duration>.broadcast();
  final _waits = StreamController<bool>.broadcast();
  ControlledEncodedInput? controlled;
  Duration mediaDuration = const Duration(seconds: 180);
  Duration livePosition = Duration.zero;
  @override
  Duration get playbackPosition => livePosition;
  int _buffered = 180;
  bool _waiting = false;
  @override
  PlaybackBuffer get playbackBuffer => (
    playing: !_waiting,
    waiting: _waiting,
    bufferedThrough: Duration(seconds: _buffered),
    duration: mediaDuration,
  );
  @override
  Stream<bool> get waitingForPlaybackBuffer => _waits.stream;
  @override
  Stream<Duration> get position => _positions.stream;
  void tick(int position, {int buffered = 180}) {
    _waiting = false;
    _buffered = buffered;
    livePosition = Duration(seconds: position);
    _positions.add(livePosition);
  }

  void stall() {
    _waiting = true;
    _waits.add(true);
  }

  @override
  Future<void> openQueue(List<AudioTrack> tracks) async {
    controlled?.close();
    controlled = null;
    await super.openQueue(tracks);
  }

  @override
  Future<void> openControlledEncoded(
    ControlledEncodedInput input, {
    required String title,
    Duration? start,
    String? artist,
    String? album,
    Uri? artwork,
    required String identity,
    PcmCancellation? cancellation,
    PcmCancellation? opening,
  }) async {
    cancellation?.check();
    opening?.check();
    controlled?.close();
    controlled = input;
    await super.openQueue([
      AudioTrack(uri: identity, title: title, artist: artist, album: album),
    ]);
  }

  @override
  Future<void> dispose() async {
    controlled?.close();
    await _positions.close();
    await _waits.close();
    await super.dispose();
  }
}

class _FailingQqPreload extends FakePlaybackSource
    implements PreloadPlaybackSource {
  _FailingQqPreload(this.kind) : super('qq');
  final OnlineErrorKind kind;
  int attempts = 0;

  @override
  Future<ControlledOnlineStream> preload(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    required LxPreloadBudget budget,
    DiagnosticTrace? trace,
  }) async {
    attempts++;
    throw OnlineException(kind);
  }
}

class _WarmSource implements LxPreloadSource {
  _WarmSource(this.sourceId);
  @override
  final String sourceId;
  final played = <QqTrack>[];
  final warmed = <QqTrack>[];
  final warmPlatforms = <LxPlatform?>[];
  final _lifetime = PcmCancellation();
  PcmCancellation? warmScope;
  ControlledOnlineStream? lastWarm, lastForeground;
  Future<ControlledOnlineStream> Function(
    QqTrack,
    OnlineQuality,
    PcmCancellation,
  )?
  warm;
  int _number = 0;
  @override
  bool supports(LxPlatform platform, OnlineQuality quality) =>
      platform == LxPlatform.tx;
  ControlledOnlineStream create(OnlineQuality quality) {
    final owner = PcmCancellation();
    return ControlledOnlineStream(
      uri: Uri(scheme: 'motif-controlled', path: '$sourceId/${++_number}'),
      sourceId: sourceId,
      requestedQuality: quality,
      owner: owner,
      input: _WarmInput(_lifetime.listen(owner.cancel)),
    );
  }

  @override
  Future<ControlledOnlineStream> preload(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    required LxPreloadBudget budget,
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
  }) async {
    warmed.add(track);
    warmPlatforms.add(onlyPlatform);
    warmScope = cancellation;
    final result =
        await (warm?.call(track, quality, cancellation) ??
            Future<ControlledOnlineStream>.value(create(quality)));
    lastWarm = result;
    return result;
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
  }) async {
    cancellation.check();
    played.add(track);
    return lastForeground = create(quality);
  }

  @override
  Set<OnlineQuality> get downloadQualities => {};
  @override
  Future<String> transfer(
    QqTrack track,
    OnlineQuality quality, {
    required PcmCancellation cancellation,
    required DownloadWrite write,
    required void Function(int) onTotal,
    void Function()? onStaging,
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
    LxBackendSelection? backends,
  }) => throw StateError('preload must not use the download path');
  @override
  void close() => _lifetime.cancel();
}

class _WarmInput implements ControlledEncodedInput {
  _WarmInput(this.release);
  final void Function() release;
  bool closed = false;
  @override
  ControlledAudioFormat get format => ControlledAudioFormat.mp3;
  @override
  bool get seekable => false;
  @override
  int get size => 1;
  @override
  Future<ControlledPcmRead> openAt(int offset, PcmCancellation cancellation) =>
      throw UnimplementedError();
  @override
  void close() {
    closed = true;
    release();
  }
}
