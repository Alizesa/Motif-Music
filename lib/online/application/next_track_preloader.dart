import 'dart:async';

import '../../audio/controlled_encoded.dart';
import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../../settings/online_playback_preferences.dart';
import '../domain/playback_source.dart';
import '../qq/qq_track.dart';
import 'preload_disk_cache.dart';

typedef PrepareNextTrack = Future<ControlledOnlineStream?> Function(
  QqTrack,
  OnlinePlaybackPreferences,
  PcmCancellation,
  DiagnosticTrace?,
);

/// One checked next-track lease. Only matching playback progress can keep an
/// unused lease alive; a foreground handoff adopts the in-flight task instead
/// of starting a second resolution.
final class NextTrackPreloader {
  NextTrackPreloader({required this.prepare, this.diagnostics, this.diskCache});

  final PrepareNextTrack prepare;
  final DiagnosticRecorder? diagnostics;
  final PreloadDiskCache? diskCache;
  // Match the foreground selection budget across metadata and all sources.
  static const _workTimeout = Duration(seconds: 60);
  static const _idleTimeout = Duration(seconds: 20);
  QqTrack? _attempted;
  _PreloadTask? _slot;
  bool get hasUnclaimedTask => _slot != null && !_slot!.claimed;

  void onEligibleProgress(
    QqTrack track,
    OnlinePlaybackPreferences preferences,
  ) {
    if (identical(_attempted, track)) {
      final task = _slot;
      if (task != null &&
          !task.claimed &&
          task.ready != null &&
          identical(task.preferences, preferences)) {
        if (task.idle.elapsed >= _idleTimeout) {
          _discard(task, DiagnosticResult.skipped);
        } else {
          _renewReadyLease(task);
        }
      }
      return; // Never restart failed work or extend the preparation deadline.
    }
    cancel();
    _attempted = track;
    final trace = diagnostics?.begin(DiagnosticOperation.preload);
    final task = _slot = _PreloadTask(track, preferences, trace);
    trace?.record(DiagnosticEvent.preloadStarted, {
      DiagnosticField.timeoutMs: _workTimeout.inMilliseconds,
    });
    task.timer = Timer(
      _workTimeout,
      () => _discard(
        task,
        DiagnosticResult.failed,
        error: TimeoutException('Preload preparation', _workTimeout),
      ),
    );
    unawaited(_run(task));
  }

  Future<void> _run(_PreloadTask task) async {
    try {
      final result = await task.work.until(
        prepare(task.track, task.preferences, task.work, task.trace),
        discard: _close,
      );
      if (!identical(_slot, task)) {
        _close(result);
        return;
      }
      if (result == null || result.owner.cancelled) {
        _close(result);
        _discard(task, DiagnosticResult.skipped);
        return;
      }
      final ready =
          diskCache?.wrap(result, task.preferences.preloadCacheBytes) ?? result;
      task.timer?.cancel();
      task.ready = ready;
      if (!task.claimed) {
        _renewReadyLease(task);
        task.unwatch = ready.owner.listen(
          () => _discard(task, DiagnosticResult.cancelled),
        );
      }
      task.trace?.record(DiagnosticEvent.preloadReady);
      task.finish();
    } catch (error) {
      if (identical(_slot, task)) {
        _discard(task, DiagnosticResult.failed, error: error);
      }
    }
  }

  void _renewReadyLease(_PreloadTask task) {
    task.timer?.cancel();
    task.idle
      ..reset()
      ..start();
    task.timer = Timer(
      _idleTimeout,
      () => _discard(task, DiagnosticResult.skipped),
    );
  }

  void keepFor(QqTrack track) {
    final task = _slot;
    if (task != null && !identical(task.track, track)) {
      _discard(task, DiagnosticResult.cancelled);
    }
  }

  Future<ControlledOnlineStream?> take(
    QqTrack track,
    OnlinePlaybackPreferences preferences,
    PcmCancellation cancellation,
  ) async {
    cancellation.check();
    final task = _slot;
    if (task == null) return null;
    if (!identical(track, task.track) ||
        !identical(preferences, task.preferences) ||
        task.claimed) {
      if (!task.claimed) _discard(task, DiagnosticResult.skipped);
      return null;
    }
    if (task.ready == null) {
      task.claimed = true;
      final unlink = cancellation.listen(
        () => _discard(task, DiagnosticResult.cancelled),
      );
      task.trace?.record(DiagnosticEvent.preloadHandoffWaiting);
      try {
        await task.settled.future;
        cancellation.check();
      } finally {
        unlink();
      }
    }
    if (!identical(_slot, task)) return null;
    final result = task.ready;
    if (result == null ||
        result.owner.cancelled ||
        (result.requireSeekable &&
            !switch (result.input) {
              ControlledEncodedInput(:final seekable) => seekable,
              ControlledPcmInput(:final seekable) => seekable,
              _ => false,
            }) ||
        task.idle.elapsed >= _idleTimeout) {
      _discard(task, DiagnosticResult.skipped);
      return null;
    }
    if (result.input case CachedPreloadInput cached) cached.claim();
    _slot = null;
    task.detach();
    task.trace?.record(DiagnosticEvent.preloadUsed);
    return result;
  }

  void cancel({bool pendingOnly = false}) {
    final task = _slot;
    if (task == null) return;
    if (!pendingOnly || task.ready == null) {
      _discard(task, DiagnosticResult.cancelled);
    } else if (task.ready!.input case CachedPreloadInput cached) {
      cached.stopFilling();
    }
  }

  void reset() {
    cancel();
    _attempted = null;
  }

  void _discard(_PreloadTask task, DiagnosticResult reason, {Object? error}) {
    if (!identical(_slot, task)) return;
    _slot = null;
    task.detach();
    task.work.cancel();
    _close(task.ready);
    task.finish();
    task.trace?.record(DiagnosticEvent.preloadDiscarded, {
      DiagnosticField.state: reason,
      if (error != null) ...diagnosticFailure(error),
    });
  }

  static void _close(ControlledOnlineStream? stream) {
    stream?.owner.cancel();
    stream?.input.close();
  }
}

final class _PreloadTask {
  _PreloadTask(this.track, this.preferences, this.trace);
  final QqTrack track;
  final OnlinePlaybackPreferences preferences;
  final DiagnosticTrace? trace;
  final work = PcmCancellation();
  final settled = Completer<void>();
  final idle = Stopwatch();
  bool claimed = false;
  ControlledOnlineStream? ready;
  void Function()? unwatch;
  Timer? timer;

  void finish() {
    if (!settled.isCompleted) settled.complete();
  }

  void detach() {
    timer?.cancel();
    unwatch?.call();
    idle.stop();
  }
}
