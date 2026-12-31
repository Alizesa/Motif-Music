import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/settings/playback_settings_page.dart';
import 'package:motif/library/data/library_database.dart';
import 'package:motif/online/application/preload_disk_cache.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';
import 'package:motif/settings/playback_quality_repository.dart';
import 'package:motif/settings/playback_quality_settings.dart';

import '../online/playback_fakes.dart';

class FailingSettingsRepository extends PlaybackQualitySettingsRepository {
  FailingSettingsRepository(super.database);

  bool failLoad = false;
  bool failSave = false;
  Completer<void>? saving;

  @override
  Future<PlaybackQualityMode> loadMode() async {
    if (failLoad) throw StateError('read failed');
    return super.loadMode();
  }

  @override
  Future<void> saveMode(PlaybackQualityMode mode) async {
    if (failSave) throw StateError('write failed');
    await saving?.future;
    return super.saveMode(mode);
  }
}

void main() {
  late LibraryDatabase database;
  late FailingSettingsRepository repository;

  setUp(() {
    database = LibraryDatabase(NativeDatabase.memory());
    repository = FailingSettingsRepository(database);
  });
  tearDown(() => database.close());

  Future<void> open(
    WidgetTester tester, {
    double scale = 1,
    Brightness brightness = Brightness.light,
    TargetPlatform platform = TargetPlatform.android,
    OnlinePlaybackSettingsController? online,
    PreloadDiskCache? cache,
    Future<void> Function()? clear,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF91C8B0),
            brightness: brightness,
          ),
          platform: platform,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: PlaybackSettingsPage(
          repository: repository,
          onlineSettings: online,
          preloadCache: cache,
          onClearPreloadCache: clear,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  RadioListTile<PlaybackQualityMode> tile(WidgetTester tester, String name) =>
      tester.widget(find.byKey(ValueKey('quality-$name')));

  testWidgets('position memory defaults on and can be disabled independently', (
    tester,
  ) async {
    final store = MemoryPlaybackPreferencesStore();
    final settings = OnlinePlaybackSettingsController(store);
    addTearDown(settings.dispose);
    await open(tester, online: settings);
    final option = find.widgetWithText(SwitchListTile, '记忆歌曲播放位置');
    await tester.scrollUntilVisible(option, 160);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(option).value, isTrue);
    await tester.tap(option);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(option).value, isFalse);
    expect(store.value.rememberPosition, isFalse);
    expect(store.value.preloadNext, isTrue);
  });

  testWidgets(
    'preload switch is on by default and saving off survives reopening',
    (tester) async {
      final store = MemoryPlaybackPreferencesStore();
      final first = OnlinePlaybackSettingsController(store);
      final reopened = OnlinePlaybackSettingsController(store);
      addTearDown(first.dispose);
      addTearDown(reopened.dispose);
      await open(tester, online: first);
      final toggle = find.byKey(const ValueKey('preload-next-track'));
      await tester.scrollUntilVisible(toggle, 180);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      store.saveError = StateError('fixture failure');
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      store.saveError = null;
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      await open(tester, online: reopened);
      await tester.scrollUntilVisible(toggle, 180);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'choose optional disk capacity and clear from a narrow settings page',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final settings = OnlinePlaybackSettingsController(
        MemoryPlaybackPreferencesStore(),
      );
      final cache = PreloadDiskCache(
        () async => throw StateError('No disk during this UI test'),
      );
      var clears = 0;
      await open(
        tester,
        scale: 1.5,
        online: settings,
        cache: cache,
        clear: () async {
          clears++;
        },
      );
      final dropdown = find.byKey(const ValueKey('preload-cache-capacity'));
      await tester.scrollUntilVisible(dropdown, 180);
      await tester.pumpAndSettle();
      expect(tester.widget<DropdownButton<int>>(dropdown).value, 1024);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('32 MiB').last);
      await tester.pumpAndSettle();
      expect(settings.value.preloadCacheMiB, 32);
      final clearButton = find.byKey(const ValueKey('clear-preload-cache'));
      await tester.scrollUntilVisible(clearButton, 150);
      await tester.pumpAndSettle();
      await tester.tap(clearButton);
      await tester.pumpAndSettle();
      expect(clears, 1);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await cache.close();
      settings.dispose();
    },
  );

  testWidgets(
    'compact rows keep full touch targets and persist subtitle selections',
    (tester) async {
      await open(tester);
      expect(tile(tester, 'followOnline').selected, isTrue);
      expect(
        tester
            .getSize(find.byKey(const ValueKey('quality-highestLocal')))
            .height,
        greaterThanOrEqualTo(48),
      );
      await tester.tap(find.text('优先选择能够确认音质最高的本地版本。'));
      await tester.pumpAndSettle();
      expect(tile(tester, 'highestLocal').selected, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await open(tester);
      expect(tile(tester, 'highestLocal').selected, isTrue);
    },
  );

  testWidgets(
    'read error has retry and write error preserves saved selection',
    (tester) async {
      repository.failLoad = true;
      await open(tester);
      expect(find.text('无法读取播放设置，请重试。'), findsOneWidget);
      repository.failLoad = false;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(tile(tester, 'followOnline').selected, isTrue);
      repository.failSave = true;
      await tester.tap(find.text('本地最高音质'));
      await tester.pumpAndSettle();
      expect(find.text('保存失败，请重新选择。'), findsOneWidget);
      expect(tile(tester, 'followOnline').selected, isTrue);
      repository.failSave = false;
      await tester.tap(find.text('本地最高音质'));
      await tester.pumpAndSettle();
      expect(tile(tester, 'highestLocal').selected, isTrue);
    },
  );

  testWidgets(
    'pending save disables changes and finishing after route disposal is safe',
    (tester) async {
      await open(tester);
      repository.saving = Completer<void>();
      await tester.tap(find.text('本地最高音质'));
      await tester.pump();
      expect(tile(tester, 'followOnline').enabled, isFalse);
      expect(tile(tester, 'highestLocal').enabled, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      repository.saving!.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await open(tester);
      expect(tile(tester, 'highestLocal').selected, isTrue);
    },
  );

  testWidgets(
    'narrow Android sized viewport supports large text without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await open(tester, scale: 1.6);
      await tester.ensureVisible(find.text('本地最高音质'));
      await tester.tap(find.text('本地最高音质'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tile(tester, 'highestLocal').selected, isTrue);
    },
  );

  for (final brightness in Brightness.values) {
    for (final (size, platform, scale) in [
      (const Size(320, 720), TargetPlatform.android, 1.8),
      (const Size(1280, 800), TargetPlatform.windows, 1.2),
    ]) {
      testWidgets(
        'playback controls work on ${platform.name} in ${brightness.name} theme',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final store = MemoryPlaybackPreferencesStore();
          final settings = OnlinePlaybackSettingsController(store);
          final cache = PreloadDiskCache(
            () async => throw StateError('No disk during this UI test'),
          );
          addTearDown(settings.dispose);
          addTearDown(cache.close);
          await open(
            tester,
            online: settings,
            cache: cache,
            brightness: brightness,
            platform: platform,
            scale: scale,
            clear: () async {},
          );
          final quality = OnlineQuality.values.last;
          final online = find.byKey(ValueKey('online-quality-${quality.name}'));
          await tester.scrollUntilVisible(online, 180);
          await tester.pumpAndSettle();
          await tester.tap(online);
          await tester.pumpAndSettle();
          expect(store.value.quality, quality);
          final local = find.byKey(const ValueKey('quality-highestLocal'));
          await tester.scrollUntilVisible(local, 180);
          await tester.pumpAndSettle();
          await tester.tap(local);
          await tester.pumpAndSettle();
          expect(await repository.loadMode(), PlaybackQualityMode.highestLocal);
          final remember = find.byKey(
            const ValueKey('remember-playback-position'),
          );
          await tester.scrollUntilVisible(remember, 180);
          await tester.pumpAndSettle();
          await tester.tap(remember);
          await tester.pumpAndSettle();
          expect(store.value.rememberPosition, isFalse);
          final preload = find.byKey(const ValueKey('preload-next-track'));
          await tester.scrollUntilVisible(preload, 180);
          await tester.pumpAndSettle();
          await tester.tap(preload);
          await tester.pumpAndSettle();
          expect(store.value.preloadNext, isFalse);
          final capacity = find.byKey(const ValueKey('preload-cache-capacity'));
          await tester.scrollUntilVisible(capacity, 180);
          await tester.pumpAndSettle();
          expect(
            tester.widget<DropdownButton<int>>(capacity).onChanged,
            isNull,
          );
          final clear = find.byKey(const ValueKey('clear-preload-cache'));
          await tester.scrollUntilVisible(clear, 180);
          await tester.pumpAndSettle();
          expect(tester.getRect(clear).right, lessThanOrEqualTo(size.width));
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
