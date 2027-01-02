import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/audio/mpv_audio_engine.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';

import '../online/playback_fakes.dart';
import '../support/library_fixtures.dart';
import '../support/lx_fixture_range.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakePlaybackSource primary, backup;
  setUp(() {
    primary = FakePlaybackSource('qq');
    backup = FakePlaybackSource('backup')
      ..reply = (_, quality) async => OnlineStream(
        uri: Uri.https('backup.invalid', '/song'),
        sourceId: 'backup',
        requestedQuality: quality,
      );
  });

  OnlinePlaybackController create(
    AudioEngine engine, {
    DiagnosticRecorder? diagnostics,
  }) {
    addTearDown(engine.dispose);
    final sources = MusicSourceRegistry(
      qq: primary,
      thirdPartySources: [
        MusicSourceRegistration(name: 'Backup', resolver: backup),
      ],
    );
    addTearDown(sources.close);
    final settings = OnlinePlaybackSettingsController(
      MemoryPlaybackPreferencesStore()
        ..value = const OnlinePlaybackPreferences(fallbackOrder: ['backup']),
    );
    addTearDown(settings.dispose);
    final playback = OnlinePlaybackController(
      engine: engine,
      diagnostics: diagnostics,
      settings: settings,
      resolver: TrackPlaybackResolver(
        sources: sources,
        matchLocal: (_, _) async => LocalPlaybackResolution(
          status: LocalPlaybackStatus.noMatch,
          reason: LocalPlaybackReason.noCandidates,
          candidates: [],
        ),
        prepareLocal: (file) async => file,
      ),
      confirmLocal: (_, _) async => fail('No local candidates'),
    );
    addTearDown(playback.dispose);
    return playback;
  }

  final first = playbackTrack(1), second = playbackTrack(2);
  Future<void> flush() => Future<void>.delayed(Duration.zero);

  test('only a matching decoder start can publish the next queue', () async {
    final engine = _DeferredEngine();
    final playback = create(engine);
    expect(await playback.playQueue([first]), isTrue);
    final previous = engine.opened.single.uri;
    engine.holdNext = true;
    final next = playback.playQueue([second]);
    await flush();
    engine.starts.add(previous);
    engine.reportError('non-terminal diagnostic log');
    engine.completeTrack();
    await flush();
    expect(playback.isLoading, isTrue);
    expect(playback.currentTrack, first);
    expect(backup.calls, isEmpty);
    engine.faults.add(PlaybackFault.media);
    expect(await next, isTrue);
    expect(playback.currentTrack, second);
    expect(backup.calls, hasLength(1));
    expect(engine.opened.single.uri, contains('backup.invalid'));
  });

  test(
    'a read error reported as EOF while opening continues to the backup',
    () async {
      final engine = _DeferredEngine()..holdNext = true;
      final playback = create(engine);
      final opening = playback.playQueue([first, second]);
      await flush();
      engine.endedWithReadError = true;
      engine.completeTrack();
      expect(await opening, isTrue);
      expect(playback.currentTrack, first);
      expect(playback.error, isNull);
      expect(backup.calls, hasLength(1));
      engine.completeTrack();
      await flush();
      expect(playback.currentTrack, second);
      expect(backup.calls, hasLength(1));
    },
  );

  test(
    'an interrupted EOF keeps the queue and last position until explicit retry',
    () async {
      final engine = _DeferredEngine();
      final diagnostics = DiagnosticRecorder()..setEnabled(true);
      addTearDown(diagnostics.dispose);
      final playback = create(engine, diagnostics: diagnostics);
      expect(await playback.playQueue([first]), isTrue);
      expect(playback.append([second]), 1);
      const point = Duration(seconds: 42);
      engine.positions.add(point);
      await flush();
      engine.endedWithReadError = true;
      engine.completeTrack();
      await flush();
      engine.positions.add(Duration.zero);
      await flush();
      expect(playback.canRetry, isTrue);
      expect(playback.currentTrack, first);
      expect(playback.position, point);
      expect(primary.calls, hasLength(1));
      expect(backup.calls, isEmpty);
      expect(await playback.retry(), isTrue);
      expect(engine.opened.single.uri, contains('backup.invalid'));
      expect(engine.opened.single.start, point);
      expect(playback.queue.tracks, [first, second]);
      expect(playback.error, isNull);
      final log = utf8.decode(diagnostics.export({}).bytes);
      final events = jsonDecode(log)['events'] as List;
      final interruption = events.singleWhere(
        (e) => e['event'] == 'playbackInterrupted',
      );
      expect(interruption['operationId'], 1);
      expect(interruption['reason'], 'media');
      expect(interruption['readError'], isTrue);
      expect(interruption['positionMs'], point.inMilliseconds);
      expect(log, isNot(contains('backup.invalid')));
    },
  );

  test('an audio output fault during open stops source selection', () async {
    final engine = _DeferredEngine();
    final playback = create(engine);
    expect(await playback.playQueue([first]), isTrue);
    engine.holdNext = true;
    final opening = playback.playQueue([second]);
    await flush();
    engine.faults.add(PlaybackFault.audioOutput);
    expect(await opening, isFalse);
    expect(playback.currentTrack, first);
    expect(playback.error, contains('音频输出'));
    expect(backup.calls, isEmpty);
    expect(await playback.retry(), isTrue);
    expect(playback.currentTrack, second);
    expect(backup.calls, isEmpty);
  });

  test(
    'another retry after a failed lookup still resumes the interrupted track',
    () async {
      final engine = _DeferredEngine();
      final playback = create(engine);
      expect(await playback.playQueue([first, second]), isTrue);
      const point = Duration(seconds: 31);
      engine.positions.add(point);
      await flush();
      engine.faults.add(PlaybackFault.media);
      await flush();
      final recovered = backup.reply;
      backup.reply = (_, _) async =>
          throw const OnlineException(OnlineErrorKind.unavailable);
      expect(await playback.retry(), isFalse);
      expect(playback.position, point);
      // The primary is still unavailable when the backup recovers.
      primary.reply = (_, _) async =>
          throw const OnlineException(OnlineErrorKind.transport);
      backup.reply = recovered;
      expect(await playback.retry(), isTrue);
      expect(engine.opened.single.uri, contains('backup.invalid'));
      expect(engine.opened.single.start, point);
      expect(playback.queue.tracks, [first, second]);
    },
  );

  test(
    'silent output cannot erase the fault or blacklist good media',
    () async {
      final engine = _DeferredEngine();
      final playback = create(engine);
      expect(await playback.playQueue([first, second]), isTrue);
      const position = Duration(seconds: 27);
      engine.positions.add(position);
      await flush();
      engine.faults.add(PlaybackFault.audioOutput);
      engine.faults.add(PlaybackFault.media);
      engine.positions.add(const Duration(seconds: 28));
      await flush();
      expect(playback.isPlaying, isFalse);
      expect(engine.pauseCount, 1);
      expect(playback.error, contains('音频输出'));
      expect(await playback.retry(), isTrue);
      expect(engine.opened.single.start, position);
      expect(backup.calls, isEmpty);
      expect(playback.error, isNull);
    },
  );

  testWidgets('a stalled open leaves time for another selected source', (
    tester,
  ) async {
    final engine = _DeferredEngine()..holdNext = true;
    final playback = create(engine);
    final opening = playback.playQueue([first]);
    await tester.pump();
    expect(playback.currentTrack, isNull);
    await tester.pump(const Duration(seconds: 15));
    expect(await opening, isTrue);
    expect(engine.opened.single.uri, contains('backup.invalid'));
    expect(engine.stopCount, 1);
  });

  testWidgets('play reopens the retained song after a late decoder start', (
    tester,
  ) async {
    final engine = _DeferredEngine();
    final playback = create(engine);
    expect(await playback.playQueue([first, second]), isTrue);
    final original = engine.opened.single.uri;
    const point = Duration(seconds: 34);
    engine.positions.add(point);
    await tester.pump();

    backup.reply = (_, _) async =>
        throw const OnlineException(OnlineErrorKind.unavailable);
    engine.holdNext = true;
    final next = playback.next();
    await tester.pump();
    final lateTrack = engine.opened.single;
    expect(lateTrack.uri, isNot(original));
    await tester.pump(const Duration(seconds: 15));
    expect(await next, isFalse);
    expect(engine.stopCount, 1);
    expect(engine.opened, isEmpty);
    engine.reportQueue(
      AudioQueueSnapshot(tracks: [lateTrack], currentIndex: 0),
    );
    engine.starts.add(lateTrack.uri);
    engine.positions.add(const Duration(seconds: 59));
    await tester.pump();
    expect(playback.currentTrack, first);
    expect(playback.canRetry, isTrue);
    expect(playback.position, point);
    expect(playback.isPlaying, isFalse);
    expect(playback.canSeek, isFalse);

    await playback.togglePlay();
    expect(engine.playCount, 0);
    expect(engine.opened.single.uri, original);
    expect(engine.opened.single.start, point);
    expect(playback.queue.tracks, [first, second]);
    expect(playback.currentTrack, first);
    expect(playback.error, isNull);
  });

  testWidgets('retry after a timeout still targets the failed selection', (
    tester,
  ) async {
    final engine = _DeferredEngine();
    final playback = create(engine);
    expect(await playback.playQueue([first, second]), isTrue);
    backup.reply = (_, _) async =>
        throw const OnlineException(OnlineErrorKind.unavailable);
    engine.holdNext = true;
    final next = playback.next();
    await tester.pump();
    await tester.pump(const Duration(seconds: 15));
    expect(await next, isFalse);
    expect(playback.currentTrack, first);
    expect(await playback.retry(), isTrue);
    expect(playback.currentTrack, second);
    expect(engine.opened.single.title, second.title);
  });

  test(
    'a new selection cancels the outstanding decoder wait immediately',
    () async {
      final engine = _DeferredEngine()..holdNext = true;
      final playback = create(engine);
      final firstOpen = playback.playQueue([first]);
      await flush();
      final secondOpen = playback.playQueue([second]);
      expect(await firstOpen.timeout(const Duration(seconds: 1)), isFalse);
      expect(await secondOpen, isTrue);
      expect(playback.currentTrack, second);
      expect(backup.calls, isEmpty);
    },
  );

  test(
    'mpv accepts the load command before rejecting the file, then plays the selected backup',
    () async {
      MpvAudioKit.ensureInitialized();
      final player = Player(
        configuration: const PlayerConfiguration(
          autoPlay: false,
          resumePlayback: false,
        ),
      );
      final engine = MpvAudioEngine(player: player);
      final playback = create(engine);
      await player.setRawProperty('ao', 'null');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requested = Completer<void>();
      final release = Completer<void>();
      server.listen((request) async {
        if (!requested.isCompleted) requested.complete();
        await release.future;
        if (request.uri.path == '/next.wav') {
          final bytes = WaveFixtureTransport().bytes;
          request.response
            ..headers.contentType = ContentType('audio', 'wav')
            ..contentLength = bytes.length
            ..add(bytes);
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      primary.reply = (track, quality) async => OnlineStream(
        uri: Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: server.port,
          path: track == first ? '/missing.mp3' : '/next.wav',
          query: 'token=fixture',
        ),
        sourceId: 'qq',
        requestedQuality: quality,
      );
      backup.reply = (_, quality) async => ControlledOnlineStream(
        uri: Uri.parse('motif-controlled:backup/1'),
        sourceId: 'backup',
        requestedQuality: quality,
        input: await FixtureWave.open(
          lxFixtureWaveUrl,
          WaveFixtureTransport(),
          PcmCancellation(),
        ),
        owner: PcmCancellation(),
      );
      final opening = playback.playQueue([first, second]);
      try {
        await requested.future.timeout(const Duration(seconds: 5));
        expect(playback.currentTrack, isNull);
        expect(playback.isLoading, isTrue);
      } finally {
        release.complete();
      }
      expect(await opening.timeout(const Duration(seconds: 8)), isTrue);
      expect(backup.calls, hasLength(1));
      await engine.position
          .firstWhere((p) => p > const Duration(milliseconds: 30))
          .timeout(const Duration(seconds: 5));
      expect(playback.currentTrack, first);
      expect(playback.error, isNull);
      expect(await playback.next().timeout(const Duration(seconds: 8)), isTrue);
      expect(playback.currentTrack, second);
      expect(backup.calls, hasLength(1));
      expect(playback.error, isNull);
    },
    skip:
        !(Platform.isWindows || Platform.isLinux) ||
        !const bool.fromEnvironment('MOTIF_LX_NATIVE_TEST'),
  );
}

class _DeferredEngine extends FakeAudioEngine
    implements PlaybackFaultAudioEngine, PlaybackStartAudioEngine {
  final starts = StreamController<String>.broadcast();
  final faults = StreamController<PlaybackFault>.broadcast();
  final positions = StreamController<Duration>.broadcast();
  bool holdNext = false;
  @override
  bool endedWithReadError = false;
  @override
  Stream<Duration> get position => positions.stream;
  @override
  Stream<PlaybackFault> get playbackFaults => faults.stream;
  @override
  Stream<String> get playbackStarts => starts.stream;

  @override
  Future<void> openQueue(List<AudioTrack> tracks) async {
    endedWithReadError = false;
    await super.openQueue(tracks);
    if (!holdNext) starts.add(tracks.single.uri);
    holdNext = false;
  }

  @override
  Future<void> dispose() async {
    await starts.close();
    await faults.close();
    await positions.close();
    await super.dispose();
  }
}
