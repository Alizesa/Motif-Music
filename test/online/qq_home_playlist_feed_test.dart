import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/network/qq_account_transport.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_home_controller.dart';
import 'package:motif/online/qq/qq_home_parser.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

const _module = 'music.recommend.RecommendFeed';
Map<String, Object?> folder(int id, {int style = 302}) => {
  'id': '$id',
  'style': style,
  'title': '清单 $id',
};
Map<String, Object?> shelf(String id, List<Map<String, Object?>> cards) => {
  'id': id,
  'title': '歌曲 $id',
  'v_niche': [
    {'v_card': cards},
  ],
};
Map<String, Object?> rpc(QqAccountRequest r) =>
    (r.jsonBody!['req_0'] ?? r.jsonBody!['songlist']) as Map<String, Object?>;
int pageOf(QqAccountRequest r) => (rpc(r)['param'] as Map)['page'] as int;
void main() {
  late QqHomeController home;
  late QqAccountApi api;
  late QqSessionManager sessions;
  late FakeQqAccountTransport http;
  late TestClock clock;
  late Future<QqAccountResponse> Function(QqAccountRequest) feedResponse;
  setUp(() async {
    sessions = await signedSession(MemoryQqVault());
    clock = TestClock();
    http = FakeQqAccountTransport()
      ..reply = (r) async {
        final module = rpc(r)['module'];
        if (module == _module) return feedResponse(r);
        if (module == 'music.radioProxy.MbTrackRadioSvr') {
          return accountModuleResponse(r, {'tracks': []});
        }
        if (module == 'music.srfDissInfo.DissInfo') {
          return accountModuleResponse(r, {'songlist': []});
        }
        return accountModuleResponse(r, {}, code: -300);
      };
    api = QqAccountApi(
      sessions: sessions,
      transport: http,
      coordinator: clock.coordinator(),
      now: clock.now,
    );
    home = QqHomeController(sessions: sessions, api: api);
  });
  tearDown(() async {
    home.dispose();
    api.close();
    await sessions.close();
  });
  List<QqAccountRequest> feedCalls() =>
      http.requests.where((r) => rpc(r)['module'] == _module).toList();
  test('one signed mixed feed supplies songs and playlists across sparse pages; eight distinct cards stop probing', () async {
    feedResponse = (r) async => accountModuleResponse(
      r,
      pageOf(r) == 1
          ? {
              'v_shelf': [
                shelf('315', [
                  {
                    'id': '17',
                    'type': 200,
                    'style': 208,
                    'title': 'First song',
                    'subtitle': 'Singer',
                  },
                ]),
                shelf('315', []),
                shelf('other', []),
              ],
            }
          : {
              'Shelfs': [
                shelf('folder', [
                  folder(90),
                  folder(90),
                  for (var i = 91; i <= 99; i++) folder(i),
                ]),
              ],
            },
    );
    await home.initialize();
    expect(
      http.requests.map((r) => rpc(r)['module']),
      unorderedEquals([
        'music.srfDissInfo.DissInfo',
        'music.radioProxy.MbTrackRadioSvr',
        _module,
        _module,
      ]),
    );
    final pages = feedCalls();
    expect(pages.map(pageOf), [1, 2]);
    final one = rpc(pages.first), two = rpc(pages.last);
    expect(one['method'], 'get_recommend_feed');
    expect(pages.first.jsonBody!.keys, unorderedEquals(['comm', 'req_0']));
    expect(pages.first.uri.toString(), 'https://u.y.qq.com/cgi-bin/musicu.fcg');
    expect(pages.first.userAgent, 'QQMusic 14090008(android 14)');
    expect(pages.first.cookie, contains('musickey=fixture-key'));
    expect(pages.first.referer, 'https://y.qq.com/');
    expect(pages.first.jsonBody!['comm'], {
      'ct': 11,
      'cv': 14090008,
      'v': 14090008,
      'chid': '10003505',
      'qq': '42',
      'authst': 'fixture-key',
      'tmeAppID': 'qqmusic',
      'tmeLoginType': 2,
      'format': 'json',
    });
    final first = one['param'] as Map, second = two['param'] as Map;
    expect(first['direction'], 0);
    expect(first['s_num'], 0);
    expect(first['v_cache'], isEmpty);
    expect(first.containsKey('v_uniq'), isFalse);
    expect(second['direction'], 1);
    expect(second['s_num'], 3);
    expect(second['v_cache'], ['315', 'other']);
    expect(second['v_uniq'], ['200_0_17']);
    expect((first['ext'] as Map)['first_req_time'], '1');
    expect((second['ext'] as Map)['first_req_time'], '0');
    expect(first['ext'], {
      'bluetooth': '0',
      'has_login': '1',
      'no_need_sound_quality': '1',
      'ifRadarBlock': '0',
      'nopack_people': '0',
      'auto_folding_time': '0',
      'first_req_time': '1',
      'is_20_style': '1',
      'client_time_zone': 'UTC',
    });
    expect(first['client_time'], isA<int>());
    expect(pages.first.origin, isNull);
    expect(home.playlists.map((p) => p.id), [
      for (var i = 90; i < 98; i++) '$i',
    ]);
    expect(home.feed!.shelves.first.pages.first.first.title, 'First song');
  });
  test('CDN playlist covers use HTTPS without losing the path or query; invalid covers remain absent', () {
    for (final (wire, expected) in <(Object?, String?)>[
      (
        ' HTTP://qpic.y.qq.com:80/music_cover/a%2Fb/300?n=1 ',
        'https://qpic.y.qq.com/music_cover/a%2Fb/300?n=1',
      ),
      ('  //y.gtimg.cn/cover.jpg ', 'https://y.gtimg.cn/cover.jpg'),
      (
        'https://music-file.y.qq.com/a?n=2&size=300',
        'https://music-file.y.qq.com/a?n=2&size=300',
      ),
      ('file:///cover.jpg', null),
      ('data:image/png;base64,00', null),
      ('http://user:pwd@qpic.y.qq.com/cover', null),
      ('http://qpic.y.qq.com/a#fragment', null),
      ('/relative.jpg', null),
      ('', null),
      (null, null),
    ]) {
      final feed = parseQqHomeFeed({
        'v_shelf': [
          shelf('folder', [
            {...folder(1), 'cover': wire},
          ]),
        ],
      }, page: 1);
      expect(
        feed.playlists.single.artwork?.toString(),
        expected,
        reason: '$wire',
      );
    }
  });
  test('only real feed playlist targets survive, even if a playlist includes song previews', () {
    final parsed = parseQqHomeFeed({
      'v_shelf': [
        shelf('315', [
          {
            ...folder(10),
            'card_extra_info': {
              'Tracks': [songJson()],
            },
            'title': 'A &amp; B',
            'cover': '//audio.example/cover',
            'miscellany': '{"p_Template_setTitle":"<b>常听精选</b> →"}',
            'v_user': [
              {'nick': 'ignored'},
            ],
          },
          {...folder(10), 'title': 'duplicate'},
          {
            ...folder(20, style: 54),
            'type': 500,
            'jumptype': 10014,
            'subtitle': '12万播放',
            'miscellany': {'rec_reason': '为你推荐'},
            'v_user': '[{"nick":"Creator"}]',
          },
          {...folder(30, style: 241), 'jumptype': 10014, 'subtitle': '副文案'},
          {...folder(31, style: 54), 'jumptype': 0},
          {...folder(32, style: 2), 'type': 500, 'jumptype': 10025},
          {
            ...folder(33, style: 205),
            'type': 500,
            'subtype': 2001,
            'jumptype': 10014,
          },
          {...folder(34, style: 7), 'type': 500, 'jumptype': 10014},
          {...folder(35), 'type': 500, 'subtype': 510},
          {...folder(36), 'title': '每日 30 首'},
          {...folder(38), 'type': 1700},
          {...folder(39), 'id': 'album'},
        ]),
      ],
    }, page: 1);
    expect(parsed.playlists.map((p) => p.id), ['10', '20', '30']);
    expect(parsed.playlists.map((p) => p.subtitle), ['常听精选', 'Creator', '副文案']);
    expect(parsed.playlists.first.title, 'A & B');
    expect(
      parsed.playlists.first.artwork.toString(),
      'https://audio.example/cover',
    );
  });
  test(
    'empty raw shelf list stops, without asking the legacy source',
    () async {
      feedResponse = (r) async => accountModuleResponse(r, {'v_shelf': []});
      await home.initialize();
      expect(feedCalls(), hasLength(1));
      expect(http.requests, hasLength(3));
      expect(home.playlists, isEmpty);
      expect(home.error('feed'), isNull);
      expect(home.feed!.hasMore, isFalse);
    },
  );
  test('three sparse pages end the home feed; retry is not a load-more action and refresh starts over', () async {
    feedResponse = (r) async => accountModuleResponse(r, {
      'v_shelf': [
        shelf('p${pageOf(r)}', [folder(pageOf(r))]),
      ],
    });
    await home.initialize();
    expect(feedCalls().map(pageOf), [1, 2, 3]);
    await home.retry('feed');
    expect(home.feed!.hasMore, isFalse);
    expect(home.playlists.map((p) => p.id), ['1', '2', '3']);
    await home.refresh(force: true);
    expect(feedCalls().map(pageOf), [1, 2, 3, 1, 2, 3]);
    expect(home.playlists.map((p) => p.id), ['1', '2', '3']);
  });
  test('a refused later page preserves the last successful cursor and partial results for retry', () async {
    var fail = true;
    feedResponse = (r) async {
      if (fail && pageOf(r) == 2) {
        return accountModuleResponse(r, {'retcode': -300});
      }
      return accountModuleResponse(r, {
        'v_shelf': pageOf(r) > 2
            ? []
            : [
                shelf('x', [folder(pageOf(r))]),
              ],
      });
    };
    await home.initialize();
    expect(feedCalls().map(pageOf), [1, 2]);
    expect(home.error('feed'), contains('-300'));
    expect(home.playlists.single.id, '1');
    fail = false;
    await home.retry('feed');
    expect(feedCalls().map(pageOf), [1, 2, 2, 3]);
    expect(home.error('feed'), isNull);
    expect(home.playlists.map((p) => p.id), ['1', '2']);
  });
  test('feed cursor retains the last 100 distinct keys from shelf 315, including undisplayed cards', () async {
    feedResponse = (r) async => accountModuleResponse(r, {
      'v_shelf': pageOf(r) == 1
          ? [
              shelf('315', [
                for (var i = 0; i < 90; i++) {'type': 1700, 'id': i},
              ]),
              shelf('315', [
                for (var i = 90; i < 110; i++) {'type': 1700, 'id': i},
              ]),
              shelf('other', [
                {'type': 1700, 'id': 999},
              ]),
            ]
          : [],
    });
    await home.initialize();
    final params = rpc(feedCalls().last)['param'] as Map;
    expect(params['s_num'], 3);
    expect(params['v_cache'], ['315', 'other']);
    expect(params['v_uniq'], [for (var i = 10; i < 110; i++) '1700_0_$i']);
  });
  test('a throttled feed never issues fallback or further network reads during cooldown', () async {
    feedResponse = (_) async => accountResponse({}, status: 429);
    await home.initialize();
    await home.retry('feed');
    expect(feedCalls(), hasLength(1));
    expect(http.requests, hasLength(2));
    expect(home.error('feed'), isNotNull);
    expect(home.playlists, isEmpty);
  });
  test('refresh cancels a retry from the old feed and never publishes its stale playlist', () async {
    final started = Completer<void>(), pending = Completer<QqAccountResponse>();
    var version = 1;
    feedResponse = (r) async {
      final page = pageOf(r);
      if (version == 1 && page == 2) {
        if (feedCalls().length == 2) {
          return accountModuleResponse(r, {'retcode': -300});
        }
        started.complete();
        return pending.future;
      }
      return accountModuleResponse(r, {
        'v_shelf': [
          shelf('rows', [folder(version * 10 + page)]),
        ],
      });
    };
    await home.initialize();
    final retry = home.retry('feed');
    await started.future;
    final old = feedCalls().last;
    version = 2;
    final refresh = home.refresh(force: true);
    await retry;
    expect(old.cancellation!.cancelled, isTrue);
    pending.complete(
      accountModuleResponse(old, {
        'v_shelf': [
          shelf('late', [folder(999)]),
        ],
      }),
    );
    await refresh;
    expect(feedCalls().map(pageOf), [1, 2, 2, 1, 2, 3]);
    expect(home.playlists.map((p) => p.id), ['21', '22', '23']);
  });
  test(
    'logout during a follow-up page discards the old account and stops probing',
    () async {
      final started = Completer<void>(), late = Completer<QqAccountResponse>();
      feedResponse = (r) async {
        if (pageOf(r) == 2) {
          started.complete();
          return late.future;
        }
        return accountModuleResponse(r, {
          'v_shelf': [
            shelf('old', [folder(1)]),
          ],
        });
      };
      final load = home.initialize();
      await started.future;
      final request = feedCalls().last;
      await sessions.logout();
      await load;
      expect(request.cancellation?.cancelled, isTrue);
      late.complete(
        accountModuleResponse(request, {
          'v_shelf': [
            shelf('old', [folder(2)]),
          ],
        }),
      );
      await Future<void>.delayed(Duration.zero);
      expect(home.feed, isNull);
      expect(home.playlists, isEmpty);
      expect(feedCalls().map(pageOf), [1, 2]);
    },
  );
}
