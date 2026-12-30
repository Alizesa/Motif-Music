import 'dart:async';

import 'package:flutter/foundation.dart';

enum SleepTimerMode { off, duration, endOfTrack }

/// Owned by the playback session, so navigation never cancels a sleep timer.
class PlaybackSleepTimer extends ChangeNotifier {
  PlaybackSleepTimer({required this.onElapsed});

  final Future<void> Function() onElapsed;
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
    _timer?.cancel();
    _mode = SleepTimerMode.duration;
    _deadline = DateTime.now().add(duration);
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
