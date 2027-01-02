import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../audio/audio_engine.dart';
import '../../audio/audio_effects_controller.dart';
import '../../audio/playback_sleep_timer.dart';
import '../../audio/controlled_pcm.dart';
import '../../audio/controlled_encoded.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../../library/domain/library_models.dart';
import '../../library/domain/library_playback_error.dart';
import '../../settings/online_playback_preferences.dart';
import '../../settings/online_playback_settings_controller.dart';
import '../../settings/playback_session_store.dart';
import '../domain/music_source_registry.dart' show PlaybackRecovery;
import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import '../lx/lx_request_error.dart';
import '../qq/qq_track.dart';
import 'next_track_preloader.dart';
import 'preload_disk_cache.dart';
import 'recommendation_queue.dart';
import 'track_playback_resolver.dart';

/// One controller and engine survive page changes. A native playlist contains
/// only the current resolved item, so future URLs cannot expire in the queue.
class OnlinePlaybackController extends ChangeNotifier {
  OnlinePlaybackController({
    required this.engine,
    required this.resolver,
    required this.settings,
    required this.confirmLocal,
    this.canConfirmLocal,
    this.diagnostics,
    this.preloadCache,
    this.sessionStore,
  }) {
    continuation = RecommendationContinuation(
      queue: queue,
      onChanged: () {
        if (!continuation.isLoading) _rememberQueue();
        _schedulePreloadCheck();
        _notify();
      },
      remaining: () => _remaining,
    );
    _preloader = NextTrackPreloader(
      prepare: resolver.preload,
      diagnostics: diagnostics,
      diskCache: preloadCache,
    );
    _preloadPreferences = settings.value;
    _rememberPosition = settings.isReady && settings.value.rememberPosition;
    settings.addListener(_settingsChanged);
    resolver.sources.changes.addListener(_resetPreload);
    final health = switch (engine) {
      PlaybackFaultAudioEngine player => player,
      _ => null,
    };
    final faults =
        health?.playbackFaults ?? engine.errors.map((_) => PlaybackFault.media);
    if (engine case PlaybackStartAudioEngine startup) {
      _subscriptions.add(
        startup.playbackStarts.listen((uri) {
          if (_opening && uri == _pendingStart?.uri) _finishStartWait();
        }),
      );
    }
    if (engine case BufferedAudioEngine buffering) {
      _subscriptions.add(
        buffering.waitingForPlaybackBuffer.listen((waiting) {
          if (waiting && !_loading) _suspendPreload(pendingOnly: true);
          _schedulePreloadCheck();
        }),
      );
    }
    _subscriptions.addAll([
      engine.playWhenReady.listen((value) {
        if (_awaitingPlay && (!_opening || _openingEnded)) return;
        if (_playing && !value && !_opening) _saveProgress();
        // A pending open may report auto-play after the sleep deadline. Its
        // engine transaction pauses again before committing the new media.
        final sleeping = _sleepPausedGeneration == _generation;
        if (value && sleeping && !_loading) _sleepPausedGeneration = null;
        _playing = value && !_outputFailed && !(sleeping && _loading);
        _clearPreloadPause();
        if (!value && !_loading) _pausePreloadAfterCompletionSignal();
        if (value) _schedulePreloadCheck();
        _notify();
      }),
      engine.position.listen((value) {
        if (_awaitingPlay || _opening) return;
        // mpv may echo the requested seek or report a shorter file's end
        // before its duration. Keep the start until playback moves past it.
        if (_startingAtPosition) {
          if (!_playing || value <= _position || value >= _duration) return;
          _startingAtPosition = false;
        }
        // Actual forward progress can recover a native read/decoder hiccup. It
        // must not erase a failed request to replace the still-playing song.
        if (_engineFailed) {
          // A stopped decoder can publish a final zero. The null audio
          // driver can advance indefinitely without producing sound.
          if (_outputFailed || _loading || !_playing || value <= _position) {
            return;
          }
          _fault = null;
        }
        _position = value;
        _scheduleProgressSave();
        _maybePreload();
        _notify();
      }),
      engine.duration.listen((value) {
        if (_opening) {
          if (value > Duration.zero) _openingDuration = value;
          return;
        }
        if (_awaitingPlay ||
            _engineFailed ||
            (_startingAtPosition && value <= Duration.zero)) {
          return;
        }
        _duration = value;
        _notify();
      }),
      engine.queue.listen(_onNativeQueue),
      engine.completed.distinct().listen((value) {
        if (value &&
            health?.endedWithReadError == true &&
            (_opening || !_loading && _currentUri != null)) {
          // mpv can park at EOF when the server closes mid-stream. Keep the
          // queue and position for recovery instead of advancing the song.
          _onPlaybackFault(PlaybackFault.media, readError: true);
        }
        if (value && _engineFailed) {
          if (!_loading) sleepTimer.completeCurrentTrack();
          return;
        }
        if (_opening && value) {
          // A restored item has no previous native track. Its seek can hit
          // EOF before open returns. Otherwise a late untagged EOF cannot
          // confirm that a newly requested stream started.
          if (isRestored) _openingEnded = true;
          return;
        }
        if (_awaitingPlay) return;
        if (value && _startingAtPosition) {
          _stopAtResumeEof();
          sleepTimer.completeCurrentTrack();
          _saveProgress();
          _notify();
          return;
        }
        _completed = value;
        if (value && !_loading) {
          _saveProgress();
          if (sleepTimer.completeCurrentTrack() ||
              _sleepPausedGeneration == _generation) {
            return;
          }
          if (_current != null) {
            unawaited(_advance(automatic: true));
          } else if (_localFile != null) {
            unawaited(_completeLocal());
          }
        }
      }),
      faults.listen(_onPlaybackFault),
    ]);
    if (engine case ApplicationQueueAudioEngine navigation) {
      navigation.useApplicationQueueNavigation(true);
      _subscriptions.add(
        navigation.navigationRequests.listen((command) {
          if (command == AudioQueueNavigation.next) {
            unawaited(next());
          } else {
            unawaited(previous());
          }
        }),
      );
    }
  }

  final AudioEngine engine;
  late final audioEffects = AudioEffectsController(engine);
  late final sleepTimer = PlaybackSleepTimer(
    onElapsed: _pauseForSleep,
    canFinishCurrentTrack: () =>
        _playing &&
        _currentUri != null &&
        !_loading &&
        !_completed &&
        !_engineFailed,
  );
  int? _sleepPausedGeneration;
  final TrackPlaybackResolver resolver;
  final OnlinePlaybackSettingsController settings;
  final ConfirmLocalPlayback confirmLocal;
  final bool Function()? canConfirmLocal;
  final DiagnosticRecorder? diagnostics;
  final PreloadDiskCache? preloadCache;
  final PlaybackSessionStore? sessionStore;
  Future<void> _sessionWrites = Future.value();
  PlaybackSession? _lastSession;
  Timer? _progressSave;
  late bool _rememberPosition;
  DiagnosticTrace? _playingTrace;
  final RecommendationQueue queue = RecommendationQueue();
  late final RecommendationContinuation continuation;
  late final NextTrackPreloader _preloader;
  late OnlinePlaybackPreferences _preloadPreferences;
  static const _decoderStartTimeout = Duration(seconds: 15);
  static const _preloadCheckInterval = Duration(seconds: 3);
  Duration? _preloadCheckPosition;
  Duration? _preloadLastPosition;
  Timer? _preloadCheck;
  Timer? _preloadPause;
  bool _catalogLocal = false;
  bool _seekAllowed = true;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Future<void> _engineTail = Future.value();
  Future<bool> Function()? _retry;
  QqTrack? _current;
  LocalAudioFile? _localFile;
  final _shuffle = _ShuffleOrder();
  QqTrack? _requested;
  AudioTrack? _external;
  String? _currentUri;
  PlaybackMedia? _playingMedia;
  PcmCancellation? _intent;
  void Function()? _watchControlled;
  AudioQueueSnapshot _nativeQueue = AudioQueueSnapshot.empty;
  bool _closed = false;
  bool _loading = false;
  bool _playing = false;
  bool _completed = false;
  int _generation = 0;
  int _queueRequest = 0;
  int? _openingGeneration;
  ({String uri, Completer<void> ready})? _pendingStart;
  Duration? _openingDuration;
  bool _openingEnded = false;
  bool _startingAtPosition = false;
  ({int generation, bool navigating})? _confirmation;
  PlaybackFault? _fault;
  bool get _engineFailed => _fault != null;
  bool get _outputFailed => _fault == PlaybackFault.audioOutput;
  String? _error;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;

  bool _officialStandard = false;
  String? _catalogQuality;

  /// The tier used for this stream can differ from the saved preference.
  /// For a file only show metadata actually read from it.
  String? get currentQualityLabel =>
      _current == null ? _fileQualityLabel(_localFile) : _catalogQuality;

  static String? _fileQualityLabel(LocalAudioFile? file) {
    final quality = file?.quality;
    if (quality?.isLossless == true) return '无损';
    if (quality?.bitrateKbps case final bitrate?) return '$bitrate kbps';
    return null;
  }

  String? get qualityNotice =>
      _current != null && _officialStandard ? 'QQ 音乐 · 标准音质' : null;
  QqTrack? get currentTrack => _current;
  String? get currentTitle =>
      _current?.title ??
      _external?.title ??
      (_loading ? _requested?.title : null);
  String get currentArtist =>
      _current?.artists.join('、') ??
      _external?.artist ??
      (_external == null && _loading ? _requested?.artists.join('、') : null) ??
      '';
  bool get canSeek =>
      _seekAllowed &&
      !isRestored &&
      !_loading &&
      hasMedia &&
      _duration > Duration.zero;
  bool get isRestored => _currentUri == null && _hasSelection;
  // After a failed initial seek, even a false/true EOF pair belongs to the
  // stopped item. A new open resets both flags in _commitTimeline.
  bool get _awaitingPlay => isRestored || (_startingAtPosition && _completed);
  bool get _opening => _loading && _openingGeneration == _generation;
  bool get isLoading => _loading;
  // A version picker may stay open indefinitely. Only real work or a still
  // playing previous song needs the CPU while a choice is outstanding.
  bool get needsPlaybackWakeLock =>
      (_playing && !_completed) ||
      (_loading && _confirmation?.generation != _generation);
  bool get confirmingNavigation =>
      _confirmation == (generation: _generation, navigating: true);
  bool get isPlaying => _playing;
  bool get hasMedia => currentTitle != null || queue.tracks.isNotEmpty;
  String? get error =>
      _error ??
      (_loading
          ? null
          : switch (_fault) {
              PlaybackFault.audioOutput =>
                const AudioOutputFailure().toString(),
              PlaybackFault.media => '播放失败，请重试。',
              null => null,
            });
  bool get canRetry => !_closed && !_loading && _retry != null && error != null;
  Duration get position => _position;
  Duration get duration => _duration;
  PlaybackMode get mode => settings.value.mode;
  bool get canChangeMode => !_closed && settings.isReady && !settings.isSaving;
  Future<bool> cycleMode() =>
      settings.save(settings.value.copyWith(mode: mode.next));
  String? get currentAlbum => _current?.album ?? _external?.album;
  AudioTrack? get localQueueTrack => _localFile == null ? null : _external;
  bool get canNext => _current != null
      ? queue.tracks.length > 1 || continuation.isActive
      : queue.tracks.isNotEmpty ||
            _nativeQueue.currentIndex + 1 < _nativeQueue.tracks.length;
  bool get canPrevious => _current != null
      ? queue.tracks.length > 1
      : _nativeQueue.currentIndex > 0;

  /// Restore the application queue only. No stream URL, file access or native
  /// playback is needed until the user chooses to play.
  Future<void> restoreSession({
    required Future<LocalAudioFile?> Function(int id) lookupLocal,
  }) async {
    bool untouched() => !_closed && _generation == 0 && !hasMedia;
    await settings.initialize();
    if (!untouched()) return;
    try {
      final session = await sessionStore?.load();
      if (session == null || !untouched()) return;
      final id = session.localFileId;
      final local = id == null ? null : await lookupLocal(id);
      if (!untouched()) return;
      final missingLocal = id != null && local == null;
      // Rescanning a replaced file can keep its row ID. Older snapshots
      // without a revision can restore the selection but not its timeline.
      final staleLocal =
          missingLocal ||
          (local != null && session.localFileRevision != local.revision);
      if (session.tracks.isNotEmpty) {
        queue.replace(
          session.tracks,
          startIndex: session.currentIndex ?? 0,
          allowLargeCatalog:
              session.tracks.length > RecommendationQueue.defaultMaxTracks,
        );
        if (session.currentIndex != null || missingLocal) {
          _current = queue.tracks[queue.currentIndex];
        }
        if (mode == PlaybackMode.shuffle) {
          _shuffle.restore(session.shuffleOrder);
        }
      }
      if (local != null) {
        _localFile = local;
        _external = _localTrack(local);
      }
      _lastSession = session;
      _duration = _metadataDuration;
      _position = Duration.zero;
      if (_rememberPosition && !staleLocal && isRestored) {
        if (session.duration > Duration.zero) _duration = session.duration;
        _position = _safePosition(session.position, _duration);
      }
      if (staleLocal || session.position != _position) _rememberQueue();
      _notify();
    } catch (_) {
      // A damaged snapshot or temporarily unavailable index must not block play.
    }
  }

  Duration get _metadataDuration => Duration(
    milliseconds: _localFile?.metadata.durationMs ?? _current?.durationMs ?? 0,
  );

  // A start beyond EOF can immediately advance the native player. Require a
  // known duration and leave the last five seconds for a fresh replay.
  static Duration _safePosition(Duration position, Duration duration) =>
      position > Duration.zero &&
          duration - position > const Duration(seconds: 5)
      ? position
      : Duration.zero;

  Duration get _sessionDuration =>
      _duration > Duration.zero ? _duration : _metadataDuration;
  bool get _hasSelection => _current != null || _localFile != null;
  bool get _canRecordPosition =>
      !_closed && sessionStore != null && _rememberPosition && _hasSelection;
  Duration get _sessionPosition => _canRecordPosition && !_completed
      ? _safePosition(_position, _sessionDuration)
      : Duration.zero;

  void _scheduleProgressSave() {
    if (!_canRecordPosition || _progressSave != null) return;
    // One timer for any number of native ticks, including Android background
    // playback. No recurring work while the player is idle.
    _progressSave = Timer(const Duration(seconds: 20), _saveProgress);
  }

  void _saveProgress() {
    _progressSave?.cancel();
    _progressSave = null;
    if (_canRecordPosition && _lastSession?.position != _sessionPosition) {
      _rememberQueue();
    }
  }

  void _rememberQueue() {
    final store = sessionStore;
    if (_closed || store == null) return;
    _progressSave?.cancel();
    _progressSave = null;
    final session = _lastSession = PlaybackSession(
      tracks: queue.tracks,
      currentIndex: _current == null ? null : queue.currentIndex,
      localFileId: _localFile?.id,
      localFileRevision: _localFile?.revision,
      position: _sessionPosition,
      duration: _sessionDuration,
      shuffleOrder: mode == PlaybackMode.shuffle && queue.tracks.isNotEmpty
          ? _shuffle.snapshot(queue)
          : const [],
    );
    // Never delay the player for disk I/O. Coalesce pending writes, but wait
    // for a rename already in flight before publishing a newer snapshot.
    _sessionWrites = _sessionWrites.then((_) async {
      if (!identical(session, _lastSession)) return;
      try {
        await store.save(session);
      } catch (_) {
        // Playback remains available on a full disk or read-only profile.
        if (identical(session, _lastSession)) _lastSession = null;
      }
    });
  }

  Future<void> flushSession() {
    _saveProgress();
    return _sessionWrites;
  }

  int get _remaining => mode == PlaybackMode.shuffle && queue.tracks.isNotEmpty
      ? _shuffle.remaining(queue)
      : queue.remaining;
  int _neighbor({bool previous = false}) => mode == PlaybackMode.shuffle
      ? _shuffle.neighbor(queue, previous: previous)
      : (queue.currentIndex + (previous ? -1 : 1)) % queue.tracks.length;

  DiagnosticFacts diagnosticSnapshot() => {
    DiagnosticField.loading: _loading,
    DiagnosticField.playWhenReady: _playing,
    DiagnosticField.hasMedia: hasMedia,
    DiagnosticField.positionMs: _position.inMilliseconds,
    DiagnosticField.durationMs: _duration.inMilliseconds,
    DiagnosticField.quality: settings.value.quality,
    DiagnosticField.queueSize: _current == null
        ? _nativeQueue.tracks.length
        : queue.tracks.length,
    DiagnosticField.queueIndex: _current == null
        ? _nativeQueue.currentIndex
        : queue.currentIndex,
  };

  void _settingsChanged() {
    final next = settings.value;
    final remember = settings.isReady && next.rememberPosition;
    if (_rememberPosition != remember) {
      _rememberPosition = remember;
      if (!remember && isRestored) _position = Duration.zero;
      if (_hasSelection) _rememberQueue();
    }
    // The preloader keys leases by preferences identity. A position-only
    // edit must neither drop a ready lease nor restart a failed attempt.
    final old = _preloadPreferences;
    if (identical(old, next) ||
        (old.mode == next.mode &&
            old.quality == next.quality &&
            old.preloadNext == next.preloadNext &&
            old.preloadCacheMiB == next.preloadCacheMiB &&
            old.preferredSourceId == next.preferredSourceId &&
            old.fallbackSourceId == next.fallbackSourceId &&
            listEquals(old.scriptOrder, next.scriptOrder) &&
            listEquals(old.fallbackOrder, next.fallbackOrder))) {
      _notify(); // Saving/initialization state also drives the mode button.
      return;
    }
    if (_preloadPreferences.mode != mode) {
      _shuffle.reset();
      if (queue.tracks.isNotEmpty) _rememberQueue();
    }
    _preloadPreferences = settings.value;
    _resetPreload();
    _schedulePreloadCheck();
    _notify();
  }

  void _resetPreload({bool preserveFailedAttempt = false}) {
    _clearPreloadPause();
    _preloader.reset(preserveFailedAttempt: preserveFailedAttempt);
    _clearPreloadCheck();
  }

  void _suspendPreload({bool pendingOnly = false}) {
    _clearPreloadPause();
    _preloader.cancel(pendingOnly: pendingOnly);
    _clearPreloadCheck();
  }

  void _onPlaybackFault(PlaybackFault fault, {bool readError = false}) {
    // During resolution, untagged events belong to the previous medium.
    if (_loading ? !_opening : _currentUri == null) return;
    if (!_loading && !_outputFailed && (_fault != fault || readError)) {
      // A parked EOF has no corresponding native end-file event.
      _playingTrace?.record(DiagnosticEvent.playbackInterrupted, {
        DiagnosticField.reason: fault,
        if (readError) DiagnosticField.readError: true,
        DiagnosticField.positionMs: _position.inMilliseconds,
      });
    }
    _suspendPreload();
    if (!_outputFailed) _fault = fault;
    _finishStartWait();
    if (!_loading && _outputFailed && _playing) {
      _playing = false;
      final generation = _generation;
      unawaited(
        _serializeEngine(() async {
          if (_closed || generation != _generation) return;
          try {
            await engine.pause();
          } catch (_) {
            // Keep the audio device error visible.
          }
        }),
      );
    }
    _notify();
  }

  void _clearPreloadCheck() {
    _preloadCheck?.cancel();
    _preloadCheck = null;
    _preloadCheckPosition = _preloadLastPosition = null;
  }

  void _clearPreloadPause() {
    _preloadPause?.cancel();
    _preloadPause = null;
  }

  void _pausePreloadAfterCompletionSignal() {
    _clearPreloadCheck();
    if (_closed || !_preloader.hasUnclaimedTask) return;
    // The native engine can publish not-playing immediately before EOF on
    // another event stream. Keep the attempt for that transition, not a pause.
    _preloadPause = Timer(const Duration(milliseconds: 200), () {
      _preloadPause = null;
      if (!_closed && !_playing && !_loading) {
        // A genuine native pause has the same meaning as the UI pause,
        // including a fresh stability window when playback resumes.
        _resetPreload(preserveFailedAttempt: true);
      }
    });
  }

  Future<void> clearPreloadCache() async {
    _suspendPreload();
    await preloadCache?.clearUnused();
  }

  bool get _canCheckPreload =>
      !_closed &&
      !_loading &&
      !_completed &&
      !_engineFailed &&
      _playing &&
      _current != null &&
      settings.isReady &&
      settings.value.preloadNext &&
      preloadCache?.isClearing != true &&
      engine is BufferedAudioEngine &&
      mode != PlaybackMode.repeatOne &&
      queue.tracks.length >= 2;

  // Sample the same decoder state when position events become sparse in
  // the background. A timer alone must never count as playback progress.
  void _schedulePreloadCheck() {
    if (_preloadCheck != null || !_canCheckPreload) return;
    if (engine case LiveBufferedAudioEngine player) {
      _preloadCheckPosition ??= player.playbackPosition;
      _preloadLastPosition ??= _preloadCheckPosition;
      _preloadCheck = Timer(_preloadCheckInterval, () {
        _preloadCheck = null;
        if (_canCheckPreload) _maybePreload(player.playbackPosition);
      });
    }
  }

  void _maybePreload([Duration? sample]) {
    if (!_canCheckPreload) return;
    final snapshot = (engine as BufferedAudioEngine).playbackBuffer;
    final position = sample ?? _position;
    if (!snapshot.playing || snapshot.waiting || position < Duration.zero) {
      _suspendPreload(pendingOnly: true);
      // mpv's initial load and a network pause have distinct event streams.
      // A stalled snapshot may have no matching paused-for-cache event.
      _schedulePreloadCheck();
      return;
    }
    final last = _preloadLastPosition;
    if (last != null &&
        (position < last ||
            position - last >
                _preloadCheckInterval + const Duration(milliseconds: 500))) {
      _suspendPreload();
    }
    _preloadLastPosition = position;
    final previousCheck = _preloadCheckPosition ??= position;
    if (position - previousCheck < _preloadCheckInterval) {
      _schedulePreloadCheck();
      return;
    }
    _preloadCheckPosition = position;
    final bufferedToEnd =
        snapshot.duration > Duration.zero &&
        snapshot.bufferedThrough > Duration.zero &&
        snapshot.bufferedThrough >=
            snapshot.duration - const Duration(milliseconds: 500);
    if (!_catalogLocal &&
        snapshot.bufferedThrough - position < const Duration(seconds: 10) &&
        !bufferedToEnd) {
      _preloader.cancel(pendingOnly: true);
      _schedulePreloadCheck();
      return;
    }
    if (continuation.isActive && _remaining == 0) {
      _schedulePreloadCheck();
      return;
    }
    final index = _neighbor();
    final next = queue.tracks[index];
    if (next.identity == _current!.identity) return;
    _preloader.onEligibleProgress(next, _preloadPreferences);
    if (_preloader.hasUnclaimedTask) _schedulePreloadCheck();
  }

  /// Claim the next queue while its tracks are still being fetched. A newer
  /// request or a selection already entering playback supersedes this one.
  bool Function() beginQueueRequest() {
    final request = ++_queueRequest;
    final generation = _generation;
    return () =>
        !_closed && request == _queueRequest && generation == _generation;
  }

  Future<bool> playQueue(
    List<QqTrack> tracks, {
    int startIndex = 0,
    bool allowLargeCatalog = false,
    NextRecommendationBatch? nextRecommendationBatch,
  }) async {
    // A fixed collection can exceed the rolling radio window. An unbounded
    // recommendation provider always keeps its original queue budget.
    final largeCatalog = allowLargeCatalog && nextRecommendationBatch == null;
    final draft = RecommendationQueue();
    try {
      draft.replace(
        tracks,
        startIndex: startIndex,
        allowLargeCatalog: largeCatalog,
      );
    } catch (error) {
      _report(error, stage: DiagnosticStage.resolve);
      return false;
    }
    Future<bool> start({required bool manualRetry}) {
      _resetPreload();
      continuation.stop();
      return _load(draft.tracks[draft.currentIndex], () {
        _shuffle.reset();
        queue.replace(
          draft.tracks,
          startIndex: draft.currentIndex,
          allowLargeCatalog: largeCatalog,
        );
        if (nextRecommendationBatch != null) {
          continuation.begin(nextRecommendationBatch);
        }
      }, manualRetry: manualRetry);
    }

    _retry = () => start(manualRetry: true);
    return start(manualRetry: false);
  }

  Future<bool> select(int index) => _select(index, navigating: false);

  Future<bool> _navigateTo(int index) => _select(index, navigating: true);

  // A read interruption may be temporary. Prefer an alternative on the first
  // retry when backups are configured. A lone source can recheck its URL now.
  Future<bool> _retryCurrent() {
    final interrupted = _engineFailed && _error == null ? _playingMedia : null;
    final preferBackup =
        !_outputFailed && settings.value.selectedBackups.isNotEmpty;
    return _select(
      queue.currentIndex,
      navigating: false,
      manualRetry: true,
      retryPosition: interrupted == null ? null : _position,
      rejected: preferBackup ? interrupted : null,
    );
  }

  Future<bool> _select(
    int index, {
    required bool navigating,
    bool manualRetry = false,
    Duration? retryPosition,
    PlaybackMedia? rejected,
  }) {
    if (index < 0 || index >= queue.tracks.length || _closed) {
      return Future.value(false);
    }
    final track = queue.tracks[index];
    // Carry the resume point into further manual attempts. Each attempt gets
    // its own exclusions for any media rejected during automatic reselection.
    _retry = () => _select(
      queue.tracks.indexWhere((item) => item.identity == track.identity),
      navigating: false,
      manualRetry: true,
      retryPosition: retryPosition,
    );
    // A recommendation append may trim the front while resolution is pending.
    return queue.retainSelection(
      track.identity,
      () => _load(
        track,
        () => queue.select(
          queue.tracks.indexWhere((t) => t.identity == track.identity),
        ),
        navigating: navigating,
        manualRetry: manualRetry,
        retryPosition: retryPosition,
        rejected: rejected,
        resume:
            retryPosition == null && isRestored && identical(track, _current),
      ),
    );
  }

  Future<bool> _load(
    QqTrack track,
    void Function() commitQueue, {
    bool navigating = false,
    bool resume = false,
    bool manualRetry = false,
    Duration? retryPosition,
    PlaybackMedia? rejected,
  }) async {
    if (_closed) return false;
    _clearPreloadPause();
    _preloader.keepFor(track);
    _clearPreloadCheck();
    sleepTimer.trackChanged();
    final generation = ++_generation;
    _intent?.cancel();
    final intent = _intent = PcmCancellation();
    bool isCurrent() => !_closed && generation == _generation;
    final trace = diagnostics?.begin(DiagnosticOperation.playback);
    trace?.record(DiagnosticEvent.playbackRequested);
    var stage = DiagnosticStage.preferences;
    var committed = false;
    var failed = false;
    final recovery = PlaybackRecovery(previous: rejected);
    final replacements = PcmCancellation();
    final unlink = intent.listen(replacements.cancel);
    void Function()? cancelDeadline;
    _loading = true;
    _requested = track;
    _error = null;
    _notify();
    try {
      await settings.initialize();
      if (!isCurrent()) return false;
      if (!settings.isReady) throw StateError('Preferences unavailable');
      final preferences = settings.value;
      final preloadPreferences = _preloadPreferences;
      stage = DiagnosticStage.resolve;
      Future<ResolvedPlaybackTrack> resolve(
        PcmCancellation work,
      ) => resolver.resolve(
        track,
        preferences.quality,
        preferredSourceId: preferences.preferredSourceId,
        fallbackSourceId: preferences.fallbackSourceId,
        fallbackOrder: preferences.fallbackOrder,
        scriptOrder: preferences.scriptOrder,
        manualRetry: manualRetry,
        recovery: recovery,
        confirm: (track, local) async {
          _preloader.cancel();
          // Check after matching: the screen may have turned off during I/O.
          // This also covers queue navigation from background media keys.
          if (navigating && canConfirmLocal?.call() == false) {
            return const LocalPlaybackChoice.online();
          }
          _confirmation = (generation: generation, navigating: navigating);
          _notify();
          try {
            return await confirmLocal(track, local);
          } finally {
            if (isCurrent()) {
              _confirmation = null;
              _notify();
            }
          }
        },
        isCurrent: isCurrent,
        cancellation: work,
        trace: trace,
        takePreloaded: () {
          // The local version picker has no deadline. Once online selection
          // begins, a failed engine open must not restart the whole clock.
          cancelDeadline = recovery.deadlines.schedule(
            const Duration(seconds: 60),
            replacements.cancel,
          );
          return _preloader.take(track, preloadPreferences, intent);
        },
      );
      var resolved = await resolve(intent);
      while (true) {
        stage = DiagnosticStage.engine;
        try {
          await _openResolved(
            track,
            resolved,
            commitQueue,
            generation: generation,
            intent: intent,
            resume: resume,
            retryPosition: retryPosition,
            trace: trace,
          );
          committed = true;
          break;
        } on PlaybackOpenFailure {
          if (!isCurrent()) return false;
          final stream = resolved.stream;
          if (stream == null) rethrow;
          recovery.reject(stream);
          _fault = PlaybackFault.media;
          stage = DiagnosticStage.resolve;
          try {
            replacements.check();
            resolved = await replacements.until(
              resolve(replacements),
              discard: (late) {
                if (late.stream case ControlledOnlineStream stream) {
                  stream.owner.cancel();
                  stream.input.close();
                }
              },
            );
          } on PcmCancelled {
            intent.check();
            if (!replacements.cancelled) rethrow;
            throw const LxRequestException(LxRequestFailure.timeout);
          }
        }
      }
      if (!isCurrent()) return false;
      if (mode != PlaybackMode.repeatOne) unawaited(continuation.check());
      return true;
    } on PlaybackCancelled {
      return false;
    } on PcmCancelled {
      return false;
    } catch (error) {
      if (isCurrent()) {
        failed = true;
        if (stage == DiagnosticStage.engine) {
          _fault = error is AudioOutputFailure
              ? PlaybackFault.audioOutput
              : PlaybackFault.media;
        }
        _report(error, stage: stage, trace: trace);
      }
      return false;
    } finally {
      if (!committed && !failed) {
        trace?.record(DiagnosticEvent.playbackCancelled, {
          DiagnosticField.stage: stage,
        });
      }
      cancelDeadline?.call();
      unlink();
      if (identical(_intent, intent)) _intent = null;
      if (isCurrent()) {
        _resetPreload();
        if (isRestored) _playing = false;
        _loading = false;
        _schedulePreloadCheck();
        _requested = null;
        _notify();
      }
    }
  }

  Future<void> _openResolved(
    QqTrack track,
    ResolvedPlaybackTrack resolved,
    void Function() commitQueue, {
    required int generation,
    required PcmCancellation intent,
    required bool resume,
    required Duration? retryPosition,
    required DiagnosticTrace? trace,
  }) async {
    bool isCurrent() => !_closed && generation == _generation;
    final managed = switch (resolved.stream) {
      ControlledOnlineStream stream => stream,
      _ => null,
    };
    var ownedByEngine = false;
    var opening = false;
    var committed = false;
    try {
      await _serializeEngine(() async {
        if (!isCurrent()) throw const PlaybackCancelled();
        _beginOpening(generation, stream: resolved.stream);
        final input = managed?.input;
        final medium = switch (input) {
          ControlledEncodedInput(:final format) => switch (format) {
            ControlledAudioFormat.mp3 => DiagnosticMedium.mp3,
            ControlledAudioFormat.flac => DiagnosticMedium.flac,
            ControlledAudioFormat.m4a => DiagnosticMedium.m4a,
            ControlledAudioFormat.aac => DiagnosticMedium.aac,
          },
          ControlledPcmInput() => DiagnosticMedium.wave,
          _ =>
            resolved.localFile != null
                ? DiagnosticMedium.file
                : DiagnosticMedium.directStream,
        };
        final seekable = switch (input) {
          ControlledPcmInput(:final seekable) => seekable,
          ControlledEncodedInput(:final seekable) => seekable,
          _ => null,
        };
        final length = switch (input) {
          ControlledPcmInput(:final frames, :final sampleRate)
              when sampleRate > 0 =>
            Duration(
              microseconds:
                  frames * Duration.microsecondsPerSecond ~/ sampleRate,
            ),
          _ =>
            VerifiedAudioDuration.of(input) ??
                Duration(
                  milliseconds:
                      resolved.localFile?.metadata.durationMs ??
                      track.durationMs ??
                      0,
                ),
        };
        final point = retryPosition == null || resolved.stream == null
            ? Duration.zero
            : _safePosition(retryPosition, length);
        final start = seekable == false
            ? null
            : resume
            ? _resumeStart(length)
            : point > Duration.zero
            ? point
            : null;
        trace?.record(DiagnosticEvent.engineOpening, {
          DiagnosticField.medium: medium,
          if (_pendingStart != null)
            DiagnosticField.timeoutMs: _decoderStartTimeout.inMilliseconds,
          DiagnosticField.quality:
              resolved.stream?.effectiveQuality ?? settings.value.quality,
          DiagnosticField.seekable: seekable,
        });
        // A local match can be a different release. Leave the catalog image
        // unset so the session follows the file's embedded artwork and tags.
        final artwork =
            defaultTargetPlatform == TargetPlatform.android &&
                resolved.localFile == null
            ? track.artwork
            : null;
        opening = true;
        if (managed case final stream?) {
          final player = engine;
          stream.owner.check();
          if (input is ControlledPcmInput &&
              player is ControlledPcmAudioEngine) {
            ownedByEngine = true;
            await (player as ControlledPcmAudioEngine).openControlledPcm(
              input,
              title: track.title,
              start: start,
              artist: track.artists.join('、'),
              album: track.album,
              artwork: artwork,
              identity: resolved.uri,
              cancellation: stream.owner,
              opening: intent,
            );
          } else if (input is ControlledEncodedInput &&
              player is ControlledEncodedAudioEngine) {
            ownedByEngine = true;
            await (player as ControlledEncodedAudioEngine)
                .openControlledEncoded(
                  input,
                  title: track.title,
                  start: start,
                  artist: track.artists.join('、'),
                  album: track.album,
                  artwork: artwork,
                  identity: resolved.uri,
                  cancellation: stream.owner,
                  opening: intent,
                );
          } else {
            throw const OnlineException(OnlineErrorKind.unsupportedFormat);
          }
        } else {
          await engine.openQueue([
            AudioTrack(
              uri: resolved.uri,
              isCatalogStream: resolved.stream != null,
              title: track.title,
              start: start,
              artist: track.artists.join('、'),
              album: track.album,
              artwork: artwork,
            ),
          ]);
        }
        try {
          if (_pendingStart != null) {
            await _waitForStart(intent, managed?.owner);
          }
          if (!isCurrent()) throw const PlaybackCancelled();
          managed?.owner.check();
          _checkOpening();
          opening = false;
          if (_sleepPausedGeneration == generation) await engine.pause();
          if (!isCurrent()) throw const PlaybackCancelled();
          managed?.owner.check();
          _checkOpening();
        } catch (_) {
          await _discardOpening(managed);
          rethrow;
        }
        _stopWatchingControlled();
        commitQueue();
        _retry = _retryCurrent;
        _error = null;
        _localFile = null;
        _current = track;
        _officialStandard = resolved.stream?.accountStandardOnly ?? false;
        _catalogQuality =
            resolved.stream?.effectiveQuality.label ??
            _fileQualityLabel(resolved.localFile);
        _catalogLocal = resolved.localFile != null;
        _seekAllowed = seekable ?? true;
        _external = null;
        _currentUri = resolved.uri;
        _playingMedia = resolved.stream == null
            ? null
            : resolved.stream!.media ?? PlaybackMedia(resolved.stream!.uri);
        _playingTrace = trace;
        if (managed case final stream?) {
          _watchControlled = stream.owner.listen(() {
            if (_currentUri != resolved.uri || _closed) return;
            trace?.record(DiagnosticEvent.controlledRevoked);
            _suspendPreload();
            _completed = true;
            _seekAllowed = false;
            _playing = false;
            sleepTimer.completeCurrentTrack();
            _notify();
          });
        }
        _commitTimeline(length, start);
        trace?.record(DiagnosticEvent.playbackReady, {
          DiagnosticField.medium: medium,
        });
        committed = true;
      });
    } on PcmCancelled {
      rethrow;
    } on PlaybackCancelled {
      rethrow;
    } catch (error) {
      if (!isCurrent()) throw const PlaybackCancelled();
      intent.check();
      managed?.owner.check();
      if (_outputFailed) throw const AudioOutputFailure();
      // Never switch online for a failed local choice, revoked stream,
      // credential failure or an error committing the application queue.
      if (!opening ||
          error is AudioOutputFailure ||
          resolved.stream == null ||
          error is OnlineException && !canTryNextSource(error)) {
        rethrow;
      }
      trace?.record(DiagnosticEvent.engineOpenFailed, diagnosticFailure(error));
      throw const PlaybackOpenFailure();
    } finally {
      if (_openingGeneration == generation) {
        _openingGeneration = null;
        _pendingStart = null;
      }
      if (!committed && managed != null) {
        managed.owner.cancel();
        if (!ownedByEngine) managed.input.close();
      }
    }
  }

  Duration? _resumeStart(Duration length) {
    if (!_rememberPosition) return null;
    final point = _safePosition(
      _position,
      length > Duration.zero ? length : _duration,
    );
    return point > Duration.zero ? point : null;
  }

  void _beginOpening(int generation, {OnlineStream? stream}) {
    _openingGeneration = generation;
    _pendingStart = stream != null && engine is PlaybackStartAudioEngine
        ? (uri: stream.uri.toString(), ready: Completer<void>())
        : null;
    _openingDuration = null;
    _openingEnded = false;
    _fault = null;
  }

  void _finishStartWait() {
    final ready = _pendingStart?.ready;
    if (ready != null && !ready.isCompleted) ready.complete();
  }

  // A successful load command replaced the previous native entry. Retain the
  // selection and position, but require Play to reopen the selected track.
  Future<void> _discardOpening(ControlledOnlineStream? managed) async {
    if (_closed || !_loading) return; // An external player took over.
    _stopWatchingControlled();
    _currentUri = null;
    _playingMedia = null;
    _playingTrace = null;
    _playing = false;
    // Cancelling the owner tears down controlled inputs. A paused direct URL
    // could still finish loading and be resumed by a native media key.
    if (managed != null) return;
    if (engine case StoppableAudioEngine player) {
      await player.stop();
    } else {
      await engine.pause();
    }
  }

  // The command can finish before mpv has even requested the file. Wait
  // for decoder startup, a fault, or cancellation by either owner.
  Future<void> _waitForStart(
    PcmCancellation intent,
    PcmCancellation? owner,
  ) async {
    final pending = _pendingStart!;
    final unlink = intent.listen(_finishStartWait);
    final revoke = owner?.listen(_finishStartWait);
    try {
      await pending.ready.future.timeout(_decoderStartTimeout);
    } finally {
      unlink();
      revoke?.call();
    }
  }

  void _checkOpening() {
    if (_outputFailed) throw const AudioOutputFailure();
    if (_engineFailed) throw const PlaybackOpenFailure();
  }

  void _stopAtResumeEof() {
    _completed = true;
    _position = Duration.zero;
    _playing = false;
  }

  void _commitTimeline(Duration length, Duration? start) {
    _startingAtPosition = start != null;
    _position = start ?? Duration.zero;
    _duration =
        _openingDuration ??
        (start != null && length == Duration.zero ? _duration : length);
    _completed = false;
    if (_startingAtPosition && _openingEnded) _stopAtResumeEof();
    _rememberQueue();
  }

  /// The library route has already verified this file using playFile.
  Future<void> playLocal(LocalAudioFile file) => _openLocal(file);

  AudioTrack _localTrack(LocalAudioFile file, {Duration? start}) => AudioTrack(
    uri: file.location.locator,
    title: file.displayTitle,
    start: start,
    artist: file.metadata.artist.isEmpty ? null : file.metadata.artist,
    album: file.metadata.album.isEmpty ? null : file.metadata.album,
  );

  Future<void> _openLocal(LocalAudioFile file, {bool reopen = false}) async {
    if (_closed) throw const PlaybackCancelled();
    final resume = reopen && isRestored;
    _resetPreload();
    sleepTimer.trackChanged();
    final generation = ++_generation;
    final trace = diagnostics?.begin(DiagnosticOperation.playback);
    trace?.record(DiagnosticEvent.playbackRequested, {
      DiagnosticField.medium: DiagnosticMedium.file,
    });
    _intent?.cancel();
    if (!reopen) continuation.stop();
    _retry = null;
    _requested = null;
    _loading = true;
    _error = null;
    _notify();
    try {
      if (resume) file = await resolver.prepareLocal(file);
      await _serializeEngine(() async {
        if (_closed || generation != _generation) {
          throw const PlaybackCancelled();
        }
        final length = Duration(milliseconds: file.metadata.durationMs ?? 0);
        final start = resume ? _resumeStart(length) : null;
        final track = _localTrack(file, start: start);
        trace?.record(DiagnosticEvent.engineOpening, {
          DiagnosticField.medium: DiagnosticMedium.file,
        });
        _beginOpening(generation);
        await engine.openQueue([track]);
        if (_closed || generation != _generation) {
          throw const PlaybackCancelled();
        }
        if (_sleepPausedGeneration == generation) await engine.pause();
        if (_closed || generation != _generation) {
          throw const PlaybackCancelled();
        }
        _checkOpening();
        if (!reopen) {
          queue.clear();
          _shuffle.reset();
        }
        _error = null;
        _stopWatchingControlled();
        _current = null;
        _localFile = file;
        _external = track;
        _seekAllowed = true;
        _currentUri = track.uri;
        _playingMedia = null;
        _playingTrace = trace;
        _commitTimeline(length, start);
        trace?.record(DiagnosticEvent.playbackReady, {
          DiagnosticField.medium: DiagnosticMedium.file,
        });
      });
    } on PlaybackCancelled {
      trace?.record(DiagnosticEvent.playbackCancelled);
      rethrow;
    } catch (error) {
      if (trace?.active == true) {
        trace!.record(DiagnosticEvent.playbackFailed, {
          DiagnosticField.stage: DiagnosticStage.engine,
          ...diagnosticFailure(error),
        });
      }
      rethrow;
    } finally {
      if (_openingGeneration == generation) _openingGeneration = null;
      if (!_closed && generation == _generation) {
        if (isRestored) _playing = false;
        _loading = false;
        _notify();
      }
    }
  }

  int append(List<QqTrack> tracks, {bool allowLargeCatalog = false}) {
    if (_closed || tracks.isEmpty) return 0;
    final added = queue.append(tracks, allowLargeCatalog: allowLargeCatalog);
    if (added > 0) {
      // Explicitly adding a fixed collection turns a radio queue into a fixed
      // queue too; future radio batches must not inherit its larger budget.
      if (allowLargeCatalog) continuation.stop();
      _rememberQueue();
    }
    _notify();
    return added;
  }

  void releaseCatalogQueue() {
    if (_closed) return;
    _resetPreload();
    sleepTimer.trackChanged();
    _generation++;
    _intent?.cancel();
    _stopWatchingControlled();
    continuation.stop();
    queue.clear();
    _startingAtPosition = false;
    if (isRestored) {
      _external = null;
      _duration = Duration.zero;
      _position = Duration.zero;
    }
    if (_current != null && _currentUri != null) {
      _external = AudioTrack(uri: _currentUri!, title: _current!.title);
    }
    _localFile = null;
    _shuffle.reset();
    _current = null;
    _playingMedia = null;
    _requested = null;
    _loading = false;
    _retry = null;
    _error = null;
    _fault = null;
    _rememberQueue();
    _notify();
  }

  Future<void> _completeLocal() async {
    if (mode != PlaybackMode.repeatOne && queue.tracks.isNotEmpty) {
      await _navigateTo(0);
    } else {
      await _reopenLocal();
    }
  }

  Future<bool> _reopenLocal() async {
    final generation = _generation + 1;
    try {
      await _openLocal(_localFile!, reopen: true);
      return true;
    } on PlaybackCancelled {
      return false;
    } catch (error) {
      if (!_closed && generation == _generation) {
        _retry = _reopenLocal;
        _report(error);
      }
      return false;
    }
  }

  Future<bool> next() => _advance(automatic: false);

  Future<bool> _advance({required bool automatic}) async {
    if (_closed || _loading) return false;
    _action(DiagnosticAction.next);
    final generation = _generation;
    // A fresh manual command may resume playback, but a sleep deadline must
    // still stop it if it fires while the command awaits more tracks.
    if (!automatic) _sleepPausedGeneration = null;
    bool stoppedBySleep() => _sleepPausedGeneration == generation;
    if (stoppedBySleep()) return false;
    if (_current == null && queue.tracks.isNotEmpty) return _navigateTo(0);
    if (_current != null) {
      if (automatic && mode == PlaybackMode.repeatOne) {
        return _navigateTo(queue.currentIndex);
      }
      if (_remaining == 0 && continuation.isActive) {
        await continuation.check();
        if (_closed ||
            _loading ||
            generation != _generation ||
            stoppedBySleep()) {
          return false;
        }
      }
      if (automatic && mode == PlaybackMode.repeatOne) {
        return _navigateTo(queue.currentIndex);
      }
      if (!automatic && queue.tracks.length == 1) return false;
      return _navigateTo(_neighbor());
    }
    try {
      var moved = false;
      await _serializeEngine(() async {
        if (!_closed && generation == _generation && !stoppedBySleep()) {
          moved = await engine.next();
        }
      });
      return moved;
    } catch (error) {
      if (_closed || generation != _generation) return false;
      _action(DiagnosticAction.next, error: error);
      _report(error);
      return false;
    }
  }

  Future<bool> previous() async {
    if (_closed || _loading) return false;
    _action(DiagnosticAction.previous);
    if (_current != null) {
      return queue.tracks.length > 1
          ? _navigateTo(_neighbor(previous: true))
          : false;
    }
    final generation = _generation;
    try {
      var moved = false;
      await _serializeEngine(() async {
        if (!_closed && generation == _generation) {
          moved = await engine.previous();
        }
      });
      return moved;
    } catch (error) {
      if (_closed || generation != _generation) return false;
      _action(DiagnosticAction.previous, error: error);
      _report(error);
      return false;
    }
  }

  Future<void> togglePlay() async {
    if (_closed || _loading || !hasMedia) return;
    _sleepPausedGeneration = null;
    final action = _playing ? DiagnosticAction.pause : DiagnosticAction.play;
    if (_playing) _resetPreload(preserveFailedAttempt: true);
    _action(action);
    if ((isRestored || _completed) && _localFile != null) {
      await _reopenLocal();
      return;
    }
    if (_current != null && (_completed || isRestored)) {
      await select(queue.currentIndex);
      return;
    }
    if (currentTitle == null && queue.tracks.isNotEmpty) {
      await select(0);
      return;
    }
    final generation = _generation;
    try {
      final pause = _playing;
      await _serializeEngine(() async {
        if (!_closed && generation == _generation) {
          await (pause ? engine.pause() : engine.play());
          if (pause && generation == _generation) _saveProgress();
        }
      });
    } catch (error) {
      if (_closed || generation != _generation) return;
      _action(action, error: error);
      _report(error);
    }
  }

  Future<void> _pauseForSleep() async {
    if (_closed) return;
    final generation = _generation;
    _sleepPausedGeneration = generation;
    _resetPreload(preserveFailedAttempt: true);
    _playing = false;
    _notify();
    try {
      await _serializeEngine(() async {
        if (_closed || generation != _generation) return;
        await engine.pause();
        _saveProgress();
      });
    } catch (error) {
      if (_closed || generation != _generation) return;
      _action(DiagnosticAction.pause, error: error);
      _report(error);
    }
  }

  Future<void> seek(Duration target) async {
    if (_closed || _loading || isRestored) return;
    _startingAtPosition = false;
    _resetPreload(preserveFailedAttempt: true);
    _action(DiagnosticAction.seek, target: target);
    final generation = _generation;
    try {
      await _serializeEngine(() async {
        if (!_closed && generation == _generation) await engine.seek(target);
      });
      if (generation == _generation) _schedulePreloadCheck();
    } catch (error) {
      if (_closed || generation != _generation) return;
      _action(DiagnosticAction.seek, error: error);
      _report(error);
    }
  }

  Future<bool> retry() {
    if (!canRetry) return Future.value(false);
    _action(DiagnosticAction.retry);
    return _retry?.call() ?? Future.value(false);
  }

  void _action(DiagnosticAction action, {Duration? target, Object? error}) {
    if (diagnostics?.enabled != true) return;
    final event = error == null
        ? DiagnosticEvent.playbackAction
        : DiagnosticEvent.playbackActionFailed;
    final facts = {
      DiagnosticField.action: action,
      DiagnosticField.positionMs: (target ?? _position).inMilliseconds,
      if (error != null) ...diagnosticFailure(error),
    };
    final trace = _playingTrace;
    if (trace?.active == true) {
      trace!.record(event, facts);
    } else {
      diagnostics!.record(event, facts);
    }
  }

  Future<void> _serializeEngine(Future<void> Function() action) {
    final result = _engineTail.then((_) => action());
    _engineTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  void _onNativeQueue(AudioQueueSnapshot snapshot) {
    if (_closed) return;
    // An empty playlist or a late notification after an abandoned load
    // cannot replace the retained selection. External opens release it first.
    if (_hasSelection &&
        (snapshot.currentTrack == null || isRestored && !_loading)) {
      return;
    }
    _nativeQueue = snapshot;
    if (!_loading && snapshot.currentTrack?.uri != _currentUri) {
      _resetPreload();
      sleepTimer.trackChanged();
      _startingAtPosition = false;
      _generation++;
      _intent?.cancel();
      _stopWatchingControlled();
      continuation.stop();
      queue.clear();
      _localFile = null;
      _shuffle.reset();
      _current = null;
      _external = snapshot.currentTrack;
      _error = null;
      _fault = null;
      _retry = null;
      _completed = false;
      _seekAllowed = true;
      _playingTrace = null;
      _currentUri = snapshot.currentTrack?.uri;
      _playingMedia = null;
      _rememberQueue();
    }
    _notify();
  }

  void _stopWatchingControlled() {
    _watchControlled?.call();
    _watchControlled = null;
  }

  void _report(Object error, {DiagnosticStage? stage, DiagnosticTrace? trace}) {
    if (_closed) return;
    if (stage != null && diagnostics?.enabled == true) {
      final facts = {DiagnosticField.stage: stage, ...diagnosticFailure(error)};
      if (trace == null) {
        diagnostics!.record(DiagnosticEvent.playbackFailed, facts);
      } else {
        trace.record(DiagnosticEvent.playbackFailed, facts);
      }
    }
    _suspendPreload();
    _error = switch (error) {
      AudioOutputFailure value => value.toString(),
      OnlineException value => value.toString(),
      LibraryPlaybackException value => value.toString(),
      _ => '播放失败，请重试。',
    };
    _notify();
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  @override
  void dispose() {
    if (_closed) return;
    _saveProgress();
    _closed = true;
    sleepTimer.dispose();
    audioEffects.dispose();
    _resetPreload();
    settings.removeListener(_settingsChanged);
    resolver.sources.changes.removeListener(_resetPreload);
    if (engine case ApplicationQueueAudioEngine navigation) {
      navigation.useApplicationQueueNavigation(false);
    }
    _generation++;
    _intent?.cancel();
    _stopWatchingControlled();
    continuation.stop();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    super.dispose();
  }
}

/// A permutation of catalog identities, not native URLs. Peeking for preload,
/// advancing and stepping back all consult the same order. Appends retain the
/// relative order of existing tracks; a replacement starts a new shuffle.
class _ShuffleOrder {
  List<QqTrack>? _snapshot;
  final _order = <String>[];
  void restore(List<String> order) {
    reset();
    _order.addAll(order);
  }

  List<String> snapshot(RecommendationQueue queue) {
    _position(queue);
    return List.unmodifiable(_order);
  }

  void reset() {
    _snapshot = null;
    _order.clear();
  }

  int _position(RecommendationQueue queue) {
    final tracks = queue.tracks;
    if (!identical(_snapshot, tracks)) {
      final ids = tracks.map((t) => t.identity).toSet();
      _order.removeWhere((id) => !ids.contains(id));
      if (_order.isEmpty) _order.add(tracks[queue.currentIndex].identity);
      _order.addAll(ids.difference(_order.toSet()).toList()..shuffle());
      _snapshot = tracks;
    }
    return _order.indexOf(tracks[queue.currentIndex].identity);
  }

  int remaining(RecommendationQueue queue) =>
      queue.tracks.length - 1 - _position(queue);
  int neighbor(RecommendationQueue queue, {required bool previous}) {
    final tracks = queue.tracks;
    final i = _position(queue);
    final id = _order[(i + (previous ? -1 : 1)) % _order.length];
    return tracks.indexWhere((t) => t.identity == id);
  }
}
