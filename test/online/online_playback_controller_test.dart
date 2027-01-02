import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/recommendation_queue.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../support/library_fixtures.dart';
import 'playback_fakes.dart';

void main() {
  late _EventEngine engine;
  late FakePlaybackSource qq;
  late FakePlaybackSource custom;
  late OnlinePlaybackSettingsController settings;
  late OnlinePlaybackController playback;
  late DiagnosticRecorder diagnostics;
  late bool foreground;
  late Completer<LocalPlaybackChoice?> choice;
  late Future<LocalPlaybackResolution> Function(QqTrack) match;

  LocalPlaybackResolution noMatch() => LocalPlaybackResolution(
    status: LocalPlaybackStatus.noMatch,
    reason: LocalPlaybackReason.noCandidates,
    candidates: [],
  );

  setUp(() async {
    engine = _EventEngine();
    qq = FakePlaybackSource('qq');
    custom = FakePlaybackSource('custom');
    settings = OnlinePlaybackSettingsController(
      MemoryPlaybackPreferencesStore(),
    );
    await settings.initialize();
    match = (_) async => noMatch();
    diagnostics = DiagnosticRecorder();
    foreground = true;
    choice = Completer<LocalPlaybackChoice?>();
    playback = OnlinePlaybackController(
      engine: engine,
      diagnostics: diagnostics,
      settings: settings,
      resolver: TrackPlaybackResolver(
        sources: MusicSourceRegistry(
          qq: qq,
          thirdPartySources: [
            MusicSourceRegistration(name: 'Custom', resolver: custom),
          ],
        ),
        matchLocal: (track, _) => match(track),
        prepareLocal: (file) async => file,
      ),
      canConfirmLocal: () => foreground,
      confirmLocal: (_, _) => choice.future,
    );
  });

  tearDown(() async {
    playback.dispose();
    playback.resolver.sources.close();
    settings.dispose();
    diagnostics.dispose();
    await engine.dispose();
  });

  test(
    'resolves only the current URL and resolves the next song on demand',
    () async {
      final tracks = List.generate(3, (i) => playbackTrack(i + 1));
      expect(await playback.playQueue(tracks), isTrue);
      expect(qq.calls, hasLength(1));
      expect(playback.queue.tracks, hasLength(3));
      expect(engine.opened, hasLength(1));

      expect(await playback.next(), isTrue);
      expect(qq.calls, hasLength(2));
      expect(playback.currentTrack?.identity, tracks[1].identity);
      expect(playback.queue.currentIndex, 1);
      expect(engine.opened.single.title, tracks[1].title);
    },
  );

  test(
    'failed replacement preserves the previous queue and can be retried',
    () async {
      final first = playbackTrack(1);
      final second = playbackTrack(2);
      await playback.playQueue([first]);
      qq.reply = (_, _) async =>
          throw const OnlineException(OnlineErrorKind.unavailable);
      expect(await playback.playQueue([second]), isFalse);
      expect(playback.currentTrack?.identity, first.identity);
      expect(playback.queue.tracks.single.identity, first.identity);
      expect(engine.openCount, 1);
      expect(
        playback.error,
        const OnlineException(OnlineErrorKind.unavailable).toString(),
      );

      qq.reply = null;
      expect(await playback.retry(), isTrue);
      expect(playback.currentTrack?.identity, second.identity);
      expect(playback.error, isNull);
    },
  );

  test('an opted-in fixed catalog plays beyond 200; radio keeps its bounded window', () async {
    final tracks = List.generate(240, playbackTrack);
    expect(
      await playback.playQueue(
        tracks,
        startIndex: 220,
        allowLargeCatalog: true,
      ),
      isTrue,
    );
    expect(playback.queue.tracks, tracks);
    expect(playback.currentTrack, tracks[220]);
    expect(qq.calls, hasLength(1));
    expect(await playback.next(), isTrue);
    expect(playback.currentTrack, tracks[221]);

    expect(
      await playback.playQueue(
        tracks,
        allowLargeCatalog: true,
        nextRecommendationBatch: (_, _) async => [],
      ),
      isFalse,
    );
    expect(playback.queue.tracks, tracks);
    expect(qq.calls, hasLength(2));
    expect(await playback.playQueue([playbackTrack(999)]), isTrue);
    expect(playback.queue.maxTracks, RecommendationQueue.defaultMaxTracks);
  });

  test('large catalog capacity stays bounded and append retains visible identities', () async {
    final tracks = List.generate(1500, playbackTrack);
    expect(await playback.playQueue(tracks, allowLargeCatalog: true), isTrue);
    expect(playback.append([playbackTrack(1500)]), 1);
    expect(playback.append([tracks.first]), 0);
    final tooMany = List.generate(
      RecommendationQueue.catalogMaxTracks + 1,
      playbackTrack,
    );
    expect(await playback.playQueue(tooMany, allowLargeCatalog: true), isFalse);
    expect(playback.queue.tracks, hasLength(1501));
    expect(playback.currentTrack, tracks.first);
    expect(qq.calls, hasLength(1));
  });

  test(
    'appending a fixed catalog fills an empty queue without resolving songs',
    () {
      final tracks = List.generate(240, playbackTrack);
      expect(playback.append(tracks, allowLargeCatalog: true), 240);
      expect(playback.queue.tracks, tracks);
      expect(playback.queue.maxTracks, RecommendationQueue.catalogMaxTracks);
      expect(playback.append(tracks, allowLargeCatalog: true), 0);
      expect(playback.currentTrack, isNull);
      expect(engine.openCount, 0);
      expect(qq.calls, isEmpty);
    },
  );

  test('fixed catalog append preserves playback and counts unique songs before limiting', () async {
    final original = List.generate(3, playbackTrack);
    await playback.playQueue(original, startIndex: 1);
    final incoming = List.generate(240, (i) => playbackTrack(i + 3));
    expect(
      playback.append([
        ...List.filled(240, original.first),
        ...incoming,
      ], allowLargeCatalog: true),
      240,
    );
    expect(playback.queue.tracks, [...original, ...incoming]);
    expect(playback.queue.currentIndex, 1);
    expect(playback.currentTrack, original[1]);
    expect(engine.openCount, 1);
    expect(qq.calls, hasLength(1));
  });

  test('fixed catalog append caps the combined queue at 10000', () async {
    final original = List.generate(20, playbackTrack);
    await playback.playQueue(original);
    expect(
      playback.append(
        List.generate(10001, (i) => playbackTrack(i + 20)),
        allowLargeCatalog: true,
      ),
      9980,
    );
    expect(playback.queue.tracks, hasLength(10000));
    expect(playback.queue.tracks.first, original.first);
    expect(playback.queue.tracks.last.mid, 'songMid9999');
    expect(playback.append([playbackTrack(20000)]), 0);
    expect(playback.currentTrack, original.first);
    expect(engine.openCount, 1);
  });

  test('fixed append cancels radio continuation and a new radio restores its budget', () async {
    final original = List.generate(20, playbackTrack);
    final batch = Completer<List<QqTrack>>();
    await playback.playQueue(
      original,
      startIndex: 14,
      nextRecommendationBatch: (_, _) => batch.future,
    );
    final loading = playback.continuation.check();
    await Future<void>.delayed(Duration.zero);
    expect(playback.continuation.isLoading, isTrue);
    expect(
      playback.append(
        List.generate(240, (i) => playbackTrack(i + 20)),
        allowLargeCatalog: true,
      ),
      240,
    );
    batch.complete([playbackTrack(20000)]);
    await loading;
    expect(playback.continuation.isActive, isFalse);
    expect(playback.queue.tracks, hasLength(260));
    expect(playback.queue.tracks.first, original.first);
    expect(playback.currentTrack, original[14]);
    await playback.playQueue(
      original,
      nextRecommendationBatch: (_, _) async => [],
    );
    expect(playback.queue.maxTracks, RecommendationQueue.defaultMaxTracks);
    expect(playback.continuation.isActive, isTrue);
  });

  test('old engine error while resolving does not poison successful playback or EOF', () async {
    await playback.playQueue([playbackTrack(1)]);
    final lookup = Completer<LocalPlaybackResolution>();
    match = (_) => lookup.future;
    final opening = playback.playQueue([playbackTrack(2), playbackTrack(3)]);
    engine.reportError('old native event');
    await Future<void>.delayed(Duration.zero);
    lookup.complete(noMatch());
    expect(await opening, isTrue);
    expect(playback.error, isNull);
    engine.completeTrack();
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack?.mid, 'songMid3');
  });

  void useDistinctBackup() {
    custom.reply = (_, quality) async => OnlineStream(
      uri: Uri.https('backup.invalid', '/secret'),
      sourceId: custom.sourceId,
      requestedQuality: quality,
    );
  }

  for (final signal in [false, true]) {
    test(
      'native open failure continues once on the selected backup (event=$signal)',
      () async {
        diagnostics.setEnabled(true);
        useDistinctBackup();
        await settings.save(
          signal
              ? const OnlinePlaybackPreferences(fallbackOrder: ['custom'])
              : const OnlinePlaybackPreferences(fallbackSourceId: 'custom'),
        );
        var matches = 0;
        match = (_) async {
          matches++;
          return noMatch();
        };
        final attempts = <String>[];
        engine.beforeOpen = (track) async {
          attempts.add(Uri.parse(track.uri).host);
          if (attempts.length > 1) return;
          if (!signal) throw StateError('private decoder details');
          engine.reportError('private decoder details');
          await Future<void>.delayed(Duration.zero);
        };
        final song = playbackTrack(1);
        expect(await playback.playQueue([song]), isTrue);
        expect(attempts, ['audio.example', 'backup.invalid']);
        expect(matches, 1);
        expect(qq.calls, hasLength(1));
        expect(custom.calls, hasLength(1));
        expect(playback.currentTrack, song);
        expect(playback.error, isNull);
        final log = utf8.decode(diagnostics.export({}).bytes);
        for (final secret in [
          'audio.example',
          'private decoder details',
          'secret',
          'songMid1',
        ]) {
          expect(log, isNot(contains(secret)));
        }
        final events = jsonDecode(log)['events'] as List;
        expect(events.every((e) => e['operationId'] == 1), isTrue);
        expect(
          events.map((e) => e['event']),
          containsAllInOrder([
            'engineOpening',
            'engineOpenFailed',
            'sourceFallback',
            'engineOpening',
            'playbackReady',
          ]),
        );
        expect(
          events.where((e) => e['event'] == 'playbackReady'),
          hasLength(1),
        );
      },
    );
  }

  test(
    'a second provider returning the same failed URL cannot reopen it',
    () async {
      await settings.save(
        const OnlinePlaybackPreferences(fallbackOrder: ['custom']),
      );
      engine.openError = StateError('cannot play');
      expect(await playback.playQueue([playbackTrack(1)]), isFalse);
      expect(qq.calls, hasLength(1));
      expect(custom.calls, hasLength(1));
      expect(engine.openCount, 1);
      expect(playback.currentTrack, isNull);
      expect(playback.canRetry, isTrue);
    },
  );

  test(
    'a decoder event alone cannot commit a failed queue replacement',
    () async {
      final old = playbackTrack(1);
      await playback.playQueue([old]);
      engine.beforeOpen = (_) async {
        engine.reportError('decoder error');
        await Future<void>.delayed(Duration.zero);
      };
      expect(await playback.playQueue([playbackTrack(2)]), isFalse);
      expect(playback.currentTrack, old);
      expect(playback.queue.tracks, [old]);
      expect(custom.calls, isEmpty);
      expect(playback.canRetry, isTrue);
    },
  );

  test('a cancelled or protected engine open cannot switch sources', () async {
    await settings.save(
      const OnlinePlaybackPreferences(fallbackOrder: ['custom']),
    );
    for (final error in [
      const PcmCancelled(),
      const OnlineException(OnlineErrorKind.certificate),
      const OnlineException(OnlineErrorKind.sessionChanged),
      const OnlineException(OnlineErrorKind.rateLimited),
    ]) {
      engine.openError = error;
      expect(await playback.playQueue([playbackTrack(1)]), isFalse);
      expect(custom.calls, isEmpty);
    }
  });

  test(
    'a superseded open cannot retry or overwrite a newer play request',
    () async {
      await settings.save(
        const OnlinePlaybackPreferences(fallbackOrder: ['custom']),
      );
      final entered = Completer<void>(), release = Completer<void>();
      engine.beforeOpen = (track) async {
        if (track.title != 'Song 1') return;
        entered.complete();
        await release.future;
        throw StateError('late decoder error');
      };
      final old = playback.playQueue([playbackTrack(1)]);
      await entered.future;
      final next = playback.playQueue([playbackTrack(2)]);
      release.complete();
      expect(await old, isFalse);
      expect(await next, isTrue);
      expect(playback.currentTrack?.mid, 'songMid2');
      expect(custom.calls, isEmpty);
      expect(playback.error, isNull);
    },
  );

  test('retry after a native interruption skips the failed URL and restores safe progress', () async {
    useDistinctBackup();
    await settings.save(
      const OnlinePlaybackPreferences(fallbackOrder: ['custom']),
    );
    expect(await playback.playQueue([playbackTrack(1)]), isTrue);
    engine.positions.add(const Duration(seconds: 36));
    await Future<void>.delayed(Duration.zero);
    engine.reportError('native error');
    await Future<void>.delayed(Duration.zero);
    expect(await playback.retry(), isTrue);
    expect(engine.opened.single.uri, contains('backup.invalid'));
    expect(engine.opened.single.start, const Duration(seconds: 36));
    expect(playback.position, const Duration(seconds: 36));
    expect(playback.error, isNull);
  });

  for (final hasBackup in [false, true]) {
    test(
      'an interrupted stable URL can resume after network recovery (backup=$hasBackup)',
      () async {
        await settings.save(
          OnlinePlaybackPreferences(
            fallbackOrder: [if (hasBackup) 'custom'],
            rememberPosition: false,
          ),
        );
        final url = Uri.https('audio.example', '/stable');
        final cdn = Uri.https('cdn.example', '/song');
        qq.reply = (_, quality) async => OnlineStream(
          uri: cdn,
          media: PlaybackMedia(url, resolved: cdn),
          sourceId: 'qq',
          requestedQuality: quality,
        );
        custom.reply = (_, _) async =>
            throw const OnlineException(OnlineErrorKind.transport);
        final song = playbackTrack(1), other = playbackTrack(2);
        expect(await playback.playQueue([song]), isTrue);
        const point = Duration(seconds: 28);
        engine.positions.add(point);
        engine.reportError('connection lost');
        await Future<void>.delayed(Duration.zero);
        if (hasBackup) {
          expect(await playback.retry(), isFalse);
          expect(custom.calls, hasLength(1));
          expect(engine.openCount, 1);
          expect(playback.canRetry, isTrue);
        }
        playback.append([other]);
        expect(await playback.retry(), isTrue);
        expect(engine.opened.single.uri, cdn.toString());
        expect(engine.opened.single.start, point);
        expect(playback.queue.tracks, [song, other]);
        expect(playback.error, isNull);
      },
    );
  }

  test(
    'external replacement clears the failed request and its retry',
    () async {
      qq.reply = (_, _) async =>
          throw const OnlineException(OnlineErrorKind.unavailable);
      expect(await playback.playQueue([playbackTrack(1)]), isFalse);
      await engine.openQueue([
        const AudioTrack(uri: 'file:///local.mp3', title: 'Local'),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(playback.currentTitle, 'Local');
      expect(playback.error, isNull);
      expect(await playback.retry(), isFalse);
      expect(qq.calls, hasLength(1));
    },
  );

  test(
    'current native failure blocks false EOF; moving media can recover',
    () async {
      await playback.playQueue([playbackTrack(1), playbackTrack(2)]);
      engine.reportError('current');
      await Future<void>.delayed(Duration.zero);
      expect(playback.error, isNotNull);
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      expect(playback.currentTrack?.mid, 'songMid1');
      await engine.play();
      await Future<void>.delayed(Duration.zero);
      engine.positions.add(const Duration(seconds: 1));
      await Future<void>.delayed(Duration.zero);
      expect(playback.error, isNull);
    },
  );

  test(
    'progress on the retained song does not dismiss a failed replacement',
    () async {
      await playback.playQueue([playbackTrack(1), playbackTrack(2)]);
      qq.reply = (_, _) async =>
          throw const OnlineException(OnlineErrorKind.unavailable);
      expect(await playback.playQueue([playbackTrack(3)]), isFalse);
      engine.positions.add(const Duration(seconds: 1));
      await Future<void>.delayed(Duration.zero);
      expect(playback.isPlaying, isTrue);
      expect(playback.error, isNotNull);
      qq.reply = null;
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      expect(playback.currentTrack?.mid, 'songMid2');
      expect(playback.error, isNull);
    },
  );

  test(
    'late seek failure cannot report against a newer track intent',
    () async {
      await playback.playQueue([playbackTrack(1)]);
      engine.seekGate = Completer<void>();
      final seeking = playback.seek(const Duration(seconds: 1));
      await engine.seekStarted.future;
      final lookup = Completer<LocalPlaybackResolution>();
      match = (_) => lookup.future;
      final replacing = playback.playQueue([playbackTrack(2)]);
      engine.seekGate!.completeError(StateError('old seek'));
      await seeking;
      expect(playback.error, isNull);
      lookup.complete(noMatch());
      expect(await replacing, isTrue);
      expect(playback.error, isNull);
    },
  );

  test(
    'new selection cancels stale matching before it requests a URL',
    () async {
      final lookup = Completer<LocalPlaybackResolution>();
      match = (track) =>
          track.mid == 'songMid1' ? lookup.future : Future.value(noMatch());
      final first = playback.playQueue([playbackTrack(1)]);
      await Future<void>.delayed(Duration.zero);
      expect(await playback.playQueue([playbackTrack(2)]), isTrue);
      lookup.complete(noMatch());
      expect(await first, isFalse);
      expect(qq.calls.single.$1.mid, 'songMid2');
      expect(engine.openCount, 1);
    },
  );

  test('selection from the unified backup editor reaches the player without a mode switch', () async {
    await settings.save(
      OnlinePlaybackPreferences.fromJson({
        'version': 3,
        'quality': 'high',
        'preferredSourceId': 'qq',
        'fallbackOrder': ['missing', 'custom'],
      }),
    );
    qq.reply = (_, _) async =>
        throw const OnlineException(OnlineErrorKind.unavailable);
    final track = playbackTrack(1);
    expect(await playback.playQueue([track]), isTrue);
    expect(qq.calls, [(track, OnlineQuality.high)]);
    expect(custom.calls, [(track, OnlineQuality.high)]);
    expect(engine.openCount, 1);
  });

  test('fallback and native opening share a playback ID without exposing track identity', () async {
    diagnostics.setEnabled(true);
    await settings.save(
      const OnlinePlaybackPreferences(fallbackSourceId: 'custom'),
    );
    qq.reply = (_, _) async =>
        throw const OnlineException(OnlineErrorKind.unavailable);
    expect(await playback.playQueue([playbackTrack(1)]), isTrue);
    final log = utf8.decode(
      diagnostics.export({
        DiagnosticSection.playback: playback.diagnosticSnapshot(),
      }).bytes,
    );
    final events = (jsonDecode(log) as Map)['events'] as List;
    expect(events.map((event) => event['event']), [
      'playbackRequested',
      'localMatch',
      'sourceRequest',
      'sourceFailure',
      'sourceFallback',
      'sourceRequest',
      'sourceReady',
      'engineOpening',
      'playbackReady',
    ]);
    expect(events.every((event) => event['operationId'] == 1), isTrue);
    expect(events[2]['source'], 'qq');
    expect(events[4]['source'], 'other');
    expect(events[4]['sourceIndex'], 2);
    expect(log, isNot(contains('songMid1')));
    expect(log, isNot(contains('audio.example')));
    expect(log, isNot(contains('custom')));
  });

  test('local-only repeat keeps a queued catalog song, and list loop hands off to it', () async {
    await playback.playLocal(playbackFile(1));
    final local = playback.localQueueTrack!;
    await playback.cycleMode();
    playback.append([playbackTrack(2)]);
    for (var i = 0; i < 2; i++) {
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      expect(playback.localQueueTrack?.uri, local.uri);
      expect(playback.queue.tracks.single.mid, 'songMid2');
    }
    expect(engine.openCount, 3);
    expect(qq.calls, isEmpty);
    await playback.cycleMode();
    await playback.cycleMode();
    engine.completeTrack();
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack?.mid, 'songMid2');
    expect(playback.localQueueTrack, isNull);
  });
  test('list loop wraps in both directions, repeat-one applies to EOF but not media keys', () async {
    final tracks = [playbackTrack(1), playbackTrack(2), playbackTrack(3)];
    await playback.playQueue(tracks);
    expect(playback.mode, PlaybackMode.listLoop);
    expect(await playback.previous(), isTrue);
    expect(playback.currentTrack, tracks.last);
    engine.completeTrack();
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack, tracks.first);
    expect(await playback.cycleMode(), isTrue);
    expect(playback.mode, PlaybackMode.repeatOne);
    final opens = engine.openCount;
    engine.completeTrack();
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack, tracks.first);
    expect(engine.openCount, opens + 1);
    engine.requestNavigation(AudioQueueNavigation.next);
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack, tracks[1]);
    await playback.previous();
    expect(playback.currentTrack, tracks.first);
  });
  test('shuffle visits each identity once, previous retraces next, and keeps the displayed queue intact', () async {
    final tracks = List.generate(8, (i) => playbackTrack(i + 1));
    await playback.playQueue(tracks, startIndex: 2);
    await playback.cycleMode();
    await playback.cycleMode();
    expect(playback.mode, PlaybackMode.shuffle);
    final visited = <String>{playback.currentTrack!.mid};
    for (var i = 1; i < tracks.length; i++) {
      final from = playback.currentTrack;
      await playback.next();
      final to = playback.currentTrack;
      expect(visited.add(to!.mid), isTrue);
      await playback.previous();
      expect(playback.currentTrack, from);
      await playback.next();
      expect(playback.currentTrack, to);
    }
    engine.completeTrack();
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack, tracks[2]);
    expect(playback.queue.tracks, tracks);
    expect(
      OnlinePlaybackPreferences.fromJson(settings.value.toJson()).mode,
      PlaybackMode.shuffle,
    );
    expect(
      settings.value.copyWith(preloadNext: false).mode,
      PlaybackMode.shuffle,
    );
    await playback.cycleMode();
    expect(playback.mode, PlaybackMode.listLoop);
    expect(
      OnlinePlaybackPreferences.fromJson({
        ...settings.value.toJson(),
        'mode': 'future',
      }).mode,
      PlaybackMode.listLoop,
    );
  });
  test('selecting a previous entry while an append trims the queue commits the selected identity', () async {
    final original = List.generate(200, (i) => playbackTrack(i + 1));
    await playback.playQueue(original, startIndex: 195);
    final lookup = Completer<LocalPlaybackResolution>();
    match = (_) => lookup.future;
    final selecting = playback.select(1);
    await Future<void>.delayed(Duration.zero);
    expect(
      playback.append(List.generate(10, (i) => playbackTrack(201 + i))),
      1,
    );
    lookup.complete(noMatch());
    expect(await selecting, isTrue);
    expect(playback.currentTrack, original[1]);
    expect(playback.queue.tracks[playback.queue.currentIndex], original[1]);
    expect(playback.queue.tracks, hasLength(200));
  });
  LocalPlaybackResolution ambiguous() => LocalPlaybackResolution(
    status: LocalPlaybackStatus.needsConfirmation,
    reason: LocalPlaybackReason.conflictingMetadata,
    candidates: [playbackFile(2)],
  );

  test('failure opening an explicitly chosen local file cannot start an online retry', () async {
    await settings.save(
      const OnlinePlaybackPreferences(fallbackOrder: ['custom']),
    );
    match = (_) async => ambiguous();
    choice.complete(const LocalPlaybackChoice.file(2));
    engine.openError = StateError('local failure');
    expect(await playback.playQueue([playbackTrack(1)]), isFalse);
    expect(qq.calls, isEmpty);
    expect(custom.calls, isEmpty);
  });

  test(
    'screen off during local lookup lets EOF and media keys continue online',
    () async {
      final tracks = List.generate(3, (i) => playbackTrack(i + 1));
      await playback.playQueue(tracks);
      final lookup = Completer<LocalPlaybackResolution>();
      match = (_) => lookup.future;
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      expect(playback.needsPlaybackWakeLock, isTrue);
      foreground = false;
      lookup.complete(ambiguous());
      await Future<void>.delayed(Duration.zero);
      expect(playback.currentTrack, tracks[1]);
      expect(playback.isLoading, isFalse);
      engine.requestNavigation(AudioQueueNavigation.next);
      await Future<void>.delayed(Duration.zero);
      expect(playback.currentTrack, tracks[2]);
      expect(qq.calls, hasLength(3));
    },
  );

  test(
    'a foreground version choice alone does not keep the CPU awake',
    () async {
      await playback.playQueue([playbackTrack(1), playbackTrack(2)]);
      match = (_) async => ambiguous();
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      expect(playback.isLoading, isTrue);
      expect(playback.needsPlaybackWakeLock, isFalse);
      expect(qq.calls, hasLength(1));
      choice.complete(const LocalPlaybackChoice.file(2));
      await Future<void>.delayed(Duration.zero);
      expect(engine.opened.single.uri, playbackFile(2).location.locator);
      expect(playback.needsPlaybackWakeLock, isTrue);
    },
  );

  test('each native completion lazily advances one catalog entry', () async {
    await playback.playQueue(List.generate(3, (i) => playbackTrack(i + 1)));
    engine.completeTrack();
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack?.mid, 'songMid2');
    expect(qq.calls, hasLength(2));
    engine.completeTrack();
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack?.mid, 'songMid3');
    expect(qq.calls, hasLength(3));
  });

  test('disposing during URL resolution prevents a late native open', () async {
    final response = Completer<OnlineStream>();
    qq.reply = (_, _) => response.future;
    final opening = playback.playQueue([playbackTrack(1)]);
    await Future<void>.delayed(Duration.zero);
    playback.dispose();
    response.complete(
      OnlineStream(
        uri: Uri.https('audio.example', '/song.mp3'),
        sourceId: 'qq',
        requestedQuality: OnlineQuality.standard,
      ),
    );
    expect(await opening, isFalse);
    expect(engine.openCount, 0);
  });

  test(
    'Android leaves artwork to the local release and keeps online covers',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final track = QqTrack(
        mid: 'songMid1',
        title: 'Song 1',
        artists: ['Artist'],
        album: 'Online release',
        albumMid: 'albumMid1',
      );
      expect(await playback.playQueue([track]), isTrue);
      expect(track.artwork, isNotNull);
      expect(engine.opened.single.artwork, track.artwork);
      expect(engine.opened.single.isCatalogStream, isTrue);
      final file = playbackFile(1);
      match = (_) async => LocalPlaybackResolution(
        status: LocalPlaybackStatus.selected,
        reason: LocalPlaybackReason.uniqueVersion,
        candidates: [file],
        selected: file,
      );
      expect(await playback.playQueue([track]), isTrue);
      expect(engine.opened.single.uri, file.location.locator);
      expect(engine.opened.single.artwork, isNull);
      expect(engine.opened.single.isCatalogStream, isFalse);
    },
  );

  test(
    'verified local playback opens its locator without any URL request',
    () async {
      final file = playbackFile(1);
      match = (_) async => LocalPlaybackResolution(
        status: LocalPlaybackStatus.selected,
        reason: LocalPlaybackReason.uniqueVersion,
        candidates: [file],
        selected: file,
      );
      expect(await playback.playQueue([playbackTrack(1)]), isTrue);
      expect(engine.opened.single.uri, file.location.locator);
      expect(qq.calls, isEmpty);
      expect(custom.calls, isEmpty);
    },
  );

  test(
    'replacing a recommendation queue drops the old pending batch',
    () async {
      final batch = Completer<List<QqTrack>>();
      await playback.playQueue(
        List.generate(20, (i) => playbackTrack(i + 1)),
        startIndex: 14,
        nextRecommendationBatch: (_, _) => batch.future,
      );
      final loading = playback.continuation.check();
      await Future<void>.delayed(Duration.zero);
      await playback.playQueue([playbackTrack(100)]);
      batch.complete(List.generate(20, (i) => playbackTrack(i + 21)));
      await loading;
      expect(playback.queue.tracks.single.mid, 'songMid100');
      expect(playback.continuation.isActive, isFalse);
    },
  );

  test(
    'saved source priority and requested quality are used at playback',
    () async {
      await settings.save(
        const OnlinePlaybackPreferences(
          preferredSourceId: 'custom',
          fallbackSourceId: 'qq',
          quality: OnlineQuality.lossless,
        ),
      );
      expect(await playback.playQueue([playbackTrack(1)]), isTrue);
      expect(qq.calls, isEmpty);
      expect(custom.calls.single.$2, OnlineQuality.lossless);
    },
  );

  test('opening the prototype releases pending catalog work', () async {
    final response = Completer<OnlineStream>();
    qq.reply = (_, _) => response.future;
    final opening = playback.playQueue([playbackTrack(1)]);
    await Future<void>.delayed(Duration.zero);
    playback.releaseCatalogQueue();
    await engine.openQueue([
      const AudioTrack(uri: 'file:///C:/sample.mp3', title: 'External'),
    ]);
    response.complete(
      OnlineStream(
        uri: Uri.https('audio.example', '/song.mp3'),
        sourceId: 'qq',
        requestedQuality: OnlineQuality.standard,
      ),
    );
    expect(await opening, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTitle, 'External');
    expect(engine.openCount, 1);
  });
  test(
    'a waiting old next command cannot skip a song in a replacement queue',
    () async {
      final batch = Completer<List<QqTrack>>();
      await playback.playQueue([
        playbackTrack(1),
      ], nextRecommendationBatch: (_, _) => batch.future);
      final moving = playback.next();
      await Future<void>.delayed(Duration.zero);
      await playback.playQueue([playbackTrack(100), playbackTrack(101)]);
      batch.complete([playbackTrack(2)]);
      expect(await moving, isFalse);
      expect(playback.currentTrack?.mid, 'songMid100');
      expect(qq.calls, hasLength(2));
    },
  );

  test(
    'a one-item list loops at EOF and resolves its playback URL again',
    () async {
      await playback.playQueue([playbackTrack(1)]);
      engine.completeTrack();
      await Future<void>.delayed(Duration.zero);
      expect(playback.currentTrack?.mid, 'songMid1');
      expect(qq.calls, hasLength(2));
      expect(engine.openCount, 2);
    },
  );
  test('native media navigation uses the catalog queue rather than one native entry', () async {
    await playback.playQueue([playbackTrack(1), playbackTrack(2)]);
    expect(engine.applicationNavigation, isTrue);
    engine.requestNavigation(AudioQueueNavigation.next);
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack?.mid, 'songMid2');
    engine.requestNavigation(AudioQueueNavigation.previous);
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack?.mid, 'songMid1');
    expect(qq.calls, hasLength(3));
    expect(engine.opened.single.artist, 'Artist');
    expect(engine.opened.single.album, 'Album');
  });
}

class _EventEngine extends FakeAudioEngine {
  Future<void> Function(AudioTrack)? beforeOpen;
  @override
  Future<void> openQueue(List<AudioTrack> tracks) async {
    if (beforeOpen case final hook?) await hook(tracks.single);
    await super.openQueue(tracks);
  }

  final positions = StreamController<Duration>.broadcast();
  final seekStarted = Completer<void>();
  Completer<void>? seekGate;
  @override
  Stream<Duration> get position => positions.stream;
  @override
  Future<void> seek(Duration position) async {
    if (seekGate case final gate?) {
      seekStarted.complete();
      await gate.future;
    }
  }

  @override
  Future<void> dispose() async {
    await positions.close();
    await super.dispose();
  }
}
