import 'dart:async';

import 'package:flutter/foundation.dart';

enum SleepTimerMode { off, duration, clock, waitingForTrack }

/// Owned by the playback session, so navigation never cancels a sleep timer.
class PlaybackSleepTimer extends ChangeNotifier {
  PlaybackSleepTimer({
    required this.onElapsed,
    required this.canFinishCurrentTrack,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Future<void> Function() onElapsed;
  final bool Function() canFinishCurrentTrack;
  final DateTime Function() _now;
  Timer? _timer;
  SleepTimerMode _mode = SleepTimerMode.off;
  DateTime? _deadline;
  bool _finishCurrentTrack = false;

  SleepTimerMode get mode => _mode;
  DateTime? get deadline => _deadline;
  bool get isActive => _mode != SleepTimerMode.off;
  bool get isWaitingForTrack => _mode == SleepTimerMode.waitingForTrack;
  bool get finishCurrentTrack => _finishCurrentTrack;

  /// The preference lasts for this session, independently of the deadline.
  void setFinishCurrentTrack(bool value) {
    if (_finishCurrentTrack == value) return;
    _finishCurrentTrack = value;
    if (isWaitingForTrack) {
      cancel();
      return;
    }
    notifyListeners();
  }

  void start(Duration duration) {
    if (duration <= Duration.zero || duration > const Duration(hours: 24)) {
      throw RangeError('定时时长需在 0 到 24 小时之间。');
    }
    _schedule(SleepTimerMode.duration, duration, _now().add(duration));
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
    _schedule(SleepTimerMode.clock, deadline.difference(now), deadline);
  }

  void _schedule(SleepTimerMode mode, Duration duration, DateTime deadline) {
    _timer?.cancel();
    _mode = mode;
    _deadline = deadline;
    _timer = Timer(duration, _onDeadline);
    notifyListeners();
  }

  void _onDeadline() {
    if (!_finishCurrentTrack || !canFinishCurrentTrack()) {
      _pause();
      return;
    }
    _timer = null;
    _deadline = null;
    _mode = SleepTimerMode.waitingForTrack;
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
    if (isWaitingForTrack) cancel();
  }

  bool completeCurrentTrack() {
    if (!isWaitingForTrack) return false;
    _pause();
    return true;
  }

  void _pause() {
    cancel();
    unawaited(onElapsed());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
