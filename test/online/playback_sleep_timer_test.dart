import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/playback_sleep_timer.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../support/library_fixtures.dart';
import 'playback_fakes.dart';

void main() {
  late FakeAudioEngine engine;
  late FakePlaybackSource source;
  late OnlinePlaybackController playback;
  late OnlinePlaybackSettingsController settings;
  final tracks = [playbackTrack(1), playbackTrack(2), playbackTrack(3)];

  Future<void> initialize() async {
    engine = FakeAudioEngine();
    source = FakePlaybackSource('qq');
    settings = OnlinePlaybackSettingsController(
      MemoryPlaybackPreferencesStore(),
    );
    await settings.initialize();
    playback = OnlinePlaybackController(
      engine: engine,
      settings: settings,
      resolver: TrackPlaybackResolver(
        sources: MusicSourceRegistry(qq: source),
        matchLocal: (_, _) async => LocalPlaybackResolution(
          status: LocalPlaybackStatus.noMatch,
          reason: LocalPlaybackReason.noCandidates,
          candidates: [],
        ),
        prepareLocal: (file) async => file,
      ),
      confirmLocal: (_, _) async => null,
    );
  }

  tearDown(() async {
    playback.dispose();
    playback.resolver.sources.close();
    settings.dispose();
    await engine.dispose();
  });

  testWidgets(
    'deadline pauses without a mounted player and blocks a late EOF',
    (t) async {
      await initialize();
      await playback.playQueue(tracks);
      await t.pump();
      playback.sleepTimer.start(const Duration(minutes: 10));
      await t.pump(const Duration(minutes: 10));
      expect(engine.pauseCount, 1);
      expect(playback.isPlaying, isFalse);
      expect(playback.sleepTimer.mode, SleepTimerMode.off);
      engine.completeTrack();
      await t.pump();
      expect(engine.openCount, 1);
      expect(playback.currentTrack, tracks.first);

      await playback.togglePlay();
      await t.pump();
      expect(playback.isPlaying, isTrue);
    },
  );

  testWidgets('replacing and cancelling a timer removes previous deadlines', (
    t,
  ) async {
    await initialize();
    await playback.playQueue(tracks);
    playback.sleepTimer.start(const Duration(minutes: 10));
    playback.sleepTimer.start(const Duration(minutes: 20));
    await t.pump(const Duration(minutes: 10));
    expect(engine.pauseCount, 0);
    playback.sleepTimer.cancel();
    await t.pump(const Duration(minutes: 20));
    expect(engine.pauseCount, 0);
    expect(playback.sleepTimer.isActive, isFalse);
  });

  for (final mode in PlaybackMode.values) {
    testWidgets('after deadline EOF pauses before advancing in ${mode.name}', (
      t,
    ) async {
      await initialize();
      await settings.save(settings.value.copyWith(mode: mode));
      await playback.playQueue(tracks);
      playback.sleepTimer.setFinishCurrentTrack(true);
      playback.sleepTimer.start(const Duration(minutes: 1));
      await t.pump(const Duration(minutes: 1));
      expect(engine.pauseCount, 0);
      expect(playback.isPlaying, isTrue);
      expect(playback.sleepTimer.isWaitingForTrack, isTrue);
      engine.completeTrack();
      await t.pump();
      expect(engine.openCount, 1);
      expect(engine.pauseCount, 1);
      expect(playback.isPlaying, isFalse);
      expect(playback.currentTrack, tracks.first);
      expect(playback.sleepTimer.isActive, isFalse);
    });
  }

  testWidgets('manual navigation cancels only the wait after expiry', (
    t,
  ) async {
    await initialize();
    await playback.playQueue(tracks);
    playback.sleepTimer.setFinishCurrentTrack(true);
    playback.sleepTimer.start(const Duration(minutes: 10));
    await playback.next();
    await t.pump();
    expect(playback.sleepTimer.mode, SleepTimerMode.duration);
    await t.pump(const Duration(minutes: 10));
    expect(playback.sleepTimer.isWaitingForTrack, isTrue);
    await playback.next();
    await t.pump();
    expect(playback.sleepTimer.isActive, isFalse);
    expect(engine.pauseCount, 0);
    expect(playback.currentTrack, tracks.last);
  });

  testWidgets('EOF before expiry advances, EOF after expiry stops', (t) async {
    await initialize();
    await playback.playQueue(tracks);
    playback.sleepTimer.setFinishCurrentTrack(true);
    playback.sleepTimer.start(const Duration(minutes: 2));
    await t.pump(const Duration(minutes: 1));
    engine.completeTrack();
    await t.pump();
    expect(playback.currentTrack, tracks[1]);
    await t.pump(const Duration(minutes: 1));
    expect(engine.pauseCount, 0);
    engine.completeTrack();
    await t.pump();
    expect(engine.openCount, 2);
    expect(engine.pauseCount, 1);
    expect(playback.currentTrack, tracks[1]);
    expect(playback.sleepTimer.isActive, isFalse);
  });

  testWidgets('a local track can finish without being reopened', (t) async {
    await initialize();
    await playback.playLocal(playbackFile(1));
    playback.sleepTimer.setFinishCurrentTrack(true);
    playback.sleepTimer.start(const Duration(minutes: 1));
    await t.pump(const Duration(minutes: 1));
    expect(engine.pauseCount, 0);
    engine.completeTrack();
    await t.pump();
    expect(engine.openCount, 1);
    expect(engine.pauseCount, 1);
    expect(playback.sleepTimer.isActive, isFalse);
  });

  testWidgets('a paused song at expiry does not leave a pending wait', (
    t,
  ) async {
    await initialize();
    await playback.playQueue(tracks);
    await t.pump();
    playback.sleepTimer.setFinishCurrentTrack(true);
    playback.sleepTimer.start(const Duration(minutes: 1));
    await playback.togglePlay();
    await t.pump(const Duration(minutes: 1));
    expect(playback.isPlaying, isFalse);
    expect(playback.sleepTimer.isActive, isFalse);
    await playback.togglePlay();
    await t.pump();
    engine.completeTrack();
    await t.pump();
    expect(playback.currentTrack, tracks[1]);
  });

  testWidgets('deadline during URL resolution also pauses the eventual open', (
    t,
  ) async {
    await initialize();
    await playback.playQueue(tracks);
    final resolving = Completer<OnlineStream>();
    source.reply = (_, _) => resolving.future;
    final loading = playback.next();
    playback.sleepTimer.setFinishCurrentTrack(true);
    playback.sleepTimer.start(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(engine.pauseCount, 1);
    resolving.complete(
      OnlineStream(
        uri: Uri.https('audio.example', '/second.mp3'),
        sourceId: 'qq',
        requestedQuality: settings.value.quality,
      ),
    );
    expect(await loading, isTrue);
    await t.pump();
    expect(engine.pauseCount, 2);
    expect(playback.isPlaying, isFalse);
    expect(playback.currentTrack, tracks[1]);
  });

  testWidgets('deadline during native open is serialized after that open', (
    t,
  ) async {
    await initialize();
    await playback.playQueue(tracks);
    final opening = Completer<void>();
    engine.openWait = opening.future;
    final loading = playback.next();
    await t.pump();
    expect(engine.openCount, 2);
    playback.sleepTimer.start(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    opening.complete();
    expect(await loading, isTrue);
    await t.pump();
    expect(playback.isPlaying, isFalse);
    expect(engine.pauseCount, greaterThanOrEqualTo(1));
    expect(playback.sleepTimer.isActive, isFalse);
  });

  testWidgets(
    'deadline while EOF awaits a recommendation batch blocks auto advance',
    (t) async {
      await initialize();
      final batch = Completer<List<QqTrack>>();
      await playback.playQueue([
        tracks.first,
      ], nextRecommendationBatch: (_, _) => batch.future);
      await t.pump();
      expect(playback.continuation.isLoading, isTrue);
      playback.sleepTimer.setFinishCurrentTrack(true);
      playback.sleepTimer.start(const Duration(seconds: 1));
      engine.completeTrack();
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(engine.pauseCount, 1);
      batch.complete([tracks[1]]);
      await t.pump();
      expect(engine.openCount, 1);
      expect(playback.currentTrack, tracks.first);
      expect(playback.isPlaying, isFalse);
      expect(playback.queue.tracks, [tracks.first, tracks[1]]);
    },
  );

  testWidgets(
    'deadline while manual next awaits a recommendation batch blocks advance',
    (t) async {
      await initialize();
      final batch = Completer<List<QqTrack>>();
      await playback.playQueue([
        tracks.first,
      ], nextRecommendationBatch: (_, _) => batch.future);
      await t.pump();
      expect(playback.continuation.isLoading, isTrue);
      playback.sleepTimer.start(const Duration(seconds: 1));
      final moving = playback.next();
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(engine.pauseCount, 1);
      expect(playback.isPlaying, isFalse);

      batch.complete([tracks[1]]);
      await t.pump();
      expect(await moving, isFalse);
      expect(engine.openCount, 1);
      expect(source.calls, hasLength(1));
      expect(playback.currentTrack, tracks.first);
      expect(playback.isPlaying, isFalse);
      expect(playback.queue.tracks, [tracks.first, tracks[1]]);

      expect(await playback.next(), isTrue);
      await t.pump();
      expect(engine.openCount, 2);
      expect(playback.currentTrack, tracks[1]);
      expect(playback.isPlaying, isTrue);
    },
  );

  testWidgets('manual next after a deadline can await a recommendation batch', (
    t,
  ) async {
    await initialize();
    final batch = Completer<List<QqTrack>>();
    await playback.playQueue([
      tracks.first,
    ], nextRecommendationBatch: (_, _) => batch.future);
    playback.sleepTimer.start(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(engine.pauseCount, 1);
    expect(playback.isPlaying, isFalse);
    expect(playback.continuation.isLoading, isTrue);

    final moving = playback.next();
    batch.complete([tracks[1]]);
    await t.pump();
    expect(await moving, isTrue);
    expect(engine.openCount, 2);
    expect(playback.currentTrack, tracks[1]);
    expect(playback.isPlaying, isTrue);
  });

  testWidgets('disposing the playback session cancels its timer', (t) async {
    await initialize();
    await playback.playQueue(tracks);
    playback.sleepTimer.start(const Duration(minutes: 10));
    playback.dispose();
    await t.pump(const Duration(minutes: 10));
    expect(engine.pauseCount, 0);
  });
}
