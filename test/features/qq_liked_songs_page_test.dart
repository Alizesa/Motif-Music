import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/home/qq_track_list_page.dart';
import 'package:motif/features/player/catalog_player_page.dart';
import 'package:motif/features/player/catalog_player_widgets.dart';
import 'package:motif/features/player/catalog_playback_button.dart';
import 'package:motif/features/search/catalog_detail_scaffold.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/lyrics/lyric_display_controller.dart';
import 'package:motif/lyrics/timed_lyrics.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/network/qq_account_transport.dart';
import 'package:motif/online/qq/auth/qq_auth_client.dart';
import 'package:motif/online/qq/auth/qq_credential.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_home_models.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../online/online_fakes.dart';
import '../online/playback_fakes.dart';
import '../online/qq_auth_fakes.dart';
import '../support/library_fixtures.dart';

void main() {
  late TestClock clock;
  late QqSessionManager sessions;
  late FakeQqAccountTransport authHttp;
  late QqAuthClient auth;
  late FakeQqAccountTransport http;
  late QqAccountApi api;
  late FakeAudioEngine engine;
  late MusicSourceRegistry sources;
  late OnlinePlaybackSettingsController settings;
  late OnlinePlaybackController playback;
  final downloaded = <QqTrack>[];

  Future<void> initialize() async {
    clock = TestClock();
    sessions = await signedSession(MemoryQqVault());
    authHttp = FakeQqAccountTransport();
    auth = QqAuthClient(transport: authHttp, now: clock.now);
    http = FakeQqAccountTransport();
    api = QqAccountApi(
      sessions: sessions,
      transport: http,
      renewClient: auth,
      now: clock.now,
      coordinator: clock.coordinator(),
    );
    engine = FakeAudioEngine();
    sources = MusicSourceRegistry(qq: FakePlaybackSource('qq'));
    settings = OnlinePlaybackSettingsController(
      MemoryPlaybackPreferencesStore()
        ..value = const OnlinePlaybackPreferences(preloadNext: false),
    );
    await settings.initialize();
    playback = OnlinePlaybackController(
      engine: engine,
      settings: settings,
      resolver: TrackPlaybackResolver(
        sources: sources,
        matchLocal: (_, _) async => LocalPlaybackResolution(
          status: LocalPlaybackStatus.noMatch,
          reason: LocalPlaybackReason.noCandidates,
          candidates: [],
        ),
        prepareLocal: (file) async => file,
      ),
      confirmLocal: (_, _) async => null,
    );
    downloaded.clear();
  }

  void testPage(String description, Future<void> Function(WidgetTester) body) {
    testWidgets(description, (t) async {
      // Setup, playback/vault futures and cleanup must share the fake clock.
      await initialize();
      try {
        await body(t);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        playback.dispose();
        sources.close();
        settings.dispose();
        api.close();
        auth.close();
        await sessions.close();
        await engine.dispose();
      }
    });
  }

  int offset(QqAccountRequest r) =>
      ((r.jsonBody!['playlist'] as Map)['param'] as Map)['song_begin'] as int;

  Future<void> open(
    WidgetTester t, {
    bool settle = true,
    QqPlaylist? playlist,
  }) async {
    final label = playlist == null ? '打开我喜欢' : '打开歌单';
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => QqTrackListPage(
                    title: playlist?.title ?? '我喜欢',
                    kind: playlist == null
                        ? QqTrackListKind.liked
                        : QqTrackListKind.playlist,
                    playlist: playlist,
                    api: api,
                    playback: playback,
                    onDownload: downloaded.add,
                  ),
                ),
              ),
              child: Text(label),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text(label));
    if (settle) {
      await t.pumpAndSettle();
    } else {
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
    }
  }

  const playlist = QqPlaylist(id: '8123', title: '测试歌单');

  final songs = [
    for (final id in [42, 43])
      QqTrack(
        mid: 'song$id',
        songId: id,
        title: 'Title $id',
        artists: ['Artist'],
        album: '',
      ),
  ];
  final heart = find.byKey(const Key('player-favorite'));
  Future<void> showPlayer(
    WidgetTester t, {
    bool aboveList = false,
    bool settle = true,
    VoidCallback? login,
  }) async {
    final display = LyricDisplayController();
    addTearDown(display.dispose);
    final page = CatalogPlayerPage(
      accountApi: api,
      lyricDisplay: display,
      playback: playback,
      loadLyrics: (_, _) async => TimedLyrics.noLyrics(),
      onLogin: login,
      onOpenSettings: () {},
    );
    if (aboveList) {
      final context = t.element(find.byType(QqTrackListPage));
      unawaited(
        Navigator.of(context)
            .push<void>(MaterialPageRoute(builder: (_) => page)),
      );
    } else {
      await t.pumpWidget(MaterialApp(home: page));
    }
    if (settle) await t.pumpAndSettle();
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testPage('red heart and an already open account list agree on $platform', (
      t,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      http.reply = (r) async => accountModuleResponse(r, {
        'songlist': [songJson(mid: 'song42')..['name'] = 'First favorite'],
      });
      await open(t);
      if (platform == TargetPlatform.windows) {
        t.view.physicalSize = const Size(1280, 720);
      }
      await playback.playQueue(songs);
      await showPlayer(t, aboveList: true);
      expect(find.byTooltip('取消喜欢'), findsOneWidget);
      expect(find.byIcon(Icons.favorite_rounded), findsOneWidget);
      expect(http.requests, hasLength(1));
      http.reply = (r) async => accountModuleResponse(r, {'retCode': 0});
      await t.tap(heart);
      await t.pumpAndSettle();
      expect(find.byTooltip('添加到我喜欢'), findsOneWidget);
      expect(find.byIcon(Icons.favorite_border_rounded), findsOneWidget);
      await playback.next();
      await t.pumpAndSettle();
      await t.tap(heart);
      await t.pumpAndSettle();
      expect(find.byTooltip('取消喜欢'), findsOneWidget);
      expect(http.requests, hasLength(3));
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('First favorite'), findsNothing);
      expect(find.text('Title 43'), findsOneWidget);
      expect(playback.queue.tracks, songs);
    });
  }

  testPage(
    'login is explicit, login and logout refresh the heart without changing songs',
    (t) async {
      await sessions.logout();
      await playback.playQueue(songs);
      var opened = false;
      await showPlayer(t, login: () => opened = true);
      await t.tap(heart);
      await t.pumpAndSettle();
      expect(find.text('请先登录 QQ 音乐后使用「我喜欢」。'), findsOneWidget);
      expect(http.requests, isEmpty);
      await t.tap(find.text('登录'));
      await t.pumpAndSettle();
      expect(opened, isTrue);
      http.reply = (r) async => accountModuleResponse(r, {
        'songlist': [songJson(mid: 'song42')],
      });
      await sessions.completeLogin(
        await sessions.beginLogin(),
        testCredential(),
      );
      await t.pumpAndSettle();
      expect(find.byTooltip('取消喜欢'), findsOneWidget);
      await sessions.logout();
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.favorite_border_rounded), findsOneWidget);
      expect(http.requests, hasLength(1));
    },
  );

  testPage(
    'an unreadable collection retries before writing and a refusal leaves the heart empty',
    (t) async {
      await playback.playQueue(songs);
      http.reply = (r) async => accountModuleResponse(r, {}, code: -300);
      await showPlayer(t);
      expect(find.byTooltip('「我喜欢」同步失败，点击重试'), findsOneWidget);
      http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
      await t.tap(heart);
      await t.pumpAndSettle();
      expect(http.requests.map(offset), [0, 0]);
      http.reply = (r) async => accountModuleResponse(r, {'retCode': -300});
      await t.tap(heart);
      await t.pumpAndSettle();
      expect(find.textContaining('添加到「我喜欢」失败'), findsOneWidget);
      expect(find.byTooltip('添加到我喜欢'), findsOneWidget);
      expect(api.likes.tracks, isEmpty);
      expect(http.requests, hasLength(3));
    },
  );

  testPage(
    'a pending write survives a track change without lighting the wrong heart',
    (t) async {
      await playback.playQueue(songs);
      http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
      await showPlayer(t);
      final response = Completer<QqAccountResponse>();
      http.reply = (_) => response.future;
      await t.tap(heart);
      await t.tap(heart);
      await t.pump();
      expect(find.byTooltip('正在同步「我喜欢」'), findsOneWidget);
      expect(find.byIcon(Icons.favorite_rounded), findsNothing);
      expect(http.requests, hasLength(2));
      await playback.next();
      await t.pump();
      response.complete(
        accountModuleResponse(http.requests.last, {'retCode': 0}),
      );
      await t.pumpAndSettle();
      expect(find.byTooltip('添加到我喜欢'), findsOneWidget);
      await playback.previous();
      await t.pumpAndSettle();
      expect(find.byTooltip('取消喜欢'), findsOneWidget);
      expect(http.requests, hasLength(2));
    },
  );

  testPage(
    'a rejected favorite names the original song after an immediate skip',
    (t) async {
      await playback.playQueue(songs);
      http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
      await showPlayer(t);
      final response = Completer<QqAccountResponse>();
      http.reply = (_) => response.future;
      await t.tap(heart);
      await t.pump();
      final write = http.requests.last;
      await playback.next();
      await t.pump();
      expect(playback.currentTrack, songs.last);

      response.complete(accountModuleResponse(write, {'retCode': -300}));
      await t.pumpAndSettle();
      expect(find.textContaining('添加到「我喜欢」失败'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.textContaining('Title 42'),
        ),
        findsOneWidget,
      );
      expect(find.byTooltip('添加到我喜欢'), findsOneWidget);
      expect(api.likes.tracks, isEmpty);
      expect(http.requests, hasLength(2));
    },
  );

  testPage(
    'the app preload survives a skip and a closed player and feeds both routes',
    (t) async {
      final response = Completer<QqAccountResponse>();
      http.reply = (_) => response.future;
      api.likes.startPreloading();
      await t.pump();
      final request = http.requests.single;
      await playback.playQueue(songs);
      await showPlayer(t, settle: false);
      await playback.next();
      await t.pump();
      expect(find.byTooltip('正在同步「我喜欢」'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
      expect(request.cancellation!.cancelled, isFalse);
      response.complete(
        accountModuleResponse(request, {
          'songlist': [
            songJson(mid: 'song43')..addAll({'id': 43, 'name': 'Warm'}),
          ],
        }),
      );
      await t.pump();
      await open(t);
      expect(find.text('Warm'), findsOneWidget);
      await showPlayer(t, aboveList: true);
      expect(find.byTooltip('取消喜欢'), findsOneWidget);
      expect(http.requests, hasLength(1));
    },
  );

  testPage(
    'leaving a cold retry after failed preload suppresses late verification',
    (t) async {
      var prompts = 0;
      api.verify = (_) async {
        prompts++;
        return null;
      };
      http.reply = (_) async => accountResponse({}, status: 502);
      api.likes.startPreloading();
      await t.pump();
      expect(api.likes.error, isNotNull);

      final pending = Completer<QqAccountResponse>();
      http.reply = (_) => pending.future;
      await open(t, settle: false);
      expect(http.requests, hasLength(2));
      final retry = http.requests.last;
      await t.pageBack();
      await t.pump(); // The route is still animating out.
      pending.complete(
        accountModuleResponse(retry, {
          'feedbackURL': 'https://ssl.captcha.qq.com/verify',
        }, code: 2001),
      );
      await t.pumpAndSettle();
      expect(prompts, 0);
      expect(retry.cancellation!.cancelled, isTrue);
      expect(api.likes.loading, isFalse);

      http.reply = (r) async => accountModuleResponse(r, {'songlist': []});
      await t.tap(find.text('打开我喜欢'));
      await t.pumpAndSettle();
      expect(api.likes.tracks, isEmpty);
      expect(http.requests, hasLength(3));
    },
  );

  testPage(
    'popping the player after failed preload suppresses verification during the transition',
    (t) async {
      // The page under the player has no interest in the favorites read.
      http.reply = (r) async => accountModuleResponse(r, {'songlist': []});
      await open(t, playlist: playlist);
      await playback.playQueue(songs);
      http.reply = (_) async => accountResponse({}, status: 502);
      api.likes.startPreloading();
      await t.pump();
      expect(api.likes.error, isNotNull);

      var prompts = 0;
      api.verify = (_) async {
        prompts++;
        return null;
      };
      final pending = Completer<QqAccountResponse>();
      http.reply = (_) => pending.future;
      await showPlayer(t, aboveList: true, settle: false);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(http.requests, hasLength(3));
      final retry = http.requests.last;
      expect(retry.cancellation!.cancelled, isFalse);

      await t.binding.handlePopRoute();
      await t.pump();
      expect(find.byType(CatalogPlayerPage), findsOneWidget);
      pending.complete(
        accountModuleResponse(retry, {
          'feedbackURL': 'https://ssl.captcha.qq.com/verify',
        }, code: 2001),
      );
      await t.pump();
      expect(prompts, 0);
      expect(retry.cancellation!.cancelled, isTrue);
      expect(api.likes.loading, isFalse);

      // A track change can replace the button before the route is disposed.
      await playback.next();
      await t.pumpAndSettle();
      expect(http.requests, hasLength(3));
      http.reply = (r) async => accountModuleResponse(r, {'songlist': []});
      await showPlayer(t, aboveList: true);
      expect(find.byTooltip('添加到我喜欢'), findsOneWidget);
      expect(http.requests, hasLength(4));
    },
  );

  testPage('a tap during background refresh wins over its late response', (
    t,
  ) async {
    await playback.playQueue(songs);
    http.reply = (r) async => accountModuleResponse(r, {
      'songlist': [songJson(mid: 'song42')],
    });
    await showPlayer(t);
    final pending = Completer<QqAccountResponse>();
    http.reply = (r) async => r.jsonBody!.containsKey('playlist')
        ? pending.future
        : accountModuleResponse(r, {'retCode': 0});
    clock.advance(const Duration(minutes: 2));
    api.likes.refreshIfStale();
    await t.pump();
    final stale = http.requests.last;
    expect(find.byTooltip('取消喜欢'), findsOneWidget);
    await t.tap(heart);
    await t.pumpAndSettle();
    expect(stale.cancellation!.cancelled, isTrue);
    pending.complete(
      accountModuleResponse(stale, {
        'songlist': [songJson(mid: 'song42')],
      }),
    );
    await t.pumpAndSettle();
    expect(api.likes.tracks, isEmpty);
    expect(find.byTooltip('添加到我喜欢'), findsOneWidget);
    expect(http.requests, hasLength(3));
  });

  testPage(
    'a warm player opens locally even when stale and stays usable during refresh',
    (t) async {
      await playback.playQueue(songs);
      http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
      await open(t);
      await showPlayer(t, aboveList: true);
      expect(find.byTooltip('添加到我喜欢'), findsOneWidget);
      expect(http.requests, hasLength(1));
      await t.pageBack();
      await t.pumpAndSettle();

      clock.advance(const Duration(minutes: 2));
      final refresh = Completer<QqAccountResponse>();
      http.reply = (_) => refresh.future;
      await showPlayer(t, aboveList: true);
      expect(http.requests, hasLength(1));
      api.likes.refreshIfStale();
      await t.pump();
      expect(http.requests.map(offset), [0, 0]);
      expect(find.byTooltip('添加到我喜欢'), findsOneWidget);
      expect(t.widget<IconButton>(heart).onPressed, isNotNull);
      refresh.complete(
        accountModuleResponse(http.requests.last, {
          'songlist': [songJson(mid: 'song42')..['name'] = 'Added elsewhere'],
        }),
      );
      await t.pumpAndSettle();
      expect(find.byTooltip('取消喜欢'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('Added elsewhere'), findsOneWidget);
    },
  );

  testPage(
    'a failed refresh keeps the complete collection and retries on resume',
    (t) async {
      http.reply = (r) async => accountModuleResponse(r, {
        'songlist': [songJson()..['name'] = 'Old favorite'],
      });
      await open(t);
      expect(find.text('Old favorite'), findsOneWidget);

      clock.advance(const Duration(minutes: 3));
      http.reply = (r) async => accountModuleResponse(r, {}, code: -300);
      api.likes.refreshIfStale();
      await t.pumpAndSettle();
      expect(api.likes.isLiked(songs.first), isTrue);
      expect(find.text('Old favorite'), findsOneWidget);
      expect(find.textContaining('正在显示上次同步的结果'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(http.requests, hasLength(2));

      http.reply = (r) async => accountModuleResponse(r, {
        'songlist': [songJson(mid: 'new')..['name'] = 'New favorite'],
      });
      api.likes.refreshIfStale();
      await t.pumpAndSettle();
      expect(http.requests.map(offset), [0, 0, 0]);
      expect(find.text('Old favorite'), findsNothing);
      expect(find.text('New favorite'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
    },
  );

  testPage(
    'visible favorites pick up remote changes after idle and stop reading on exit',
    (t) async {
      await playback.playQueue(songs);
      http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
      await open(t);
      await showPlayer(t, aboveList: true);
      api.likes.refreshIfStale();
      await t.pumpAndSettle();
      expect(http.requests, hasLength(1));
      http.reply = (r) async => accountModuleResponse(r, {
        'songlist': [songJson(mid: 'song42')..['name'] = 'Added elsewhere'],
      });
      clock.advance(const Duration(minutes: 3));
      api.likes.refreshIfStale();
      await t.pumpAndSettle();
      expect(find.byTooltip('取消喜欢'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('Added elsewhere'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      clock.advance(const Duration(minutes: 3));
      api.likes.refreshIfStale();
      await t.pumpAndSettle();
      expect(http.requests, hasLength(2));
    },
  );

  testPage(
    'popping the player before a successful write still updates the list',
    (t) async {
      await playback.playQueue(songs);
      http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
      await open(t);
      await showPlayer(t, aboveList: true);
      final response = Completer<QqAccountResponse>();
      http.reply = (_) => response.future;
      await t.tap(heart);
      await t.pump();
      final write = http.requests.last;
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('Title 42'), findsNothing);
      expect(write.cancellation!.cancelled, isFalse);
      response.complete(accountModuleResponse(write, {'retCode': 0}));
      await t.pumpAndSettle();
      expect(find.text('Title 42'), findsOneWidget);
      expect(http.requests, hasLength(2));
    },
  );

  testPage('a local file cannot start an account read or be liked by name', (
    t,
  ) async {
    await playback.playLocal(playbackFile(1));
    await showPlayer(t);
    expect(find.byTooltip('仅支持收藏 QQ 音乐歌曲'), findsOneWidget);
    expect(t.widget<IconButton>(heart).onPressed, isNull);
    expect(http.requests, isEmpty);
  });

  int expiresInOneHour() =>
      clock.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000;

  Future<void> signInWithExpiringKey() async {
    await sessions.completeLogin(
      await sessions.beginLogin(),
      QqCredential.fromLoginData({
        ...loginData(),
        'expired_at': expiresInOneHour(),
      }),
    );
  }

  testPage('a 502 during background renewal preserves login and favorites', (
    t,
  ) async {
    await signInWithExpiringKey();
    final login = sessions.snapshot;
    http.reply = (r) async => accountModuleResponse(r, {
      'songlist': [songJson(mid: 'song42')],
    });
    api.likes.startPreloading();
    await t.pump();
    expect(api.likes.isLiked(songs.first), isTrue);

    clock.advance(const Duration(hours: 2));
    authHttp.reply = (_) async => accountResponse('Bad Gateway', status: 502);
    http.reply = (_) async => accountResponse({}, status: 401);
    api.likes.refreshIfStale();
    await t.pump();
    expect(authHttp.requests, hasLength(1));
    expect(sessions.isCurrent(login), isTrue);
    expect(sessions.status, QqSessionStatus.signedIn);
    expect(api.likes.isLiked(songs.first), isTrue);

    clock.advance(const Duration(minutes: 2));
    authHttp.reply = (r) async => accountModuleResponse(r, {
      'musickey': 'renewed-key',
      'expired_at': expiresInOneHour(),
    });
    http.reply = (r) async => accountModuleResponse(r, {'songlist': []});
    api.likes.refreshIfStale();
    await t.pump();
    expect(sessions.isSameLogin(login), isTrue);
    expect(http.requests.last.cookie, contains('musickey=renewed-key'));
    expect(api.likes.tracks, isEmpty);
  });

  testPage('an explicit expiry during renewal still ends the login', (t) async {
    await signInWithExpiringKey();
    clock.advance(const Duration(hours: 2));
    authHttp.reply = (r) async => accountModuleResponse(r, {}, code: 1000);
    await api.likes.refresh();
    expect(sessions.status, QqSessionStatus.expired);
    expect(http.requests, isEmpty);
  });

  testPage(
    'renewal before reading and writing preserves the open list and new key',
    (t) async {
      await signInWithExpiringKey();
      authHttp.reply = (r) async => accountModuleResponse(r, {
        'musickey': 'renewed${authHttp.requests.length}',
        'expired_at': expiresInOneHour(),
      });
      clock.advance(const Duration(hours: 2));
      http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
      await open(t);
      expect(http.requests.single.cookie, contains('musickey=renewed1'));
      await playback.playQueue(songs);
      await showPlayer(t, aboveList: true);
      clock.advance(const Duration(hours: 2));
      http.reply = (r) async => accountModuleResponse(r, {'retCode': 0});
      await t.tap(heart);
      await t.pumpAndSettle();
      expect(http.requests.last.cookie, contains('musickey=renewed2'));
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('Title 42'), findsOneWidget);
      expect(find.textContaining('账号已变化'), findsNothing);
    },
  );

  for (final kind in [QqTrackListKind.daily, QqTrackListKind.heartRadar]) {
    for (final pending in [false, true]) {
      testPage(
        'background favorites renewal preserves ${kind.name} ${pending ? 'while loading' : 'after loading'}',
        (t) async {
          await signInWithExpiringKey();
          final login = sessions.snapshot;
          authHttp.reply = (r) async => accountModuleResponse(r, {
            'musickey': 'renewed-key',
            'expired_at': expiresInOneHour(),
          });
          final first = Completer<void>();
          var reads = 0;
          http.reply = (r) async {
            final rpc =
                (r.jsonBody!['req_0'] ?? r.jsonBody!['playlist']) as Map;
            if (rpc['method'] == 'GetPlayRecentlyInfo') {
              return accountModuleResponse(r, {
                'geDanList': [
                  {'id': 737, 'name': '红心雷达'},
                ],
              });
            }
            if ((rpc['param'] as Map)['dirid'] == 201) {
              return accountModuleResponse(r, {'songlist': []});
            }
            final stalled = ++reads == 1 && pending;
            if (stalled) await first.future;
            return accountModuleResponse(r, {
              'songlist': [songJson()..['name'] = stalled ? '旧响应' : '推荐曲'],
            });
          };
          await t.pumpWidget(
            MaterialApp(
              home: QqTrackListPage(
                title: kind.name,
                kind: kind,
                api: api,
                playback: playback,
              ),
            ),
          );
          await t.pump();
          expect(reads, 1);
          if (!pending) expect(find.text('推荐曲'), findsOneWidget);

          clock.advance(const Duration(hours: 2));
          api.likes.startPreloading();
          await t.pump();
          expect(sessions.isSameLogin(login), isTrue);
          expect(sessions.isCurrent(login), isFalse);
          first.complete();
          await t.pumpAndSettle();
          expect(api.likes.tracks, isEmpty);
          expect(find.textContaining('账号已变化'), findsNothing);
          expect(find.text('旧响应'), findsNothing);
          expect(reads, pending ? 2 : 1);
          await t.tap(find.text('推荐曲'));
          await t.pumpAndSettle();
          expect(playback.currentTrack?.title, '推荐曲');

          // A fresh login, even to the same account, must clear the list.
          await sessions.completeLogin(
            await sessions.beginLogin(),
            testCredential(),
          );
          await t.pumpAndSettle();
          expect(find.text('推荐曲'), findsNothing);
          expect(find.textContaining('账号已变化'), findsOneWidget);
        },
      );
    }
  }

  for (final onOpen in [true, false]) {
    testPage(
      'playlist renews after idle before ${onOpen ? 'opening' : 'loading more'}',
      (t) async {
        await signInWithExpiringKey();
        authHttp.reply = (request) async => accountModuleResponse(request, {
          'musickey': 'renewed-key',
          'expired_at': expiresInOneHour(),
        });
        http.reply = (request) async {
          final begin = offset(request);
          if ((onOpen || begin > 0) &&
              !request.cookie.contains('musickey=renewed-key')) {
            return accountResponse({}, status: 401);
          }
          return accountModuleResponse(request, {
            'songlist': [
              for (var i = begin; i < (begin == 0 ? 18 : 19); i++)
                songJson(mid: 'song$i'),
            ],
            'hasmore': begin == 0,
          });
        };

        const idle = Duration(hours: 2);
        if (onOpen) clock.advance(idle);
        await open(t, playlist: playlist);
        expect(sessions.status, QqSessionStatus.signedIn);
        expect(authHttp.requests, hasLength(onOpen ? 1 : 0));
        expect(http.requests.map(offset), [0]);
        if (!onOpen) clock.advance(idle);
        final position = t
            .state<ScrollableState>(find.byType(Scrollable).first)
            .position;
        position.jumpTo(position.maxScrollExtent);
        await t.pumpAndSettle();
        expect(sessions.status, QqSessionStatus.signedIn);
        expect(authHttp.requests, hasLength(1));
        expect(sessions.snapshot.credential?.musicKey, 'renewed-key');
        expect(http.requests.map(offset), [0, 18]);
        expect(
          (http.requests.last.jsonBody!['comm'] as Map)['authst'],
          'renewed-key',
        );
        expect(find.textContaining('账号已变化'), findsNothing);
        position.jumpTo(0);
        await t.pumpAndSettle();
        await t.tap(find.text('播放全部'));
        await t.pumpAndSettle();
        expect(playback.queue.tracks, hasLength(19));
      },
    );
  }

  for (final id in ['42', '84']) {
    testPage('a new login as $id during renewal invalidates the playlist', (
      t,
    ) async {
      await signInWithExpiringKey();
      clock.advance(const Duration(hours: 2));
      final pending = Completer<QqAccountResponse>();
      authHttp.reply = (_) => pending.future;
      await open(t, playlist: playlist, settle: false);
      final renewal = authHttp.requests.single;
      await sessions.completeLogin(
        await sessions.beginLogin(),
        testCredential(id: id, key: 'replacement'),
      );
      pending.complete(accountModuleResponse(renewal, {'musickey': 'late'}));
      await t.pumpAndSettle();
      expect(sessions.snapshot.credential?.musicKey, 'replacement');
      expect(http.requests, isEmpty);
      expect(find.textContaining('账号已变化'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
    });
  }

  testPage(
    'playlist appends from the raw cursor and retries without clearing rows',
    (t) async {
      final pending = Completer<void>();
      http.reply = (request) async {
        if (offset(request) == 0) {
          return accountModuleResponse(request, {
            'songlist': [
              for (var i = 0; i < 18; i++)
                songJson(mid: 'song$i')..['name'] = '歌曲 $i',
              songJson(mid: 'song17'),
              null,
            ],
            'dirinfo': {'desc': '保留简介'},
            'hasmore': true,
          });
        }
        if (http.requests.length == 2) {
          await pending.future;
          throw StateError('offline');
        }
        return accountModuleResponse(request, {
          'songlist': [
            songJson(mid: 'song17'),
            songJson(mid: 'song18')..['name'] = '歌曲 18',
          ],
          'hasmore': false,
        });
      };
      await open(t, playlist: playlist);
      expect(http.requests.map(offset), [0]);
      expect(find.text('播放已加载'), findsOneWidget);
      expect(find.text('下一页'), findsNothing);
      final position = t
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      position.jumpTo(position.maxScrollExtent);
      await t.pump();
      await t.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('歌曲 17'), findsOneWidget);
      position.jumpTo(position.maxScrollExtent);
      await t.pump(const Duration(milliseconds: 500));
      expect(http.requests.map(offset), [0, 20]);
      pending.complete();
      await t.pumpAndSettle();
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('歌曲 17'), findsOneWidget);
      await t.ensureVisible(find.text('重试'));
      await t.pumpAndSettle();
      expect(http.requests.map(offset), [0, 20]);
      await t.tap(find.text('重试'));
      await t.pumpAndSettle();
      expect(http.requests.map(offset), [0, 20, 20]);
      expect(position.pixels, greaterThan(0));
      expect(find.text('歌曲 17'), findsOneWidget);
      expect(find.text('已经到底了'), findsOneWidget);
      await t.ensureVisible(find.text('歌曲 18'));
      await t.pumpAndSettle();
      await t.tap(find.text('歌曲 18'));
      await t.pumpAndSettle();
      expect(playback.queue.tracks, hasLength(19));
      expect(playback.currentTrack?.mid, 'song18');
      position.jumpTo(0);
      await t.pumpAndSettle();
      expect(find.text('保留简介'), findsOneWidget);
      expect(find.text('播放全部'), findsOneWidget);
      expect(find.text('歌曲 0'), findsOneWidget);
      expect(http.requests, hasLength(3));
    },
  );

  testPage('a repeated short playlist page waits for a manual retry', (
    t,
  ) async {
    http.reply = (request) async => accountModuleResponse(request, {
      'songlist': [songJson()],
      'hasmore': true,
    });
    await open(t, playlist: playlist);
    expect(http.requests.map(offset), [0, 1]);
    expect(find.text('Song'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testPage('logout cancels pending playlist pagination and clears old songs', (
    t,
  ) async {
    final pending = Completer<QqAccountResponse>();
    http.reply = (request) async => offset(request) == 0
        ? accountModuleResponse(request, {
            'songlist': [songJson()],
            'hasmore': true,
          })
        : pending.future;
    await open(t, playlist: playlist, settle: false);
    await t.pump();
    await t.pump();
    expect(http.requests.map(offset), [0, 1]);
    final request = http.requests.last;
    await sessions.logout();
    await t.pumpAndSettle();
    expect(request.cancellation!.cancelled, isTrue);
    pending.complete(
      accountModuleResponse(request, {
        'songlist': [songJson(mid: 'late')..['name'] = '迟到的歌曲'],
        'hasmore': false,
      }),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('账号已变化'), findsOneWidget);
    expect(find.text('Song'), findsNothing);
    expect(find.text('迟到的歌曲'), findsNothing);
    expect(find.text('重试'), findsNothing);
  });

  testPage(
    'likes reuse the cover detail and song menu, and Play All queues more than 200 songs',
    (t) async {
      http.reply = (r) async {
        final begin = offset(r);
        return accountModuleResponse(r, {
          'total_song_num': 205,
          'songlist': [
            for (var i = begin; i < (begin + 100).clamp(0, 205); i++)
              songJson(mid: 'liked$i')..['name'] = '喜欢的歌 $i',
          ],
        });
      };
      await open(t);
      expect(http.requests.map(offset), [0, 100, 200]);
      final detail = t.widget<CatalogDetailScaffold>(
        find.byType(CatalogDetailScaffold),
      );
      expect(detail.title, '我喜欢');
      expect(detail.cover?.scheme, 'https');
      expect(detail.metadata, contains('205 首'));
      expect(find.text('播放本页'), findsNothing);
      expect(engine.openCount, 0);
      final row = find.widgetWithText(ListTile, '喜欢的歌 1');
      expect(
        find.descendant(of: row, matching: find.text('Artist')),
        findsOneWidget,
      );
      final art = t.widget<SongArtwork>(
        find.descendant(of: row, matching: find.byType(SongArtwork)),
      );
      expect(art.track?.artwork, detail.cover);

      await t.tap(row);
      await t.pumpAndSettle();
      expect(playback.queue.tracks, hasLength(205));
      expect(playback.currentTrack?.mid, 'liked1');
      await t.tap(find.text('播放全部'));
      await t.pumpAndSettle();
      expect(playback.queue.tracks, hasLength(205));
      expect(playback.currentTrack?.mid, 'liked0');
      expect(playback.continuation.isActive, isFalse);
      expect(engine.openCount, 2);

      await t.tap(
        find.descendant(of: row, matching: find.byIcon(Icons.more_vert)),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('下载'));
      await t.pumpAndSettle();
      expect(downloaded.single.mid, 'liked1');
      expect(http.requests, hasLength(3));
    },
  );

  for (final playing in [false, true]) {
    testPage(
      'adding 205 likes to an ${playing ? 'existing' : 'empty'} queue preserves every song',
      (t) async {
        if (playing) await playback.playQueue([playbackTrack(1)]);
        http.reply = (r) async {
          final begin = offset(r);
          return accountModuleResponse(r, {
            'total_song_num': 205,
            'songlist': [
              for (var i = begin; i < (begin + 100).clamp(0, 205); i++)
                songJson(mid: 'liked$i'),
            ],
          });
        };
        await open(t);
        await t.tap(find.text('加入队列'));
        await t.pumpAndSettle();
        expect(playback.queue.tracks, hasLength(playing ? 206 : 205));
        expect(playback.queue.tracks.last.mid, 'liked204');
        expect(playback.currentTrack?.mid, playing ? 'songMid1' : isNull);
        expect(engine.openCount, playing ? 1 : 0);
        expect(find.text('已加入 205 首'), findsOneWidget);
      },
    );
  }

  testPage(
    'an empty likes list explains how to add songs and disables playback',
    (t) async {
      http.reply = (r) async => accountModuleResponse(r, {'total_song_num': 0});
      await open(t);
      expect(find.text('还没有喜欢的歌曲，点播放页的红心即可添加。'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      final buttons = find.byType(CatalogPlaybackButton);
      expect(buttons, findsNWidgets(2));
      expect(
        t
            .widgetList<CatalogPlaybackButton>(buttons)
            .map((button) => button.onPressed),
        everyElement(isNull),
      );
      expect(engine.openCount, 0);
    },
  );

  testPage(
    'page two failure hides the partial collection; only a manual retry starts a new read',
    (t) async {
      http.reply = (r) async => accountModuleResponse(r, {
        'songlist': [songJson()..['name'] = '不能当作全量的歌曲'],
        'total_song_num': 2,
      }, code: offset(r) == 0 ? 0 : -300);
      await open(t);
      expect(find.textContaining('「我喜欢」加载失败'), findsOneWidget);
      expect(find.text('不能当作全量的歌曲'), findsNothing);
      expect(http.requests, hasLength(2));
      http.reply = (r) async => accountModuleResponse(r, {'songlist': []});
      await t.tap(find.text('重试'));
      await t.pumpAndSettle();
      expect(find.text('还没有喜欢的歌曲，点播放页的红心即可添加。'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      expect(http.requests, hasLength(3));
    },
  );

  testPage('an expired session explains re-login and offers a return to My', (
    t,
  ) async {
    http.reply = (r) async => accountModuleResponse(r, {}, code: 1000);
    await open(t);
    expect(find.text('QQ 音乐登录已失效，请返回「我的」重新登录。'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    await t.tap(find.text('返回「我的」'));
    await t.pumpAndSettle();
    expect(find.text('打开我喜欢'), findsOneWidget);
    expect(http.requests, hasLength(1));
  });

  for (final logout in [false, true]) {
    testPage(
      '${logout ? 'logout' : 'leaving the page'} cancels page two and discards late likes',
      (t) async {
        final pending = Completer<QqAccountResponse>();
        http.reply = (r) async => offset(r) == 0
            ? accountModuleResponse(r, {
                'songlist': [songJson(mid: 'first')],
                'total_song_num': 3,
              })
            : pending.future;
        await open(t, settle: false);
        expect(http.requests.map(offset), [0, 1]);
        final stalled = http.requests.last;
        if (logout) {
          await sessions.logout();
        } else {
          await t.pageBack();
        }
        await t.pumpAndSettle();
        expect(stalled.cancellation!.cancelled, isTrue);
        pending.complete(
          accountModuleResponse(stalled, {
            'songlist': [songJson(mid: 'late')..['name'] = '旧账号的歌曲'],
            'total_song_num': 3,
          }),
        );
        await t.pumpAndSettle();
        expect(find.text('旧账号的歌曲'), findsNothing);
        expect(http.requests, hasLength(2));
        expect(engine.openCount, 0);
        if (logout) {
          expect(find.textContaining('账号已变化'), findsOneWidget);
          expect(find.text('重试'), findsNothing);
        }
      },
    );
  }
}
