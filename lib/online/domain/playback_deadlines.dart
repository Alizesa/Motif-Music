import 'dart:async';

/// Deadlines for one playback request share a clock. Human verification
/// suspends network budgets without extending them for unrelated requests.
final class PlaybackDeadlines {
  PlaybackDeadlines({Stopwatch? clock})
    : _clock = (clock ?? Stopwatch())..start();

  final Stopwatch _clock;
  final _timers = <void Function()>{};

  /// Returns a cancellation callback for just this deadline.
  void Function() schedule(Duration limit, void Function() expire) {
    final end = _clock.elapsed + limit;
    Timer? timer;
    void update() {
      timer?.cancel();
      if (!_clock.isRunning) return;
      timer = Timer(end - _clock.elapsed, () {
        _timers.remove(update);
        expire();
      });
    }

    _timers.add(update);
    update();
    return () {
      _timers.remove(update);
      timer?.cancel();
    };
  }

  void setWaitingForUser(bool waiting) {
    if (waiting) {
      _clock.stop();
    } else {
      _clock.start();
    }
    for (final update in _timers) {
      update();
    }
  }
}
