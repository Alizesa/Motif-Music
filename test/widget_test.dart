import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/library/application/library_controller.dart';
import 'package:motif/library/data/library_database.dart';
import 'package:motif/main.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/settings/playback_quality_settings.dart';
import 'package:motif/settings/theme_store.dart';

import 'online/online_fakes.dart';
import 'online/playback_fakes.dart';
import 'online/qq_auth_fakes.dart';
import 'support/desktop_lyric_store.dart';
import 'support/library_fixtures.dart';

class _MemoryThemeStore implements ThemeStore {
  ThemeMode mode = ThemeMode.dark;
  Future<void>? saveWait;

  @override
  Future<ThemeMode> load() async => mode;

  @override
  Future<void> save(ThemeMode value) async {
    await saveWait;
    mode = value;
  }
}

void main() {
  late FakeLibrarySource source;
  late LibraryController library;
  late FakeAudioEngine engine;
  late int engineCreations;
  late int libraryCreations;
  late _MemoryThemeStore themes;

  setUp(() {
    source = FakeLibrarySource()..files = [testAudio(1)];
    library = LibraryController(
      database: LibraryDatabase(NativeDatabase.memory()),
      source: source,
      verifyFile: (_) async {},
    );
    engine = FakeAudioEngine();
    engineCreations = 0;
    libraryCreations = 0;
    themes = _MemoryThemeStore();
  });

  testWidgets(
    'restoring a signed-in app preloads likes before either route opens',
    (t) async {
      final vault = MemoryQqVault();
      await (await signedSession(vault)).close();
      final clock = TestClock();
      final http = FakeQqAccountTransport();
      var reads = 0;
      http.reply = (r) async {
        if (r.jsonBody == null) return accountResponse('', status: 403);
        if (r.jsonBody!.containsKey('playlist')) {
          reads++;
          return accountModuleResponse(r, {
            'songlist': [songJson()..['name'] = 'Preloaded song'],
          });
        }
        return accountModuleResponse(r, {'songlist': [], 'v_shelf': []});
      };
      try {
        await t.pumpWidget(
          MotifApp(
            libraryControllerFactory: () => library,
            engineFactory: () => engine,
            qqSessionFactory: () => QqSessionManager(vault: vault),
            qqAccountApiFactory: (sessions, _) => QqAccountApi(
              sessions: sessions,
              transport: http,
              now: clock.now,
              coordinator: clock.coordinator(),
            ),
            onlinePreferencesStore: MemoryPlaybackPreferencesStore(),
            desktopLyricStore: MemoryDesktopLyricStore(),
          ),
        );
        await t.pumpAndSettle();
        expect(reads, 1);
        await t.tap(find.text('我的').last);
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('my-liked-songs')));
        await t.pumpAndSettle();
        expect(find.text('Preloaded song'), findsOneWidget);
        expect(reads, 1);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        await library.close();
      }
    },
  );

  void testAppWidgets(
    String description,
    WidgetTesterCallback body, {
    TestVariant<Object?> variant = const DefaultTestVariant(),
  }) {
    testWidgets(description, (tester) async {
      try {
        await tester.pumpWidget(
          MotifApp(
            themeStore: themes,
            qqSessionFactory: () => QqSessionManager(vault: MemoryQqVault()),
            onlinePreferencesStore: MemoryPlaybackPreferencesStore(),
            desktopLyricStore: MemoryDesktopLyricStore(),
            engineFactory: () {
              engineCreations++;
              return engine;
            },
            libraryControllerFactory: () {
              libraryCreations++;
              return library;
            },
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('我的').last);
        await tester.pumpAndSettle();
        await body(tester);
      } finally {
        // Close in the same fake-async zone used by application callbacks.
        await tester.pumpWidget(const SizedBox.shrink());
        await library.close();
      }
    }, variant: variant);
  }

  Future<void> openLibrary(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('my-local-library')));
    await tester.pumpAndSettle();
  }

  testAppWidgets(
    'My shows the current theme left of Settings and both controls stay in sync',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = defaultTargetPlatform == TargetPlatform.windows
          ? const Size(1280, 900)
          : const Size(320, 640);
      addTearDown(tester.view.reset);
      await tester.pumpAndSettle();

      final shortcut = find.byKey(const Key('my-theme-toggle'));
      final settings = find.byKey(const Key('my-settings'));
      expect(tester.getSize(shortcut), tester.getSize(settings));
      expect(tester.getCenter(shortcut).dy, tester.getCenter(settings).dy);
      expect(
        tester.getRect(shortcut).right,
        lessThanOrEqualTo(tester.getRect(settings).left),
      );
      expect(find.byIcon(Icons.dark_mode_outlined), findsOneWidget);
      await tester.tap(shortcut);
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.light_mode_outlined), findsOneWidget);
      expect(themes.mode, ThemeMode.light);

      await tester.tap(settings);
      await tester.pumpAndSettle();
      final toggle = find.widgetWithText(SwitchListTile, '深色模式');
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.dark_mode_outlined), findsOneWidget);
      expect(themes.mode, ThemeMode.dark);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.windows,
    }),
  );

  testAppWidgets('a second tap mid-animation restores and saves dark mode', (
    tester,
  ) async {
    final shortcut = find.byKey(const Key('my-theme-toggle'));
    await tester.tap(shortcut);
    // Start the animation on the next frame and tap again at 100 ms.
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 84));
    expect(themes.mode, ThemeMode.light);
    expect(Theme.of(tester.element(shortcut)).brightness, Brightness.dark);

    await tester.tap(shortcut);
    await tester.pumpAndSettle();
    expect(Theme.of(tester.element(shortcut)).brightness, Brightness.dark);
    expect(themes.mode, ThemeMode.dark);
  });

  testAppWidgets('theme changes before saving and rolls back on failure', (
    tester,
  ) async {
    final saving = Completer<void>();
    themes.saveWait = saving.future;
    await tester.tap(find.byKey(const Key('my-theme-toggle')));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.light_mode_outlined), findsOneWidget);
    expect(themes.mode, ThemeMode.dark);

    saving.completeError(StateError('write failed'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.dark_mode_outlined), findsOneWidget);
    expect(find.text('主题保存失败，请重试。'), findsOneWidget);
  });

  testAppWidgets('a second tap while saving persists the latest theme', (
    tester,
  ) async {
    final saving = Completer<void>();
    themes.saveWait = saving.future;
    final shortcut = find.byKey(const Key('my-theme-toggle'));
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.dark_mode_outlined), findsOneWidget);
    saving.complete();
    await tester.pumpAndSettle();
    expect(themes.mode, ThemeMode.dark);
  });

  testAppWidgets('changing theme keeps the settings route and player', (
    tester,
  ) async {
    await tester.tap(find.byKey(const Key('my-settings')));
    await tester.pumpAndSettle();
    final toggle = find.text('深色模式');
    ThemeData theme() => Theme.of(tester.element(toggle));
    expect(theme().brightness, Brightness.dark);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(themes.mode, ThemeMode.light);
    expect(theme().brightness, Brightness.light);
    expect(theme().cardTheme.color, Colors.white);
    await tester.pageBack();
    await tester.pumpAndSettle();
    final settings = find.byKey(const Key('my-settings'));
    expect(Theme.of(tester.element(settings)).brightness, Brightness.light);
    await tester.tap(settings);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(themes.mode, ThemeMode.dark);
    expect(theme().brightness, Brightness.dark);
    expect(engineCreations, 1);
    expect(libraryCreations, 1);
    expect(engine.disposeCount, 0);
  });

  testAppWidgets(
    'Home/My and the catalog player share an engine with the library route',
    (tester) async {
      expect(find.byKey(const Key('my-local-library')), findsOneWidget);
      await openLibrary(tester);
      expect(find.text('本地曲库'), findsOneWidget);
      await library.addDirectory();
      await tester.pumpAndSettle();
      await tester.tap(find.text('track-1.flac'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('catalog-mini-player')), findsOneWidget);
      expect(engine.opened.single.title, 'track-1.flac');
      expect(engine.opened.single.uri, testAudio(1).location.locator);
      expect(engineCreations, 1);
      expect(libraryCreations, 1);
      expect(engine.disposeCount, 0);
      await tester.tap(find.byKey(const Key('mini-open-player')));
      await tester.pumpAndSettle();
      final header = find.byType(AppBar);
      expect(
        find.descendant(of: header, matching: find.text('track-1.flac')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: header, matching: find.text('正在播放')),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await library.close();
      expect(engine.disposeCount, 1);
    },
  );

  testAppWidgets('failed playback stays in the library and can be retried', (
    tester,
  ) async {
    await library.addDirectory();
    engine.openError = StateError('decoder failed');
    await openLibrary(tester);
    await tester.tap(find.text('track-1.flac'));
    await tester.pumpAndSettle();
    expect(find.text('本地曲库'), findsOneWidget);
    expect(find.textContaining('decoder failed'), findsOneWidget);
    expect(engine.opened, isEmpty);
    engine.openError = null;
    await tester.tap(find.text('track-1.flac'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('catalog-mini-player')), findsOneWidget);
    expect(engine.opened, hasLength(1));
    engine.reportError('播放中解码失败');
    await tester.pumpAndSettle();
    expect(find.text('播放失败，请重试。'), findsOneWidget);
  });

  testAppWidgets('reopening the library retains its database and engine', (
    tester,
  ) async {
    await library.addDirectory();
    final fileId = library.files.single.id;
    await openLibrary(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(await library.refresh(), isTrue);
    await openLibrary(tester);
    expect(find.text('track-1.flac'), findsOneWidget);
    expect(library.files.single.id, fileId);
    expect(engineCreations, 1);
    expect(libraryCreations, 1);
    expect(engine.disposeCount, 0);
  });

  testAppWidgets(
    'settings route shares the application database and keeps the player alive',
    (tester) async {
      await tester.tap(find.byKey(const Key('my-settings')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('播放设置'));
      await tester.pumpAndSettle();
      expect(find.text('播放设置'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const ValueKey('quality-highestLocal')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('quality-highestLocal')));
      await tester.pumpAndSettle();
      expect(
        await library.playbackQualitySettings.loadMode(),
        PlaybackQualityMode.highestLocal,
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('播放设置'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<RadioListTile<PlaybackQualityMode>>(
              find.byKey(const ValueKey('quality-highestLocal')),
            )
            .selected,
        isTrue,
      );
      expect(engineCreations, 1);
      expect(libraryCreations, 1);
      expect(engine.disposeCount, 0);
    },
  );

  testAppWidgets('finishing playback during back navigation keeps the player', (
    tester,
  ) async {
    await library.addDirectory();
    final opening = Completer<void>();
    engine.openWait = opening.future;
    await openLibrary(tester);
    await tester.tap(find.text('track-1.flac'));
    await tester.pump();
    expect(library.isBusy, isTrue);
    await tester.pageBack();
    // The outgoing library is still mounted during its reverse transition.
    await tester.pump();
    opening.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('my-local-library')), findsOneWidget);
    expect(find.byKey(const Key('catalog-mini-player')), findsOneWidget);
    expect(engine.opened, hasLength(1));
  });

  testAppWidgets('backgrounding keeps the library and exit cancels its scan', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    expect(await library.refresh(), isTrue);
    source.files = List.generate(201, testAudio);
    final blocked = Completer<void>();
    source.beforeBatch = (batch, cancellation) async {
      if (batch == 1) {
        blocked.complete();
        await cancellation.whenCancelled;
      }
    };
    final scanning = library.addDirectory();
    await blocked.future;
    expect(library.indexedFiles, 200);
    expect(await tester.binding.handleRequestAppExit(), AppExitResponse.exit);
    expect(await scanning, isFalse);
    expect(await library.refresh(), isFalse);
    expect(engineCreations, 1);
    expect(libraryCreations, 1);
  });
}
