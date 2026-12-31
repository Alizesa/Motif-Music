import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:material_ui/material_ui.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';
import 'package:path_provider/path_provider.dart';

import 'audio/android_session_messenger.dart';
import 'audio/audio_engine.dart';
import 'features/home/motif_home_page.dart';
import 'library/application/library_controller.dart';
import 'lyrics/desktop/desktop_lyric_settings.dart';
import 'lyrics/lyric_disk_cache.dart';
import 'online/qq/auth/qq_auth_client.dart';
import 'online/qq/auth/qq_session_manager.dart';
import 'online/qq/auth/secure_qq_credential_vault.dart';
import 'online/qq/qq_account_api.dart';
import 'online/qq/qq_music_client.dart';
import 'settings/online_playback_preferences.dart';
import 'settings/theme_store.dart';
import 'third_party_licenses.dart';

const _themeStore = FileThemeStore(getApplicationSupportDirectory);

Future<void> main() async {
  if (Platform.isAndroid) {
    AndroidPlaybackBinding();
  } else {
    WidgetsFlutterBinding.ensureInitialized();
  }
  registerThirdPartyLicenses();
  MpvAudioKit.ensureInitialized();
  runApp(MotifApp(initialThemeMode: await _themeStore.load()));
}

class MotifApp extends StatefulWidget {
  const MotifApp({
    super.key,
    this.initialThemeMode = ThemeMode.dark,
    this.themeStore = _themeStore,
    this.engineFactory,
    this.libraryControllerFactory,
    this.qqMusicClientFactory,
    this.onlinePreferencesStore,
    this.desktopLyricStore,
    this.qqSessionFactory,
    this.qqAuthClientFactory,
    this.qqAccountApiFactory,
  });

  final ThemeMode initialThemeMode;
  final ThemeStore themeStore;
  final AudioEngine Function()? engineFactory;
  final LibraryController Function()? libraryControllerFactory;
  final QqMusicClient Function()? qqMusicClientFactory;
  final OnlinePlaybackPreferencesStore? onlinePreferencesStore;
  final DesktopLyricStore? desktopLyricStore;
  final QqSessionManager Function()? qqSessionFactory;
  final QqAuthClient Function()? qqAuthClientFactory;
  final QqAccountApi Function(QqSessionManager, QqAuthClient)?
  qqAccountApiFactory;

  @override
  State<MotifApp> createState() => _MotifAppState();
}

class _MotifAppState extends State<MotifApp> with WidgetsBindingObserver {
  late ThemeMode _themeMode = widget.initialThemeMode;
  bool _savingTheme = false;

  Future<void> _toggleTheme() => _changeTheme(
    _themeMode == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark,
  );

  Future<void> _changeTheme(ThemeMode mode) async {
    if (mode == _themeMode) return;
    var saved = _themeMode;
    setState(() => _themeMode = mode);

    // A tap during a write updates the UI and the pending choice immediately.
    if (_savingTheme) return;
    _savingTheme = true;
    final store = widget.themeStore;
    try {
      while (saved != _themeMode) {
        final target = _themeMode;
        await store.save(target);
        saved = target;
      }
    } catch (_) {
      if (!mounted || saved == _themeMode) return;
      setState(() => _themeMode = saved);
      rethrow;
    } finally {
      _savingTheme = false;
    }
  }

  late final LibraryController _library;
  late final QqMusicClient _qqMusic;
  late final QqSessionManager _sessions;
  late final QqAuthClient _auth;
  late final QqAccountApi _accountApi;

  @override
  void initState() {
    super.initState();
    _library = (widget.libraryControllerFactory ?? LibraryController.open)();
    _sessions =
        widget.qqSessionFactory?.call() ??
        QqSessionManager(vault: const SecureQqCredentialVault());
    _auth = widget.qqAuthClientFactory?.call() ?? QqAuthClient();
    _accountApi =
        widget.qqAccountApiFactory?.call(_sessions, _auth) ??
        QqAccountApi(
          sessions: _sessions,
          renewClient: _auth,
          monitorMembership: true,
        );
    _qqMusic =
        widget.qqMusicClientFactory?.call() ??
        QqMusicClient(
          accountApi: _accountApi,
          lyricDiskCache: LyricDiskCache(getApplicationCacheDirectory),
        );
    WidgetsBinding.instance.addObserver(this);
    unawaited(_library.initialize());
    unawaited(_sessions.initialize());
    _accountApi.likes.startPreloading();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // On Android the mpv session can outlive the Activity and resolve more files.
    if (!Platform.isAndroid && state == AppLifecycleState.detached) {
      unawaited(_library.close());
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await _library.close();
    return AppExitResponse.exit;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_library.close());
    _qqMusic.close();
    _accountApi.close();
    _auth.close();
    unawaited(_sessions.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const seedColor = Color(0xFF91C8B0);
    const lightSurface = Color(0xFFF3F7F4);
    return MaterialApp(
      title: 'Motif',
      themeMode: _themeMode,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seedColor,
          primary: const Color(0xFF14664D),
          surface: lightSurface,
        ),
        scaffoldBackgroundColor: lightSurface,
        cardTheme: const CardThemeData(color: Colors.white, elevation: 0),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seedColor,
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF101311),
        cardTheme: const CardThemeData(color: Color(0xFF191E1B), elevation: 0),
        useMaterial3: true,
      ),
      builder: (context, child) {
        final theme = Theme.of(context);
        final dark = theme.brightness == Brightness.dark;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle(
            systemNavigationBarColor: theme.colorScheme.surface,
            systemNavigationBarIconBrightness: dark
                ? Brightness.light
                : Brightness.dark,
          ),
          child: child!,
        );
      },
      home: MotifHomePage(
        onThemeChanged: _changeTheme,
        onToggleTheme: _toggleTheme,
        library: _library,
        qqMusic: _qqMusic,
        engineFactory: widget.engineFactory,
        preferencesStore: widget.onlinePreferencesStore,
        desktopLyricStore: widget.desktopLyricStore,
        sessions: _sessions,
        authClient: _auth,
        accountApi: _accountApi,
      ),
    );
  }
}
