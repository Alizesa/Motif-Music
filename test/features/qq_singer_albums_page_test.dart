import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/features/search/qq_collection_page.dart';
import 'package:motif/library/domain/local_playback_matcher.dart';
import 'package:motif/online/application/online_playback_controller.dart';
import 'package:motif/online/application/track_playback_resolver.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/network/qq_account_transport.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_catalog_item.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/settings/online_playback_preferences.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../online/online_fakes.dart';
import '../online/playback_fakes.dart';
import '../online/qq_auth_fakes.dart';
import '../support/library_fixtures.dart';

void main() {
  late QqSessionManager sessions;
  late FakeQqAccountTransport auth;
  late FakeQqTransport public;
  late QqAccountApi api;
  late QqMusicClient client;
  late FakeAudioEngine engine;
  late MusicSourceRegistry sources;
  late OnlinePlaybackSettingsController settings;
  late OnlinePlaybackController playback;
  late DiagnosticRecorder diagnostics;
  final downloads = <QqTrack>[];
  const singer = QqCatalogItem(QqSearchKind.singer, 'artistMID', '歌手详情');

  Map rpc(Map<String, Object?> body) =>
      body.entries.singleWhere((entry) => entry.key != 'comm').value as Map;
  Map<String, Object?> album(int index) => {
    'albumMid': 'album$index',
    'albumName': '歌手专辑 $index',
    'singerName': '歌手',
    'publishDate': '2026-12-01',
  };
  Future<QqAccountResponse> accountReply(QqAccountRequest request) async {
    final call = rpc(request.jsonBody!);
    if (call['method'] == 'GetAlbumList') {
      return accountModuleResponse(request, {
        'albumList': [album(0)],
        'total': 1,
      });
    }
    final offset = (call['param'] as Map)['sin'] as int;
    return accountModuleResponse(request, {
      'songlist': [
        for (var i = offset; i < offset + 30; i++)
          songJson(mid: 'song$i')..['name'] = '歌手歌曲 $i',
      ],
      'total_song': 60,
    });
  }

  Future<void> initialize() async {
    sessions = await signedSession(MemoryQqVault());
    auth = FakeQqAccountTransport()..reply = accountReply;
    public = FakeQqTransport()
      ..reply = (request) async {
        if (request.jsonBody == null) {
          return QqHttpResponse(
            statusCode: 200,
            body:
                '<root><code>0</code><info><desc>歌手的完整简介。</desc></info></root>',
          );
        }
        final call = rpc(request.jsonBody!);
        final slot = request.jsonBody!.keys.singleWhere((key) => key != 'comm');
        return jsonResponse({
          'code': 0,
          slot: {
            'code': 0,
            'data': call['method'] == 'GetAlbumDetail'
                ? {
                    'basicInfo': {'desc': '专辑详情简介'},
                  }
                : {
                    'songList': [
                      {
                        'songInfo': songJson(mid: 'albumSong')
                          ..['name'] = '专辑详情歌曲',
                      },
                    ],
                    'totalNum': 1,
                  },
          },
        });
      };
    api = QqAccountApi(
      sessions: sessions,
      transport: auth,
      coordinator: TestClock().coordinator(),
    );
    client = QqMusicClient(
      accountApi: api,
      transport: public,
      coordinator: TestClock().coordinator(),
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
    diagnostics = DiagnosticRecorder();
    downloads.clear();
  }

  void testPage(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      await initialize();
      try {
        await body(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        playback.dispose();
        sources.close();
        settings.dispose();
        client.close();
        api.close();
        await sessions.close();
        diagnostics.dispose();
        await engine.dispose();
      }
    });
  }

  Future<void> open(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double scale = 1,
    Brightness brightness = Brightness.light,
    bool settle = true,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => QqCollectionPage(
                    client: client,
                    playback: playback,
                    item: singer,
                    diagnostics: diagnostics,
                    onDownload: downloads.add,
                  ),
                ),
              ),
              child: const Text('打开歌手'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开歌手'));
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  Future<void> albumsTab(WidgetTester tester, {bool settle = true}) async {
    final tab = find.widgetWithText(Tab, '专辑');
    await tester.ensureVisible(tab);
    await tester.tap(tab);
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  int albumCalls() => auth.requests
      .where((r) => rpc(r.jsonBody!)['method'] == 'GetAlbumList')
      .length;

  testPage(
    'tabs and swipe keep songs, selected indicator, album route capabilities and return state',
    (tester) async {
      await open(tester);
      expect(albumCalls(), 0);
      expect(find.text('歌手歌曲 0'), findsOneWidget);
      await albumsTab(tester);
      expect(albumCalls(), 1);
      final tabs = tester.widget<TabBar>(find.byType(TabBar));
      expect(tabs.controller!.index, 1);
      expect(find.text('歌手专辑 0'), findsOneWidget);
      await tester.tap(find.text('歌手专辑 0'));
      await tester.pumpAndSettle();
      final detail = tester.widget<QqCollectionPage>(
        find.byType(QqCollectionPage).last,
      );
      expect(detail.item.id, 'album0');
      expect(detail.client, same(client));
      expect(detail.playback, same(playback));
      expect(detail.diagnostics, same(diagnostics));
      expect(find.text('专辑详情歌曲'), findsOneWidget);
      await tester.tap(find.byTooltip('歌曲操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(downloads.single.mid, 'albumSong');
      await tester.tap(find.text('加入队列'));
      await tester.pumpAndSettle();
      expect(find.text('已加入 1 首'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(tester.widget<TabBar>(find.byType(TabBar)).controller!.index, 1);
      expect(find.text('歌手专辑 0'), findsOneWidget);
      expect(albumCalls(), 1);
      await tester.drag(find.byType(TabBarView), const Offset(350, 0));
      await tester.pumpAndSettle();
      expect(tester.widget<TabBar>(find.byType(TabBar)).controller!.index, 0);
      expect(find.text('歌手歌曲 0'), findsOneWidget);
      await tester.drag(find.byType(TabBarView), const Offset(-350, 0));
      await tester.pumpAndSettle();
      expect(tester.widget<TabBar>(find.byType(TabBar)).controller!.index, 1);
      expect(albumCalls(), 1);
      expect(tester.takeException(), isNull);
    },
  );

  testPage(
    'song pagination and album scroll survive tab changes and detail return',
    (tester) async {
      auth.reply = (request) async {
        if (rpc(request.jsonBody!)['method'] != 'GetAlbumList') {
          return accountReply(request);
        }
        return accountModuleResponse(request, {
          'albumList': [for (var i = 0; i < 30; i++) album(i)],
          'total': 30,
        });
      };
      await open(tester);
      final songs = find.byKey(const PageStorageKey('singer-songs'));
      final songScroll = find
          .descendant(of: songs, matching: find.byType(Scrollable))
          .first;
      expect(find.text('播放已加载'), findsOneWidget);
      final nested = tester.state<NestedScrollViewState>(
        find.byType(NestedScrollView),
      );
      nested.outerController.jumpTo(
        nested.outerController.position.maxScrollExtent,
      );
      await tester.pumpAndSettle();
      final firstBatch = tester.state<ScrollableState>(songScroll).position;
      firstBatch.jumpTo(firstBatch.maxScrollExtent);
      await tester.pumpAndSettle();
      firstBatch.jumpTo(firstBatch.pixels + 160);
      await tester.pumpAndSettle();
      expect(find.text('下一页'), findsNothing);
      expect(find.text('歌手歌曲 29'), findsOneWidget);
      expect(find.text('歌手歌曲 30').hitTestable(), findsOneWidget);
      final songPosition = tester
          .state<ScrollableState>(songScroll)
          .position
          .pixels;
      expect(songPosition, greaterThan(0));
      await tester.tap(find.text('歌手歌曲 30'));
      await tester.pumpAndSettle();
      expect(playback.queue.tracks, hasLength(60));
      expect(playback.currentTrack?.mid, 'song30');
      await albumsTab(tester);
      final albumsView = find.byKey(const PageStorageKey('singer-albums'));
      await tester.drag(albumsView, const Offset(0, -600));
      await tester.pumpAndSettle();
      final scroll = tester.state<ScrollableState>(
        find
            .descendant(of: albumsView, matching: find.byType(Scrollable))
            .first,
      );
      final position = scroll.position.pixels;
      expect(position, greaterThan(0));
      final row = find
          .byWidgetPredicate(
            (widget) =>
                widget is ListTile &&
                widget.key.toString().contains('singer-album-'),
          )
          .hitTestable()
          .first;
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.text('专辑详情歌曲'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(scroll.position.pixels, closeTo(position, .1));
      await tester.tap(find.widgetWithText(Tab, '歌曲'));
      await tester.pumpAndSettle();
      expect(
        tester.state<ScrollableState>(songScroll).position.pixels,
        closeTo(songPosition, .1),
      );
      await tester.scrollUntilVisible(
        find.text('已经到底了'),
        500,
        scrollable: songScroll,
      );
      await tester.pumpAndSettle();
      expect(find.text('歌手歌曲 59'), findsOneWidget);
      expect(find.text('上一页'), findsNothing);
      await albumsTab(tester);
      final restored = tester.state<ScrollableState>(
        find
            .descendant(of: albumsView, matching: find.byType(Scrollable))
            .first,
      );
      expect(restored.position.pixels, closeTo(position, .1));
      expect(albumCalls(), 1);
      expect(tester.takeException(), isNull);
    },
  );

  testPage(
    'next album failure keeps rows and retries only from an explicit tap',
    (tester) async {
      var secondPageAttempts = 0;
      auth.reply = (request) async {
        final call = rpc(request.jsonBody!);
        if (call['method'] != 'GetAlbumList') {
          return accountReply(request);
        }
        final begin = (call['param'] as Map)['begin'];
        if (begin == 0) {
          return accountModuleResponse(request, {
            'albumList': [album(0), album(1)],
            'total': 3,
          });
        }
        expect(begin, 2);
        secondPageAttempts++;
        if (secondPageAttempts == 1) throw StateError('offline');
        return accountModuleResponse(request, {
          'albumList': [album(1), album(2)],
          'total': 4,
        });
      };
      await open(tester);
      await albumsTab(tester);
      expect(find.text('加载更多专辑'), findsNothing);
      expect(find.text('歌手专辑 0'), findsOneWidget);
      expect(find.textContaining('专辑加载失败'), findsOneWidget);
      expect(albumCalls(), 2);
      await tester.tap(find.widgetWithText(Tab, '歌曲'));
      await tester.pumpAndSettle();
      expect(find.text('歌手歌曲 0'), findsOneWidget);
      await albumsTab(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(albumCalls(), 2);
      await tester.tap(find.text('重试专辑'));
      await tester.pumpAndSettle();
      expect(find.text('歌手专辑 0'), findsOneWidget);
      expect(find.text('歌手专辑 1'), findsOneWidget);
      expect(find.text('歌手专辑 2'), findsOneWidget);
      expect(find.text('已经到底了'), findsOneWidget);
      expect(albumCalls(), 3);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (size, scale, brightness) in [
    (const Size(360, 800), 1.0, Brightness.light),
    (const Size(390, 844), 2.5, Brightness.dark),
    (const Size(1440, 1000), 1.0, Brightness.dark),
  ]) {
    testPage(
      'shared prose, pinned title and tabs preserve visible first row at $size scale $scale',
      (tester) async {
        final prose = List.filled(6, '完整简介的长段落，展开后必须继续在正常滚动流中阅读。').join('\n');
        public.reply = (request) async => QqHttpResponse(
          statusCode: 200,
          body: '<root><code>0</code><info><desc>$prose</desc></info></root>',
        );
        await open(tester, size: size, scale: scale, brightness: brightness);
        final introduction = find.byKey(
          const ValueKey('catalog-introduction-text'),
        );
        final toggle = find.byKey(
          const ValueKey('catalog-introduction-toggle'),
        );
        expect(tester.widget<Text>(introduction).maxLines, 2);
        final extent = tester
            .widget<SliverPersistentHeader>(
              find.byType(SliverPersistentHeader).first,
            )
            .delegate
            .maxExtent;
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(tester.widget<Text>(introduction).maxLines, isNull);
        expect(
          tester
              .widget<SliverPersistentHeader>(
                find.byType(SliverPersistentHeader).first,
              )
              .delegate
              .maxExtent,
          extent,
        );
        final nested = tester.state<NestedScrollViewState>(
          find.byType(NestedScrollView),
        );
        final expandedLength = nested.outerController.position.maxScrollExtent;
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(
          nested.outerController.position.maxScrollExtent,
          lessThan(expandedLength),
        );
        nested.outerController.jumpTo(0);
        await tester.pumpAndSettle();
        expect(tester.widget<Text>(introduction).maxLines, 2);
        await albumsTab(tester);
        nested.outerController.jumpTo(
          nested.outerController.position.maxScrollExtent,
        );
        await tester.pumpAndSettle();
        final bar = tester.getRect(find.byType(TabBar));
        final row = tester.getRect(
          find.byKey(const ValueKey('singer-album-album0')),
        );
        expect(row.top, greaterThanOrEqualTo(bar.bottom - .1));
        expect(bar.top, greaterThanOrEqualTo(kToolbarHeight - .1));
        expect(
          tester.getSize(find.byType(NestedScrollView)).width,
          lessThanOrEqualTo(900),
        );
        await tester.tap(find.widgetWithText(Tab, '歌曲'));
        await tester.pumpAndSettle();
        await tester.drag(find.byType(TabBarView), const Offset(0, -500));
        await tester.pumpAndSettle();
        final songs = tester.state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(const PageStorageKey('singer-songs')),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        final before = songs.position.pixels;
        expect(before, greaterThan(0));
        await albumsTab(tester);
        await tester.tap(find.widgetWithText(Tab, '歌曲'));
        await tester.pumpAndSettle();
        final restored = tester.state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(const PageStorageKey('singer-songs')),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        expect(restored.position.pixels, closeTo(before, .1));
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final leave in [false, true]) {
    testPage(
      'pending albums leave songs usable and late replies cannot publish after leave=$leave',
      (tester) async {
        final late = Completer<QqAccountResponse>();
        QqAccountRequest? pending;
        auth.reply = (request) {
          if (rpc(request.jsonBody!)['method'] == 'GetAlbumList') {
            pending = request;
            return late.future;
          }
          return accountReply(request);
        };
        await open(tester);
        await albumsTab(tester, settle: false);
        expect(pending, isNotNull);
        await tester.tap(find.widgetWithText(Tab, '歌曲'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('歌手歌曲 0'), findsOneWidget);
        expect(find.text('歌手的完整简介。'), findsOneWidget);
        if (leave) {
          await tester.pageBack();
        } else {
          await sessions.logout();
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        if (leave) await tester.pumpAndSettle();
        expect(pending!.cancellation!.cancelled, isTrue);
        late.complete(
          accountModuleResponse(pending!, {
            'albumList': [album(99)],
            'total': 1,
          }),
        );
        await tester.pumpAndSettle();
        expect(find.text('歌手专辑 99'), findsNothing);
        if (!leave) {
          expect(find.text('账号已变化，请返回后重新打开。'), findsOneWidget);
          await albumsTab(tester);
          expect(find.text('账号已变化，请返回后重新打开。'), findsOneWidget);
          expect(find.text('重试专辑'), findsNothing);
        }
        expect(albumCalls(), 1);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
