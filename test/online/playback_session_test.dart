import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/library/domain/library_models.dart';
import 'package:motif/library/domain/library_playback_error.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/online/qq/qq_response_parser.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';
import 'package:motif/settings/playback_session_store.dart';

import '../support/library_fixtures.dart';
import 'playback_fakes.dart';

void main() {
  late MemoryPlaybackPreferencesStore preferences;
  late MemorySessionStore memory;
  late _PositionEngine engine;
  late FakePlaybackSource qq;
  late bool accessible;
  late int checks;

  setUp(() {
    preferences = MemoryPlaybackPreferencesStore();
    memory = MemorySessionStore();
    accessible = true;
    checks = 0;
  });

  OnlinePlaybackController create({PlaybackSessionStore? store}) {
    final player = engine = _PositionEngine();
    final sources = MusicSourceRegistry(qq: qq = FakePlaybackSource('qq'));
    final settings = OnlinePlaybackSettingsController(preferences);
    final controller = OnlinePlaybackController(
      engine: player,
      settings: settings,
      sessionStore: store ?? memory,
      resolver: TrackPlaybackResolver(
        sources: sources,
        matchLocal: (_, _) async => LocalPlaybackResolution(
          status: LocalPlaybackStatus.noMatch,
          reason: LocalPlaybackReason.noCandidates,
          candidates: [],
        ),
        prepareLocal: (file) async {
          checks++;
          if (!accessible) {
            throw const LibraryPlaybackException(
              LibraryPlaybackErrorKind.unavailable,
            );
          }
          return file;
        },
      ),
      confirmLocal: (_, _) async => null,
    );
    addTearDown(() async {
      controller.dispose();
      sources.close();
      settings.dispose();
      await player.dispose();
    });
    return controller;
  }

  Future<LocalAudioFile?> lookup(int id) async => playbackFile(id);

  test('session round trips keep display and original titles and accept older queues', () {
    final track = parseQqTrack({
      'mid': 'song1',
      'name': 'Original',
      'title': '译名',
      'subtitle': 'Live',
    });
    final json = PlaybackSession(tracks: [track]).toJson();
    final restored = PlaybackSession.fromJson(json).tracks.single;
    expect(restored.title, '译名 (Live)');
    expect(restored.metadata.title, 'Original (Live)');
    ((json['tracks'] as List).single as Map).remove('originalTitle');
    final legacy = PlaybackSession.fromJson(json).tracks.single;
    expect(legacy.title, track.title);
    expect(legacy.metadata.title, track.title);
  });

  test(
    'large fixed catalog round trip keeps metadata, never resolved addresses',
    () async {
      final dir = await Directory.systemTemp.createTemp('motif-playback-');
      addTearDown(() => deleteTestDirectory(dir));
      final store = FilePlaybackSessionStore(() async => dir);
      final player = create(store: store);
      final song = QqTrack(
        mid: 'extra',
        songType: 1,
        songId: 987,
        mediaMid: 'media',
        title: '标题',
        artists: ['歌手'],
        artistMids: {'歌手': 'artist'},
        album: '专辑',
        albumMid: 'album',
        durationMs: 180000,
        qualityCatalogKnown: true,
        qualitySizes: {OnlineQuality.high: 4000000},
      );
      await player.playQueue(
        [...List.generate(239, playbackTrack), song],
        startIndex: 239,
        allowLargeCatalog: true,
      );
      const point = Duration(milliseconds: 42789);
      engine.ticks.add(point);
      await player.flushSession();
      final file = await dir.list().single as File;
      expect(await file.length(), greaterThan(16 * 1024));
      expect(await file.readAsString(), isNot(contains('audio.example')));
      final restored = create(store: store);
      await restored.restoreSession(lookupLocal: lookup);
      expect(restored.queue.tracks, hasLength(240));
      expect(restored.queue.currentIndex, 239);
      final current = restored.currentTrack!;
      expect(current.identity, song.identity);
      expect(current.mediaMid, song.mediaMid);
      expect(current.artistMids, song.artistMids);
      expect(current.qualitySizes, song.qualitySizes);
      expect(current.qualityCatalogKnown, isTrue);
      expect(current.artwork, song.artwork);
      expect(restored.isPlaying, isFalse);
      engine.ticks.add(Duration.zero);
      expect(restored.position, point);
      expect(restored.duration, const Duration(minutes: 3));
      expect(restored.needsPlaybackWakeLock, isFalse);
      expect(qq.calls, isEmpty);
      expect(engine.openCount, 0);
      await restored.togglePlay();
      expect(qq.calls.single.$1.identity, song.identity);
      expect(engine.opened.single.title, song.title);
      expect(engine.opened.single.start, point);
      expect(restored.position, point);
      await restored.flushSession();
      await file.writeAsString('{bad');
      final damaged = create(store: store);
      await damaged.restoreSession(lookupLocal: lookup);
      expect(damaged.hasMedia, isFalse);
      expect(damaged.error, isNull);
    },
  );

  test(
    'shuffle order and recommendation appends survive without a live provider',
    () async {
      final player = create();
      await player.playQueue(
        [playbackTrack(1), playbackTrack(2)],
        startIndex: 1,
        nextRecommendationBatch: (_, _) async =>
            List.generate(8, (i) => playbackTrack(i + 3)),
      );
      await player.continuation.check();
      await player.cycleMode();
      await player.cycleMode();
      await player.flushSession();
      final restored = create();
      await restored.restoreSession(lookupLocal: lookup);
      expect(restored.mode, PlaybackMode.shuffle);
      expect(restored.queue.tracks, hasLength(10));
      expect(restored.continuation.isActive, isFalse);
      await player.next();
      await restored.next();
      expect(restored.currentTrack?.mid, player.currentTrack?.mid);
      await restored.previous();
      expect(restored.currentTrack?.mid, 'songMid2');
    },
  );

  test('local file is checked on play and a missing file yields to the appended queue', () async {
    final player = create();
    await player.restoreSession(lookupLocal: lookup);
    await player.playLocal(playbackFile(7));
    const point = Duration(seconds: 31);
    engine.ticks.add(point);
    player.append([playbackTrack(2)]);
    await player.flushSession();
    expect(memory.value!.toJson().toString(), isNot(contains('file:///')));
    expect(memory.value!.localFileRevision, playbackFile(7).revision);
    final restored = create();
    await restored.restoreSession(lookupLocal: lookup);
    expect(restored.localQueueTrack?.uri, playbackFile(7).location.locator);
    expect(checks, 0);
    accessible = false;
    await restored.togglePlay();
    expect(checks, 1);
    expect(engine.openCount, 0);
    expect(restored.canRetry, isTrue);
    accessible = true;
    expect(await restored.retry(), isTrue);
    expect(engine.opened.single.uri, playbackFile(7).location.locator);
    expect(engine.opened.single.start, point);
    expect(restored.queue.tracks.single.mid, 'songMid2');
    await restored.flushSession();
    final removed = create();
    await removed.restoreSession(lookupLocal: (_) async => null);
    expect(removed.currentTrack?.mid, 'songMid2');
    expect(removed.localQueueTrack, isNull);
    expect(removed.position, Duration.zero);
    expect(engine.openCount, 0);
  });

  test(
    'a changed or unknown file revision discards only the old timeline',
    () async {
      for (final revision in [1, null]) {
        await memory.save(
          PlaybackSession(
            tracks: [playbackTrack(2)],
            localFileId: 7,
            localFileRevision: revision,
            position: const Duration(seconds: 42),
            duration: const Duration(minutes: 3),
          ),
        );
        final player = create();
        await player.restoreSession(
          lookupLocal: (id) async =>
              playbackFile(id, revision: 2, durationMs: 120000),
        );
        expect(player.localQueueTrack?.uri, playbackFile(7).location.locator);
        expect(player.position, Duration.zero);
        expect(player.duration, const Duration(minutes: 2));
        await player.flushSession();
        expect(memory.value!.localFileRevision, 2);
        expect(memory.value!.position, Duration.zero);
        expect(memory.value!.tracks.single.mid, 'songMid2');
        await player.togglePlay();
        expect(engine.opened.single.uri, playbackFile(7).location.locator);
        expect(engine.opened.single.start, isNull);
        await player.flushSession();
      }
    },
  );

  test('failed source resolution leaves the restored selection ready for navigation', () async {
    memory.value = PlaybackSession(
      tracks: List.generate(3, playbackTrack),
      currentIndex: 1,
      position: const Duration(seconds: 12),
    );
    final player = create();
    await player.restoreSession(lookupLocal: lookup);
    qq.reply = (_, _) async =>
        throw const OnlineException(OnlineErrorKind.unavailable);
    await player.togglePlay();
    expect(player.canRetry, isTrue);
    expect(player.queue.currentIndex, 1);
    expect(player.position, const Duration(seconds: 12));
    expect(player.isPlaying, isFalse);
    qq.reply = null;
    expect(await player.next(), isTrue);
    expect(engine.opened.single.start, isNull);
    expect(player.currentTrack?.mid, 'songMid2');
  });

  testWidgets(
    'progress writes are throttled, pauses and shutdown capture the latest tick',
    (tester) async {
      final player = create();
      await player.playQueue([playbackTrack(1), playbackTrack(2)]);
      await player.flushSession();
      expect(memory.saves, 1);
      for (var i = 1; i <= 19; i++) {
        engine.ticks.add(Duration(seconds: i));
        await tester.pump(const Duration(seconds: 1));
      }
      expect(memory.saves, 1);
      engine.ticks.add(const Duration(seconds: 20));
      await tester.pump(const Duration(seconds: 1));
      expect(memory.saves, 2);
      expect(memory.value!.position, const Duration(seconds: 20));
      engine.ticks.add(const Duration(seconds: 23));
      await engine.pause();
      await tester.pump();
      expect(memory.value!.position, const Duration(seconds: 23));
      await player.flushSession();
      expect(memory.saves, 3);
      await player.next();
      await player.flushSession();
      expect(memory.value!.currentIndex, 1);
      expect(memory.value!.position, Duration.zero);
      engine.ticks.add(const Duration(seconds: 6));
      player.dispose();
      await player.flushSession();
      expect(memory.value!.position, const Duration(seconds: 6));
      await tester.pump(const Duration(minutes: 1));
      expect(memory.saves, 5);
    },
  );

  test('turning off clears the last point even during a write and leaves playback alone', () async {
    final player = create();
    await player.playQueue([playbackTrack(1), playbackTrack(2)], startIndex: 1);
    await player.flushSession();
    final gate = Completer<void>();
    memory.saveWait = gate.future;
    const point = Duration(seconds: 79);
    engine.ticks.add(point);
    final writing = player.flushSession();
    final settings = player.settings;
    await settings.save(settings.value.copyWith(rememberPosition: false));
    expect(player.position, point);
    expect(player.isPlaying, isTrue);
    gate.complete();
    await writing;
    await player.flushSession();
    final saves = memory.saves;
    engine.ticks.add(const Duration(seconds: 95));
    await player.togglePlay();
    await player.flushSession();
    expect(memory.saves, saves);
    expect(memory.value!.toJson().containsKey('positionMs'), isFalse);
    expect(memory.value!.currentIndex, 1);
    final restored = create();
    await restored.restoreSession(lookupLocal: lookup);
    expect(restored.position, Duration.zero);
    await restored.togglePlay();
    expect(engine.opened.single.start, isNull);
    expect(restored.queue.tracks, hasLength(2));
  });

  test(
    'opt-out ignores stale disk position and also clears a pending restore',
    () async {
      for (final initial in [true, false]) {
        preferences.value = OnlinePlaybackPreferences(
          rememberPosition: initial,
        );
        memory.value = PlaybackSession(
          tracks: [playbackTrack(1)],
          currentIndex: 0,
          position: const Duration(seconds: 26),
        );
        final player = create();
        await player.restoreSession(lookupLocal: lookup);
        if (initial) {
          expect(player.position.inSeconds, 26);
          await player.settings.save(
            player.settings.value.copyWith(rememberPosition: false),
          );
        }
        await player.flushSession();
        expect(memory.value!.position, Duration.zero);
        await player.settings.save(
          player.settings.value.copyWith(rememberPosition: true),
        );
        await player.togglePlay();
        expect(engine.opened.single.start, isNull);
      }
    },
  );

  test(
    'invalid, finished and last-five-second positions restart the same track',
    () async {
      for (final seconds in [-5, 175, 179, 250]) {
        memory.value = PlaybackSession(
          tracks: [playbackTrack(1), playbackTrack(2)],
          currentIndex: 0,
          position: Duration(seconds: seconds),
        );
        final player = create();
        await player.restoreSession(lookupLocal: lookup);
        expect(player.position, Duration.zero);
        await player.togglePlay();
        expect(engine.opened.single.start, isNull);
        expect(player.currentTrack?.mid, 'songMid1');
        await player.flushSession();
      }
    },
  );

  Future<OnlinePlaybackController> restoreAt42Seconds() async {
    memory.value = PlaybackSession(
      tracks: [playbackTrack(1), playbackTrack(2)],
      currentIndex: 0,
      position: const Duration(seconds: 42),
    );
    final player = create();
    await player.restoreSession(lookupLocal: lookup);
    return player;
  }

  test(
    'a shorter recording cannot advance on repeated EOF during resume',
    () async {
      const point = Duration(seconds: 42);
      final player = await restoreAt42Seconds();
      await player.togglePlay();
      expect(engine.opened.single.start, point);
      await engine.openQueue([]);
      engine.ticks.add(Duration.zero);
      engine.ticks.add(point);
      engine.ticks.add(const Duration(seconds: 9));
      engine.ticks.add(const Duration(seconds: 10));
      await player.flushSession();
      expect(memory.value!.position, point);
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      expect(player.currentTrack?.mid, 'songMid1');
      expect(player.position, Duration.zero);
      expect(player.isPlaying, isFalse);

      // The empty native queue emits completed=false before the next EOF.
      await engine.openQueue([]);
      engine.ticks.add(const Duration(seconds: 43));
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      await player.flushSession();
      expect(qq.calls, hasLength(1));
      expect(player.position, Duration.zero);
      expect(memory.value!.position, Duration.zero);
      expect(memory.value!.currentIndex, 0);

      await player.togglePlay();
      expect(engine.opened.single.start, isNull);
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      expect(player.currentTrack?.mid, 'songMid2');
    },
  );

  test(
    'EOF before open returns leaves the same selection ready to replay',
    () async {
      final player = await restoreAt42Seconds();
      final gate = Completer<void>();
      engine.openWait = gate.future;
      final opening = player.togglePlay();
      await Future<void>.delayed(Duration.zero);
      expect(engine.openCount, 1);
      final ended = engine.completed.first;
      engine.completeTrack();
      await ended;
      gate.complete();
      await opening;
      await player.flushSession();
      expect(player.position, Duration.zero);
      expect(player.isPlaying, isFalse);
      expect(memory.value!.position, Duration.zero);
      await player.togglePlay();
      expect(player.currentTrack?.mid, 'songMid1');
      expect(engine.opened.single.start, isNull);
    },
  );

  test('progress beyond the resume point allows normal completion', () async {
    final player = await restoreAt42Seconds();
    await player.togglePlay();
    const progress = Duration(seconds: 43);
    engine.ticks.add(progress);
    await player.flushSession();
    expect(memory.value!.position, progress);
    engine.completeTrack();
    await Future<void>.delayed(Duration.zero);
    expect(player.currentTrack?.mid, 'songMid2');
    expect(engine.opened.single.start, isNull);
  });

  test(
    'a newly resolved stream must still be seekable and long enough',
    () async {
      for (final (seekable, seconds, expected) in [
        (false, 180, false),
        (true, 43, false),
        (true, 180, true),
      ]) {
        const point = Duration(seconds: 41);
        memory.value = PlaybackSession(
          tracks: [playbackTrack(1)],
          currentIndex: 0,
          position: point,
        );
        final player = create();
        await player.restoreSession(lookupLocal: lookup);
        qq.reply = (_, quality) async => ControlledOnlineStream(
          uri: Uri.parse('motif-controlled:session/1'),
          sourceId: 'qq',
          requestedQuality: quality,
          input: _Input(seekable, Duration(seconds: seconds)),
          owner: PcmCancellation(),
        );
        await player.togglePlay();
        expect(engine.opened.single.start, expected ? point : null);
        expect(player.position, expected ? point : Duration.zero);
        await player.flushSession();
      }
    },
  );

  test(
    'a slow local lookup cannot override play, append or session release',
    () async {
      for (final action in ['play', 'append', 'release']) {
        memory.value = const PlaybackSession(tracks: [], localFileId: 7);
        final player = create();
        final entered = Completer<void>();
        final local = Completer<LocalAudioFile?>();
        final loading = player.restoreSession(
          lookupLocal: (id) {
            entered.complete();
            return local.future;
          },
        );
        await entered.future;
        switch (action) {
          case 'play':
            await player.playQueue([playbackTrack(2)]);
          case 'append':
            player.append([playbackTrack(2)]);
          case 'release':
            player.releaseCatalogQueue();
        }
        local.complete(playbackFile(7));
        await loading;
        await player.flushSession();
        expect(player.localQueueTrack, isNull);
        expect(memory.value!.localFileId, isNull);
        expect(player.hasMedia, action != 'release');
      }
    },
  );

  test(
    'release wins over in-flight saves and failed replacement never commits',
    () async {
      final player = create();
      final gate = Completer<void>();
      memory.saveWait = gate.future;
      expect(await player.playQueue([playbackTrack(1)]), isTrue);
      await memory.firstSaveStarted.future;
      expect(memory.saves, 1);
      engine.openError = StateError('opening failed');
      expect(await player.playQueue([playbackTrack(2)]), isFalse);
      expect(memory.saves, 1);
      player.releaseCatalogQueue();
      gate.complete();
      await player.flushSession();
      expect(memory.value!.tracks, isEmpty);
      expect(memory.saves, 2);
    },
  );
}

class _PositionEngine extends FakeAudioEngine
    implements ControlledEncodedAudioEngine {
  final ticks = StreamController<Duration>.broadcast(sync: true);
  @override
  Stream<Duration> get position => ticks.stream;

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
  }) => openQueue([AudioTrack(uri: identity, title: title, start: start)]);

  @override
  Future<void> dispose() async {
    await ticks.close();
    await super.dispose();
  }
}

class _Input implements ControlledEncodedInput, VerifiedAudioDuration {
  _Input(this.seekable, this.verifiedDuration);
  @override
  final bool seekable;
  @override
  final Duration verifiedDuration;
  @override
  ControlledAudioFormat get format => ControlledAudioFormat.mp3;
  @override
  int get size => 1;
  @override
  Future<ControlledPcmRead> openAt(int offset, PcmCancellation cancellation) =>
      throw UnimplementedError();
  @override
  void close() {}
}
