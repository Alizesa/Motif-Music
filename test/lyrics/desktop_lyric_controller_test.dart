import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/features/settings/desktop_lyric_settings_page.dart';
import 'package:motif/lyrics/desktop/desktop_lyric_controller.dart';
import 'package:motif/lyrics/desktop/desktop_lyric_host.dart';
import 'package:motif/lyrics/desktop/desktop_lyric_layout.dart';
import 'package:motif/lyrics/desktop/desktop_lyric_settings.dart';
import 'package:motif/lyrics/timed_lyrics.dart';
import 'package:motif/lyrics/lyric_display_controller.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/qq/qq_track.dart';

import '../online/playback_fakes.dart';
import '../support/desktop_lyric_store.dart';

class _Clock extends ChangeNotifier implements OnlinePlaybackController {
  @override
  QqTrack? currentTrack;
  @override
  bool isLoading = false;
  @override
  bool isRestored = false;
  @override
  String? error;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = const Duration(minutes: 3);
  void tick(int ms) {
    position = Duration(milliseconds: ms);
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Host implements DesktopLyricHost {
  final permissions = <bool>[];
  Completer<LyricDisplay>? displayGate;
  bool allowed = true;
  int hides = 0, updates = 0, displays = 0;
  final frames = <(int, bool, int, bool)>[];
  final sizes = <(int, int)>[];
  final masks = <Uint8List>[];
  Int32List? rects;
  void Function()? changed, requestLock;
  @override
  void watch({
    void Function()? onDisplayChanged,
    void Function()? onLockRequested,
  }) {
    changed = onDisplayChanged;
    requestLock = onLockRequested;
  }

  @override
  Future<bool> permission({bool request = false}) async {
    permissions.add(request);
    return allowed;
  }

  @override
  Future<LyricDisplay> display() async {
    displays++;
    if (displayGate case final gate?) return gate.future;
    return (width: 400, height: 600, scale: 1.0);
  }

  @override
  Future<void> present(
    int id,
    int w,
    int h,
    Uint8List pixels,
    Int32List clip,
    int opacity, {
    required bool vertical,
    required bool locked,
  }) async {
    expect(pixels.length, w * h * 4);
    frames.add((id, vertical, opacity, locked));
    sizes.add((w, h));
    masks.add(pixels);
    rects = clip;
  }

  @override
  Future<void> highlight(int id, Int32List clip) async {
    expect(id, frames.last.$1);
    updates++;
    rects = clip;
  }

  @override
  Future<void> hide() async {
    hides++;
  }
}

Future<void> until(bool Function() done) async {
  final timer = Stopwatch()..start();
  while (!done()) {
    if (timer.elapsed > const Duration(seconds: 5)) {
      fail('Desktop lyric update did not settle');
    }
    await Future<void>.delayed(const Duration(milliseconds: 3));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Clock clock;
  late MemoryDesktopLyricStore store;
  late _Host host;
  late DesktopLyricController c;
  late LyricDisplayController lyricDisplay;
  final owners = <PcmCancellation>[], loads = <QqTrack>[];
  late Future<TimedLyrics> Function(QqTrack, PcmCancellation) read;
  TimedLyrics doc() => TimedLyrics([
    LyricLine(0, 'Hello', words: [const LyricWord(0, 4000, 'Hello')]),
    LyricLine(5000, '次句'),
  ]);
  void setup() {
    clock = _Clock();
    store = MemoryDesktopLyricStore();
    host = _Host();
    lyricDisplay = LyricDisplayController();
    loads.clear();
    owners.clear();
    read = (_, _) async => doc();
    c = DesktopLyricController(
      lyricDisplay: lyricDisplay,
      playback: clock,
      store: store,
      host: host,
      load: (track, owner) {
        loads.add(track);
        owners.add(owner);
        return read(track, owner);
      },
    );
  }

  setUp(setup);
  tearDown(() {
    c.dispose();
    lyricDisplay.dispose();
    clock.dispose();
  });
  test('default off does not load or prompt; user denial is actionable and never saved as enabled', () async {
    clock.currentTrack = playbackTrack(1);
    await c.initialize();
    clock.tick(600);
    expect(host.permissions, isEmpty);
    expect(loads, isEmpty);
    host.allowed = false;
    await c.save(c.value.copyWith(enabled: true));
    expect(host.permissions, [true]);
    expect(store.saved.enabled, isFalse);
    expect(c.message, contains('悬浮窗权限'));
    expect(loads, isEmpty);
  });
  test('restored consent uses non-interactive check and reuses the mask on confirmed position changes', () async {
    clock.currentTrack = playbackTrack(1);
    clock.isRestored = true;
    store.saved = const DesktopLyricSettings(enabled: true);
    await c.initialize();
    expect(loads, isEmpty);
    clock.isRestored = false;
    clock.tick(0);
    await until(() => host.frames.length == 1);
    expect(host.permissions, [false]);
    expect(host.rects, isEmpty);
    clock.tick(900);
    await until(() => host.updates == 1);
    final old = host.rects!.toList();
    clock.tick(900);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(host.updates, 1);
    clock.tick(3100);
    await until(() => host.updates == 2);
    expect(host.rects!.last, old.last);
    expect(host.rects![2], greaterThan(old[2]));
    clock.tick(900);
    await until(() => host.updates == 3);
    expect(host.rects, old);
    expect(host.frames, hasLength(1));
    await c.save(c.value.copyWith(vertical: true, fontSize: 36, opacity: 65));
    await until(() => host.frames.length == 2);
    expect(host.frames.last.$2, isTrue);
    expect(host.frames.last.$3, 65);
    host.changed!();
    await until(() => host.frames.length == 3);
    expect(host.displays, 2);
    expect(loads, hasLength(1));
    clock.tick(5200);
    await until(() => host.frames.length == 4);
    expect(host.updates, 3);
    host.allowed = false;
    await c.onResume();
    expect(c.value.enabled, isFalse);
    expect(host.permissions, [false, false]);
    expect(host.changed, isNull);
    expect(host.hides, 1);
  });
  test('long press locks once across lines, settings unlock, and late presses are ignored', () async {
    clock.currentTrack = playbackTrack(1);
    store.saved = const DesktopLyricSettings(enabled: true);
    await c.initialize();
    await until(() => host.frames.length == 1);
    expect(host.frames.single.$4, isFalse);
    final requestLock = host.requestLock!;
    store.fail = true;
    requestLock();
    await until(() => !c.busy);
    expect(c.value.locked, isFalse);
    expect(host.frames, hasLength(1));
    store.fail = false;
    requestLock();
    await until(() => host.frames.length == 2);
    expect(store.saved.locked, isTrue);
    expect(host.frames.last.$4, isTrue);
    requestLock();
    expect(c.busy, isFalse);
    clock.tick(5200);
    await until(() => host.frames.length == 3);
    expect(host.frames.last.$4, isTrue);
    await c.save(c.value.copyWith(locked: false));
    await until(() => host.frames.length == 4);
    expect(host.frames.last.$4, isFalse);
    expect(loads, hasLength(1));
    await c.save(c.value.copyWith(enabled: false));
    expect(host.requestLock, isNull);
    requestLock();
    expect(c.busy, isFalse);
    expect(store.saved.locked, isFalse);
  });
  test('changing/disabling track cancels shared-reader leases and drops late documents', () async {
    final gates = <Completer<TimedLyrics>>[];
    read = (_, _) {
      final gate = Completer<TimedLyrics>();
      gates.add(gate);
      return gate.future;
    };
    clock.currentTrack = playbackTrack(1);
    await c.initialize();
    await c.save(c.value.copyWith(enabled: true));
    expect(gates, hasLength(1));
    clock.currentTrack = playbackTrack(2);
    clock.tick(0);
    expect(owners.first.cancelled, isTrue);
    gates[0].complete(doc());
    await Future<void>.delayed(Duration.zero);
    expect(host.frames, isEmpty);
    gates[1].complete(doc());
    await until(() => host.frames.isNotEmpty);
    clock.isLoading = true;
    clock.tick(0);
    expect(host.hides, 1);
    clock.isLoading = false;
    clock.currentTrack = playbackTrack(3);
    clock.tick(0);
    await c.save(c.value.copyWith(enabled: false));
    expect(owners.last.cancelled, isTrue);
    gates.last.complete(doc());
    await Future<void>.delayed(Duration.zero);
    expect(host.frames, hasLength(1));
    clock.currentTrack = null;
    clock.tick(10);
    expect(loads, hasLength(3));
  });
  for (final vertical in [false, true]) {
    test(
      'shared translation changes redraw a paused cached line immediately ($vertical)',
      () async {
        final cached = TimedLyrics([
          LyricLine(0, 'AB', translation: 'Translated words'),
          LyricLine(5000, 'No translation'),
        ]);
        read = (_, _) async => cached;
        clock.currentTrack = playbackTrack(1);
        store.saved = DesktopLyricSettings(enabled: true, vertical: vertical);
        await c.initialize();
        await until(() => host.frames.length == 1);
        final withTranslation = host.sizes.single;
        lyricDisplay.toggleTranslation();
        await until(() => host.frames.length == 2);
        final originalOnly = host.sizes.last;
        expect(
          vertical ? originalOnly.$1 : originalOnly.$2,
          lessThan(vertical ? withTranslation.$1 : withTranslation.$2),
        );
        expect(clock.position, Duration.zero);
        expect(loads, hasLength(1));
        expect(store.saved.toJson().keys, isNot(contains('translation')));
        lyricDisplay.toggleTranslation();
        await until(() => host.frames.length == 3);
        expect(host.sizes.last, withTranslation);
        expect(host.masks.last, host.masks.first);
        // A cache hit for a new track still obeys the same choice.
        lyricDisplay.toggleTranslation();
        await until(() => host.frames.length == 4);
        clock.currentTrack = playbackTrack(2);
        clock.tick(0);
        await until(() => host.frames.length == 5);
        expect(loads, hasLength(2));
        expect(host.sizes.last, originalOnly);
        clock.tick(5200);
        await until(() => host.frames.length == 6);
        final missing = host.masks.last;
        final missingSize = host.sizes.last;
        lyricDisplay.toggleTranslation();
        await until(() => host.frames.length == 7);
        expect(host.sizes.last, missingSize);
        expect(host.masks.last, missing);
        expect(loads, hasLength(2));
      },
    );
  }
  test(
    'translation changes supersede an in-flight render without reloading',
    () async {
      read = (_, _) async =>
          TimedLyrics([LyricLine(0, 'AB', translation: 'Translation')]);
      clock.currentTrack = playbackTrack(1);
      host.displayGate = Completer<LyricDisplay>();
      store.saved = const DesktopLyricSettings(enabled: true);
      await c.initialize();
      await until(() => host.displays == 1);
      lyricDisplay.toggleTranslation();
      host.displayGate!.complete((width: 400, height: 600, scale: 1.0));
      await until(() => host.frames.length == 1);
      final expected = DesktopLyricLayout.build(LyricLine(0, 'AB'), c.value, (
        width: 400,
        height: 600,
        scale: 1.0,
      ));
      addTearDown(expected.dispose);
      expect(host.masks.single, await expected.raster(0));
      expect(loads, hasLength(1));
      c.dispose();
      lyricDisplay.toggleTranslation();
      expect(host.frames, hasLength(1));
    },
  );
  test('local-only, instrumental and failed lyrics never leave stale words or retry per tick', () async {
    store.saved = const DesktopLyricSettings(enabled: true);
    await c.initialize();
    expect(loads, isEmpty);
    clock.currentTrack = playbackTrack(1);
    clock.tick(0);
    await until(() => host.frames.length == 1);
    read = (_, _) async => TimedLyrics.instrumental();
    clock.currentTrack = playbackTrack(2);
    clock.tick(0);
    await Future<void>.delayed(Duration.zero);
    expect(host.hides, 1);
    expect(host.frames, hasLength(1));
    read = (_, _) async => throw StateError('source');
    clock.currentTrack = playbackTrack(3);
    clock.tick(0);
    await Future<void>.delayed(Duration.zero);
    clock.tick(2000);
    expect(loads, hasLength(3));
  });
  test('an in-flight display request cannot reopen an overlay after disable or disposal', () async {
    clock.currentTrack = playbackTrack(1);
    host.displayGate = Completer<LyricDisplay>();
    await c.initialize();
    await c.save(c.value.copyWith(enabled: true));
    await until(() => host.displays == 1);
    await c.save(c.value.copyWith(enabled: false));
    c.dispose();
    host.displayGate!.complete((width: 400, height: 600, scale: 1.0));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(owners.single.cancelled, isTrue);
    expect(host.frames, isEmpty);
    expect(host.changed, isNull);
  });
  test('turning off always removes the window, including when storage is unavailable', () async {
    clock.currentTrack = playbackTrack(1);
    store.saved = const DesktopLyricSettings(enabled: true);
    await c.initialize();
    await until(() => host.frames.isNotEmpty);
    store.fail = true;
    final saving = c.save(c.value.copyWith(enabled: false));
    expect(host.hides, 1);
    expect(host.changed, isNull);
    await saving;
    expect(c.value.enabled, isFalse);
    expect(c.message, contains('已关闭'));
    clock.tick(1000);
    expect(host.updates, 0);
  });
  testWidgets(
    'settings allow locking without permission and retain values on save failure',
    (t) async {
      t.view.physicalSize = const Size(320, 600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await c.initialize();
      await t.pumpWidget(
        MaterialApp(home: DesktopLyricSettingsPage(controller: c)),
      );
      await t.pumpAndSettle();
      expect(find.text('启用桌面歌词'), findsOneWidget);
      await t.tap(find.text('锁定桌面歌词'));
      await t.pumpAndSettle();
      expect(store.saved.locked, isTrue);
      await t.tap(find.text('锁定桌面歌词'));
      await t.pumpAndSettle();
      expect(store.saved.locked, isFalse);
      expect(find.textContaining('90°'), findsNothing);
      await t.tap(find.text('竖排'));
      await t.pumpAndSettle();
      expect(store.saved.vertical, isTrue);
      expect(host.permissions, isEmpty);
      final sliders = find.byType(Slider);
      expect(sliders, findsNWidgets(2));
      t.widget<Slider>(sliders.first).onChangeEnd!(36);
      await t.pumpAndSettle();
      expect(store.saved.fontSize, 36);
      t.widget<Slider>(sliders.last).onChangeEnd!(60);
      await t.pumpAndSettle();
      expect(store.saved.opacity, 60);
      store.fail = true;
      await t.tap(find.text('启用桌面歌词'));
      await t.pumpAndSettle();
      expect(c.value.enabled, isFalse);
      expect(host.changed, isNull);
      expect(find.textContaining('未能生效'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  for (final brightness in Brightness.values) {
    for (final (size, platform, scale) in [
      (const Size(320, 720), TargetPlatform.android, 1.8),
      (const Size(1280, 800), TargetPlatform.windows, 1.2),
    ]) {
      testWidgets(
        'lyric style controls work on ${platform.name} in ${brightness.name} theme',
        (t) async {
          t.view.physicalSize = size;
          t.view.devicePixelRatio = 1;
          addTearDown(t.view.reset);
          await c.initialize();
          await t.pumpWidget(
            MaterialApp(
              theme: ThemeData(brightness: brightness, platform: platform),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: DesktopLyricSettingsPage(controller: c),
            ),
          );
          final direction = find.text('竖排');
          await t.scrollUntilVisible(direction, 180);
          await t.pumpAndSettle();
          await t.tap(direction);
          await t.pumpAndSettle();
          expect(store.saved.vertical, isTrue);
          final initialSize = store.saved.fontSize;
          final fontSize = find.byType(Slider).first;
          await t.scrollUntilVisible(fontSize, 180);
          await t.pumpAndSettle();
          await t.drag(fontSize, const Offset(40, 0));
          await t.pumpAndSettle();
          expect(store.saved.fontSize, isNot(initialSize));
          final initialOpacity = store.saved.opacity;
          final opacity = find.byType(Slider).last;
          await t.scrollUntilVisible(opacity, 180);
          await t.pumpAndSettle();
          await t.drag(opacity, const Offset(-40, 0));
          await t.pumpAndSettle();
          expect(store.saved.opacity, isNot(initialOpacity));
          expect(host.permissions, isEmpty);
          expect(t.takeException(), isNull);
          await t.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
