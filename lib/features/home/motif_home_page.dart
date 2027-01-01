import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../../audio/audio_engine.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../../downloads/download_controller.dart';
import '../../downloads/download_directory_store.dart';
import '../../downloads/platform_download_destination.dart';
import '../downloads/download_page.dart';
import '../../audio/mpv_audio_engine.dart';
import '../../library/application/library_controller.dart';
import '../../library/domain/local_playback_matcher.dart';
import '../../online/application/online_playback_controller.dart';
import '../../online/application/preload_disk_cache.dart';
import '../../online/application/track_playback_resolver.dart';
import '../../online/domain/music_source_registry.dart';
import '../../online/lx/lx_native_worker.dart';
import '../../online/lx/lx_source_manager.dart';
import '../../online/lx/lx_source_store.dart';
import '../../online/qq/qq_music_client.dart';
import '../../online/qq/qq_track.dart' show QqTrack;
import '../../settings/file_online_playback_preferences_store.dart';
import '../../settings/online_playback_preferences.dart';
import '../../settings/online_playback_settings_controller.dart';
import '../../settings/playback_session_store.dart';
import '../../settings/qq_radio_cache.dart';
import '../library/library_page.dart';
import '../player/catalog_player_page.dart';
import '../player/catalog_player_widgets.dart';
import '../player/playback_error_notice.dart';
import '../player/player_prototype_page.dart';
import '../search/qq_search_page.dart';
import '../search/qq_collection_page.dart';
import '../../online/qq/qq_catalog_item.dart';
import '../../lyrics/desktop/desktop_lyric_controller.dart';
import '../../lyrics/lyric_display_controller.dart';
import '../../lyrics/desktop/desktop_lyric_host.dart';
import '../../lyrics/desktop/desktop_lyric_settings.dart';
import '../settings/desktop_lyric_settings_page.dart';
import '../settings/application_settings_page.dart';
import '../settings/diagnostics_settings_page.dart';
import '../settings/music_source_settings_page.dart';
import '../settings/playback_settings_page.dart';
import 'motif_home_tabs.dart';
import '../../online/qq/auth/qq_auth_client.dart';
import '../../online/qq/auth/qq_session_manager.dart';
import '../../online/qq/qq_account_api.dart';
import '../../online/qq/qq_home_controller.dart';
import '../../online/qq/qq_home_models.dart';
import '../account/qq_login_page.dart';
import '../account/qq_account_page.dart';
import '../account/qq_verification_page.dart';
import 'qq_track_list_page.dart';

class MotifHomePage extends StatefulWidget {
  const MotifHomePage({
    super.key,
    required this.library,
    required this.qqMusic,
    this.onThemeChanged,
    this.onToggleTheme,
    this.engineFactory,
    this.preferencesStore,
    this.sessionStore = const FilePlaybackSessionStore(
      getApplicationSupportDirectory,
    ),
    this.radioCache = const QqRadioCache(getApplicationCacheDirectory),
    this.desktopLyricStore,
    this.thirdPartySources = const [],
    this.sessions,
    this.authClient,
    this.accountApi,
    this.saveDiagnosticReport,
  });

  final LibraryController library;
  final QqMusicClient qqMusic;
  final Future<void> Function(ThemeMode)? onThemeChanged;
  final AsyncCallback? onToggleTheme;
  final AudioEngine Function()? engineFactory;
  final OnlinePlaybackPreferencesStore? preferencesStore;
  final PlaybackSessionStore sessionStore;
  final QqRadioCache? radioCache;
  final DesktopLyricStore? desktopLyricStore;
  final List<MusicSourceRegistration> thirdPartySources;
  final QqSessionManager? sessions;
  final QqAuthClient? authClient;
  final QqAccountApi? accountApi;
  final DiagnosticSave? saveDiagnosticReport;

  @override
  State<MotifHomePage> createState() => _MotifHomePageState();
}

class _MotifHomePageState extends State<MotifHomePage>
    with WidgetsBindingObserver {
  final _diagnostics = DiagnosticRecorder();
  late final AudioEngine _engine;
  late final MusicSourceRegistry _sources;
  late final DownloadController _downloads;
  LxSourceManager? _lxSources;
  late final OnlinePlaybackSettingsController _settings;
  late final PreloadDiskCache _preloadCache;
  late final OnlinePlaybackController _playback;
  QqTrack? _lastTrack;
  static const _androidPlayback = MethodChannel('motif/playback');
  bool _playbackActive = false;
  ModalBottomSheetRoute<LocalPlaybackChoice>? _versionPicker;
  final _lyricDisplay = LyricDisplayController();
  late final DesktopLyricController _desktopLyrics;
  int _selectedIndex = 0;
  final _playbackNotice = PlaybackErrorNotice();
  QqHomeController? _home;
  bool _startingRadio = false;
  StreamSubscription<QqSessionStatus>? _sessionSubscription;

  bool get _useSideNavigation =>
      defaultTargetPlatform == TargetPlatform.windows;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _engine =
        widget.engineFactory?.call() ??
        MpvAudioEngine(diagnostics: _diagnostics);
    _sources = MusicSourceRegistry(
      publicDetail: widget.qqMusic.publicDetail,
      policyChanges: widget.qqMusic.accountApi?.membershipChanges,
      qq: widget.qqMusic,
      thirdPartySources: widget.thirdPartySources,
    );
    if (const LxNativeWorker().available &&
        _engine is ControlledPcmAudioEngine) {
      final manager = _lxSources = LxSourceManager(
        registry: _sources,
        publicDetail: widget.qqMusic.publicDetail,
        store: LxSourceStore(() async {
          final directory = await getApplicationSupportDirectory();
          return Directory(
            '${directory.path}${Platform.pathSeparator}lx-sources',
          );
        }),
      );
      _sources.loadManaged = manager.initialize;
      unawaited(manager.initialize());
    }
    _settings = OnlinePlaybackSettingsController(
      widget.preferencesStore ??
          FileOnlinePlaybackPreferencesStore(
            file: () async {
              final directory = await getApplicationSupportDirectory();
              return File(
                '${directory.path}${Platform.pathSeparator}online-playback.json',
              );
            },
          ),
    );
    _downloads = DownloadController(
      sources: _sources,
      destination: const PlatformDownloadDestination(),
      currentScriptOrder: () => _settings.value.downloadOrder,
      directoryStore: FileDownloadDirectoryStore(() async {
        final support = await getApplicationSupportDirectory();
        return File.fromUri(
          support.uri.resolve('download-settings/directory.json'),
        );
      }),
      diagnostics: _diagnostics,
    );
    _preloadCache = PreloadDiskCache(
      () async => Directory.fromUri(
        (await getTemporaryDirectory()).uri.resolve('motif-next-track-v1/'),
      ),
    );
    _playback = OnlinePlaybackController(
      engine: _engine,
      settings: _settings,
      sessionStore: widget.sessionStore,
      diagnostics: _diagnostics,
      preloadCache: _preloadCache,
      resolver: TrackPlaybackResolver(
        sources: _sources,
        matchLocal: (track, quality) => widget.library.resolveLocalPlayback(
          track: track.metadata,
          onlineQuality: quality,
        ),
        prepareLocal: widget.library.preparePlaybackFile,
      ),
      confirmLocal: _confirmLocal,
      canConfirmLocal: () =>
          !Platform.isAndroid ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
    )..addListener(_showPlaybackError);
    _playback.addListener(_syncFavorites);
    if (Platform.isAndroid) _playback.addListener(_syncAndroidPlayback);
    _desktopLyrics = DesktopLyricController(
      lyricDisplay: _lyricDisplay,
      playback: _playback,
      load: widget.qqMusic.lyrics,
      host: SystemDesktopLyricHost(),
      store:
          widget.desktopLyricStore ??
          FileDesktopLyricStore(getApplicationSupportDirectory),
    );
    unawaited(_desktopLyrics.initialize());
    unawaited(
      _playback.restoreSession(lookupLocal: widget.library.lookupPlaybackFile),
    );
    final sessions = widget.sessions;
    final api = widget.accountApi ?? widget.qqMusic.accountApi;
    if (sessions != null && api != null) {
      api.verify = (challenge) => showQqVerification(context, challenge);
      _home = QqHomeController(
        sessions: sessions,
        api: api,
        radioCache: widget.radioCache,
      )..addListener(_homeChanged);
      var accountId = sessions.account?.id;
      _sessionSubscription = sessions.changes.listen((status) {
        if (!mounted) return;
        // Renewal changes the epoch. A login attempt temporarily has no ID.
        if (status != QqSessionStatus.authenticating) {
          final nextId = sessions.account?.id;
          if (accountId != null && accountId != nextId) {
            _playback.releaseCatalogQueue();
          }
          accountId = nextId;
        }
        setState(() {});
      });
      unawaited(_home!.initialize());
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await Future.wait([_playback.flushSession(), _downloads.close()]);
    return AppExitResponse.exit;
  }

  void _syncFavorites() {
    final track = _playback.currentTrack;
    if (identical(_lastTrack, track)) return;
    _lastTrack = track;
    if (track != null) {
      (widget.accountApi ?? widget.qqMusic.accountApi)?.likes.refreshIfStale();
    }
  }

  void _syncAndroidPlayback() {
    // Keep the CPU available across an automatic track change, even when
    // mpv has already reported the previous item as paused at EOF.
    final active = _playback.needsPlaybackWakeLock;
    if (active == _playbackActive) return;
    _playbackActive = active;
    unawaited(_androidPlayback.invokeMethod<void>('setActive', active));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _diagnostics.record(DiagnosticEvent.lifecycle, {
      DiagnosticField.state: state,
    });
    if (state == AppLifecycleState.resumed) {
      unawaited(_desktopLyrics.onResume());
      unawaited(_home?.refreshRadio());
      (widget.accountApi ?? widget.qqMusic.accountApi)?.likes.refreshIfStale();
    }
    final background =
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    if (background) unawaited(_playback.flushSession());
    if (Platform.isAndroid && background) {
      // The screen can turn off just after a foreground confirmation opens.
      // Resolve that exact route without waiting for another rendered frame.
      final picker = _versionPicker;
      if (_playback.confirmingNavigation && picker != null && picker.isActive) {
        picker.navigator?.removeRoute(
          picker,
          const LocalPlaybackChoice.online(),
        );
      }
    }
    if (!Platform.isAndroid && state == AppLifecycleState.detached) {
      unawaited(_downloads.close());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _home?.removeListener(_homeChanged);
    _home?.dispose();
    unawaited(_sessionSubscription?.cancel() ?? Future.value());
    (widget.accountApi ?? widget.qqMusic.accountApi)?.verify = null;
    _playback.removeListener(_showPlaybackError);
    _playback.removeListener(_syncFavorites);
    if (Platform.isAndroid) {
      _playback.removeListener(_syncAndroidPlayback);
      if (_playbackActive) {
        unawaited(_androidPlayback.invokeMethod<void>('setActive', false));
      }
    }
    _desktopLyrics.dispose();
    _lyricDisplay.dispose();
    _playbackNotice.dispose();
    _playback.dispose();
    _downloads.dispose();
    _settings.dispose();
    _lxSources?.dispose();
    _sources.close();
    unawaited(_disposeEngineAndCache());
    _diagnostics.dispose();
    super.dispose();
  }

  Future<void> _disposeEngineAndCache() async {
    try {
      await _engine.dispose();
    } finally {
      await _preloadCache.close();
    }
  }

  void _homeChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _openLogin() async {
    if (widget.sessions == null || widget.authClient == null) return;
    await _push(
      QqLoginPage(
        sessions: widget.sessions!,
        client: widget.authClient!,
        accountApi: _home?.api,
      ),
      showMiniPlayer: false,
    );
  }

  Future<void> _openAccount() async {
    if (widget.sessions == null || widget.authClient == null) return;
    if (widget.sessions!.account == null) {
      await _openLogin();
      return;
    }
    await _push(
      QqAccountPage(
        sessions: widget.sessions!,
        accountApi: _home?.api,
        onLogin: _openLogin,
      ),
    );
  }

  Future<void> _openList(QqTrackListKind kind, {QqPlaylist? playlist}) async {
    final api = widget.accountApi ?? widget.qqMusic.accountApi;
    if (api == null) {
      if (kind == QqTrackListKind.liked) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('QQ 音乐账号服务暂不可用，请稍后重试。')));
      }
      return;
    }
    if (kind == QqTrackListKind.liked) {
      await api.sessions.initialize();
      if (!mounted) return;
    }
    if (api.sessions.account == null) {
      if (kind == QqTrackListKind.liked) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('请先登录 QQ 音乐后查看「我喜欢」。'),
            action: widget.sessions != null && widget.authClient != null
                ? SnackBarAction(
                    label: '登录',
                    onPressed: () => unawaited(_openLogin()),
                  )
                : null,
          ),
        );
        return;
      }
      await _openLogin();
      return;
    }
    await _push(
      QqTrackListPage(
        title: switch (kind) {
          QqTrackListKind.daily => '每日推荐',
          QqTrackListKind.heartRadar => '红心雷达',
          QqTrackListKind.liked => '我喜欢',
          QqTrackListKind.playlist => playlist!.title,
        },
        kind: kind,
        api: api,
        playback: _playback,
        playlist: playlist,
        onDownload: _download,
      ),
    );
  }

  Future<void> _playRadio() async {
    final home = _home;
    if (home == null || _startingRadio) return;
    final api = home.api;
    final session = api.sessions.snapshot;
    if (session.credential == null) return _openLogin();

    final canPlay = _playback.beginQueueRequest();
    await home.refreshRadio(interactive: true);
    if (!mounted ||
        !canPlay() ||
        !api.sessions.isSameLogin(session) ||
        _selectedIndex != 0 ||
        ModalRoute.isCurrentOf(context) != true) {
      return;
    }
    final tracks = home.radio;
    if (tracks.isEmpty) {
      final message = home.error('radio') ?? '暂无推荐，请稍后重试。';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
      return;
    }
    _startingRadio = true;
    try {
      await _playback.playQueue(
        tracks,
        nextRecommendationBatch: (seen, owner) => api.radioBatch(
          session: session,
          existingMids: seen,
          cancellation: owner,
        ),
      );
    } finally {
      _startingRadio = false;
    }
  }

  Future<void> _playRecommended(QqRecommendedSong song) async {
    final api = widget.accountApi ?? widget.qqMusic.accountApi;
    if (api == null) return;
    final snapshot = api.sessions.snapshot;
    final canPlay = _playback.beginQueueRequest();
    try {
      final track = await api.songDetail(song);
      if (mounted && canPlay() && api.sessions.isCurrent(snapshot)) {
        await _playback.playQueue([track]);
      }
    } catch (error) {
      if (mounted && canPlay() && api.sessions.isCurrent(snapshot)) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('歌曲信息获取失败，请重试。')));
      }
    }
  }

  void _showPlaybackError() => _playbackNotice.sync(context, _playback);

  Widget _miniPlayer() => CatalogMiniPlayer(
    playback: _playback,
    onOpenPlayer: _openPlayer,
    floating: !_useSideNavigation,
  );

  Future<void> _push(Widget page, {bool showMiniPlayer = true}) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => showMiniPlayer
              ? _PlayerRouteFrame(miniPlayer: _miniPlayer(), child: page)
              : page,
        ),
      );

  Future<void> _openCollection(QqCatalogItem item) => _push(
    QqCollectionPage(
      diagnostics: _diagnostics,
      client: widget.qqMusic,
      playback: _playback,
      item: item,
      onDownload: _download,
      onOpenCollection: _openCollection,
    ),
  );

  void _browseCredit(QqSearchKind kind, String name, String? mid) {
    if (mid != null) {
      unawaited(_openCollection(QqCatalogItem(kind, mid, name)));
    } else {
      unawaited(_openSearch(kind: kind, query: name));
    }
  }

  Future<void> _openSearch({
    QqSearchKind kind = QqSearchKind.song,
    String query = '',
  }) => _push(
    QqSearchPage(
      diagnostics: _diagnostics,
      initialKind: kind,
      initialQuery: query,
      onOpenCollection: _openCollection,
      client: widget.qqMusic,
      playback: _playback,
      onDownload: _download,
    ),
  );

  Future<void> _openDownloads() => _push(DownloadPage(controller: _downloads));

  Future<void> _download(QqTrack track) async {
    await _sources.loadManaged?.call();
    await _settings.initialize();
    if (!mounted) return;
    final started = await showTrackDownloadSheet(
      context,
      controller: _downloads,
      track: track,
      preferredSourceId: _sources.downloadDefault(
        _settings.value.preferredSourceId,
        _settings.value.fallbackOrder,
      ),
      scriptOrder: _settings.value.downloadOrder,
      quality: _settings.value.quality,
    );
    if (started && mounted) await _openDownloads();
  }

  Future<void> _openLibrary() => _push(
    LibraryPage(controller: widget.library, onPlay: _playback.playLocal),
  );

  Future<void> _openPlayer() => _push(
    CatalogPlayerPage(
      lyricDisplay: _lyricDisplay,
      playback: _playback,
      accountApi: widget.accountApi ?? widget.qqMusic.accountApi,
      onLogin: widget.sessions != null && widget.authClient != null
          ? _openLogin
          : null,
      loadLyrics: widget.qqMusic.lyrics,
      loadComments: widget.qqMusic.trackComments,
      onBrowseCredit: _browseCredit,
      onOpenSettings: _openSettings,
      onDownload: _download,
    ),
    showMiniPlayer: false,
  );

  Future<void> _openPlayerPrototype() {
    return _push(
      PlayerPrototypePage(
        engine: _engine,
        audioEffects: _playback.audioEffects,
        library: widget.library,
        onQueueWillOpen: _playback.releaseCatalogQueue,
      ),
      showMiniPlayer: false,
    );
  }

  Future<void> _handleThemeChange(AsyncCallback changeTheme) async {
    try {
      await changeTheme();
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('主题保存失败，请重试。')));
    }
  }

  ValueChanged<ThemeMode>? get _onThemeChanged {
    final changeTheme = widget.onThemeChanged;
    if (changeTheme == null) return null;
    return (mode) => _handleThemeChange(() => changeTheme(mode));
  }

  Future<void> _openSettings() => _push(
    ApplicationSettingsPage(
      onThemeChanged: _onThemeChanged,
      onOpenQuality: _openQualitySettings,
      onOpenDesktopLyrics: () =>
          _push(DesktopLyricSettingsPage(controller: _desktopLyrics)),
      onOpenSources: _openSourceSettings,
      onOpenAudioTest: _openPlayerPrototype,
      onOpenDiagnostics: _openDiagnostics,
    ),
  );

  Future<void> _openDiagnostics() => _push(
    DiagnosticsSettingsPage(
      recorder: _diagnostics,
      snapshot: _diagnosticSnapshot,
      save: widget.saveDiagnosticReport,
    ),
    showMiniPlayer: !_useSideNavigation,
  );

  Map<DiagnosticSection, DiagnosticFacts> _diagnosticSnapshot() => {
    DiagnosticSection.app: {
      DiagnosticField.lxAvailable: _lxSources != null,
      DiagnosticField.ready: _lxSources?.ready,
      DiagnosticField.sourceCount: _sources.sources.length,
      DiagnosticField.state: WidgetsBinding.instance.lifecycleState,
    },
    DiagnosticSection.playback: _playback.diagnosticSnapshot(),
    if (_engine case final MpvAudioEngine mpv)
      DiagnosticSection.player: mpv.diagnosticSnapshot(),
    DiagnosticSection.downloads: _downloads.diagnosticSnapshot(),
  };

  Future<void> _openQualitySettings() => _push(
    PlaybackSettingsPage(
      repository: widget.library.playbackQualitySettings,
      onlineSettings: _settings,
      preloadCache: _preloadCache,
      onClearPreloadCache: _playback.clearPreloadCache,
    ),
  );

  Future<void> _openSourceSettings() => _push(
    MusicSourceSettingsPage(
      sources: _sources,
      settings: _settings,
      managed: _lxSources,
    ),
  );

  Future<LocalPlaybackChoice?> _confirmLocal(
    QqTrack track,
    LocalPlaybackResolution resolution,
  ) {
    if (!mounted) return Future.value();
    final navigator = Navigator.of(context);
    final labels = MaterialLocalizations.of(context);
    final picker = _versionPicker = ModalBottomSheetRoute<LocalPlaybackChoice>(
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      barrierLabel: labels.scrimLabel,
      barrierOnTapHint: labels.scrimOnTapHint(labels.bottomSheetLabel),
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.75,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '选择播放版本',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 8),
                    Text(track.title),
                    const SizedBox(height: 8),
                    Text(
                      resolution.isTruncated
                          ? '候选较多，可到本地曲库查看全部版本。'
                          : '请确认本地歌曲版本，也可以选择在线播放。',
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView.separated(
                  itemCount: resolution.candidates.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final file = resolution.candidates[index];
                    final metadata = file.metadata;
                    return ListTile(
                      key: ValueKey('local-choice-${file.id}'),
                      leading: const Icon(Icons.audio_file_outlined),
                      title: Text(file.displayTitle),
                      subtitle: Text(
                        [
                          if (metadata.artist.isNotEmpty) metadata.artist,
                          if (metadata.album.isNotEmpty) metadata.album,
                          if (metadata.bitrateKbps != null)
                            '${metadata.bitrateKbps} kbps',
                          if (metadata.sampleRateHz != null)
                            '${metadata.sampleRateHz} Hz',
                          file.location.locator,
                        ].join(' · '),
                      ),
                      onTap: () =>
                          Navigator.of(context)
                              .pop(LocalPlaybackChoice.file(file.id)),
                    );
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    key: const Key('local-choice-online'),
                    onPressed: () =>
                        Navigator.of(context)
                            .pop(const LocalPlaybackChoice.online()),
                    child: const Text('在线播放'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return navigator.push(picker).whenComplete(() {
      if (identical(_versionPicker, picker)) _versionPicker = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final toggleTheme = widget.onToggleTheme;
    final pages = [
      MotifHomeTab(
        onOpenSearch: _openSearch,
        controller: _home,
        onDaily: () => _openList(QqTrackListKind.daily),
        onRadio: _playRadio,
        onHeartRadar: () => _openList(QqTrackListKind.heartRadar),
        onPlaylist: (playlist) =>
            _openList(QqTrackListKind.playlist, playlist: playlist),
        onSong: _playRecommended,
      ),
      MotifMyTab(
        onOpenLibrary: _openLibrary,
        onOpenPlayer: _openPlayer,
        onOpenSettings: _openSettings,
        onToggleTheme: toggleTheme == null
            ? null
            : () => _handleThemeChange(toggleTheme),
        onOpenDownloads: _openDownloads,
        onOpenLiked: () => _openList(QqTrackListKind.liked),
        // The IndexedStack also builds My while it is offstage. Defer
        // profile requests until the user actually opens that tab.
        sessions: _selectedIndex == 1 ? widget.sessions : null,
        accountApi: _home?.api,
        onOpenAccount: _openAccount,
      ),
    ];
    final tabs = IndexedStack(index: _selectedIndex, children: pages);
    if (_useSideNavigation) {
      final extended = MediaQuery.sizeOf(context).width >= 880;
      return Scaffold(
        body: SafeArea(
          child: Row(
            children: [
              NavigationRail(
                extended: extended,
                selectedIndex: _selectedIndex,
                onDestinationSelected: (index) =>
                    setState(() => _selectedIndex = index),
                labelType: extended ? null : NavigationRailLabelType.all,
                destinations: const [
                  NavigationRailDestination(
                    icon: Icon(Icons.home_outlined),
                    selectedIcon: Icon(Icons.home_rounded),
                    label: Text('首页'),
                  ),
                  NavigationRailDestination(
                    icon: Icon(Icons.person_outline_rounded),
                    selectedIcon: Icon(Icons.person_rounded),
                    label: Text('我的'),
                  ),
                ],
              ),
              const VerticalDivider(width: 1),
              Expanded(
                child: Column(
                  children: [
                    Expanded(child: tabs),
                    _miniPlayer(),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Scaffold(
      // Expose the measured dock height as the tabs' bottom scroll inset.
      // Content can pass behind the floating surface without hiding the last row.
      extendBody: true,
      body: tabs,
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _miniPlayer(),
          NavigationBar(
            height: 56,
            labelPadding: const EdgeInsets.only(top: 2),
            selectedIndex: _selectedIndex,
            onDestinationSelected: (index) =>
                setState(() => _selectedIndex = index),
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.home_outlined),
                selectedIcon: Icon(Icons.home_rounded),
                label: '首页',
              ),
              NavigationDestination(
                icon: Icon(Icons.person_outline_rounded),
                selectedIcon: Icon(Icons.person_rounded),
                label: '我的',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PlayerRouteFrame extends StatelessWidget {
  const _PlayerRouteFrame({required this.child, required this.miniPlayer});

  final Widget child;
  final Widget miniPlayer;

  @override
  Widget build(BuildContext context) => Scaffold(
    // Scaffold resizes for the keyboard. Consume the system bottom inset once
    // for the entire route; the nested page ends where the dock begins.
    body: SafeArea(
      top: false,
      left: false,
      right: false,
      child: Column(
        children: [
          Expanded(child: child),
          miniPlayer,
        ],
      ),
    ),
  );
}
