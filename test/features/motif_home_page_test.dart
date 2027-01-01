import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/audio_engine.dart';
import 'package:motif/features/account/qq_account_avatar.dart';
import 'package:motif/features/account/qq_login_page.dart';
import 'package:motif/features/home/featured_card.dart';
import 'package:motif/features/home/motif_home_page.dart';
import 'package:motif/features/home/qq_track_list_page.dart';
import 'package:motif/features/player/catalog_playback_button.dart';
import 'package:motif/features/player/catalog_player_widgets.dart';
import 'package:motif/features/search/catalog_detail_scaffold.dart';
import 'package:motif/features/settings/diagnostics_settings_page.dart';
import 'package:motif/library/application/library_controller.dart';
import 'package:motif/library/data/library_database.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/network/qq_account_transport.dart'
    show QqAccountRequest, QqAccountResponse;
import 'package:motif/online/qq/auth/qq_auth_client.dart';
import 'package:motif/online/qq/auth/qq_credential.dart';
import 'package:motif/online/qq/auth/qq_login_protocol.dart'
    show qqBrowserUserAgent;
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/settings/playback_session_store.dart';

import '../online/online_fakes.dart';
import '../online/playback_fakes.dart';
import '../online/qq_auth_fakes.dart';
import '../support/desktop_lyric_store.dart';
import '../support/library_fixtures.dart';

Future<void> _withTargetPlatform(
  TargetPlatform platform,
  Future<void> Function() body,
) async {
  final previous = debugDefaultTargetPlatformOverride;
  debugDefaultTargetPlatformOverride = platform;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = previous;
  }
}

void main() {
  late FakeLibrarySource source;
  late LibraryController library;
  late FakeQqTransport transport;
  late TestClock clock;
  late QqMusicClient client;
  late FakeAudioEngine engine;

  setUp(() {
    source = FakeLibrarySource();
    library = LibraryController(
      database: LibraryDatabase(NativeDatabase.memory()),
      source: source,
      verifyFile: (_) async {},
    );
    transport = FakeQqTransport()..reply = (_) async => searchResponse();
    clock = TestClock();
    client = testClient(transport, clock);
    engine = FakeAudioEngine();
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    client.close();
    await library.close();
    await engine.dispose();
  });

  Future<void> pumpHome(
    WidgetTester tester, {
    TextScaler scaler = TextScaler.noScaling,
    DiagnosticSave? saveDiagnosticReport,
    QqSessionManager? sessions,
    QqAuthClient? auth,
    PlaybackSessionStore? sessionStore,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: scaler),
          child: child!,
        ),
        home: MotifHomePage(
          library: library,
          qqMusic: client,
          sessions: sessions,
          authClient: auth,
          engineFactory: () => engine,
          preferencesStore: MemoryPlaybackPreferencesStore(),
          sessionStore: sessionStore ?? MemorySessionStore(),
          radioCache: null,
          desktopLyricStore: MemoryDesktopLyricStore(),
          saveDiagnosticReport: saveDiagnosticReport,
        ),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets('restored mini player stays idle on $platform', (tester) async {
      await _withTargetPlatform(platform, () async {
        final store = MemorySessionStore()
          ..value = PlaybackSession(
            tracks: [playbackTrack(1), playbackTrack(2)],
            currentIndex: 1,
          );
        await pumpHome(tester, sessionStore: store);
        expect(find.text('Song 2'), findsOneWidget);
        expect(find.byKey(const Key('mini-toggle-play')), findsOneWidget);
        expect(engine.openCount, 0);
        expect(engine.playCount, 0);
      });
    });
  }

  Future<void> openSearch(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('home-search-entry')));
    await tester.pumpAndSettle();
  }

  Future<void> submitQuery(WidgetTester tester) async {
    await tester.enterText(find.byKey(const Key('qq-search-input')), 'Song');
    await tester.tap(find.byKey(const Key('qq-search-submit')));
    await tester.pump();
  }

  Future<void> checkDownloadMenu(WidgetTester t, String title) async {
    final row = find.widgetWithText(ListTile, title);
    expect(
      find.descendant(of: row, matching: find.byIcon(Icons.download_outlined)),
      findsNothing,
    );
    await t.tap(
      find.descendant(of: row, matching: find.byIcon(Icons.more_vert)),
    );
    await t.pumpAndSettle();
    expect(find.text('下载歌曲'), findsNothing);
    await t.tap(find.text('下载'));
    await t.pumpAndSettle();
    expect(find.text('下载歌曲'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(BottomSheet), matching: find.text(title)),
      findsOneWidget,
    );
    expect(engine.openCount, 0);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('下载歌曲'), findsNothing);
  }

  Future<void> selectSearchSong(WidgetTester tester) async {
    transport.reply = (request) async {
      if (request.formBody != null) {
        return jsonResponse({
          'code': 0,
          'comment': {
            'commenttotal': 12,
            'commentlist': [
              {
                'rootcommentid': '1',
                'commentid': '1',
                'rootcommentnick': '@Listener',
                'rootcommentcontent': 'Comment fixture',
              },
            ],
          },
        });
      }
      return request.jsonBody!.containsKey(qqPublicSearchModule)
          ? searchResponse()
          : moduleResponse({
              'midurlinfo': [
                {
                  'result': 0,
                  'songmid': 'songMid001',
                  'purl': 'M500media001.mp3',
                },
              ],
              'sip': ['https://audio.example/'],
            });
    };
    await openSearch(tester);
    await submitQuery(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('qq-track-songMid001')));
    await tester.pumpAndSettle();
  }

  void checkPlayerCommentRequest({int totalRequests = 3}) {
    // Opening the full player fetches the comment count, without reopening
    // audio or requesting lyrics before the lyric tab is selected.
    expect(transport.requests, hasLength(totalRequests));
    final request = transport.requests.where((r) => r.formBody != null).single;
    expect(request.uri.path, '/base/fcgi-bin/fcg_global_comment_h5.fcg');
    expect(request.formBody?['topid'], '42');
  }

  void setPhoneView(WidgetTester tester, Size size) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.view.viewPadding = const FakeViewPadding(bottom: 24);
    tester.view.padding = const FakeViewPadding(bottom: 24);
    addTearDown(tester.view.reset);
  }

  Future<void> withSearchAccount(
    WidgetTester tester,
    Future<void> Function(
      QqSessionManager,
      QqAuthClient,
      FakeQqAccountTransport,
    )
    use, {
    bool signedIn = false,
  }) async {
    final vault = MemoryQqVault();
    final sessions = signedIn
        ? await signedSession(vault)
        : QqSessionManager(vault: vault);
    final catalog = FakeQqAccountTransport()
      ..reply = (request) async => request.jsonBody!.containsKey('SONG')
          ? accountResponse(jsonDecode(searchResponse(module: 'SONG').body))
          : accountModuleResponse(request, {});
    final account = QqAccountApi(
      sessions: sessions,
      transport: catalog,
      coordinator: clock.coordinator(),
    );
    final authRequests = FakeQqAccountTransport()
      ..reply = (request) async {
        if (request.uri.path == '/ptqrshow') {
          return accountResponse(
            'unused QR',
            cookies: ['qrsig=fixture; Path=/'],
          );
        }
        final method = (request.jsonBody!['phoneLogin'] as Map)['method'];
        return accountModuleResponse(
          request,
          method == 'Login' ? loginData() : {},
        );
      };
    final auth = QqAuthClient(transport: authRequests);
    // The initial test client and the replacement share the fake wire. Keep
    // it open until test teardown; no real credential storage or network.
    client = QqMusicClient(
      transport: transport,
      accountApi: account,
      mediaOpen: client.mediaOpen,
      coordinator: clock.coordinator(),
      now: clock.now,
    );
    try {
      await use(sessions, auth, catalog);
    } finally {
      // Dispose while the widget test can still drain the fake async zone.
      await tester.pumpWidget(const SizedBox.shrink());
      auth.close();
      account.close();
      await sessions.close();
    }
  }

  Future<void> cacheAvatar(
    WidgetTester t,
    String url, {
    bool referer = false,
  }) async {
    final key = await ResizeImage(
      NetworkImage(
        url,
        headers: {
          'User-Agent': qqBrowserUserAgent,
          if (referer) 'Referer': 'https://y.qq.com/',
        },
      ),
      width: 156,
    ).obtainKey(ImageConfiguration.empty);
    final pixels = (await t.runAsync(
      () => createTestImage(width: 16, height: 16, cache: false),
    ))!;
    final cache = PaintingBinding.instance.imageCache;
    cache.putIfAbsent(
      key,
      () => OneFrameImageStreamCompleter(
        SynchronousFuture(ImageInfo(image: pixels)),
      ),
    );
    addTearDown(() => cache.evict(key));
  }

  testWidgets(
    'cancelling account switching keeps My and liked songs signed in',
    (t) async {
      await withSearchAccount(t, (sessions, auth, catalog) async {
        await pumpHome(t, sessions: sessions, auth: auth);
        await t.tap(find.text('我的').last);
        await t.pumpAndSettle();
        final old = sessions.snapshot;
        await t.tap(find.byKey(const Key('my-qq-account')));
        await t.pumpAndSettle();
        expect(sessions.isCurrent(old), isTrue);
        await t.tap(find.text('切换账号'));
        await t.pumpAndSettle();
        expect(find.byType(QqLoginPage), findsOneWidget);
        expect(
          find.byKey(const Key('qq-switch-account-notice')),
          findsOneWidget,
        );
        expect(sessions.isCurrent(old), isTrue);
        expect(sessions.status, QqSessionStatus.signedIn);
        await t.pageBack();
        await t.pumpAndSettle();
        expect(find.text('退出登录'), findsOneWidget);
        expect(find.text('Account 42'), findsOneWidget);
        await t.pageBack();
        await t.pumpAndSettle();
        expect(find.text('Account 42'), findsOneWidget);
        expect(find.text('未登录'), findsNothing);
        await t.tap(find.text('我喜欢'));
        await t.pumpAndSettle();
        expect(find.byType(QqTrackListPage), findsOneWidget);
        expect(find.text('请先登录 QQ 音乐后查看「我喜欢」。'), findsNothing);
        expect(sessions.isCurrent(old), isTrue);
        expect(t.takeException(), isNull);
      }, signedIn: true);
    },
  );

  testWidgets(
    'a login avatar without a nickname still resolves one name across account screens',
    (t) async {
      await withSearchAccount(t, (sessions, auth, catalog) async {
        const url = 'https://images.example/face';
        await cacheAvatar(t, url);
        await sessions.completeLogin(
          await sessions.beginLogin(),
          QqCredential.fromLoginData({
            ...loginData(),
            'nick': null,
            'headPic': url,
          }),
        );
        final snapshot = sessions.snapshot;
        catalog.reply = (r) async => r.jsonBody != null
            ? accountModuleResponse(r, {})
            : accountResponse({
                'code': 0,
                'data': {
                  'creator': {'uin': 42, 'nickname': '  小梦 &amp; 风  '},
                },
              });
        await pumpHome(t, sessions: sessions, auth: auth);
        final requests = catalog.requests.where((r) => r.jsonBody == null);
        expect(requests, isEmpty);
        await t.tap(find.text('我的').last);
        await t.pumpAndSettle();
        expect(find.text('小梦 & 风'), findsOneWidget);
        expect(find.text('QQ 用户'), findsNothing);
        expect(find.text('QQ 音乐账号'), findsNothing);
        expect(find.byKey(ValueKey(Uri.parse(url))), findsOneWidget);
        await t.tap(find.byKey(const Key('my-qq-account')));
        await t.pumpAndSettle();
        expect(find.text('小梦 & 风'), findsOneWidget);
        expect(find.text('42'), findsOneWidget);
        await t.tap(find.text('切换账号'));
        await t.pumpAndSettle();
        expect(find.textContaining('当前账号：小梦 & 风'), findsOneWidget);
        expect(requests, hasLength(1));
        expect(sessions.isCurrent(snapshot), isTrue);
      });
    },
  );

  testWidgets(
    'switching profiles clears the old nickname before falling back',
    (t) async {
      await withSearchAccount(t, (sessions, auth, catalog) async {
        const picture = 'https://images.example/face';
        await cacheAvatar(t, picture);
        Future<void> switchTo(String id) async {
          await sessions.completeLogin(
            await sessions.beginLogin(),
            QqCredential.fromLoginData({
              ...loginData(id: id),
              'nick': 'QQ 用户',
              'headPic': picture,
            }),
          );
        }

        final next = Completer<QqAccountResponse>();
        catalog.reply = (r) async {
          if (r.jsonBody != null) return accountModuleResponse(r, {});
          if (r.uri.queryParameters['userid'] == '84') return next.future;
          return accountResponse({
            'code': 0,
            'data': {'nick': '小梦'},
          });
        };
        await switchTo('42');
        await pumpHome(t, sessions: sessions, auth: auth);
        await t.tap(find.text('我的').last);
        await t.pumpAndSettle();
        expect(find.text('小梦'), findsOneWidget);
        await switchTo('84');
        await t.pumpAndSettle();
        expect(find.text('小梦'), findsNothing);
        expect(find.text('QQ 用户'), findsNothing);
        next.complete(accountResponse({'code': 0, 'data': {}}));
        await t.pumpAndSettle();
        expect(find.text('QQ 用户'), findsOneWidget);
        expect(find.text('小梦'), findsNothing);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets('My and account pages share the QQ avatar and update on logout', (
    t,
  ) async {
    await withSearchAccount(t, (sessions, auth, catalog) async {
      const url = 'https://images.example/avatar';
      await cacheAvatar(t, url);
      catalog.reply = (request) async => request.jsonBody == null
          ? accountResponse('', status: 403)
          : accountModuleResponse(request, {});
      await pumpHome(t, sessions: sessions, auth: auth);
      await t.tap(find.text('我的').last);
      await t.pumpAndSettle();
      final avatar = find.byType(QqAccountAvatar);
      final image = find.descendant(
        of: avatar,
        matching: find.byType(RawImage),
      );
      expect(find.text('我'), findsOneWidget);
      expect(image, findsNothing);

      final attempt = await sessions.beginLogin();
      await sessions.completeLogin(
        attempt,
        QqCredential.fromLoginData({
          ...loginData(),
          'nick': '小梦',
          'headPic': url,
        }),
      );
      await t.pumpAndSettle();
      expect(find.text('小梦'), findsOneWidget);
      expect(t.widget<RawImage>(image).image?.width, 16);
      await t.tap(find.byKey(const Key('my-qq-account')));
      await t.pumpAndSettle();
      expect(find.text('退出登录'), findsOneWidget);
      expect(t.widget<RawImage>(image).image?.width, 16);
      expect(catalog.requests.where((r) => r.jsonBody == null), isEmpty);

      await sessions.renew(
        sessions.snapshot,
        QqCredential.fromLoginData({
          ...loginData(),
          'nick': '小梦',
          'avatar': 'https://images.example/missing',
        }),
      );
      await t.pumpAndSettle();
      expect(find.text('小'), findsOneWidget);
      expect(image, findsNothing);
      expect(catalog.requests.where((r) => r.jsonBody == null), hasLength(1));
      expect(t.takeException(), isNull);
      await t.tap(find.text('退出登录'));
      await t.pumpAndSettle();
      expect(find.text('我'), findsOneWidget);
      expect(find.text('小梦'), findsNothing);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('未登录'), findsOneWidget);
      expect(find.text('我'), findsOneWidget);
    });
  });

  testWidgets(
    'My resolves missing avatars on demand and falls back to qlogo on image failure',
    (t) async {
      await withSearchAccount(t, (sessions, auth, catalog) async {
        await cacheAvatar(t, 'https://y.gtimg.cn/face', referer: true);
        await cacheAvatar(t, 'https://q1.qlogo.cn/g?b=qq&nk=84&s=640');
        catalog.reply = (r) async => r.jsonBody != null
            ? accountModuleResponse(r, {})
            : accountResponse({
                'code': 0,
                'data': {
                  'creator': {
                    'headpic': r.uri.queryParameters['userid'] == '42'
                        ? 'http://y.gtimg.cn/face'
                        : '//images.example/missing',
                  },
                },
              });
        await pumpHome(t, sessions: sessions, auth: auth);
        final profiles = catalog.requests.where((r) => r.jsonBody == null);
        expect(profiles, isEmpty);
        await t.tap(find.text('我的').last);
        await t.pumpAndSettle();
        final image = find.descendant(
          of: find.byType(QqAccountAvatar),
          matching: find.byType(RawImage),
        );
        expect(t.widget<RawImage>(image).image?.width, 16);
        await t.tap(find.byKey(const Key('my-qq-account')));
        await t.pumpAndSettle();
        expect(t.widget<RawImage>(image).image?.width, 16);
        expect(profiles, hasLength(1));

        final attempt = await sessions.beginLogin();
        await sessions.completeLogin(attempt, testCredential(id: '84'));
        await t.pumpAndSettle();
        expect(profiles, hasLength(2));
        expect(find.text('Account 84'), findsOneWidget);
        expect(t.widget<RawImage>(image).image?.width, 16);
        expect(
          find.byKey(
            ValueKey(Uri.parse('https://q1.qlogo.cn/g?b=qq&nk=84&s=640')),
          ),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      }, signedIn: true);
    },
  );

  testWidgets('a web profile without a picture goes straight to qlogo', (
    t,
  ) async {
    await withSearchAccount(t, (sessions, _, catalog) async {
      final user = sessions.account!;
      final logo = user.fallbackAvatar!;
      await cacheAvatar(t, logo.toString());
      catalog.reply = (_) async => accountResponse({'code': 0, 'data': {}});
      await t.pumpWidget(
        MaterialApp(
          home: Center(
            child: QqAccountAvatar(account: user, api: client.accountApi),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(catalog.requests.single.uri.host, 'c6.y.qq.com');
      expect(find.byKey(ValueKey(logo)), findsOneWidget);
    }, signedIn: true);
  });

  testWidgets('renewal keeps the restored queue until logout', (t) async {
    await withSearchAccount(t, (sessions, auth, _) async {
      final store = MemorySessionStore()
        ..value = PlaybackSession(
          tracks: [playbackTrack(1), playbackTrack(2)],
          currentIndex: 1,
          position: const Duration(seconds: 42),
        );
      await pumpHome(t, sessions: sessions, auth: auth, sessionStore: store);
      expect(
        await sessions.renew(sessions.snapshot, testCredential(key: 'renewed')),
        isTrue,
      );
      await t.pumpAndSettle();
      expect(find.text('Song 2'), findsOneWidget);
      expect(store.value!.tracks, hasLength(2));
      expect(store.value!.currentIndex, 1);
      expect(store.value!.position, const Duration(seconds: 42));
      expect(engine.openCount, 0);

      await sessions.logout();
      await t.pumpAndSettle();
      expect(find.text('Song 2'), findsNothing);
      expect(store.value!.tracks, isEmpty);
    }, signedIn: true);
  });

  testWidgets('first login keeps the queue and switching accounts clears it', (
    t,
  ) async {
    await withSearchAccount(t, (sessions, auth, _) async {
      final store = MemorySessionStore()
        ..value = PlaybackSession(tracks: [playbackTrack(1)], currentIndex: 0);
      await pumpHome(t, sessions: sessions, auth: auth, sessionStore: store);
      Future<void> login(String id) async {
        final attempt = await sessions.beginLogin();
        expect(
          await sessions.completeLogin(attempt, testCredential(id: id)),
          isTrue,
        );
        await t.pumpAndSettle();
      }

      await login('42');
      expect(store.value!.tracks, hasLength(1));
      await login('42');
      expect(store.value!.tracks, hasLength(1));
      await login('84');
      expect(store.value!.tracks, isEmpty);
    });
  });

  testWidgets('search menu opens the download sheet for the selected row', (
    t,
  ) async {
    transport.reply = (_) async => searchResponse(
      tracks: [
        songJson(),
        songJson(mid: 'songMid002')..['name'] = '第二首',
      ],
      total: 2,
    );
    await pumpHome(t);
    await openSearch(t);
    await submitQuery(t);
    await t.pumpAndSettle();
    await checkDownloadMenu(t, '第二首');
  });

  testWidgets(
    'catalog filters keep the keyword, ignore an old tab, and open a real playlist without starting playback',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      final lateSinger = Completer<QqHttpResponse>();
      final calls = <int>[];
      transport.reply = (r) async {
        final slot = r.jsonBody!.entries.firstWhere((e) => e.key != 'comm');
        final rpc = slot.value as Map;
        final params = rpc['param'] as Map;
        if (slot.key == 'req_1') {
          expect(params['disstid'], 8123);
          return moduleResponse({
            'songlist': [songJson()..['name'] = '歌单里的歌'],
            'dirinfo': {'desc': '搜索打开的歌单<br/>真实介绍'},
          });
        }
        final type = params['search_type'] as int;
        calls.add(type);
        expect(params['query'], '同名');
        if (type == 1) return lateSinger.future;
        final (field, row) = type == 2
            ? ('album', {'albumMID': 'A2', 'albumName': '结果专辑'})
            : ('songlist', {'dissid': 8123, 'dissname': '结果歌单'});
        return jsonResponse({
          'code': 0,
          slot.key: {
            'code': 0,
            'data': {
              'body': {
                field: {
                  'list': [row],
                },
              },
              'meta': {'sum': 1},
            },
          },
        });
      };
      await pumpHome(t);
      await openSearch(t);
      await t.enterText(find.byKey(const Key('qq-search-input')), '同名');
      await t.tap(find.byKey(const ValueKey('search-kind-singer')));
      await t.pump();
      await t.tap(find.byKey(const ValueKey('search-kind-album')));
      await t.pump();
      lateSinger.complete(
        jsonResponse({
          'code': 0,
          qqPublicSearchModule: {
            'code': 0,
            'data': {
              'body': {
                'singer': {
                  'list': [
                    {'singerMID': 'S1', 'singerName': '迟到歌手'},
                  ],
                },
              },
            },
          },
        }),
      );
      await t.pumpAndSettle();
      expect(find.text('结果专辑'), findsOneWidget);
      expect(find.text('迟到歌手'), findsNothing);
      await t.tap(find.byKey(const ValueKey('search-kind-playlist')));
      await t.pumpAndSettle();
      expect(find.text('结果专辑'), findsNothing);
      await t.tap(find.text('结果歌单'));
      await t.pumpAndSettle();
      expect(find.text('歌单里的歌'), findsOneWidget);
      expect(find.text('搜索打开的歌单\n真实介绍'), findsOneWidget);
      await checkDownloadMenu(t, '歌单里的歌');
      expect(find.byType(CatalogPlaybackButton), findsNWidgets(2));
      await t.tap(find.text('加入队列'));
      await t.pumpAndSettle();
      expect(find.text('已加入 1 首'), findsOneWidget);
      expect(engine.openCount, 0);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('结果歌单'), findsOneWidget);
      expect(calls, [1, 2, 3]);
    },
  );
  testWidgets(
    'artist credits open exact singer and album MIDs, keep playing and return to the same pane',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await pumpHome(t);
      await selectSearchSong(t);
      final calls = <String>[];
      transport.reply = (r) async {
        if (r.jsonBody == null) {
          expect(r.uri.queryParameters['singermid'], 'artist001');
          calls.add('biography');
          return QqHttpResponse(
            statusCode: 200,
            body:
                '<root><code>0</code><info><desc>歌手的真实简介</desc></info></root>',
          );
        }
        final slot = r.jsonBody!.entries.singleWhere((e) => e.key != 'comm');
        final rpc = slot.value as Map;
        final method = rpc['method'] as String;
        calls.add(method);
        if (method == 'get_singer_detail_info') {
          expect((rpc['param'] as Map)['singermid'], 'artist001');
          return moduleResponse({
            'songlist': [songJson()..['name'] = '歌手热门曲目'],
          });
        }
        if (method == 'GetAlbumList') {
          expect((rpc['param'] as Map)['singerMid'], 'artist001');
          return jsonResponse({
            'code': 0,
            'artist': {
              'code': 0,
              'data': {
                'albumList': [
                  {'albumMid': 'album001', 'albumName': '歌手名下的专辑'},
                ],
                'total': 1,
              },
            },
          });
        }
        expect((rpc['param'] as Map)['albumMid'], 'album001');
        if (method == 'GetAlbumDetail') {
          return moduleResponse({
            'basicInfo': {'desc': '专辑的真实简介', 'publishDate': '2026-12-01'},
          });
        }
        expect(slot.key, 'req_0');
        return jsonResponse({
          'code': 0,
          'req_0': {
            'code': 0,
            'data': {
              'songList': [
                {'songInfo': songJson()..['name'] = '专辑曲目'},
              ],
            },
          },
        });
      };
      await t.tap(find.byKey(const Key('mini-open-player')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('player-pane-0')));
      await t.pumpAndSettle();
      expect(calls, isEmpty);
      for (final (credit, song) in [
        ('singer-Artist', '歌手热门曲目'),
        ('album-Album', '专辑曲目'),
      ]) {
        await t.tap(find.byKey(ValueKey('credit-$credit')));
        await t.pumpAndSettle();
        expect(find.text(song), findsOneWidget);
        expect(find.byType(CatalogPlaybackButton), findsNWidgets(2));
        expect(find.text('播放全部'), findsOneWidget);
        expect(
          find.text(credit.startsWith('singer-') ? '歌手的真实简介' : '专辑的真实简介'),
          findsOneWidget,
        );
        if (credit.startsWith('singer-')) {
          await t.tap(find.widgetWithText(Tab, '专辑'));
          await t.pumpAndSettle();
          await t.tap(find.text('歌手名下的专辑'));
          await t.pumpAndSettle();
          expect(find.text('专辑曲目'), findsOneWidget);
          expect(find.byKey(const Key('mini-open-player')), findsOneWidget);
          expect(engine.openCount, 1);
          await t.pageBack();
          await t.pumpAndSettle();
          expect(find.text('歌手名下的专辑'), findsOneWidget);
          expect(t.widget<TabBar>(find.byType(TabBar)).controller!.index, 1);
          expect(calls.where((call) => call == 'GetAlbumList'), hasLength(1));
        }
        await t.pageBack();
        await t.pumpAndSettle();
        expect(find.text('本曲歌手'), findsOneWidget);
      }
      expect(engine.openCount, 1);
      expect(calls, [
        'get_singer_detail_info',
        'biography',
        'GetAlbumList',
        'GetAlbumSongList',
        'GetAlbumDetail',
        'GetAlbumSongList',
        'GetAlbumDetail',
      ]);
    },
  );
  testWidgets(
    'pending or refused album prose leaves loaded songs visible without retrying metadata',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await pumpHome(t);
      await selectSearchSong(t);
      final metadata = Completer<QqHttpResponse>();
      var metadataCalls = 0;
      transport.reply = (r) async {
        final rpc =
            r.jsonBody!.entries.singleWhere((e) => e.key != 'comm').value
                as Map;
        if (rpc['method'] == 'GetAlbumDetail') {
          metadataCalls++;
          return metadata.future;
        }
        return jsonResponse({
          'code': 0,
          'req_0': {
            'code': 0,
            'data': {
              'songList': [
                {'songInfo': songJson()..['name'] = '简介等待中的专辑曲目'},
              ],
            },
          },
        });
      };
      await t.tap(find.byKey(const Key('mini-open-player')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('player-pane-0')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('credit-album-Album')));
      await t.pumpAndSettle();
      expect(find.text('简介等待中的专辑曲目'), findsOneWidget);
      expect(find.byKey(const ValueKey('catalog-introduction')), findsNothing);
      expect(metadataCalls, 1);
      metadata.complete(moduleResponse({}, code: 104403));
      await t.pumpAndSettle();
      expect(find.text('简介等待中的专辑曲目'), findsOneWidget);
      expect(find.byKey(const ValueKey('catalog-introduction')), findsNothing);
      expect(find.text('重试'), findsNothing);
      expect(metadataCalls, 1);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'a name-only credit opens the matching search category without guessing a catalog identity',
    (t) async {
      await pumpHome(t);
      await engine.openQueue([
        const AudioTrack(
          uri: 'file:///test.mp3',
          title: 'Local',
          artist: 'Local Artist',
        ),
      ]);
      await t.pumpAndSettle();
      transport.reply = (r) async {
        final params =
            (r.jsonBody![qqPublicSearchModule] as Map)['param'] as Map;
        expect(params['query'], 'Local Artist');
        expect(params['search_type'], 1);
        return jsonResponse({
          'code': 0,
          qqPublicSearchModule: {
            'code': 0,
            'data': {
              'body': {
                'singer': {'list': []},
              },
            },
          },
        });
      };
      await t.tap(find.byKey(const Key('mini-open-player')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('player-pane-0')));
      await t.pumpAndSettle();
      expect(transport.requests, isEmpty);
      await t.tap(find.byKey(const ValueKey('credit-singer-Local Artist')));
      await t.pumpAndSettle();
      expect(find.text('没有找到相关歌手'), findsOneWidget);
      expect(
        t
            .widget<TextField>(find.byKey(const Key('qq-search-input')))
            .controller!
            .text,
        'Local Artist',
      );
      expect(transport.requests, hasLength(1));
    },
  );

  testWidgets(
    'logout keeps public search results but a playlist opened while signed in discards its private page',
    (t) async {
      await withSearchAccount(t, (sessions, auth, catalog) async {
        transport.reply = (r) async => jsonResponse({
          'code': 0,
          qqPublicSearchModule: {
            'code': 0,
            'data': {
              'body': {
                'songlist': {
                  'list': [
                    {'dissid': 43, 'dissname': '公开搜索结果'},
                  ],
                },
              },
              'meta': {'sum': 1},
            },
          },
        });
        catalog.reply = (r) async => accountModuleResponse(
          r,
          r.jsonBody!.containsKey('playlist')
              ? {
                  'songlist': [songJson()..['name'] = '账号曲目行'],
                }
              : {},
        );
        await pumpHome(t, sessions: sessions, auth: auth);
        await openSearch(t);
        await t.enterText(find.byKey(const Key('qq-search-input')), '关键词');
        await t.tap(find.byKey(const ValueKey('search-kind-playlist')));
        await t.pumpAndSettle();
        await t.tap(find.text('公开搜索结果'));
        await t.pumpAndSettle();
        expect(find.text('账号曲目行'), findsOneWidget);
        await sessions.logout();
        await t.pumpAndSettle();
        expect(find.text('账号曲目行'), findsNothing);
        expect(find.textContaining('账号已变化'), findsOneWidget);
        await t.pageBack();
        await t.pumpAndSettle();
        expect(find.text('公开搜索结果'), findsOneWidget);
        expect(transport.requests, hasLength(1));
      }, signedIn: true);
    },
  );
  testWidgets('Android shows the bottom Home/My navigation', (tester) async {
    await _withTargetPlatform(TargetPlatform.android, () async {
      await pumpHome(tester);

      expect(find.byType(NavigationBar), findsOneWidget);
      expect(find.byType(NavigationRail), findsNothing);
      expect(find.text('每日推荐'), findsOneWidget);
      expect(find.text('个性化歌单'), findsNothing);
      expect(find.text('歌曲推荐'), findsNothing);
      expect(find.text('登录后查看为你推荐的音乐'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byTooltip('搜索'),
        ),
        findsOneWidget,
      );
      expect(find.byTooltip('刷新推荐'), findsNothing);
      expect(find.byTooltip('账号'), findsNothing);
      expect(find.text('搜索歌曲、歌手或专辑'), findsNothing);
      final list = find.byKey(const PageStorageKey('home-scroll'));
      await tester.dragFrom(
        tester.getTopLeft(list) + const Offset(30, 8),
        const Offset(0, 380),
      );
      await tester.pumpAndSettle();
      expect(transport.requests, isEmpty);

      await tester.tap(find.text('我的').last);
      await tester.pumpAndSettle();
      expect(find.text('QQ 音乐账号'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byKey(const Key('my-settings')),
        ),
        findsOneWidget,
      );
      expect(find.widgetWithText(ListTile, '设置'), findsNothing);
      expect(find.byKey(const Key('my-local-library')), findsOneWidget);
    });
  });

  Map<String, Object?> homeRpc(QqAccountRequest r) =>
      (r.jsonBody!['req_0'] ?? r.jsonBody!['songlist']) as Map<String, Object?>;

  Map<String, Object?> homeData(String module, int version) => switch (module) {
    'music.srfDissInfo.DissInfo' => {'songlist': <Object?>[]},
    'music.radioProxy.MbTrackRadioSvr' => {
      'tracks': [
        for (var i = 0; i < 20; i++)
          songJson(mid: 'radio$i')..['albummid'] = 'radioCover$i',
      ],
    },
    'music.recommend.RecommendFeed' => {
      'v_shelf': [
        {
          'id': '315',
          'v_niche': [
            {
              'v_card': [
                for (var i = 0; i < 8; i++)
                  {
                    'style': 302,
                    'id': 42 + i,
                    'title': i == 0 ? '推荐清单 $version' : '其它歌单 $i',
                  },
              ],
            },
          ],
        },
      ],
    },
    _ => throw StateError('Unexpected home module: $module'),
  };

  testWidgets(
    'My likes entry explains login without sending an anonymous request',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        await pumpHome(t, sessions: sessions, auth: auth);
        await t.tap(find.text('我的').last);
        await t.pumpAndSettle();
        expect(find.text('登录 QQ 音乐后查看喜欢的歌曲'), findsOneWidget);
        await t.tap(find.byKey(const Key('my-liked-songs')));
        await t.pumpAndSettle();
        expect(find.text('请先登录 QQ 音乐后查看「我喜欢」。'), findsOneWidget);
        expect(find.widgetWithText(SnackBarAction, '登录'), findsOneWidget);
        expect(catalog.requests, isEmpty);
        expect(engine.openCount, 0);
      });
    },
  );

  testWidgets('My likes entry reports an unavailable account service', (
    t,
  ) async {
    setPhoneView(t, const Size(390, 844));
    await pumpHome(t);
    await t.tap(find.text('我的').last);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('my-liked-songs')));
    await t.pumpAndSettle();
    expect(find.text('QQ 音乐账号服务暂不可用，请稍后重试。'), findsOneWidget);
    expect(transport.requests, isEmpty);
  });

  testWidgets(
    'My opens the signed-in likes collection only when its entry is tapped',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        var likedReads = 0;
        catalog.reply = (r) async {
          if (r.jsonBody == null) return accountResponse('', status: 403);
          if (r.jsonBody!.containsKey('playlist')) {
            likedReads++;
            expect(
              ((r.jsonBody!['playlist'] as Map)['param'] as Map)['dirid'],
              201,
            );
            return accountModuleResponse(r, {
              'songlist': [songJson(mid: 'liked1')..['name'] = '我的收藏曲'],
            });
          }
          return accountModuleResponse(
            r,
            homeData(homeRpc(r)['module'] as String, 1),
          );
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        await t.tap(find.text('我的').last);
        await t.pumpAndSettle();
        expect(likedReads, 0);
        await t.tap(find.byKey(const Key('my-liked-songs')));
        await t.pumpAndSettle();
        expect(likedReads, 1);
        expect(find.text('我喜欢'), findsOneWidget);
        expect(find.text('我的收藏曲'), findsOneWidget);
        expect(find.text('播放全部'), findsOneWidget);
        expect(engine.openCount, 0);
      }, signedIn: true);
    },
  );

  testWidgets(
    'a logged-in name-only public album credit distinguishes search and track-list refusals in the UI and the redacted report',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        var searches = 0, lists = 0;
        catalog.reply = (r) async => r.jsonBody == null
            ? accountResponse('', status: 403)
            : accountModuleResponse(
                r,
                homeData(homeRpc(r)['module'] as String, 1),
              );
        transport.reply = (r) async {
          final slot = r.jsonBody!.entries.singleWhere((e) => e.key != 'comm');
          QqHttpResponse response(Map data, {int code = 0}) => jsonResponse({
            'code': 0,
            slot.key: {'code': code, 'data': data},
          });
          if (slot.key == qqPublicSearchModule) {
            searches++;
            if (searches == 1) return response({}, code: 104403);
            return response({
              'body': {
                'album': {
                  'list': [
                    {'albumMID': 'onlyMID123', 'albumName': '唯一专辑'},
                  ],
                },
              },
              'meta': {'sum': 1},
            });
          }
          expect(slot.key, 'req_0');
          expect(
            ((slot.value as Map)['param'] as Map)['albumMid'],
            'onlyMID123',
          );
          lists++;
          if (lists == 1) return response({}, code: 104403);
          return response({
            'songList': [
              {'songInfo': songJson()..['name'] = '专辑曲目一'},
            ],
            'totalNum': 1,
          });
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        await t.tap(find.text('我的').last);
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('my-settings')));
        await t.pumpAndSettle();
        final debug = find.byKey(const Key('settings-diagnostics'));
        await t.ensureVisible(debug);
        await t.tap(debug);
        await t.pumpAndSettle();
        final recorder = t
            .widget<DiagnosticsSettingsPage>(
              find.byType(DiagnosticsSettingsPage),
            )
            .recorder;
        await t.tap(find.text('记录诊断信息'));
        await t.pumpAndSettle();
        for (var i = 0; i < 2; i++) {
          await t.pageBack();
          await t.pumpAndSettle();
        }
        await engine.openQueue([
          const AudioTrack(
            uri: 'file:///album-test.mp3',
            title: 'Local Song',
            artist: 'Singer',
            album: '专辑入口样本',
          ),
        ]);
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('mini-open-player')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('player-pane-0')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('credit-album-专辑入口样本')));
        await t.pumpAndSettle();
        expect(find.textContaining('专辑搜索失败'), findsOneWidget);
        expect(find.textContaining('104403'), findsOneWidget);
        clock.advance(const Duration(minutes: 1));
        await t.tap(find.text('重试'));
        await t.pumpAndSettle();
        await t.tap(find.text('唯一专辑'));
        await t.pumpAndSettle();
        expect(find.textContaining('专辑曲目加载失败'), findsOneWidget);
        expect(find.textContaining('104403'), findsOneWidget);
        clock.advance(const Duration(minutes: 1));
        await t.tap(find.text('重试'));
        await t.pumpAndSettle();
        expect(find.text('专辑曲目一'), findsOneWidget);
        recorder.setEnabled(false);
        final text = utf8.decode(recorder.export({}).bytes);
        final rows = (jsonDecode(text)['events'] as List).where(
          (e) => e['operation'] == 'catalog',
        );
        expect(rows.map((e) => e['event']), [
          'albumSearchFailure',
          'albumTracksFailure',
        ]);
        expect(
          rows.every((e) => e['status'] == 200 && e['code'] == 104403),
          isTrue,
        );
        for (final private in ['专辑入口样本', '唯一专辑', 'onlyMID123', 'fixture-key']) {
          expect(text, isNot(contains(private)));
        }
        expect([searches, lists], [2, 2]);
        expect(transport.requests, hasLength(4));
        expect(engine.openCount, 1);
        expect(sessions.account, isNotNull);
      }, signedIn: true);
    },
  );
  testWidgets('featured covers use distinct home songs and clear on logout', (
    t,
  ) async {
    setPhoneView(t, const Size(390, 800));
    await withSearchAccount(t, (sessions, auth, catalog) async {
      const feedCover = 'https://qpic.y.qq.com/music_cover/song/300';
      catalog.reply = (r) async {
        final rpc =
            r.jsonBody!.entries.firstWhere((e) => e.key != 'comm').value as Map;
        final module = rpc['module'] as String;
        final data = <String, Object?>{...homeData(module, 1)};
        if (module == 'music.srfDissInfo.DissInfo') {
          data['songlist'] = [
            songJson(),
            songJson(mid: 'duplicate'),
            songJson(mid: 'otherSong')..['albummid'] = 'album002',
          ];
        } else if (module == 'music.recommend.RecommendFeed') {
          data['v_shelf'] = [
            ...data['v_shelf'] as List,
            {
              'id': 'songs',
              'v_niche': [
                {
                  'v_card': [
                    {
                      'type': 200,
                      'id': 101,
                      'title': '首页歌曲',
                      'cover': feedCover,
                    },
                  ],
                },
              ],
            },
          ];
        }
        return accountModuleResponse(r, data);
      };
      await pumpHome(t, sessions: sessions, auth: auth);
      Uri? cover(int i) => t
          .widget<FeaturedCard>(find.byKey(ValueKey('home-featured-$i')))
          .cover;
      expect(cover(0)?.path, endsWith('album001.jpg'));
      await t.tap(find.byKey(const ValueKey('home-featured-dot-1')));
      await t.pumpAndSettle();
      expect(cover(1)?.path, endsWith('radioCover0.jpg'));
      await t.tap(find.byKey(const ValueKey('home-featured-dot-2')));
      await t.pumpAndSettle();
      expect(cover(2)?.path, endsWith('album002.jpg'));
      expect(catalog.requests, hasLength(3));
      await sessions.logout();
      await t.pumpAndSettle();
      expect(cover(2), isNull);
    }, signedIn: true);
  });

  testWidgets(
    'signed-in pull refresh updates cached homepage sections; guest shelves stay hidden after logout',
    (t) async {
      setPhoneView(t, const Size(390, 800));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        final counts = <String, int>{};
        catalog.reply = (r) async {
          final rpc =
              r.jsonBody!.entries.firstWhere((e) => e.key != 'comm').value
                  as Map;
          final module = rpc['module'] as String;
          final n = counts.update(module, (v) => v + 1, ifAbsent: () => 1);
          return accountModuleResponse(r, homeData(module, n));
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        expect(
          counts.keys,
          unorderedEquals([
            'music.srfDissInfo.DissInfo',
            'music.radioProxy.MbTrackRadioSvr',
            'music.recommend.RecommendFeed',
          ]),
        );
        expect(counts.values, everyElement(1));
        expect(find.byTooltip('刷新推荐'), findsNothing);
        expect(find.text('歌曲推荐'), findsOneWidget);
        final scroll = find.byKey(const PageStorageKey('home-scroll'));
        await t.dragFrom(
          t.getTopLeft(scroll) + const Offset(30, 10),
          const Offset(0, 420),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        await t.pumpAndSettle();
        expect(counts['music.radioProxy.MbTrackRadioSvr'], 1);
        expect(counts['music.srfDissInfo.DissInfo'], 2);
        expect(counts['music.recommend.RecommendFeed'], 2);
        final afterRefresh = Map.of(counts);
        await t.dragFrom(const Offset(90, 475), const Offset(0, -520));
        await t.pumpAndSettle();
        expect(find.text('推荐清单 2'), findsOneWidget);
        expect(find.text('更多推荐'), findsNothing);
        await sessions.logout();
        await t.pumpAndSettle();
        expect(find.text('歌曲推荐'), findsNothing);
        expect(find.text('个性化歌单'), findsNothing);
        expect(find.text('推荐清单 2'), findsNothing);
        expect(counts, afterRefresh);
      }, signedIn: true);
    },
  );
  testWidgets(
    'a playlist from the second mixed feed page opens its real QQ playlist',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        // Seed only the normalized CDN image. A dropped or unnormalized URI
        // must paint the placeholder rather than the fixture's decoded pixels.
        const cover = 'https://qpic.y.qq.com/music_cover/card/300?n=1';
        final coverKey = await const ResizeImage(
          NetworkImage(cover),
          width: 256,
        ).obtainKey(ImageConfiguration.empty);
        final pixels = (await t.runAsync(
          () => createTestImage(width: 12, height: 12, cache: false),
        ))!;
        final cache = PaintingBinding.instance.imageCache;
        cache.putIfAbsent(
          coverKey,
          () => OneFrameImageStreamCompleter(
            SynchronousFuture(ImageInfo(image: pixels)),
          ),
        );
        addTearDown(() => cache.evict(coverKey));
        final calls = <String>[];
        int? openedId;
        catalog.reply = (r) async {
          final slot = r.jsonBody!.entries.firstWhere((e) => e.key != 'comm');
          final method = (slot.value as Map)['method'] as String;
          calls.add(method);
          final params = (slot.value as Map)['param'] as Map;
          if (slot.key == 'playlist') {
            openedId = params['disstid'] as int;
            return accountModuleResponse(r, {
              'songlist': [songJson()..['name'] = '清单里的歌'],
              'dirinfo': {'desc': '首页真实歌单简介<br/>第二段'},
            });
          }
          if (method != 'get_recommend_feed') {
            return accountModuleResponse(r, {'songlist': []});
          }
          return accountModuleResponse(r, switch (params['page']) {
            1 => {
              'v_shelf': [
                {
                  'id': 'songs',
                  'v_niche': [
                    {
                      'v_card': [
                        {'type': 200, 'id': 100, 'title': '先到的歌曲'},
                      ],
                    },
                  ],
                },
              ],
            },
            2 => {
              'Shelfs': [
                {
                  'id': 'folders',
                  'v_niche': [
                    {
                      'v_card': [
                        {
                          'style': 54,
                          'type': 500,
                          'jumptype': 10014,
                          'id': '776',
                          'title': '专属的歌单',
                          'cover':
                              'http://qpic.y.qq.com/music_cover/card/300?n=1',
                          'miscellany': {'rcmd_reason': '因为你常听'},
                        },
                      ],
                    },
                  ],
                },
              ],
            },
            _ => {'v_shelf': []},
          });
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        expect(calls.where((c) => c == 'get_recommend_feed'), hasLength(3));
        expect(calls, isNot(contains('GetRecommendFeed')));
        await t.drag(
          find.byKey(const PageStorageKey('home-scroll')),
          const Offset(0, -680),
        );
        await t.pumpAndSettle();
        expect(find.text('因为你常听'), findsOneWidget);
        final card = find.ancestor(
          of: find.text('专属的歌单'),
          matching: find.byType(Card),
        );
        final painted = t.widget<RawImage>(
          find.descendant(of: card, matching: find.byType(RawImage)),
        );
        expect(painted.image?.width, 12);
        await t.tap(find.text('专属的歌单'));
        await t.pumpAndSettle();
        expect(openedId, 776);
        expect(find.text('清单里的歌'), findsOneWidget);
        expect(find.text('首页真实歌单简介\n第二段'), findsOneWidget);
        await checkDownloadMenu(t, '清单里的歌');
        expect(find.byType(CatalogPlaybackButton), findsNWidgets(2));
        await t.tap(find.text('加入队列'));
        await t.pumpAndSettle();
        expect(find.text('已加入 1 首'), findsOneWidget);
        expect(engine.openCount, 0);
      }, signedIn: true);
    },
  );

  testWidgets(
    'a shared feed failure gives one retry, not two empty sections; an empty success is not an error',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        var pages = 0;
        catalog.reply = (r) async {
          final rpc = homeRpc(r);
          if (r.jsonBody!.containsKey('songlist')) {
            return accountModuleResponse(r, {'tracks': []});
          }
          if (rpc['method'] == 'get_recommend_feed') {
            pages++;
            return accountModuleResponse(
              r,
              pages == 1 ? {'retcode': -300} : {'v_shelf': []},
            );
          }
          return accountModuleResponse(r, {'songlist': []});
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        await t.drag(
          find.byKey(const PageStorageKey('home-scroll')),
          const Offset(0, -460),
        );
        await t.pumpAndSettle();
        expect(find.text('重试'), findsOneWidget);
        expect(find.text('暂无推荐歌单'), findsNothing);
        expect(find.text('暂无歌曲推荐'), findsNothing);
        await t.tap(find.text('重试'));
        await t.pumpAndSettle();
        expect(find.text('重试'), findsNothing);
        expect(find.text('暂无推荐歌单'), findsOneWidget);
        expect(pages, 2);
      }, signedIn: true);
    },
  );

  testWidgets(
    'vertical round trips preserve the selected featured card and indicator',
    (t) async {
      setPhoneView(t, const Size(390, 800));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        catalog.reply = (r) async {
          final module = homeRpc(r)['module'] as String;
          final data = homeData(module, 1);
          if (data['v_shelf'] case final List shelves) {
            for (var i = 0; i < 8; i++) {
              shelves.add({
                'id': 'songs$i',
                'title': 'Shelf $i',
                'v_niche': [
                  {
                    'v_card': [
                      {'id': i + 1, 'type': 200, 'title': 'Song $i'},
                    ],
                  },
                ],
              });
            }
          }
          return accountModuleResponse(r, data);
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        final carousel = find.byKey(const Key('home-featured-carousel'));
        final page = t
            .state<ScrollableState>(
              find.descendant(
                of: find.byKey(const PageStorageKey('home-scroll')),
                matching: find.byWidgetPredicate(
                  (w) =>
                      w is Scrollable && w.axisDirection == AxisDirection.down,
                ),
              ),
            )
            .position;
        final calls = catalog.requests.length;
        final featuredController = t.widget<PageView>(carousel).controller;
        for (final index in [0, 1, 2]) {
          if (index != 0) {
            await t.drag(carousel, const Offset(-300, 0));
            await t.pumpAndSettle();
          }
          expect(
            t.widget<PageView>(carousel).controller!.page,
            closeTo(index, .01),
          );
          for (var i = 0; i < 12 && page.extentAfter > 0; i++) {
            await t.dragFrom(const Offset(160, 420), const Offset(0, -480));
            await t.pumpAndSettle();
          }
          expect(page.extentAfter, closeTo(0, 1));
          expect(carousel.hitTestable(), findsNothing);
          final strip = find.descendant(
            of: find
                .ancestor(of: find.text('个性化歌单'), matching: find.byType(Column))
                .first,
            matching: find.byType(ListView),
          );
          await t.drag(strip, const Offset(-240, 0));
          await t.pumpAndSettle();
          for (var i = 0; i < 12 && page.extentBefore > 0; i++) {
            await t.dragFrom(const Offset(160, 330), const Offset(0, 480));
            await t.pumpAndSettle();
          }
          expect(page.pixels, closeTo(0, 1));
          expect(
            t.widget<PageView>(carousel).controller,
            same(featuredController),
          );
          expect(
            t.widget<PageView>(carousel).controller!.page,
            closeTo(index, .01),
          );
          final dot = find.byKey(ValueKey('home-featured-dot-$index'));
          expect(t.widget<Semantics>(dot).properties.selected, isTrue);
        }
        expect(catalog.requests.length, calls);
      }, signedIn: true);
    },
  );

  testWidgets('daily picks use the playlist header and first available cover', (
    t,
  ) async {
    setPhoneView(t, const Size(390, 844));
    await withSearchAccount(t, (sessions, auth, catalog) async {
      catalog.reply = (r) async {
        final rpc = homeRpc(r);
        if (rpc['method'] == 'CgiGetDiss') {
          return accountModuleResponse(r, {
            'songlist': [
              songJson(mid: 'noCover')..remove('album'),
              songJson(mid: 'daily2')..['name'] = '今日推荐曲',
            ],
          });
        }
        return accountModuleResponse(r, homeData(rpc['module'] as String, 1));
      };
      await pumpHome(t, sessions: sessions, auth: auth);
      await t.tap(find.byKey(const ValueKey('home-featured-0')));
      await t.pumpAndSettle();
      final detail = t.widget<CatalogDetailScaffold>(
        find.byType(CatalogDetailScaffold),
      );
      expect(detail.title, '每日推荐');
      expect(detail.cover?.path, endsWith('album001.jpg'));
      expect(find.text('已加载 2 首'), findsOneWidget);
      expect(find.byType(CatalogPlaybackButton), findsNWidgets(2));
      await checkDownloadMenu(t, '今日推荐曲');
      await t.tap(find.text('加入队列'));
      await t.pumpAndSettle();
      expect(find.text('已加入 2 首'), findsOneWidget);
    }, signedIn: true);
  });

  Future<void> openRadar(WidgetTester t) async {
    await t.tap(find.byKey(const ValueKey('home-featured-dot-2')));
    await t.pumpAndSettle();
    expect(find.text('红心雷达'), findsOneWidget);
    expect(find.text('50 首'), findsNothing);
    await t.tap(find.byKey(const ValueKey('home-featured-2')));
    await t.pumpAndSettle();
  }

  testWidgets(
    'new account opens radar directly; successful empty response needs no playlist picker or retry',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        final calls = <String>[];
        catalog.reply = (r) async {
          final rpc =
              r.jsonBody!.entries.firstWhere((e) => e.key != 'comm').value
                  as Map;
          calls.add(rpc['method'] as String);
          if (rpc['method'] == 'GetPlayRecentlyInfo') {
            return accountModuleResponse(r, {
              'code': -300,
              'data': {'geDanList': []},
            });
          }
          return accountModuleResponse(r, homeData(rpc['module'] as String, 1));
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        expect(calls, isNot(contains('GetPlayRecentlyInfo')));
        expect(calls, isNot(contains('GetRadarSong')));
        calls.clear();
        await openRadar(t);
        expect(calls, ['GetPlayRecentlyInfo']);
        expect(find.text('红心雷达'), findsOneWidget);
        expect(find.text('暂无推荐'), findsOneWidget);
        for (final label in ['重试', '暂无曲目', '播放全部', '加入队列']) {
          expect(find.text(label), findsNothing);
        }
        expect(engine.openCount, 0);
      }, signedIn: true);
    },
  );

  testWidgets(
    'radar errors are retryable; successful retry shows only the radar songs',
    (t) async {
      setPhoneView(t, const Size(390, 844));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        final calls = <String>[];
        catalog.reply = (r) async {
          final rpc =
              r.jsonBody!.entries.firstWhere((e) => e.key != 'comm').value
                  as Map;
          calls.add(rpc['method'] as String);
          if (rpc['method'] == 'GetPlayRecentlyInfo') {
            if (calls.length == 1) {
              return accountModuleResponse(r, {}, code: -300);
            }
            return accountModuleResponse(r, {
              'geDanList': [
                {'id': 737, 'name': '红心雷达'},
              ],
            });
          }
          if ((rpc['param'] as Map)['disstid'] == 737) {
            return accountModuleResponse(r, {
              'songlist': [songJson(mid: 'radar1')..['name'] = '雷达推荐曲'],
            });
          }
          return accountModuleResponse(r, homeData(rpc['module'] as String, 1));
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        calls.clear();
        await openRadar(t);
        expect(find.textContaining('-300'), findsOneWidget);
        expect(find.text('暂无推荐'), findsNothing);
        await t.tap(find.text('重试'));
        await t.pumpAndSettle();
        expect(calls, [
          'GetPlayRecentlyInfo',
          'GetPlayRecentlyInfo',
          'CgiGetDiss',
        ]);
        expect(find.text('雷达推荐曲'), findsOneWidget);
        final detail = t.widget<CatalogDetailScaffold>(
          find.byType(CatalogDetailScaffold),
        );
        expect(detail.title, '红心雷达');
        expect(detail.cover?.path, endsWith('album001.jpg'));
        expect(find.text('已加载 1 首'), findsOneWidget);
        expect(find.byType(CatalogPlaybackButton), findsNWidgets(2));
        await t.tap(find.text('加入队列'));
        await t.pumpAndSettle();
        expect(find.text('已加入 1 首'), findsOneWidget);
        expect(engine.openCount, 0);
      }, signedIn: true);
    },
  );

  QqAccountResponse playbackTicket(QqAccountRequest r) {
    final params = (r.jsonBody!['req_1'] as Map)['param'] as Map;
    return accountModuleResponse(r, {
      'midurlinfo': [
        {
          'result': 0,
          'songmid': (params['songmid'] as List).first,
          'purl': (params['filename'] as List).first,
        },
      ],
      'sip': ['https://audio.example/'],
    });
  }

  testWidgets(
    'guess card plays its own first track and batch directly and keeps drawing',
    (t) async {
      setPhoneView(t, const Size(390, 800));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        var reads = 0;
        catalog.reply = (r) async {
          if (r.jsonBody!.containsKey('songlist')) {
            final first = reads++ * 5;
            return accountModuleResponse(r, {
              'tracks': [
                for (var i = first; i < first + 5; i++)
                  {'track': songJson(mid: 'radio$i')..['name'] = '电台曲目 $i'},
              ],
            });
          }
          if (r.jsonBody!.containsKey('req_1')) return playbackTicket(r);
          final rpc =
              r.jsonBody!.entries.firstWhere((e) => e.key != 'comm').value
                  as Map;
          return accountModuleResponse(r, homeData(rpc['module'] as String, 1));
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        expect(reads, 4);
        await t.drag(
          find.byKey(const Key('home-featured-carousel')),
          const Offset(-300, 0),
        );
        await t.pumpAndSettle();
        final card = find.byKey(const ValueKey('home-featured-1'));
        final preview = t.widget<FeaturedCard>(card);
        expect(preview.action, '直接播放');
        expect(preview.subtitle, '电台曲目 0 · Artist');
        await t.tap(card);
        await t.pumpAndSettle();
        expect(find.byType(QqTrackListPage), findsNothing);
        expect(reads, 4);
        expect(engine.opened.single.title, '电台曲目 0');
        final playback = t
            .widget<CatalogMiniPlayer>(find.byType(CatalogMiniPlayer))
            .playback;
        expect(playback.currentTrack?.artwork, preview.cover);
        expect(playback.queue.tracks.map((track) => track.mid), [
          for (var i = 0; i < 20; i++) 'radio$i',
        ]);
        expect(playback.continuation.isActive, isTrue);
        await playback.select(15);
        await t.pumpAndSettle();
        expect(reads, 8);
        expect(playback.queue.tracks.last.mid, 'radio39');
        expect(t.widget<FeaturedCard>(card).subtitle, preview.subtitle);
        await t.tap(card);
        await t.pumpAndSettle();
        expect(reads, 8);
        expect(playback.currentTrack?.mid, 'radio0');
        expect(playback.queue.tracks, hasLength(20));
      }, signedIn: true);
    },
  );

  for (final fromQueue in [true, false]) {
    testWidgets(
      'a late radio batch cannot replace a newer ${fromQueue ? 'queue' : 'home song'} selection',
      (t) async {
        setPhoneView(t, const Size(390, 844));
        await withSearchAccount(t, (sessions, auth, catalog) async {
          final radio = Completer<void>();
          final detail = Completer<void>();
          catalog.reply = (r) async {
            if (r.jsonBody!.containsKey('songlist')) await radio.future;
            if (r.jsonBody!['req_1'] case final Map rpc) {
              if (rpc['method'] != 'get_song_detail_yqq') {
                return playbackTicket(r);
              }
              await detail.future;
              return accountModuleResponse(r, {
                'track_info': songJson(mid: 'chosen'),
              });
            }
            final data = homeData(homeRpc(r)['module'] as String, 1);
            if (data['v_shelf'] case final List shelves) {
              shelves.add({
                'id': 'songs',
                'v_niche': [
                  {
                    'v_card': [
                      {'type': 200, 'id': 42, 'title': '点选歌曲'},
                    ],
                  },
                ],
              });
            }
            return accountModuleResponse(r, data);
          };
          final store = MemorySessionStore()
            ..value = PlaybackSession(
              tracks: [playbackTrack(1), playbackTrack(2)],
              currentIndex: 0,
            );
          await pumpHome(
            t,
            sessions: sessions,
            auth: auth,
            sessionStore: store,
          );
          final playback = t
              .widget<CatalogMiniPlayer>(find.byType(CatalogMiniPlayer))
              .playback;
          await t.tap(find.byKey(const ValueKey('home-featured-dot-1')));
          await t.pumpAndSettle();
          await t.tap(find.byKey(const ValueKey('home-featured-1')));
          await t.pump();
          if (fromQueue) {
            await t.tap(find.byTooltip('播放队列'));
            await t.pumpAndSettle();
            await t.tap(find.text('Song 2'));
            await t.pumpAndSettle();
            await t.tap(find.byTooltip('关闭队列'));
            await t.pumpAndSettle();
            expect(playback.currentTrack?.mid, 'songMid2');
          } else {
            await t.tap(find.text('点选歌曲'));
            await t.pump();
          }
          radio.complete();
          await t.pump();
          if (!fromQueue) {
            // The new tap owns playback even before song detail resolves.
            expect(playback.isLoading, isFalse);
            detail.complete();
          }
          await t.pumpAndSettle();
          expect(engine.openCount, 1);
          expect(find.text('Song · Artist'), findsOneWidget);
          expect(playback.currentTrack?.mid, fromQueue ? 'songMid2' : 'chosen');
          expect(
            playback.queue.tracks.map((track) => track.mid),
            fromQueue ? ['songMid1', 'songMid2'] : ['chosen'],
          );
          expect(playback.continuation.isActive, isFalse);
        }, signedIn: true);
      },
    );
  }

  testWidgets(
    'Windows mouse drag refreshes the homepage without a toolbar refresh button',
    (t) async {
      await _withTargetPlatform(TargetPlatform.windows, () async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(1100, 720);
        addTearDown(t.view.reset);
        await withSearchAccount(t, (sessions, auth, catalog) async {
          int pulls = 0;
          catalog.reply = (r) async {
            final rpc =
                r.jsonBody!.entries.firstWhere((e) => e.key != 'comm').value
                    as Map;
            final module = rpc['module'] as String;
            if (module == 'music.recommend.RecommendFeed') pulls++;
            return accountModuleResponse(r, homeData(module, pulls));
          };
          await pumpHome(t, sessions: sessions, auth: auth);
          expect(pulls, 1);
          expect(find.byType(NavigationRail), findsOneWidget);
          final start =
              t.getTopLeft(find.byKey(const PageStorageKey('home-scroll'))) +
              const Offset(36, 12);
          final drag = await t.startGesture(
            start,
            kind: PointerDeviceKind.mouse,
          );
          for (var i = 0; i < 6; i++) {
            await drag.moveBy(const Offset(0, 65));
            await t.pump(const Duration(milliseconds: 16));
          }
          await drag.up();
          await t.pumpAndSettle();
          expect(pulls, 2);
        }, signedIn: true);
      });
    },
  );
  testWidgets(
    'tapping during a radio fill joins it and logout cancels the pending play',
    (t) async {
      setPhoneView(t, const Size(390, 800));
      await withSearchAccount(t, (sessions, auth, catalog) async {
        final gate = Completer<QqAccountResponse>();
        var draws = 0;
        catalog.reply = (r) async {
          if (r.jsonBody!.containsKey('songlist')) {
            if (++draws == 2) return gate.future;
            return accountModuleResponse(r, {
              'tracks': [songJson(mid: 'first')],
            });
          }
          final rpc =
              r.jsonBody!.entries.firstWhere((e) => e.key != 'comm').value
                  as Map;
          return accountModuleResponse(r, homeData(rpc['module'] as String, 1));
        };
        await pumpHome(t, sessions: sessions, auth: auth);
        await t.drag(
          find.byKey(const Key('home-featured-carousel')),
          const Offset(-300, 0),
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('home-featured-1')));
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(draws, 2);
        final stalled = catalog.requests.last;
        await sessions.logout();
        await t.pumpAndSettle();
        expect(stalled.cancellation!.cancelled, isTrue);
        gate.complete(
          accountModuleResponse(stalled, {
            'tracks': [songJson(mid: 'late')],
          }),
        );
        await t.pumpAndSettle();
        expect(draws, 2);
        expect(engine.openCount, 0);
      }, signedIn: true);
    },
  );

  testWidgets(
    'compact Home/My bar keeps both labels, tap targets and the system inset',
    (tester) async {
      await _withTargetPlatform(TargetPlatform.android, () async {
        setPhoneView(tester, const Size(390, 844));
        await pumpHome(tester);
        final nav = find.byType(NavigationBar);
        final destinations = find.descendant(
          of: nav,
          matching: find.byType(NavigationDestination),
        );
        expect(destinations, findsNWidgets(2));
        for (var i = 0; i < 2; i++) {
          final target = destinations.at(i);
          await tester.tap(target);
          await tester.pumpAndSettle();
          expect(tester.getSize(target).height, 56);
          expect(tester.getRect(target).bottom, 820);
          expect(
            tester.getSize(nav).height,
            80,
          ); // 56 for the tabs + 24 for the system.
          final dock = find.byKey(const Key('catalog-mini-player'));
          expect(dock, findsOneWidget);
          expect(
            find.descendant(of: dock, matching: find.text('暂无播放')),
            findsOneWidget,
          );
          final play = find.byKey(const Key('mini-toggle-play'));
          expect(tester.widget<IconButton>(play).onPressed, isNull);
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: dock,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            0,
          );
          await tester.tap(play);
          await tester.tap(find.byKey(const Key('mini-open-player')));
          await tester.pumpAndSettle();
          expect(find.text('选择一首喜欢的歌曲'), findsOneWidget);
          await tester.pageBack();
          await tester.pumpAndSettle();
          expect(engine.playCount, 0);
          expect(engine.openCount, 0);
        }
        expect(transport.requests, isEmpty);
      });
    },
  );

  testWidgets(
    'recovered TLS notice is removed without hiding unrelated feedback',
    (tester) async {
      const failure = LxRequestException(LxRequestFailure.tls);
      engine.openError = failure;
      await pumpHome(tester);
      await selectSearchSong(tester);
      expect(find.text(failure.toString()), findsOneWidget);
      final messenger = ScaffoldMessenger.of(
        tester.element(find.byKey(const Key('qq-search-input'))),
      );
      messenger.showSnackBar(
        const SnackBar(content: Text('独立提示'), duration: Duration(seconds: 30)),
      );
      engine.openError = null;
      // Recovery via the song row, not the notice's action.
      await tester.tap(find.byKey(const Key('qq-track-songMid001')));
      await tester.pumpAndSettle();
      expect(engine.opened.single.title, 'Song');
      expect(find.text(failure.toString()), findsNothing);
      expect(find.text('独立提示'), findsOneWidget);
    },
  );

  testWidgets('identical failures have one expiring notice per attempt', (
    tester,
  ) async {
    const failure = LxRequestException(LxRequestFailure.tls);
    engine.openError = failure;
    await pumpHome(tester);
    await selectSearchSong(tester);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text(failure.toString()), findsOneWidget);
    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
    expect(find.text(failure.toString()), findsNothing);
    await tester.tap(find.byKey(const Key('qq-track-songMid001')));
    await tester.pumpAndSettle();
    expect(find.text(failure.toString()), findsOneWidget);
    engine.openError = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(engine.opened.single.title, 'Song');
    expect(find.text(failure.toString()), findsNothing);
  });

  testWidgets(
    'queue-only floating player starts the first queued song, not an empty engine',
    (tester) async {
      await _withTargetPlatform(TargetPlatform.android, () async {
        setPhoneView(tester, const Size(390, 844));
        await pumpHome(tester);
        await openSearch(tester);
        await submitQuery(tester);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('歌曲操作').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('加入队列'));
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        final dock = find.byKey(const Key('catalog-mini-player'));
        expect(
          find.descendant(of: dock, matching: find.text('播放队列')),
          findsOneWidget,
        );
        expect(engine.openCount, 0);
        transport.reply = (_) async => moduleResponse({
          'midurlinfo': [
            {'result': 0, 'songmid': 'songMid001', 'purl': 'M500media001.mp3'},
          ],
          'sip': ['https://audio.example/'],
        });
        await tester.tap(find.byKey(const Key('mini-toggle-play')));
        await tester.pumpAndSettle();
        expect(engine.opened.single.title, 'Song');
        expect(engine.playCount, 0);
        expect(transport.requests, hasLength(2));
      });
    },
  );

  testWidgets(
    'floating player stays above Home/My and operates the same queue',
    (tester) async {
      await _withTargetPlatform(TargetPlatform.android, () async {
        setPhoneView(tester, const Size(390, 844));
        await pumpHome(tester);
        await selectSearchSong(tester);
        await tester.pageBack();
        await tester.pumpAndSettle();
        final nav = find.byType(NavigationBar);
        final mini = find.byKey(const Key('catalog-mini-player'));
        final toggle = find.byKey(const Key('mini-toggle-play'));
        final queue = find.descendant(
          of: mini,
          matching: find.widgetWithIcon(IconButton, Icons.queue_music_rounded),
        );
        Rect checkDock() {
          expect(mini, findsOneWidget);
          final rect = tester.getRect(mini);
          expect(rect.left, 12);
          expect(rect.right, 378);
          expect(tester.getRect(nav).top - rect.bottom, 8);
          expect(tester.widget<Material>(mini).elevation, greaterThan(0));
          expect(
            find.descendant(of: mini, matching: find.text('Song')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: mini, matching: find.text('Artist')),
            findsOneWidget,
          );
          expect(tester.getSize(toggle).height, greaterThanOrEqualTo(48));
          expect(tester.getSize(queue).width, greaterThanOrEqualTo(48));
          return rect;
        }

        final home = checkDock();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(engine.pauseCount, 1);
        await tester.tap(find.descendant(of: nav, matching: find.text('我的')));
        await tester.pumpAndSettle();
        expect(checkDock(), home);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(engine.playCount, 1);
        await tester.tap(queue);
        await tester.pumpAndSettle();
        expect(find.text('播放队列 · 1'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mini-open-player')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('catalog-seek')), findsOneWidget);
        expect(mini, findsNothing);
        expect(engine.openCount, 1);
        checkPlayerCommentRequest();
      });
    },
  );

  testWidgets(
    'mobile route dock matches Home while idle, including Settings and its subpages',
    (t) async {
      await _withTargetPlatform(TargetPlatform.android, () async {
        setPhoneView(t, const Size(390, 844));
        await pumpHome(t);
        final bar = find.byKey(const Key('catalog-mini-player'));
        final home = t.getRect(bar);
        final surface = t.widget<Material>(bar);
        void checkDock() {
          expect(bar, findsOneWidget);
          expect(find.byType(NavigationBar), findsNothing);
          final rect = t.getRect(bar);
          expect(rect.size, home.size);
          expect(rect.left, home.left);
          expect(rect.bottom, 844 - 24 - 8);
          expect(t.widget<Material>(bar).shape, surface.shape);
          expect(t.widget<Material>(bar).elevation, surface.elevation);
          expect(find.text('暂无播放'), findsOneWidget);
          expect(
            t
                .widget<IconButton>(find.byKey(const Key('mini-toggle-play')))
                .onPressed,
            isNull,
          );
        }

        await t.tap(
          find.descendant(
            of: find.byType(NavigationBar),
            matching: find.text('我的'),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('my-settings')));
        await t.pumpAndSettle();
        checkDock();
        for (final entry in [
          find.text('播放设置'),
          find.text('桌面歌词'),
          find.byKey(const Key('settings-source-management')),
          find.byKey(const Key('settings-diagnostics')),
        ]) {
          await t.ensureVisible(entry);
          await t.tap(entry);
          await t.pumpAndSettle();
          checkDock();
          await t.pageBack();
          await t.pumpAndSettle();
        }
        await t.pageBack();
        await t.pumpAndSettle();
        for (final key in ['my-local-library', 'my-downloads']) {
          final entry = find.byKey(Key(key));
          await t.ensureVisible(entry);
          await t.tap(entry);
          await t.pumpAndSettle();
          checkDock();
          await t.pageBack();
          await t.pumpAndSettle();
        }
        expect(t.getRect(bar), home);
        expect(engine.openCount, 0);
        expect(transport.requests, isEmpty);
      });
    },
  );

  testWidgets(
    'mobile route dock keeps its width cap inside landscape safe insets',
    (t) async {
      await _withTargetPlatform(TargetPlatform.android, () async {
        setPhoneView(t, const Size(900, 520));
        const padding = FakeViewPadding(left: 44, right: 12, bottom: 18);
        t.view.viewPadding = padding;
        t.view.padding = padding;
        await pumpHome(t);
        final bar = find.byKey(const Key('catalog-mini-player'));
        final home = t.getRect(bar);
        await openSearch(t);
        final search = t.getRect(bar);
        expect(home.width, 600);
        expect(search.size, home.size);
        expect(search.center.dx, (44 + 900 - 12) / 2);
        expect(search.bottom, 520 - 18 - 8);
        expect(engine.openCount, 0);
      });
    },
  );

  testWidgets(
    'mobile route dock and the active search list both clear the keyboard without reopening playback',
    (t) async {
      await _withTargetPlatform(TargetPlatform.android, () async {
        setPhoneView(t, const Size(390, 844));
        await pumpHome(t);
        await selectSearchSong(t);
        final bar = find.byKey(const Key('catalog-mini-player'));
        final toggle = find.byKey(const Key('mini-toggle-play'));
        void checkSearch(double usableBottom) {
          final rect = t.getRect(bar);
          expect(t.widget<Material>(bar).elevation, greaterThan(0));
          expect(rect.left, 12);
          expect(rect.right, 378);
          expect(rect.bottom, usableBottom - 8);
          // The page fills the space above the dock, not a second IME/system inset.
          expect(
            t.getRect(find.byKey(const Key('qq-search-results'))).bottom,
            rect.top - 4,
          );
          expect(
            find.descendant(of: bar, matching: find.text('Song')),
            findsOneWidget,
          );
        }

        checkSearch(844 - 24);
        await t.tap(find.byKey(const Key('qq-search-input')));
        t.view.viewInsets = const FakeViewPadding(bottom: 300);
        t.view.padding = const FakeViewPadding();
        await t.pumpAndSettle();
        checkSearch(844 - 300);
        await t.tap(toggle);
        await t.pumpAndSettle();
        expect(engine.pauseCount, 1);
        t.view.viewInsets = const FakeViewPadding();
        t.view.padding = const FakeViewPadding(bottom: 24);
        await t.pageBack();
        await t.pumpAndSettle();
        await t.tap(
          find.descendant(
            of: find.byType(NavigationBar),
            matching: find.text('我的'),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('my-settings')));
        await t.pumpAndSettle();
        await t.tap(toggle);
        await t.pumpAndSettle();
        expect(engine.playCount, 1);
        await t.tap(find.byTooltip('播放队列'));
        await t.pumpAndSettle();
        expect(find.text('播放队列 · 1'), findsOneWidget);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('mini-open-player')));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('catalog-seek')), findsOneWidget);
        expect(bar, findsNothing);
        await t.pageBack();
        await t.pumpAndSettle();
        expect(
          find.descendant(of: bar, matching: find.text('Song')),
          findsOneWidget,
        );
        expect(engine.openCount, 1);
        checkPlayerCommentRequest();
      });
    },
  );

  testWidgets(
    'narrow large-text lists can scroll the last item clear of the floating player',
    (tester) async {
      await _withTargetPlatform(TargetPlatform.android, () async {
        setPhoneView(tester, const Size(320, 600));
        await pumpHome(tester, scaler: const TextScaler.linear(2));
        await engine.openQueue([
          const AudioTrack(
            uri: 'file:///fixture.mp3',
            title: '很长的歌曲标题 · Live Acoustic Edition',
          ),
        ]);
        await tester.pumpAndSettle();
        final mini = find.byKey(const Key('catalog-mini-player'));
        final nav = find.byType(NavigationBar);
        // Scroll the actual primary page, rather than assuming a fixed footer height.
        for (final (tab, last) in [
          ('首页', find.byKey(const ValueKey('home-featured-dot-2'))),
          ('我的', find.byKey(const Key('my-player'))),
        ]) {
          await tester.tap(find.descendant(of: nav, matching: find.text(tab)));
          await tester.pumpAndSettle();
          final page = tester
              .state<ScrollableState>(
                find
                    .byWidgetPredicate(
                      (w) =>
                          w is Scrollable &&
                          w.axisDirection == AxisDirection.down,
                    )
                    .first,
              )
              .position;
          for (var i = 0; i < 5 && page.extentAfter > 0; i++) {
            await tester.dragFrom(const Offset(95, 295), const Offset(0, -500));
            await tester.pumpAndSettle();
          }
          expect(page.extentAfter, closeTo(0, 0.5));
          expect(last.hitTestable(), findsOneWidget);
          expect(
            tester.getRect(last).bottom,
            lessThanOrEqualTo(tester.getRect(mini).top),
          );
          expect(tester.getRect(mini).left, greaterThan(0));
          expect(tester.takeException(), isNull);
        }
        await tester.tap(find.byKey(const Key('my-settings')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('settings-source-management')),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets('Windows shows the left Home/My navigation', (tester) async {
    await _withTargetPlatform(TargetPlatform.windows, () async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await pumpHome(tester);

      expect(find.byType(NavigationRail), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.text('我的'), findsOneWidget);
      await engine.openQueue([
        const AudioTrack(uri: 'file:///fixture.mp3', title: 'Desktop playback'),
      ]);
      await tester.pumpAndSettle();
      final mini = find.byKey(const Key('catalog-mini-player'));
      expect(tester.widget<Material>(mini).elevation, 0);
      expect(tester.getRect(mini).right, 1280);
      expect(tester.getRect(mini).bottom, 900);
      await openSearch(tester);
      expect(tester.widget<Material>(mini).elevation, 0);
      expect(tester.getRect(mini).width, 1280);
      expect(tester.getRect(mini).bottom, 900);
    });
  });

  testWidgets('QQ search exposes loading and real result states', (
    tester,
  ) async {
    final response = Completer<QqHttpResponse>();
    transport.reply = (_) => response.future;
    await pumpHome(tester);
    await openSearch(tester);
    await submitQuery(tester);

    // The mini player also has a (determinate) track progress indicator.
    expect(
      find.byWidgetPredicate(
        (w) => w is LinearProgressIndicator && w.value == null,
      ),
      findsOneWidget,
    );
    expect(transport.requests, hasLength(1));

    response.complete(searchResponse());
    await tester.pumpAndSettle();
    expect(find.text('搜索结果来自 QQ 音乐'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const Key('qq-search-results')),
        matching: find.text('Song'),
      ),
      findsOneWidget,
    );
    expect(find.text('Artist · Album'), findsOneWidget);
  });

  testWidgets('QQ search shows an explicit empty-results state', (
    tester,
  ) async {
    transport.reply = (_) async => searchResponse(tracks: [], total: 0);
    await pumpHome(tester);
    await openSearch(tester);
    await submitQuery(tester);
    await tester.pumpAndSettle();

    expect(find.text('没有找到相关歌曲'), findsOneWidget);
    expect(find.text('试试更换关键词。'), findsOneWidget);
  });

  testWidgets('QQ search maps transport failures to a retryable error', (
    tester,
  ) async {
    transport.reply = (_) async {
      throw const OnlineException(OnlineErrorKind.transport);
    };
    await pumpHome(tester);
    await openSearch(tester);
    await submitQuery(tester);
    await tester.pumpAndSettle();

    expect(find.text('暂时无法完成搜索'), findsOneWidget);
    expect(find.textContaining('网络请求失败，请稍后重试。'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets(
    'catalog rejection offers only public retry, never login or an automatic account request',
    (t) async {
      await withSearchAccount(t, (sessions, auth, signed) async {
        transport.reply = (_) async => jsonResponse({
          'code': 0,
          qqPublicSearchModule: {'code': 2001},
        });
        await pumpHome(t, sessions: sessions, auth: auth);
        await openSearch(t);
        await submitQuery(t);
        await t.pumpAndSettle();
        expect(find.textContaining('公开单曲搜索失败'), findsOneWidget);
        expect(find.textContaining('2001'), findsOneWidget);
        expect(find.byKey(const Key('qq-search-login')), findsNothing);
        await t.tap(find.text('重试'));
        await t.pumpAndSettle();
        expect(transport.requests, hasLength(1));
        expect(signed.requests, isEmpty);
        clock.advance(const Duration(minutes: 2));
        transport.reply = (_) async => searchResponse();
        await t.tap(find.text('重试'));
        await t.pumpAndSettle();
        expect(transport.requests, hasLength(2));
        expect(find.byKey(const Key('qq-track-songMid001')), findsOneWidget);
      });
    },
  );
  testWidgets('explicit QQ rate limiting is not shown as a login problem', (
    tester,
  ) async {
    await withSearchAccount(tester, (sessions, auth, signed) async {
      transport.reply = (_) async =>
          jsonResponse({}, status: 429, retryAfter: '120');
      await pumpHome(tester, sessions: sessions, auth: auth);
      await openSearch(tester);
      await submitQuery(tester);
      await tester.pumpAndSettle();
      expect(find.textContaining('请求过于频繁'), findsOneWidget);
      expect(find.byKey(const Key('qq-search-login')), findsNothing);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(transport.requests, hasLength(1));
      expect(signed.requests, isEmpty);
    });
  });

  testWidgets(
    'a signed-in user sees a public 403 and the account is not invalidated',
    (t) async {
      await withSearchAccount(t, (sessions, auth, signed) async {
        transport.reply = (_) async => jsonResponse({}, status: 403);
        await pumpHome(t, sessions: sessions, auth: auth);
        final before = signed.requests.length;
        await openSearch(t);
        await submitQuery(t);
        await t.pumpAndSettle();
        expect(find.textContaining('HTTP 403'), findsOneWidget);
        expect(find.text('登录 QQ 音乐'), findsNothing);
        expect(sessions.account, isNotNull);
        expect(signed.requests, hasLength(before));
        expect(transport.requests, hasLength(1));
      }, signedIn: true);
    },
  );
  testWidgets('search results only issue QQ song-search requests', (
    tester,
  ) async {
    await pumpHome(tester);
    await openSearch(tester);
    await submitQuery(tester);
    await tester.pumpAndSettle();

    expect(transport.requests, hasLength(1));
    expect(
      transport.requests.single.jsonBody!.containsKey(qqPublicSearchModule),
      isTrue,
    );
    expect(transport.requests.single.jsonBody!.containsKey('req_1'), isFalse);
  });
  testWidgets('search selection reaches QQ vkey and the shared mini player', (
    tester,
  ) async {
    await pumpHome(tester);
    await selectSearchSong(tester);
    expect(engine.opened.single.uri, 'https://audio.example/M500media001.mp3');
    expect(transport.requests, hasLength(2));
    expect(find.byKey(const Key('catalog-mini-player')), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('catalog-mini-player')), findsOneWidget);
    expect(engine.disposeCount, 0);
  });

  testWidgets(
    'mini player to lyrics requests only the committed catalog song without reopening audio',
    (tester) async {
      await pumpHome(tester);
      await selectSearchSong(tester);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mini-open-player')));
      await tester.pumpAndSettle();
      checkPlayerCommentRequest();
      transport.reply = (r) async {
        final part = r.jsonBody!['lyric'] as Map;
        expect((part['param'] as Map)['songMID'], 'songMid001');
        return jsonResponse({
          'code': 0,
          'lyric': {
            'code': 0,
            'data': {'lyric': '[00:00]测试的第一句\n[00:03]测试的第二句'},
          },
        });
      };
      await tester.tap(find.byKey(const ValueKey('player-pane-2')));
      await tester.pumpAndSettle();
      expect(find.text('测试的第一句'), findsOneWidget);
      checkPlayerCommentRequest(totalRequests: 4);
      expect(engine.openCount, 1);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('catalog-mini-player')), findsOneWidget);
    },
  );

  testWidgets('editing the field does not change the active pagination query', (
    tester,
  ) async {
    transport.reply = (_) async => searchResponse(
      tracks: transport.requests.length == 1
          ? [for (var i = 0; i < 30; i++) songJson(mid: 'songMid$i')]
          : [songJson(mid: 'songMid29'), songJson(mid: 'songMid30')],
      total: 60,
    );
    await pumpHome(tester);
    await openSearch(tester);
    await submitQuery(tester);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('qq-search-input')),
      'Different',
    );
    expect(transport.requests, hasLength(1));
    final results = find.byKey(const Key('qq-search-results'));
    await tester.scrollUntilVisible(
      find.text('已经到底了'),
      400,
      scrollable: find
          .descendant(of: results, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
    expect(transport.requests, hasLength(2));
    expect(find.byKey(const Key('qq-track-songMid29')), findsOneWidget);
    expect(find.byKey(const Key('qq-track-songMid30')), findsOneWidget);
    expect(find.text('已经到底了'), findsOneWidget);
    final search =
        transport.requests.last.jsonBody![qqPublicSearchModule] as Map;
    expect((search['param'] as Map)['query'], 'Song');
    expect((search['param'] as Map)['page_num'], 2);
  });

  testWidgets(
    'a failed continuation preserves search rows and retries the same page once',
    (tester) async {
      transport.reply = (request) async {
        if (transport.requests.length == 2) {
          throw const OnlineException(OnlineErrorKind.transport);
        }
        return searchResponse(
          tracks: [
            songJson(mid: transport.requests.length == 1 ? 'first' : 'last'),
          ],
          total: 31,
        );
      };
      await pumpHome(tester);
      await openSearch(tester);
      await submitQuery(tester);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('qq-track-first')), findsOneWidget);
      expect(find.textContaining('网络请求失败'), findsOneWidget);
      await tester.ensureVisible(find.text('重试'));
      await tester.pumpAndSettle();
      expect(transport.requests, hasLength(2));
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('qq-track-first')), findsOneWidget);
      expect(find.byKey(const Key('qq-track-last')), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      expect(
        transport.requests.map((request) {
          final search = request.jsonBody![qqPublicSearchModule] as Map;
          return (search['param'] as Map)['page_num'];
        }),
        [1, 2, 2],
      );
    },
  );

  testWidgets(
    'a new search cancels a pending continuation and ignores its late reply',
    (tester) async {
      final old = Completer<QqHttpResponse>();
      transport.reply = (request) async {
        final search = request.jsonBody![qqPublicSearchModule] as Map;
        final params = search['param'] as Map;
        if (params['page_num'] == 2) return old.future;
        if (params['query'] == 'Song') return searchResponse(total: 31);
        return searchResponse(tracks: [songJson(mid: 'newSong')]);
      };
      await pumpHome(tester);
      await openSearch(tester);
      await submitQuery(tester);
      await tester.pump();
      await tester.pump();
      expect(transport.requests, hasLength(2));
      final continuation = transport.requests.last;
      await tester.enterText(find.byKey(const Key('qq-search-input')), 'New');
      await tester.pump();
      await tester.tap(find.byKey(const Key('qq-search-submit')));
      await tester.pumpAndSettle();
      expect(continuation.cancellation!.cancelled, isTrue);
      expect(find.byKey(const Key('qq-track-newSong')), findsOneWidget);
      old.complete(searchResponse(tracks: [songJson(mid: 'late')]));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('qq-track-late')), findsNothing);
      expect(transport.requests, hasLength(3));
    },
  );

  testWidgets('a new submitted query discards the older pending response', (
    tester,
  ) async {
    final old = Completer<QqHttpResponse>();
    transport.reply = (request) {
      final query =
          ((request.jsonBody![qqPublicSearchModule] as Map)['param']
              as Map)['query'];
      if (query == 'Old') return old.future;
      return Future.value(
        searchResponse(
          tracks: [songJson(mid: 'newSong')..['name'] = 'New result'],
        ),
      );
    };
    await pumpHome(tester);
    await openSearch(tester);
    await tester.enterText(find.byKey(const Key('qq-search-input')), 'Old');
    await tester.tap(find.byKey(const Key('qq-search-submit')));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('qq-search-input')), 'New');
    await tester.pump();
    await tester.tap(find.byKey(const Key('qq-search-submit')));
    await tester.pump();
    old.complete(
      searchResponse(
        tracks: [songJson(mid: 'oldSong')..['name'] = 'Old result'],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('New result'), findsOneWidget);
    expect(find.text('Old result'), findsNothing);
    expect(transport.requests, hasLength(2));
  });

  testWidgets('source management is inside Settings with an unprefixed title', (
    tester,
  ) async {
    await pumpHome(tester);
    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();
    expect(find.text('音源管理'), findsNothing);
    await tester.tap(find.byKey(const Key('my-settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-source-management')));
    await tester.pumpAndSettle();
    expect(find.text('音源管理'), findsOneWidget);
    expect(find.text('LX 音源管理'), findsNothing);
    expect(find.text('优先播放来源'), findsOneWidget);
  });

  testWidgets(
    'debug settings capture a playback failure across route changes',
    (tester) async {
      var failure = false;
      transport.reply = (request) async =>
          request.jsonBody!.containsKey(qqPublicSearchModule)
          ? searchResponse(
              tracks: [songJson()..['name'] = 'Private song title'],
            )
          : failure
          ? moduleResponse({'midurlinfo': []})
          : moduleResponse({
              'midurlinfo': [
                {
                  'result': 0,
                  'songmid': 'songMid001',
                  'purl': 'M500media001.mp3',
                },
              ],
              'sip': ['https://audio.example/'],
            });
      Map<String, dynamic>? report;
      await pumpHome(
        tester,
        saveDiagnosticReport: (result) async {
          report =
              jsonDecode(utf8.decode(result.bytes)) as Map<String, dynamic>;
          return true;
        },
      );

      Future<void> debugSettings() async {
        await tester.tap(find.byKey(const Key('my-settings')));
        await tester.pumpAndSettle();
        final button = find.byKey(const Key('settings-diagnostics'));
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('我的').last);
      await tester.pumpAndSettle();
      await debugSettings();
      await tester.tap(find.text('记录诊断信息'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 2; i++) {
        await tester.pageBack();
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('首页').last);
      await tester.pumpAndSettle();
      failure = true;
      await openSearch(tester);
      await submitQuery(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('qq-track-songMid001')));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('我的').last);
      await tester.pumpAndSettle();
      await debugSettings();
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      final export = find.text('导出诊断报告');
      await tester.ensureVisible(export);
      await tester.tap(export);
      await tester.pumpAndSettle();
      final events = report!['events'] as List;
      expect(
        events.map((row) => row['event']),
        containsAllInOrder([
          'playbackRequested',
          'localMatch',
          'sourceRequest',
          'sourceFailure',
          'playbackFailed',
        ]),
      );
      expect(events.last['reason'], 'unavailable');
      final snapshot = report!['snapshot'] as Map;
      expect(snapshot.keys, containsAll(['app', 'playback', 'downloads']));
      for (final secret in [
        'songMid001',
        'Private song title',
        'audio.example',
      ]) {
        expect(jsonEncode(report), isNot(contains(secret)));
      }
    },
  );

  testWidgets('narrow large-text navigation and the carousel remain usable', (
    tester,
  ) async {
    await _withTargetPlatform(TargetPlatform.android, () async {
      tester.view.physicalSize = const Size(360, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await pumpHome(tester, scaler: const TextScaler.linear(1.8));
      await tester.drag(
        find.byKey(const Key('home-featured-carousel')),
        const Offset(-280, 0),
      );
      await tester.pumpAndSettle();
      expect(find.text('猜你喜欢'), findsOneWidget);
      await tester.tap(find.text('我的').last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('my-settings')));
      await tester.tap(find.byKey(const Key('my-settings')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('settings-source-management')),
        findsOneWidget,
      );
    });
  });
}
