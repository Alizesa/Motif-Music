import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';

import 'package:motif/audio/mpv_audio_engine.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';

void main() {
  late RecordingPlayer player;
  late MpvAudioEngine engine;

  setUp(() {
    player = RecordingPlayer();
    engine = MpvAudioEngine(player: player);
  });

  test(
    'preamp uses native dB gain and preserves the accepted EQ chain',
    () async {
      await engine.setEqualizer([3, ...List<double>.filled(9, 0)]);
      await engine.setPreamp(-6);

      expect(player.gainWrites, [-6]);
      expect(player.effectsWrites, hasLength(1));
      expect(player.effectsWrites.single.whereType<RawAudioEffect>(), isEmpty);
    },
  );

  test('preamp accepts both limits and resets to unity at zero dB', () async {
    for (final gain in [-12.0, 12.0, 0.0]) {
      await engine.setPreamp(gain);
    }

    expect(player.gainWrites, [-12, 12, 0]);
    expect(player.effectsWrites, isEmpty);
  });

  test('invalid preamp values are rejected before any player write', () async {
    for (final gain in [
      -12.1,
      12.1,
      double.nan,
      double.negativeInfinity,
      double.infinity,
    ]) {
      await expectLater(engine.setPreamp(gain), throwsRangeError);
    }

    expect(player.gainWrites, isEmpty);
    expect(player.effectsWrites, isEmpty);
  });

  test('changing or flattening EQ preserves the independent preamp', () async {
    await engine.setPreamp(6);
    await engine.setEqualizer([3, ...List<double>.filled(9, 0)]);
    await engine.setEqualizer(List<double>.filled(10, 0));

    expect(player.gainWrites, [6]);
    expect(player.effectsWrites, hasLength(2));
    for (final effects in player.effectsWrites) {
      expect(effects, hasLength(10));
      expect(effects.every((effect) => effect is EqualizerEffect), isTrue);
      expect(
        effects.cast<EqualizerEffect>().map((effect) => effect.frequency),
        equalizerCentersHz,
      );
    }
    expect(
      player.effectsWrites.first.where((effect) => effect.enabled),
      hasLength(1),
    );
    expect(
      player.effectsWrites.last.where((effect) => effect.enabled),
      isEmpty,
    );
  });

  test('resetting preamp preserves total volume and EQ', () async {
    await engine.setVolume(40);
    await engine.setEqualizer([3, ...List<double>.filled(9, 0)]);
    await engine.setPreamp(6);
    await engine.setPreamp(0);

    expect(player.volumeWrites, [40]);
    expect(player.gainWrites, [6, 0]);
    expect(player.effectsWrites, hasLength(1));
  });

  test(
    'a refused gain write is reported and does not block a later write',
    () async {
      const error = MpvCommandException(
        name: 'options/volume-gain',
        code: -12,
        message: 'error running command',
      );
      player.gainError = error;
      await expectLater(engine.setPreamp(-6), throwsA(same(error)));
      player.gainError = null;
      await engine.setPreamp(0);

      expect(player.gainWrites, [-6, 0]);
      expect(player.effectsWrites, isEmpty);
    },
  );

  test(
    'application navigation is opt-in and publishes catalog metadata',
    () async {
      final cover = Uri.https('y.gtimg.cn', '/album.jpg');
      final track = AudioTrack(
        uri: 'https://audio.example/song.mp3',
        isCatalogStream: true,
        title: 'Song',
        artist: 'Artist',
        album: 'Album',
        artwork: cover,
      );
      engine.useApplicationQueueNavigation(true);
      await engine.openQueue([track]);
      expect(player.sessions.single.autoApplyPlaylistNavigation, isFalse);
      final session = player.sessions.single;
      expect(session.interruptionPolicy, InterruptionPolicy.pauseAndResume);
      expect(
        session.actions,
        containsAll([
          MediaAction.play,
          MediaAction.pause,
          MediaAction.playPause,
          MediaAction.previous,
          MediaAction.next,
          MediaAction.seek,
        ]),
      );
      expect(session.artwork, MediaSessionArtwork.embedded);
      expect(session.title, 'Song');
      expect(session.artist, 'Artist');
      expect(session.album, 'Album');
      expect(player.opened.single.extras, {
        'title': 'Song',
        'artist': 'Artist',
        'album': 'Album',
        'art': cover.toString(),
      });
      engine.useApplicationQueueNavigation(false);
      await engine.openQueue([
        const AudioTrack(uri: '/local.flac', title: 'Local'),
      ]);
      expect(player.opened.single.extras, {'title': 'Local'});
      expect(player.sessions.last.autoApplyPlaylistNavigation, isTrue);
      expect(player.sessions.last.title, isNull);
      expect(player.sessions.last.artist, isNull);
      expect(player.sessions.last.album, isNull);
    },
  );

  test(
    'controlled streams override embedded tags on OS media surfaces',
    () async {
      addTearDown(engine.dispose);
      const title = '風が冴えるより疾く (寒风凛冽)';
      const artist = '少女フラクタル、柚木梨沙';
      const album = '無邪気と言う名の正義';
      await engine.openControlledEncoded(
        _EncodedInput(),
        title: title,
        artist: artist,
        album: album,
        identity: 'motif-controlled:test/1',
      );
      final session = player.sessions.single;
      expect(session.title, title);
      expect(session.artist, artist);
      expect(session.album, album);
      expect(player.opened.single.extras?['title'], title);
      expect(session.copyWith(artwork: MediaSessionArtwork.none).title, title);
      await engine.openQueue(const [
        AudioTrack(uri: 'content://library/1', title: 'Local 1'),
        AudioTrack(uri: 'content://library/2', title: 'Local 2'),
      ]);
      expect(player.sessions.last.title, isNull);
    },
  );

  test(
    'live buffer uses the absolute end first, or the reported depth alone',
    () {
      const playback = PlaybackState(
        position: Duration(seconds: 30),
        playing: true,
      );
      for (final (end, depth, expected) in [
        (40, 8, 40),
        (0, 10, 40),
        (0, 0, 0),
      ]) {
        player.state = PlayerState(
          playback: playback,
          network: NetworkState(
            buffer: Duration(seconds: end),
            bufferDuration: Duration(seconds: depth),
          ),
        );
        expect(engine.playbackPosition, const Duration(seconds: 30));
        expect(
          engine.playbackBuffer.bufferedThrough,
          Duration(seconds: expected),
        );
      }
    },
  );

  test('a resume point is scoped to the requested media entry', () async {
    const point = Duration(milliseconds: 42500);
    await engine.openQueue(const [
      AudioTrack(uri: '/track.flac', title: 'Local', start: point),
    ]);
    expect(player.opened.single.start, point);
    await engine.openQueue(const [
      AudioTrack(uri: '/other.flac', title: 'Other'),
    ]);
    expect(player.opened.single.start, isNull);
  });

  test(
    'only terminal file and output faults reach the playback controller',
    () async {
      final events = DiagnosticPlayerStream();
      final player = RecordingPlayer(stream: events);
      final adapter = MpvAudioEngine(player: player);
      final faults = <PlaybackFault>[];
      final messages = <String>[];
      final observed = adapter.playbackFaults.listen(faults.add);
      final raw = adapter.errors.listen(messages.add);
      addTearDown(() async {
        await observed.cancel();
        await raw.cancel();
        await adapter.dispose();
        await events.close();
      });
      events.errorEvents
        ..add(
          const LogError(
            prefix: 'ffmpeg/ad',
            level: LogLevel.error,
            text: 'recoverable',
          ),
        )
        ..add(
          const LogError(
            prefix: 'ao/device',
            level: LogLevel.error,
            text: 'device fallback',
          ),
        )
        ..add(
          const EndFileError(
            reason: MpvEndFileReason.error,
            code: -13,
            message: 'decoder failed',
          ),
        )
        ..add(
          const EndFileError(
            reason: MpvEndFileReason.error,
            code: MpvError.mpvErrorAoInitFailed,
            message: 'device failed',
          ),
        )
        ..add(
          const LogError(
            prefix: 'mpv_audio_kit',
            level: LogLevel.error,
            text: 'silent output',
          ),
        );
      await Future<void>.delayed(Duration.zero);
      expect(messages, hasLength(5));
      expect(faults, [
        PlaybackFault.media,
        PlaybackFault.audioOutput,
        PlaybackFault.audioOutput,
      ]);
      expect(adapter.endedWithReadError, isFalse);
      player.state = player.state.copyWith(completed: true, readError: true);
      expect(adapter.endedWithReadError, isTrue);
    },
  );

  test('a rejected output command is separate from a bad file', () async {
    player.openError = const MpvCommandException(
      name: 'loadfile',
      code: MpvError.mpvErrorAoInitFailed,
      message: 'private device details',
    );
    await expectLater(
      engine.openQueue([const AudioTrack(uri: 'file:///song', title: 'Test')]),
      throwsA(isA<AudioOutputFailure>()),
    );
  });

  test('native diagnostics record transitions and numeric codes without using the raw log', () async {
    final diagnostics = DiagnosticRecorder();
    final stream = DiagnosticPlayerStream();
    final player = RecordingPlayer(stream: stream);
    final adapter = MpvAudioEngine(player: player, diagnostics: diagnostics);
    final errors = adapter.errors.listen((_) {});
    addTearDown(() async {
      await errors.cancel();
      await adapter.dispose();
      await stream.close();
      diagnostics.dispose();
    });
    expect(stream.buffers.hasListener, isFalse);
    diagnostics.setEnabled(true);
    expect(stream.buffers.hasListener, isTrue);
    stream.buffers
      ..add(true)
      ..add(true)
      ..add(false);
    stream.audio.add(
      const AudioParams(
        sampleRate: 44100,
        channelCount: 2,
        codec: 'private codec',
      ),
    );
    stream.end.add(
      const MpvFileEndedEvent(
        reason: MpvEndFileReason.eof,
        error: 0,
        readError: true,
        position: Duration(seconds: 34),
        duration: Duration(minutes: 3),
      ),
    );
    stream.errorEvents.add(
      const EndFileError(
        reason: MpvEndFileReason.error,
        code: -13,
        message: 'https://secret.test/p?token=abc',
      ),
    );
    stream.errorEvents.add(
      const LogError(
        prefix: 'ffmpeg/private',
        level: LogLevel.error,
        text: 'secret-token-string',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final text = utf8.decode(
      diagnostics.export({
        DiagnosticSection.player: adapter.diagnosticSnapshot(),
      }).bytes,
    );
    final json = jsonDecode(text) as Map;
    final events = (json['events'] as List).cast<Map<String, Object?>>();
    final buffering = events.where(
      (entry) => entry['event'] == 'nativeBuffering',
    );
    expect(buffering.map((entry) => entry['buffering']), [true, false]);
    expect(
      events.singleWhere(
        (entry) => entry['event'] == 'nativeAudioFormat',
      )['sampleRate'],
      44100,
    );
    expect(
      events.singleWhere((entry) => entry['event'] == 'nativeEnd')['readError'],
      isTrue,
    );
    expect(
      events.singleWhere((entry) => entry['event'] == 'nativeError')['code'],
      -13,
    );
    expect(
      events.singleWhere(
        (entry) => entry['event'] == 'nativeLogError',
      )['subsystem'],
      'ffmpeg',
    );
    expect(text, isNot(contains('private')));
    expect(text, isNot(contains('secret')));
    diagnostics.setEnabled(false);
    expect(stream.buffers.hasListener, isFalse);
  });

  test(
    'only native next and previous commands enter queue navigation',
    () async {
      expect(await engine.navigationRequests.toList(), [
        AudioQueueNavigation.next,
        AudioQueueNavigation.previous,
      ]);
    },
  );
}

class _EncodedInput extends Fake implements ControlledEncodedInput {
  @override
  ControlledAudioFormat get format => ControlledAudioFormat.mp3;
  @override
  bool get seekable => true;
  @override
  void close() {}
}

final class RecordingPlayer implements PlayerApi {
  RecordingPlayer({PlayerStream? stream})
    : stream = stream ?? RecordingPlayerStream();

  final gainWrites = <double>[];
  final volumeWrites = <double>[];
  final effectsWrites = <List<AudioEffect>>[];
  Object? gainError;
  Object? openError;
  final sessions = <MediaSession>[];
  List<Media> opened = [];

  @override
  final PlayerStream stream;

  @override
  PlayerState state = const PlayerState();

  @override
  Future<void> dispose() async {}

  @override
  Future<void> registerHook(
    Hook hook, {
    int priority = 0,
    Duration? timeout,
  }) async {}

  @override
  Future<void> open(Media media, {bool? play}) async => opened = [media];

  @override
  Future<void> stop() async {}

  @override
  Future<void> setVolumeGain(double gainDb) async {
    gainWrites.add(gainDb);
    if (gainError case final error?) throw error;
  }

  @override
  Future<void> setVolume(double volume) async => volumeWrites.add(volume);

  @override
  Future<void> setAudioEffects(List<AudioEffect> effects) async {
    effectsWrites.add(List<AudioEffect>.unmodifiable(effects));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #setTlsVerify ||
        invocation.memberName == #setPrefetchPlaylist) {
      return Future<void>.value();
    }
    if (invocation.memberName == #setMediaSession) {
      sessions.add(invocation.positionalArguments.single as MediaSession);
      return Future<void>.value();
    }
    if (invocation.memberName == #openAll) {
      if (openError case final error?) throw error;
      opened = (invocation.positionalArguments.first as Iterable)
          .cast<Media>()
          .toList();
      return Future<void>.value();
    }
    throw UnimplementedError('${invocation.memberName}');
  }
}

class RecordingPlayerStream implements PlayerStream {
  @override
  Stream<MpvHookEvent> get hook => const Stream.empty();

  @override
  Stream<MediaSessionCommand> get mediaSessionCommands => Stream.fromIterable([
    MediaSessionCommand.play,
    MediaSessionCommand.next,
    MediaSessionCommand.previous,
    MediaSessionCommand.stop,
  ]);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final class DiagnosticPlayerStream extends RecordingPlayerStream {
  final buffers = StreamController<bool>.broadcast();
  final audio = StreamController<AudioParams>.broadcast();
  final end = StreamController<MpvFileEndedEvent>.broadcast();
  final errorEvents = StreamController<PlayerError>.broadcast();

  @override
  Stream<bool> get buffering => buffers.stream;
  @override
  Stream<bool> get playing => const Stream.empty();
  @override
  Stream<AudioParams> get audioParams => audio.stream;
  @override
  Stream<MpvFileEndedEvent> get endFile => end.stream;
  @override
  Stream<PlayerError> get error => errorEvents.stream;

  Future<void> close() => Future.wait([
    buffers.close(),
    audio.close(),
    end.close(),
    errorEvents.close(),
  ]);
}
