import 'dart:async';

import 'package:flutter/foundation.dart';

enum SleepTimerMode { off, duration, endOfTrack }

/// Owned by the playback session, so navigation never cancels a sleep timer.
class PlaybackSleepTimer extends ChangeNotifier {
  PlaybackSleepTimer({required this.onElapsed, DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final Future<void> Function() onElapsed;
  final DateTime Function() _now;
  Timer? _timer;
  SleepTimerMode _mode = SleepTimerMode.off;
  DateTime? _deadline;

  SleepTimerMode get mode => _mode;
  DateTime? get deadline => _deadline;
  bool get isActive => _mode != SleepTimerMode.off;

  void start(Duration duration) {
    if (duration <= Duration.zero || duration > const Duration(hours: 24)) {
      throw RangeError('定时时长需在 0 到 24 小时之间。');
    }
    _schedule(duration, _now().add(duration));
  }

  /// Uses the next local occurrence, advancing by calendar date across DST.
  void startAt({required int hour, required int minute}) {
    RangeError.checkValueInInterval(hour, 0, 23, 'hour');
    RangeError.checkValueInInterval(minute, 0, 59, 'minute');
    final now = _now().toLocal();
    var deadline = DateTime(now.year, now.month, now.day, hour, minute);
    if (!deadline.isAfter(now)) {
      deadline = DateTime(now.year, now.month, now.day + 1, hour, minute);
    }
    _schedule(deadline.difference(now), deadline);
  }

  void _schedule(Duration duration, DateTime deadline) {
    _timer?.cancel();
    _mode = SleepTimerMode.duration;
    _deadline = deadline;
    _timer = Timer(duration, _elapsed);
    notifyListeners();
  }

  void stopAfterCurrentTrack() {
    _timer?.cancel();
    _timer = null;
    _deadline = null;
    _mode = SleepTimerMode.endOfTrack;
    notifyListeners();
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    _deadline = null;
    _mode = SleepTimerMode.off;
    notifyListeners();
  }

  /// A manual track change cancels only the timer anchored to the old song.
  void trackChanged() {
    if (_mode == SleepTimerMode.endOfTrack) cancel();
  }

  bool completeCurrentTrack() {
    if (_mode != SleepTimerMode.endOfTrack) return false;
    _elapsed();
    return true;
  }

  void _elapsed() {
    cancel();
    unawaited(onElapsed());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
