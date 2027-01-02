import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart' show ServicesBinding;
import 'package:mpv_audio_kit/mpv_audio_kit.dart';

import '../diagnostics/diagnostic_failure.dart';
import '../diagnostics/diagnostic_recorder.dart';
import 'android_media_artwork.dart';
import 'android_session_messenger.dart';
import 'audio_engine.dart';
import 'controlled_pcm.dart';
import 'controlled_encoded.dart';

export 'audio_engine.dart' show equalizerCentersHz;

/// libmpv-backed audio engine used by the current cross-platform prototype.
/// Keep this adapter isolated so the native binding can be replaced if device
/// validation shows platform-specific limitations.
final class MpvAudioEngine
    implements
        AudioEngine,
        ApplicationQueueAudioEngine,
        LiveBufferedAudioEngine,
        PlaybackFaultAudioEngine,
        PlaybackStartAudioEngine,
        StoppableAudioEngine,
        ControlledPcmAudioEngine,
        ControlledEncodedAudioEngine {
  MpvAudioEngine({PlayerApi? player, this.diagnostics})
    : _player =
          player ??
          Player(
            configuration: const PlayerConfiguration(
              autoPlay: false,
              initialVolume: 75.0,
              resumePlayback: false,
            ),
          ) {
    diagnostics?.addListener(_updateDiagnostics);
    _updateDiagnostics();
  }

  final PlayerApi _player;
  AndroidSessionMessenger? _androidSession;

  late final _androidArtwork = Platform.isAndroid
      ? AndroidMediaArtwork(_player)
      : null;
  final DiagnosticRecorder? diagnostics;
  final _diagnosticSubscriptions = <StreamSubscription<void>>[];
  final List<double> _equalizerGains = List<double>.filled(10, 0);
  final _controlledErrors = StreamController<String>.broadcast();
  final _mediaChange = StreamController<void>.broadcast();
  Future<void> _mediaWrites = Future.value();
  Future<void>? _closing;
  PcmCancellation? _pending;
  PcmCancellation? _controlledPending;
  _ControlledTrack? _controlled;
  _EncodedTrack? _encoded;
  Future<void>? _encodedHookReady;
  StreamSubscription<MpvHookEvent>? _encodedHook;
  (_ControlledTrack, PcmCancellation)? _switchingSegment;
  bool _disposed = false;
  bool _applicationNavigation = false;

  void _updateDiagnostics() {
    final recorder = diagnostics;
    if (recorder == null || _disposed) return;
    if (!recorder.enabled) {
      unawaited(_stopDiagnostics());
      return;
    }
    if (_diagnosticSubscriptions.isNotEmpty) return;
    final stream = _player.stream;
    _diagnosticSubscriptions.addAll([
      stream.error.listen(_recordNativeError),
      stream.buffering.distinct().listen(
        (value) => recorder.record(DiagnosticEvent.nativeBuffering, {
          DiagnosticField.buffering: value,
          DiagnosticField.positionMs:
              _player.state.playback.position.inMilliseconds,
          DiagnosticField.durationMs:
              _player.state.playback.duration.inMilliseconds,
        }),
      ),
      stream.playing.distinct().listen(
        (value) => recorder.record(DiagnosticEvent.nativePlaying, {
          DiagnosticField.playing: value,
          DiagnosticField.positionMs:
              _player.state.playback.position.inMilliseconds,
        }),
      ),
      stream.endFile.listen(
        (event) => recorder.record(DiagnosticEvent.nativeEnd, {
          DiagnosticField.reason: event.reason,
          DiagnosticField.code: event.error,
          DiagnosticField.positionMs: event.position?.inMilliseconds,
          DiagnosticField.durationMs: event.duration?.inMilliseconds,
          DiagnosticField.readError: event.readError,
          DiagnosticField.skippedSegments: event.skippedSegments,
        }),
      ),
      stream.audioParams
          .map(_signal)
          .distinct()
          .listen(
            (signal) => recorder.record(
              DiagnosticEvent.nativeAudioFormat,
              _audioFormatFacts(signal),
            ),
          ),
    ]);
  }

  Future<void> _stopDiagnostics() async {
    final pending = _diagnosticSubscriptions
        .map((item) => item.cancel())
        .toList();
    _diagnosticSubscriptions.clear();
    await Future.wait(pending);
  }

  static ({Format? format, int? rate, int? channels}) _signal(
    AudioParams params,
  ) => (
    format: params.format,
    rate: params.sampleRate,
    channels: params.channelCount,
  );

  static DiagnosticFacts _audioFormatFacts(
    ({Format? format, int? rate, int? channels}) signal,
  ) => {
    DiagnosticField.sampleFormat: signal.format,
    DiagnosticField.sampleRate: signal.rate,
    DiagnosticField.channels: signal.channels,
  };

  DiagnosticFacts diagnosticSnapshot() {
    final state = _player.state;
    final version = RegExp(r'\bv?([0-9]{1,5})\.([0-9]{1,5})\.([0-9]{1,5})\b')
        .firstMatch(state.versions.mpvVersion);
    return {
      if (version != null) ...{
        DiagnosticField.mpvMajor: int.parse(version[1]!),
        DiagnosticField.mpvMinor: int.parse(version[2]!),
        DiagnosticField.mpvPatch: int.parse(version[3]!),
      },
      ..._audioFormatFacts(_signal(state.file.audioParams)),
      DiagnosticField.audioBitrate: state.file.audioBitrate,
      DiagnosticField.outputRate: state.output.audioOutParams.sampleRate,
      DiagnosticField.outputState: state.output.audioOutputState,
      DiagnosticField.volume: state.settings.volume,
      DiagnosticField.gainDb: state.settings.volumeGain,
      DiagnosticField.playing: state.playback.playing,
      DiagnosticField.playWhenReady: state.playback.playWhenReady,
      DiagnosticField.buffering: state.network.buffering,
      DiagnosticField.seekable:
          _encoded?.input.seekable ??
          _controlled?.input.seekable ??
          state.playback.seekable,
      DiagnosticField.readError: state.network.readError,
    };
  }

  void _recordNativeError(PlayerError error) {
    final recorder = diagnostics;
    if (recorder == null || !recorder.enabled) return;
    switch (error) {
      case EndFileError(:final reason, :final code):
        recorder.record(DiagnosticEvent.nativeError, {
          DiagnosticField.reason: reason,
          DiagnosticField.code: code,
        });
      case LogError(:final level, :final prefix):
        recorder.record(DiagnosticEvent.nativeLogError, {
          DiagnosticField.state: level,
          DiagnosticField.subsystem: switch (prefix.split('/').first) {
            'ao' => _DiagnosticNativeSubsystem.audioOutput,
            'ad' => _DiagnosticNativeSubsystem.decoder,
            'af' => _DiagnosticNativeSubsystem.filter,
            'ffmpeg' => _DiagnosticNativeSubsystem.ffmpeg,
            'demux' => _DiagnosticNativeSubsystem.demux,
            'stream' => _DiagnosticNativeSubsystem.stream,
            'lavf' => _DiagnosticNativeSubsystem.lavf,
            'cplayer' => _DiagnosticNativeSubsystem.player,
            _ => _DiagnosticNativeSubsystem.other,
          },
        });
    }
  }

  @override
  Stream<bool> get playWhenReady => _player.stream.playWhenReady;

  Duration? get _knownDuration =>
      _controlled?.duration ?? VerifiedAudioDuration.of(_encoded?.input);

  @override
  PlaybackBuffer get playbackBuffer {
    final state = _player.state;
    // demuxer-cache-time is absolute within the opened segment. Some
    // streams only report demuxer-cache-duration, a depth ahead of time-pos.
    final buffer = state.network.buffer;
    final depth = state.network.bufferDuration;
    final end = buffer > Duration.zero
        ? buffer
        : depth > Duration.zero
        ? state.playback.position + depth
        : Duration.zero;
    return (
      playing: state.playback.playing,
      waiting: state.network.buffering || state.network.pausedForCache,
      bufferedThrough: end > Duration.zero
          ? _trackPosition(end)
          : Duration.zero,
      duration: _knownDuration ?? state.playback.duration,
    );
  }

  @override
  Stream<bool> get waitingForPlaybackBuffer => _player.stream.pausedForCache;

  @override
  Duration get playbackPosition => _sessionPosition();

  Duration _sessionPosition() =>
      _trackPosition(_player.state.playback.position);

  Duration _trackPosition(Duration position) {
    final track = _controlled;
    if (track == null) return position;
    if (track.finished) return track.duration;
    if (track.segment?.media.uri != _player.state.file.path) {
      return track.offset;
    }
    final actual = track.offset + position;
    return actual > track.duration ? track.duration : actual;
  }

  late final _position = _withControlled(
    _player.stream.position,
    _trackPosition,
  );
  @override
  Stream<Duration> get position => _position;

  late final _duration = _withControlled(
    _player.stream.duration,
    (value) => _knownDuration ?? value,
  );
  @override
  Stream<Duration> get duration => _duration;

  Stream<Duration> _withControlled(
    Stream<Duration> native,
    Duration Function(Duration) transform,
  ) => Stream.multi((events) {
    var last = Duration.zero;
    final observed = native.listen((value) {
      last = value;
      events.add(transform(last));
    });
    final changed = _mediaChange.stream.listen(
      (_) => events.add(transform(last)),
      onDone: events.close,
    );
    events.onCancel = () async {
      await observed.cancel();
      await changed.cancel();
    };
  }, isBroadcast: true);

  @override
  Stream<bool> get completed => _player.stream.completed.where(
    (value) => !value || !_switchingControlledSegment,
  );

  bool get _switchingControlledSegment =>
      _controlled != null && identical(_controlled, _switchingSegment?.$1);

  @override
  Stream<AudioQueueNavigation> get navigationRequests => _player
      .stream
      .mediaSessionCommands
      .where(
        (command) =>
            command is MediaSessionCommandNext ||
            command is MediaSessionCommandPrevious,
      )
      .map(
        (command) => command is MediaSessionCommandNext
            ? AudioQueueNavigation.next
            : AudioQueueNavigation.previous,
      );

  @override
  void useApplicationQueueNavigation(bool enabled) {
    _applicationNavigation = enabled;
  }

  static String _identity(Media media) {
    final identity = media.extras?['motifPcmIdentity'];
    return identity is String ? identity : media.uri;
  }

  // mpv_audio_kit emits PLAYBACK_RESTART after loading a new file as well
  // as after a seek. Unlike playWhenReady this is not an optimistic intent.
  @override
  Stream<String> get playbackStarts => _player.stream.seekCompleted
      .map((_) => _player.state.playback.playlist.current)
      .where((media) => media != null)
      .map((media) => _identity(media!));

  late final Stream<AudioQueueSnapshot> _queue = _player.stream.playlist
      .where(
        (playlist) => playlist.items.isNotEmpty || !_switchingControlledSegment,
      )
      .map(
        (playlist) => AudioQueueSnapshot(
          tracks: playlist.items
              .map((media) {
                final title = media.extras?['title'];
                final artist = media.extras?['artist'];
                final album = media.extras?['album'];
                final art = media.extras?['art'];
                return AudioTrack(
                  uri: _identity(media),
                  title: title is String && title.isNotEmpty
                      ? title
                      : media.uri,
                  artist: artist is String ? artist : null,
                  album: album is String ? album : null,
                  artwork: art is String ? Uri.tryParse(art) : null,
                );
              })
              .toList(growable: false),
          currentIndex: playlist.index,
        ),
      );

  @override
  Stream<AudioQueueSnapshot> get queue => _queue;

  @override
  Stream<String> get errors => _observeErrors(
    (error) => _controlled == null && _encoded == null
        ? '$error'
        : '音频解码或读取失败，请换一个音源重试。',
    (message) => message,
  );

  @override
  bool get endedWithReadError => _player.state.network.readError == true;

  @override
  Stream<PlaybackFault> get playbackFaults => _observeErrors(
    (error) => switch (error) {
      EndFileError(isAudioOutputError: true) ||
      LogError(prefix: 'mpv_audio_kit') => PlaybackFault.audioOutput,
      EndFileError() => PlaybackFault.media,
      // Keep subsystem logs in diagnostics. Even a codec error can be
      // followed by successful decoding and uninterrupted playback.
      LogError() => null,
    },
    (_) => PlaybackFault.media,
  );

  Stream<T> _observeErrors<T extends Object>(
    T? Function(PlayerError) nativeError,
    T Function(String) controlledError,
  ) => Stream.multi((events) {
    final native = _player.stream.error.listen((error) {
      if (nativeError(error) case final event?) events.addSync(event);
    });
    final controlled = _controlledErrors.stream.listen(
      (message) => events.addSync(controlledError(message)),
      onDone: events.close,
    );
    events.onCancel = () async {
      await native.cancel();
      await controlled.cancel();
    };
  }, isBroadcast: true);

  @override
  Future<void> openQueue(List<AudioTrack> tracks) async {
    if (tracks.isEmpty) return;
    if (_disposed ||
        tracks.any(
          (track) => track.uri.trimLeft().toLowerCase().startsWith('mak-pcm:'),
        )) {
      throw StateError('Audio source unavailable');
    }
    final pending = _begin();
    final retired = _takeControlled();
    final retiredEncoded = _takeEncoded();
    try {
      await _serializeMedia(() async {
        // Stop the old PCM entry before the new load. PcmSource.abort()
        // can request playlist-next on the native player.
        await _stopRetired(retired);
        await _stopEncoded(retiredEncoded);
        pending.check();
        final entry = tracks.singleOrNull;
        final catalog = entry?.isCatalogStream == true ? entry : null;
        await _preparePlayer(
          title: catalog?.title,
          artist: catalog?.artist,
          album: catalog?.album,
        );
        pending.check();
        final media = tracks
            .map(
              (track) => Media(
                track.uri,
                start: track.start,
                extras: {
                  'title': track.title,
                  if (track.artist != null) 'artist': track.artist,
                  if (track.album != null) 'album': track.album,
                  'art': ?track.artwork?.toString(),
                },
              ),
            )
            .toList(growable: false);
        await _player.openAll(media, play: true);
        pending.check();
        _androidArtwork?.show(
          tracks.length == 1 ? tracks.single.artwork : null,
        );
      });
    } finally {
      _done(pending);
    }
  }

  Future<void> _preparePlayer({
    String? title,
    String? artist,
    String? album,
    Duration? duration,
    bool useEmbedded = true,
  }) async {
    // Do not silently accept invalid HTTPS certificates for online streams.
    await _player.setTlsVerify(true);
    // The queue stores lightweight references; do not decode the next track
    // while the current one is playing.
    await _player.setPrefetchPlaylist(false);
    _androidArtwork?.clear();
    if (Platform.isAndroid) {
      final messenger = ServicesBinding.instance.defaultBinaryMessenger;
      if (messenger is AndroidSessionMessenger) {
        _androidSession = messenger;
        messenger.position = _sessionPosition;
      }
    }
    await _player.setMediaSession(
      MediaSession(
        appName: 'Motif',
        // mpv tags take precedence over Media.extras. Catalog streams can
        // carry misencoded tags, so publish their display text explicitly.
        title: title,
        artist: artist,
        album: album,
        duration: duration,
        // Android publishes the composed bitmap asynchronously after open.
        artwork: _androidArtwork == null && useEmbedded
            ? MediaSessionArtwork.embedded
            : MediaSessionArtwork.none,
        interruptionPolicy: InterruptionPolicy.pauseAndResume,
        autoApplyPlaylistNavigation: !_applicationNavigation,
      ),
    );
  }

  /// Takes ownership of one checked input. Only PCM samples enter libmpv.
  @override
  Future<void> openControlledPcm(
    ControlledPcmInput input, {
    required String title,
    Duration? start,
    String? artist,
    String? album,
    Uri? artwork,
    String? identity,
    PcmCancellation? cancellation,
    PcmCancellation? opening,
  }) async {
    if (_disposed) {
      input.close();
      throw const PcmCancelled();
    }
    final track = _ControlledTrack(input, {
      'title': title,
      'artist': ?artist,
      'album': ?album,
      'art': ?artwork?.toString(),
      'motifPcmIdentity': ?identity,
    }, artwork);
    final unlinkOpening = opening?.listen(track.cancellation.cancel);
    track.listenToOwner(cancellation, () {
      if (!identical(_controlled, track)) {
        track.closeInput();
        return;
      }
      final retired = _takeControlled();
      unawaited(
        _serializeMedia(() => _stopRetired(retired)).catchError((Object _) {}),
      );
    });
    try {
      if ((input.channels != 1 && input.channels != 2) ||
          input.sampleRate < 8000 ||
          input.sampleRate > 192000 ||
          input.frames < 1 ||
          input.frames > 128 * 1024 * 1024) {
        throw ArgumentError('Unsupported controlled PCM layout');
      }
      final frame = start != null && input.seekable ? track.frameAt(start) : 0;
      await _openSegment(track, frame, replace: true);
    } catch (_) {
      track.closeInput();
      rethrow;
    } finally {
      unlinkOpening?.call();
    }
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
    final track = _EncodedTrack(input);
    final operation = _begin();
    final unlinkOpening = opening?.listen(operation.cancel);
    final removeClosing = track.scope.listen(operation.cancel);
    track.removeOwner = cancellation?.listen(() {
      if (!identical(_encoded, track)) {
        track.close();
        return;
      }
      final retired = _takeEncoded();
      unawaited(
        _serializeMedia(() => _stopEncoded(retired)).catchError((Object _) {}),
      );
    });
    var committed = false;
    try {
      if (_disposed) throw const PcmCancelled();
      operation.check();
      final server = await ControlledAudioServer.open(
        input,
        operation,
        diagnostics: diagnostics,
      );
      track.server = server;
      await _serializeMedia(() async {
        operation.check();
        await _stopRetired(_takeControlled());
        await _stopEncoded(_takeEncoded());
        // Only publish the catalog image for a controlled stream. Keep the
        // decoder's embedded pictures disabled even when no cover is known.
        await _preparePlayer(
          title: title,
          artist: artist,
          album: album,
          duration: VerifiedAudioDuration.of(input),
          useEmbedded: false,
        );
        await _ensureEncodedHook();
        operation.check();
        _encoded = track;
        if (_knownDuration != null) _mediaChange.add(null);
        await _player.open(
          Media(
            server.uri.toString(),
            start: input.seekable ? start : null,
            extras: {
              'title': title,
              'artist': ?artist,
              'album': ?album,
              'art': ?artwork?.toString(),
              'motifPcmIdentity': identity,
            },
            streamLavfOptions: {
              'reconnect': '0',
              'reconnect_on_network_error': '0',
              'seekable': input.seekable ? '1' : '0',
              'http_proxy': '',
            },
          ),
          play: true,
        );
        operation.check();
        _androidArtwork?.show(artwork, useEmbedded: false);
        committed = true;
      });
    } finally {
      unlinkOpening?.call();
      removeClosing();
      _done(operation);
      if (!committed) {
        if (identical(_encoded, track)) {
          final retired = _takeEncoded();
          await _serializeMedia(() => _stopEncoded(retired));
        } else {
          track.close();
        }
      }
    }
  }

  Future<void> _ensureEncodedHook() => _encodedHookReady ??= () async {
    _encodedHook = _player.stream.hook.listen(
      (event) => unawaited(_configureEncodedLoad(event)),
    );
    await _player.registerHook(Hook.load);
  }();

  Future<void> _configureEncodedLoad(MpvHookEvent event) async {
    final loading = _encoded;
    try {
      final track = _encoded;
      final path = await _player.getRawProperty('stream-open-filename');
      if (track == null || path != track.server?.uri.toString()) return;
      track.scope.check();
      final options = {
        'demuxer': 'lavf',
        'demuxer-lavf-format': track.input.format.demuxerName,
        'demuxer-lavf-o':
            'protocol_whitelist=none,format_whitelist=${track.input.format.demuxerName}',
        'access-references': 'no',
        'load-unsafe-playlists': 'no',
        'autoload-files': 'no',
        'audio-file-auto': 'no',
        'sub-auto': 'no',
        'vid': 'no',
        'audio-display': 'no',
        'demuxer-max-bytes': '8388608',
        'demuxer-max-back-bytes': '1048576',
      };
      for (final option in options.entries) {
        track.scope.check();
        await _player.setRawProperty(
          'file-local-options/${option.key}',
          option.value,
        );
      }
    } catch (error) {
      if (diagnostics?.enabled == true) {
        diagnostics!.record(
          DiagnosticEvent.controlledDecoderFailure,
          diagnosticFailure(error),
        );
      }
      // A load must fail closed if any decoder restriction could not be set.
      try {
        await _player.setRawProperty(
          'stream-open-filename',
          'motif-blocked:audio',
        );
      } catch (_) {
        /* Disposed. */
      }
      if (!_disposed && loading != null && !loading.scope.cancelled) {
        _controlledErrors.add('音频解码初始化失败，请换一个音源重试。');
      }
    } finally {
      await _player.continueHook(event.id);
    }
  }

  _EncodedTrack? _takeEncoded() {
    final old = _encoded;
    _encoded = null;
    old?.close();
    return old;
  }

  Future<void> _stopEncoded(_EncodedTrack? track) async {
    if (track != null) await _player.stop();
  }

  PcmCancellation _begin() {
    _pending?.cancel();
    return _pending = PcmCancellation();
  }

  void _done(PcmCancellation operation) {
    if (identical(_pending, operation)) _pending = null;
  }

  Future<void> _serializeMedia(Future<void> Function() action) {
    final result = _mediaWrites.then((_) async {
      try {
        await action();
      } on MpvCommandException catch (error) {
        if (error.code == MpvError.mpvErrorAoInitFailed) {
          throw const AudioOutputFailure();
        }
        rethrow;
      }
    });
    _mediaWrites = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _openSegment(
    _ControlledTrack track,
    int frame, {
    required bool replace,
  }) async {
    final operation = _begin();
    _controlledPending = operation;
    final unlisten = track.cancellation.listen(operation.cancel);
    ControlledPcmRead? reader;
    _PcmSegment? segment;
    var committed = false;
    var sentToPlayer = false;
    try {
      operation.check();
      final candidate = await operation.until<ControlledPcmRead>(
        track.input.openAt(frame, operation),
        discard: (late) => late.close(),
      );
      reader = candidate;
      final start = await operation.until(
        candidate.read(_PcmSegment.chunkBytes),
      );
      if (start.isEmpty || start.length > _PcmSegment.chunkBytes) {
        throw StateError('Controlled PCM input is empty');
      }
      await _serializeMedia(() async {
        operation.check();
        if (_disposed || (!replace && !identical(track, _controlled))) {
          throw const PcmCancelled();
        }
        if (replace) {
          await _preparePlayer(
            title: track.extras['title'],
            artist: track.extras['artist'],
            album: track.extras['album'],
            duration: track.duration,
          );
        }
        await _stopEncoded(_takeEncoded());
        operation.check();
        final play = replace || _player.state.playback.playWhenReady;
        final old = _controlled;
        if (old != null) {
          final previous = old.segment;
          if (identical(old, track)) {
            _switchingSegment = (track, operation);
            previous?.closeInput();
          } else {
            _takeControlled();
          }
          try {
            await _player.stop();
          } finally {
            previous?.source.abort();
          }
          operation.check();
        }
        final sink = PcmSource.create(
          PcmFormat(
            sampleRate: track.input.sampleRate,
            channels: track.input.channels,
          ),
          maxBuffered: const Duration(seconds: 1),
        );
        final next = segment = _PcmSegment(
          sink,
          candidate,
          operation,
          sink.toMedia(extras: track.extras),
        );
        _controlled = track;
        track.segment = next;
        track.offset = track.durationAt(frame);
        track.finished = false;
        next.source.add(start);
        _mediaChange.add(null);
        try {
          sentToPlayer = true;
          await _player.open(next.media, play: play);
          operation.check();
        } catch (_) {
          next.closeInput();
          if (identical(_controlled, track) && identical(track.segment, next)) {
            await _stopRetired(_takeControlled());
          }
          rethrow;
        }
        committed = true;
        // A paused seek can replace the segment without toggling play state.
        if (!replace) _androidSession?.refreshPosition();
        if (replace) _androidArtwork?.show(track.artwork, useEmbedded: false);
        unawaited(_feed(track, next));
      });
    } finally {
      if (identical(_switchingSegment?.$2, operation)) _switchingSegment = null;
      unlisten();
      _done(operation);
      if (identical(_controlledPending, operation)) _controlledPending = null;
      if (!committed) {
        operation.cancel();
        if (segment case final unattached?) {
          unattached.closeInput();
          if (!sentToPlayer) unattached.source.abort();
        }
        reader?.close();
        if (segment != null &&
            identical(_controlled, track) &&
            identical(track.segment, segment)) {
          _takeControlled();
        }
      }
    }
  }

  Future<void> _feed(_ControlledTrack track, _PcmSegment segment) async {
    final input = segment.reader;
    final output = segment.source;
    final operation = segment.cancellation;
    var reachedEnd = false;
    unawaited(
      output.done.then((_) {
        if (!reachedEnd) operation.cancel();
      }),
    );
    try {
      while (!output.isDone) {
        await operation.until(output.ready);
        operation.check();
        final chunk = await operation.until(input.read(_PcmSegment.chunkBytes));
        operation.check();
        if (chunk.isEmpty) {
          reachedEnd = true;
          await operation.until(output.close());
          break;
        }
        if (chunk.length > _PcmSegment.chunkBytes) {
          throw StateError('Controlled PCM read exceeded its limit');
        }
        output.add(chunk);
      }
      if (reachedEnd &&
          identical(_controlled, track) &&
          identical(track.segment, segment) &&
          !operation.cancelled) {
        // The response is already closed; retain the checked input for seek
        // until native playback of its buffered samples actually completes.
        segment.watchEnd(
          _player.stream.completed
              .where(
                (complete) =>
                    complete && _player.state.file.path == segment.media.uri,
              )
              .listen((_) {
                if (identical(_controlled, track) &&
                    identical(track.segment, segment)) {
                  track.finished = true;
                  track.input.close();
                  _mediaChange.add(null);
                }
              }),
        );
      }
    } on PcmCancelled {
      // A successor or a revoke owns native teardown.
    } catch (error) {
      if (identical(_controlled, track) && identical(track.segment, segment)) {
        if (diagnostics?.enabled == true) {
          diagnostics!.record(
            DiagnosticEvent.controlledReadFailure,
            diagnosticFailure(error),
          );
        }
        _controlledErrors.add('受控音频读取失败。');
        final retired = _takeControlled();
        try {
          await _serializeMedia(() => _stopRetired(retired));
        } catch (_) {
          // The read failure has already been reported.
        }
      }
    } finally {
      input.close();
    }
  }

  _ControlledTrack? _takeControlled() {
    final old = _controlled;
    _controlled = null;
    old?.closeInput();
    if (old != null) _mediaChange.add(null);
    return old;
  }

  Future<void> _stopRetired(_ControlledTrack? retired) async {
    if (retired == null) return;
    try {
      await _player.stop();
    } finally {
      retired.segment?.source.abort();
    }
  }

  Future<void> closeControlledPcm() async {
    if (_disposed) return;
    // This entry is also used to revoke a staged opening before it obtains a
    // native source. Only an existing controlled track calls player.stop().
    _controlledPending?.cancel();
    final active = _takeControlled();
    if (active != null) await _serializeMedia(() => _stopRetired(active));
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() async {
    if (_disposed) return;
    _pending?.cancel();
    final active = _takeControlled();
    _takeEncoded();
    _androidArtwork?.clear();
    await _serializeMedia(
      active == null ? _player.stop : () => _stopRetired(active),
    );
  }

  @override
  Future<bool> next() => _player.next(force: false);

  @override
  Future<bool> previous() => _player.previous(force: false);

  @override
  Future<void> seek(Duration position) async {
    final track = _controlled;
    if (_disposed) throw const PcmCancelled();
    if (_encoded?.input.seekable == false) {
      throw StateError('当前音频仅支持顺序播放。');
    }
    if (track == null) return _player.seek(position);
    if (!track.input.seekable || track.finished) {
      throw StateError('当前测试音频无法跳转，请重新播放。');
    }
    await _openSegment(track, track.frameAt(position), replace: false);
  }

  @override
  Future<void> setVolume(double percent) => _player.setVolume(percent);

  @override
  Future<void> setEqualizer(List<double> gainsDb) async {
    if (gainsDb.length != equalizerCentersHz.length) {
      throw ArgumentError.value(
        gainsDb.length,
        'gainsDb.length',
        'Expected ${equalizerCentersHz.length} bands.',
      );
    }

    _equalizerGains.setAll(0, gainsDb);
    await _applyAudioEffects();
  }

  @override
  Future<void> setPreamp(double gainDb) async {
    if (!gainDb.isFinite || gainDb < -12 || gainDb > 12) {
      throw RangeError.range(gainDb, -12, 12, 'gainDb');
    }
    // Native dB gain stays independent of the EQ filter chain.
    await _player.setVolumeGain(gainDb);
  }

  Future<void> _applyAudioEffects() async {
    final effects = <AudioEffect>[
      for (var index = 0; index < equalizerCentersHz.length; index++)
        EqualizerEffect(
          enabled: _equalizerGains[index].abs() > 0.001,
          frequency: equalizerCentersHz[index],
          gain: _equalizerGains[index],
          width: 1.0,
          widthType: EqualizerWidthType.o,
        ),
    ];

    await _player.setAudioEffects(effects);
  }

  @override
  Future<void> dispose() => _closing ??= _dispose();

  Future<void> _dispose() async {
    _androidArtwork?.clear();
    diagnostics?.removeListener(_updateDiagnostics);
    final stoppingDiagnostics = _stopDiagnostics();
    _disposed = true;
    _pending?.cancel();
    final active = _takeControlled();
    _takeEncoded();
    try {
      await _serializeMedia(() async {
        await _player.dispose();
        await _encodedHook?.cancel();
        active?.segment?.source.abort();
      });
    } finally {
      if (_androidSession?.position == _sessionPosition) {
        _androidSession?.position = null;
      }
      await stoppingDiagnostics;
      await _controlledErrors.close();
      await _mediaChange.close();
    }
  }
}

final class _EncodedTrack {
  _EncodedTrack(this.input);
  final ControlledEncodedInput input;
  final scope = PcmCancellation();
  ControlledAudioServer? server;
  void Function()? removeOwner;
  void close() {
    if (scope.cancelled) return;
    removeOwner?.call();
    removeOwner = null;
    scope.cancel();
    server?.close();
    input.close();
  }
}

final class _ControlledTrack {
  _ControlledTrack(this.input, this.extras, this.artwork);

  final ControlledPcmInput input;
  final Map<String, String> extras;
  final Uri? artwork;
  final cancellation = PcmCancellation();
  void Function()? _removeOwner;
  _PcmSegment? segment;
  Duration offset = Duration.zero;
  bool finished = false;

  Duration durationAt(int frame) => Duration(
    microseconds: frame * Duration.microsecondsPerSecond ~/ input.sampleRate,
  );
  Duration get duration => durationAt(input.frames);
  int frameAt(Duration position) =>
      (position.inMicroseconds *
              input.sampleRate ~/
              Duration.microsecondsPerSecond)
          .clamp(0, input.frames - 1);

  void listenToOwner(PcmCancellation? owner, void Function() onCancel) {
    _removeOwner = owner?.listen(onCancel);
  }

  void closeInput() {
    _removeOwner?.call();
    _removeOwner = null;
    cancellation.cancel();
    segment?.closeInput();
    input.close();
  }
}

final class _PcmSegment {
  _PcmSegment(this.source, this.reader, this.cancellation, this.media);
  static const chunkBytes = 32 * 1024;
  final PcmSource source;
  final ControlledPcmRead reader;
  final PcmCancellation cancellation;
  final Media media;
  StreamSubscription<bool>? _end;
  bool _closed = false;

  void watchEnd(StreamSubscription<bool> value) => _end = value;
  void closeInput() {
    if (_closed) return;
    _closed = true;
    unawaited(_end?.cancel());
    cancellation.cancel();
    reader.close();
  }
}

enum _DiagnosticNativeSubsystem {
  audioOutput,
  decoder,
  filter,
  ffmpeg,
  demux,
  stream,
  lavf,
  player,
  other,
}
