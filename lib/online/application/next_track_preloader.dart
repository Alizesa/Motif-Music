import 'dart:async';

import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../../settings/online_playback_preferences.dart';
import '../domain/playback_source.dart';
import '../qq/qq_track.dart';

typedef PrepareNextTrack = Future<ControlledOnlineStream?> Function(
  QqTrack,
  OnlinePlaybackPreferences,
  PcmCancellation,
  DiagnosticTrace?,
);

/// A single short-lived resource lease, not an address or disk cache. Pending
/// work never blocks a foreground play; a verified result is transferred once.
final class NextTrackPreloader {
  NextTrackPreloader({required this.prepare, this.diagnostics});

  final PrepareNextTrack prepare;
  final DiagnosticRecorder? diagnostics;
  static const _workTimeout = Duration(seconds: 10);
  static const _readyTimeout = Duration(seconds: 20);
  QqTrack? _attempted;
  _PreloadTask? _slot;

  void start(QqTrack track, OnlinePlaybackPreferences preferences) {
    if (identical(_attempted, track)) return;
    cancel();
    _attempted = track;
    final trace = diagnostics?.begin(DiagnosticOperation.preload);
    final task = _slot = _PreloadTask(track, preferences, trace);
    trace?.record(DiagnosticEvent.preloadStarted);
    task.timer = Timer(
      _workTimeout,
      () => _discard(task, DiagnosticResult.failed),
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
      task.timer?.cancel();
      task.ready = result;
      task.age.start();
      task.timer = Timer(
        _readyTimeout,
        () => _discard(task, DiagnosticResult.skipped),
      );
      task.unwatch = result.owner.listen(
        () => _discard(task, DiagnosticResult.cancelled),
      );
      task.trace?.record(DiagnosticEvent.preloadReady);
    } catch (error) {
      if (identical(_slot, task)) {
        _discard(task, DiagnosticResult.failed, error: error);
      }
    }
  }

  void keepReadyFor(QqTrack track) {
    final task = _slot;
    if (task != null && (!identical(task.track, track) || task.ready == null)) {
      _discard(task, DiagnosticResult.cancelled);
    }
  }

  ControlledOnlineStream? take(
    QqTrack track,
    OnlinePlaybackPreferences preferences,
  ) {
    final task = _slot;
    final result = task?.ready;
    if (task == null || result == null) return null;
    if (!identical(track, task.track) ||
        !identical(preferences, task.preferences) ||
        result.owner.cancelled ||
        task.age.elapsed >= _readyTimeout) {
      _discard(task, DiagnosticResult.skipped);
      return null;
    }
    _slot = null;
    task.detach();
    task.trace?.record(DiagnosticEvent.preloadUsed);
    return result;
  }

  void cancel({bool pendingOnly = false}) {
    final task = _slot;
    if (task != null && (!pendingOnly || task.ready == null)) {
      _discard(task, DiagnosticResult.cancelled);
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
  final age = Stopwatch();
  ControlledOnlineStream? ready;
  void Function()? unwatch;
  Timer? timer;

  void detach() {
    timer?.cancel();
    unwatch?.call();
    age.stop();
  }
}
