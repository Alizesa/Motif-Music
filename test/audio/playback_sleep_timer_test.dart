import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/playback_sleep_timer.dart';

void main() {
  testWidgets('custom duration expires once and clears its deadline', (
    t,
  ) async {
    final now = DateTime(2026, 12, 30, 23, 50);
    var elapsed = 0;
    final timer = PlaybackSleepTimer(
      now: () => now,
      canFinishCurrentTrack: () => true,
      onElapsed: () async => elapsed++,
    );
    addTearDown(timer.dispose);

    timer.start(const Duration(minutes: 37));
    expect(timer.mode, SleepTimerMode.duration);
    expect(timer.deadline, DateTime(2026, 12, 31, 0, 27));
    await t.pump(const Duration(minutes: 37) - const Duration(seconds: 1));
    expect(elapsed, 0);
    await t.pump(const Duration(seconds: 1));
    expect(elapsed, 1);
    expect(timer.isActive, isFalse);
    expect(timer.deadline, isNull);
    await t.pump(const Duration(days: 1));
    expect(elapsed, 1);
  });

  final clockCases = [
    (
      name: 'later today',
      now: DateTime(2026, 12, 30, 12, 15, 45),
      hour: 13,
      minute: 7,
      deadline: DateTime(2026, 12, 30, 13, 7),
    ),
    (
      name: 'earlier time tomorrow',
      now: DateTime(2026, 12, 30, 12, 15, 45),
      hour: 12,
      minute: 0,
      deadline: DateTime(2026, 12, 31, 12),
    ),
    (
      name: 'equal time tomorrow',
      now: DateTime(2026, 12, 30, 12, 15),
      hour: 12,
      minute: 15,
      deadline: DateTime(2026, 12, 31, 12, 15),
    ),
    (
      name: 'current minute tomorrow',
      now: DateTime(2026, 12, 30, 12, 15, 59),
      hour: 12,
      minute: 15,
      deadline: DateTime(2026, 12, 31, 12, 15),
    ),
    (
      name: 'midnight across year boundary',
      now: DateTime(2026, 12, 31, 23, 59, 30),
      hour: 0,
      minute: 0,
      deadline: DateTime(2027),
    ),
    (
      name: 'leap day across month boundary',
      now: DateTime(2028, 2, 29, 23, 30),
      hour: 0,
      minute: 10,
      deadline: DateTime(2028, 3, 1, 0, 10),
    ),
    (
      name: 'calendar day across spring DST change',
      now: DateTime(2026, 3, 8, 0, 15),
      hour: 0,
      minute: 0,
      deadline: DateTime(2026, 3, 9),
    ),
    (
      name: 'calendar day across fall DST change',
      now: DateTime(2026, 11, 1, 0, 15),
      hour: 0,
      minute: 0,
      deadline: DateTime(2026, 11, 2),
    ),
  ];
  for (final scenario in clockCases) {
    testWidgets('clock time schedules ${scenario.name}', (t) async {
      var elapsed = 0;
      final timer = PlaybackSleepTimer(
        now: () => scenario.now,
        canFinishCurrentTrack: () => true,
        onElapsed: () async => elapsed++,
      );
      addTearDown(timer.dispose);

      timer.startAt(hour: scenario.hour, minute: scenario.minute);
      expect(timer.mode, SleepTimerMode.clock);
      expect(timer.deadline, scenario.deadline);
      expect(timer.isActive, isTrue);
      await t.pump(
        scenario.deadline.difference(scenario.now) -
            const Duration(milliseconds: 1),
      );
      expect(elapsed, 0);
      await t.pump(const Duration(milliseconds: 1));
      expect(elapsed, 1);
      expect(timer.isActive, isFalse);
    });
  }

  testWidgets('clock and duration replace each other and cancel old timers', (
    t,
  ) async {
    var now = DateTime(2026, 12, 30, 12);
    var elapsed = 0;
    final timer = PlaybackSleepTimer(
      now: () => now,
      canFinishCurrentTrack: () => true,
      onElapsed: () async => elapsed++,
    );
    addTearDown(timer.dispose);

    timer.start(const Duration(minutes: 10));
    timer.startAt(hour: 12, minute: 20);
    await t.pump(const Duration(minutes: 10));
    now = now.add(const Duration(minutes: 10));
    expect(elapsed, 0);
    timer.start(const Duration(minutes: 30));
    await t.pump(const Duration(minutes: 10));
    now = now.add(const Duration(minutes: 10));
    expect(elapsed, 0);
    timer.startAt(hour: 13, minute: 0);
    timer.trackChanged();
    expect(timer.isActive, isTrue);
    timer.cancel();
    await t.pump(const Duration(hours: 1));
    expect(elapsed, 0);
    expect(timer.deadline, isNull);
    expect(timer.mode, SleepTimerMode.off);
  });

  testWidgets('clock waits only for the song playing at the deadline', (
    t,
  ) async {
    var elapsed = 0;
    var playing = false;
    final timer = PlaybackSleepTimer(
      now: () => DateTime(2026, 12, 31, 23, 59),
      canFinishCurrentTrack: () => playing,
      onElapsed: () async => elapsed++,
    );
    addTearDown(timer.dispose);

    timer.setFinishCurrentTrack(true);
    expect(timer.isActive, isFalse);
    timer.startAt(hour: 0, minute: 0);
    expect(timer.completeCurrentTrack(), isFalse);
    await t.pump(const Duration(seconds: 59));
    timer.trackChanged();
    playing = true;
    expect(timer.deadline, DateTime(2027));
    await t.pump(const Duration(seconds: 1));
    expect(elapsed, 0);
    expect(timer.isWaitingForTrack, isTrue);
    expect(timer.deadline, isNull);
    expect(timer.completeCurrentTrack(), isTrue);
    expect(timer.completeCurrentTrack(), isFalse);
    expect(timer.isActive, isFalse);
    expect(elapsed, 1);
  });

  testWidgets('switch changes preserve the deadline and can cancel waiting', (
    t,
  ) async {
    var elapsed = 0;
    final timer = PlaybackSleepTimer(
      canFinishCurrentTrack: () => true,
      onElapsed: () async => elapsed++,
    );
    addTearDown(timer.dispose);
    timer.start(const Duration(minutes: 1));
    final deadline = timer.deadline;
    await t.pump(const Duration(seconds: 30));
    timer.setFinishCurrentTrack(true);
    expect(timer.deadline, deadline);
    await t.pump(const Duration(seconds: 30));
    expect(timer.isWaitingForTrack, isTrue);
    timer.setFinishCurrentTrack(false);
    expect(timer.isActive, isFalse);
    expect(timer.completeCurrentTrack(), isFalse);
    expect(elapsed, 0);

    timer.setFinishCurrentTrack(true);
    timer.start(const Duration(minutes: 1));
    await t.pump(const Duration(minutes: 1));
    expect(timer.isWaitingForTrack, isTrue);
    timer.start(const Duration(minutes: 2));
    expect(timer.completeCurrentTrack(), isFalse);
    timer.setFinishCurrentTrack(false);
    await t.pump(const Duration(minutes: 2));
    expect(elapsed, 1);
  });

  testWidgets('invalid input preserves the existing timer', (t) async {
    var elapsed = 0;
    final timer = PlaybackSleepTimer(
      canFinishCurrentTrack: () => true,
      onElapsed: () async => elapsed++,
    );
    addTearDown(timer.dispose);
    timer.start(const Duration(minutes: 37));
    final deadline = timer.deadline;

    for (final duration in [
      Duration.zero,
      const Duration(minutes: -1),
      const Duration(minutes: 1441),
    ]) {
      expect(() => timer.start(duration), throwsRangeError);
    }
    for (final hour in [-1, 24]) {
      expect(() => timer.startAt(hour: hour, minute: 0), throwsRangeError);
    }
    for (final minute in [-1, 60]) {
      expect(() => timer.startAt(hour: 0, minute: minute), throwsRangeError);
    }
    expect(timer.deadline, deadline);
    await t.pump(const Duration(minutes: 37));
    expect(elapsed, 1);
  });
}
