import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_catalog_item.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_singer_albums.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

const singer = QqCatalogItem(QqSearchKind.singer, 'singerMID', 'Singer');
Map<String, Object?> album(String mid) => {
  'albumMid': mid,
  'albumName': 'Album $mid',
  'singerName': 'Singer',
  'publishDate': '2026-12-01',
};
Matcher failure(OnlineErrorKind kind) =>
    isA<OnlineException>().having((error) => error.kind, 'kind', kind);
QqHttpResponse albumsResponse(Object data, {int code = 0}) => jsonResponse({
  'code': 0,
  'artist': {'code': code, 'data': data},
});

void main() {
  test('MusicOne MID, release order and bounded raw offset contract', () {
    final rpc = qqSingerAlbumsRpc(singer, 50);
    expect(rpc.module, 'music.musichallAlbum.AlbumListServer');
    expect(rpc.method, 'GetAlbumList');
    expect(rpc.params, {
      'singerMid': 'singerMID',
      'order': 0,
      'num': 50,
      'begin': 50,
    });
    for (final offset in [-1, 10001]) {
      expect(() => qqSingerAlbumsRpc(singer, offset), throwsArgumentError);
    }
    for (final item in [
      const QqCatalogItem(QqSearchKind.album, 'singerMID', 'wrong kind'),
      const QqCatalogItem(QqSearchKind.singer, 'bad/mid', 'bad MID'),
      const QqCatalogItem(QqSearchKind.singer, '0', 'missing MID'),
    ]) {
      expect(() => qqSingerAlbumsRpc(item, 0), throwsArgumentError);
    }
  });

  test('wrapper and aliases preserve release metadata and raw-row cursor', () {
    final page = parseQqSingerAlbumPage({
      'albumList': [
        {'albumInfo': album('a')},
        {'album_mid': 'b', 'album_name': 'B &amp; C', 'pub_time': '2025'},
        {'mid': 'c', 'name': 'C'},
        album('a'),
        {'id': 42, 'name': 'numeric album ID is not a MID'},
        {'albumMid': 'bad/mid', 'albumName': 'invalid'},
        null,
      ],
      'totalNum': 11,
    }, 2);
    expect(page.items.map((item) => item.id), ['a', 'b', 'c']);
    expect(page.items[0].kind, QqSearchKind.album);
    expect(page.items[0].subtitle, 'Singer');
    expect(page.items[0].publishDate, '2026-12-01');
    expect(page.items[0].description, isEmpty);
    expect(
      page.items[0].artwork.toString(),
      'https://y.gtimg.cn/music/photo_new/T002R500x500M000a.jpg',
    );
    expect(page.items[1].title, 'B & C');
    expect(page.items[1].publishDate, '2025');
    expect(page.nextOffset, 9);
    expect(page.total, 11);
    expect(page.hasMore, isTrue);
  });

  test('total precedence, missing-total end and upper pagination boundary', () {
    expect(
      parseQqSingerAlbumPage({
        'albumList': [album('a')],
        'total': 1,
        'totalNum': 99,
      }, 0).hasMore,
      isFalse,
    );
    final fallback = parseQqSingerAlbumPage({
      'albumList': [album('a')],
    }, 50);
    expect(fallback.total, 51);
    expect(fallback.hasMore, isFalse);
    expect(
      parseQqSingerAlbumPage({
        'albumList': [album('a')],
        'total': 10002,
      }, 10000).hasMore,
      isFalse,
    );
    final empty = parseQqSingerAlbumPage({'total': 0}, 0);
    expect(empty.items, isEmpty);
    expect(empty.hasMore, isFalse);
    expect(
      parseQqSingerAlbumPage({'albumList': [], 'total': 5}, 5).hasMore,
      isFalse,
    );
  });

  test(
    'malformed and filtered pages are failures rather than phantom empties',
    () {
      for (final data in <Map<String, Object?>>[
        {},
        {'total': 0, 'albumList': {}},
        {'total': -1, 'albumList': []},
        {'total': 'bad', 'albumList': []},
        {'total': 3, 'albumList': []},
        {
          'albumList': [
            {'id': 42, 'name': 'missing MID'},
          ],
        },
        {'albumList': List.filled(51, album('a'))},
      ]) {
        expect(
          () => parseQqSingerAlbumPage(data, 0),
          throwsA(failure(OnlineErrorKind.malformedResponse)),
        );
      }
      expect(
        () => parseQqSingerAlbumPage({
          'meta': {'is_filter': -1},
          'albumList': [],
        }, 0),
        throwsA(failure(OnlineErrorKind.rejected)),
      );
    },
  );

  for (final signedIn in [false, true]) {
    test(
      'session route and exact MusicOne parameters signedIn=$signedIn',
      () async {
        final sessions = await signedSession(MemoryQqVault());
        if (!signedIn) await sessions.logout();
        final public = FakeQqTransport(), auth = FakeQqAccountTransport();
        final api = QqAccountApi(
          sessions: sessions,
          transport: auth,
          coordinator: TestClock().coordinator(),
        );
        final client = QqMusicClient(
          transport: public,
          accountApi: api,
          coordinator: TestClock().coordinator(),
        );
        addTearDown(() async {
          client.close();
          api.close();
          await sessions.close();
        });
        void check(Map<String, Object?> body) {
          final rpc = body['artist'] as Map;
          expect(rpc['module'], 'music.musichallAlbum.AlbumListServer');
          expect(rpc['method'], 'GetAlbumList');
          expect(rpc['param'], {
            'singerMid': 'singerMID',
            'order': 0,
            'num': 50,
            'begin': 7,
          });
          expect((body['comm'] as Map)['ct'], 19);
          expect((body['comm'] as Map)['cv'], 0);
        }

        final data = {
          'albumList': [album('a')],
          'total': 8,
        };
        public.reply = (request) async {
          check(request.jsonBody!);
          expect((request.jsonBody!['comm'] as Map)['uin'], '0');
          return albumsResponse(data);
        };
        auth.reply = (request) async {
          check(request.jsonBody!);
          expect(request.cookie, contains('musickey=fixture-key'));
          return accountModuleResponse(request, data);
        };
        final page = await client.singerAlbums(
          singer,
          offset: 7,
          cancellation: PcmCancellation(),
        );
        expect(page.nextOffset, 8);
        expect(page.items.single.id, 'a');
        expect(page.hasMore, isFalse);
        expect(public.requests, hasLength(signedIn ? 0 : 1));
        expect(auth.requests, hasLength(signedIn ? 1 : 0));
      },
    );

    test('cancel and late session response signedIn=$signedIn', () async {
      final sessions = await signedSession(MemoryQqVault());
      if (!signedIn) await sessions.logout();
      final public = FakeQqTransport(), auth = FakeQqAccountTransport();
      final api = QqAccountApi(
        sessions: sessions,
        transport: auth,
        coordinator: TestClock().coordinator(),
      );
      final client = QqMusicClient(
        transport: public,
        accountApi: api,
        coordinator: TestClock().coordinator(),
      );
      addTearDown(() async {
        client.close();
        api.close();
        await sessions.close();
      });
      final started = Completer<void>(), late = Completer<void>();
      public.reply = (request) async {
        started.complete();
        await late.future;
        return albumsResponse({
          'albumList': [album('a')],
        });
      };
      auth.reply = (request) async {
        started.complete();
        await late.future;
        return accountModuleResponse(request, {
          'albumList': [album('a')],
        });
      };
      final owner = PcmCancellation();
      final outcome = expectLater(
        client.singerAlbums(singer, offset: 0, cancellation: owner),
        throwsA(
          signedIn
              ? anyOf(
                  isA<PcmCancelled>(),
                  failure(OnlineErrorKind.sessionChanged),
                )
              : failure(OnlineErrorKind.sessionChanged),
        ),
      );
      await started.future;
      await sessions.logout();
      late.complete();
      await outcome;
      expect(public.requests.length + auth.requests.length, 1);
    });
  }

  test('leaving cancels a pending anonymous read with no retry', () async {
    final public = FakeQqTransport(),
        started = Completer<void>(),
        late = Completer<QqHttpResponse>();
    final client = testClient(public, TestClock());
    addTearDown(client.close);
    final owner = PcmCancellation();
    public.reply = (request) {
      expect(request.cancellation, same(owner));
      started.complete();
      return late.future;
    };
    final outcome = expectLater(
      client.singerAlbums(singer, offset: 0, cancellation: owner),
      throwsA(isA<PcmCancelled>()),
    );
    await started.future;
    owner.cancel();
    await outcome;
    late.complete(
      albumsResponse({
        'albumList': [album('a')],
      }),
    );
    expect(public.requests, hasLength(1));
  });

  for (final (code, kind) in [
    (403, OnlineErrorKind.rejected),
    (429, OnlineErrorKind.rateLimited),
    (12345, OnlineErrorKind.rejected),
  ]) {
    test(
      'payload code $code keeps its classification without fallback',
      () async {
        final public = FakeQqTransport()
          ..reply = (_) async => albumsResponse({'code': code});
        final client = testClient(public, TestClock());
        addTearDown(client.close);
        await expectLater(
          client.singerAlbums(
            singer,
            offset: 0,
            cancellation: PcmCancellation(),
          ),
          throwsA(failure(kind)),
        );
        expect(public.requests, hasLength(1));
      },
    );
  }
}
