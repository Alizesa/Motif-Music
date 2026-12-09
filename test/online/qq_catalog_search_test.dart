import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_catalog_item.dart';
import 'package:motif/online/qq/qq_catalog_collection.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_response_parser.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  const rows = {
    QqSearchKind.singer: {
      'singerMID': 'artistA',
      'singerName': '<em>Artist</em>',
    },
    QqSearchKind.album: {
      'albumMID': 'albumA',
      'albumName': 'Album',
      'singerName': 'Artist',
    },
    QqSearchKind.playlist: {
      'dissid': 729,
      'dissname': 'Mix',
      'creator': {'name': 'Curator'},
      'imgurl': 'http://qpic.y.qq.com/a',
    },
  };
  for (final signedIn in [false, true]) {
    test(
      '${signedIn ? 'signed' : 'anonymous'} searches keep separate cache, kind, page size and exact detail IDs',
      () async {
        final clock = TestClock(),
            pub = FakeQqTransport(),
            auth = FakeQqAccountTransport();
        final session = await signedSession(MemoryQqVault());
        if (!signedIn) await session.logout();
        final account = QqAccountApi(
          sessions: session,
          transport: auth,
          coordinator: clock.coordinator(),
        );
        final client = QqMusicClient(
          transport: pub,
          accountApi: account,
          coordinator: clock.coordinator(),
        );
        addTearDown(() async {
          client.close();
          account.close();
          await session.close();
        });
        for (final (kind, row) in rows.entries.map((e) => (e.key, e.value))) {
          Map<String, Object?> answer(Map body) {
            final rpc =
                body.entries.firstWhere((e) => e.key != 'comm').value as Map;
            final params = rpc['param'] as Map;
            if (rpc['method'] == 'DoSearchForQQMusicDesktop') {
              expect(params['search_type'], kind.wireType);
              expect(
                params['num_per_page'],
                kind == QqSearchKind.singer ? 20 : 30,
              );
              return {
                'body': {
                  kind.field: {
                    'list': [
                      row,
                      row,
                      {'id': 'bad'},
                    ],
                  },
                },
                'meta': {'sum': 64},
              };
            }
            final (method, field, id, offset) = switch (kind) {
              QqSearchKind.singer => (
                'get_singer_detail_info',
                'singermid',
                'artistA',
                'sin',
              ),
              QqSearchKind.album => (
                'GetAlbumSongList',
                'albumMid',
                'albumA',
                'begin',
              ),
              _ => ('CgiGetDiss', 'disstid', 729, 'song_begin'),
            };
            expect(rpc['method'], method);
            expect(params[field], id);
            expect(params[offset], 30);
            return kind == QqSearchKind.album
                ? {
                    'songList': [
                      {'songInfo': songJson()},
                    ],
                    'totalNum': 31,
                  }
                : {
                    'songlist': [songJson()],
                    'total_song': 31,
                    'total_song_num': 31,
                  };
          }

          auth.reply = (r) async {
            expect(r.cookie, contains('musickey=fixture-key'));
            return accountModuleResponse(r, answer(r.jsonBody!));
          };
          pub.reply = (r) async {
            final key = r.jsonBody!.keys.firstWhere((k) => k != 'comm');
            return jsonResponse({
              'code': 0,
              key: {'code': 0, 'data': answer(r.jsonBody!)},
            });
          };
          final page = await client.search('same', kind: kind);
          expect(page.tracks, isEmpty);
          expect(page.hasMore, isTrue);
          final item = page.items.single;
          expect(item.kind, kind);
          expect(item.title, isNot(contains('<')));
          final detail = await client.collectionTracks(
            item,
            offset: 30,
            cancellation: PcmCancellation(),
          );
          expect(detail.tracks.single.artistMids['Artist'], 'artist001');
          expect(detail.nextOffset, 31);
          expect(detail.hasMore, isFalse);
          expect(
            (await client.search('same', kind: kind)).items.single.id,
            item.id,
          );
        }
        expect(pub.requests, hasLength(signedIn ? 0 : 6));
        expect(auth.requests, hasLength(signedIn ? 6 : 0));
      },
    );
  }
  test('signed album title search uses the ALBUM slot; exact album tracks use the personalized album contract', () async {
    final clock = TestClock(),
        session = await signedSession(MemoryQqVault()),
        signed = FakeQqAccountTransport(),
        pub = FakeQqTransport();
    final account = QqAccountApi(
      sessions: session,
      transport: signed,
      coordinator: clock.coordinator(),
    );
    final client = QqMusicClient(
      accountApi: account,
      transport: pub,
      coordinator: clock.coordinator(),
    );
    addTearDown(() async {
      client.close();
      account.close();
      await session.close();
    });
    final methods = <String>[];
    signed.reply = (r) async {
      final slot = r.jsonBody!.entries.singleWhere((e) => e.key != 'comm'),
          rpc = slot.value as Map,
          params = rpc['param'] as Map;
      methods.add(rpc['method'] as String);
      expect(r.uri.toString(), 'https://u.y.qq.com/cgi-bin/musicu.fcg');
      expect(r.cookie, contains('musickey=fixture-key'));
      expect(r.referer, 'https://y.qq.com/');
      if (rpc['method'] == 'DoSearchForQQMusicDesktop') {
        expect(slot.key, 'ALBUM');
        expect(r.userAgent, 'QQMusic 20050009(android 14)');
        expect(params['search_type'], 2);
        expect(params['query'], 'same name');
        return accountModuleResponse(r, {
          'body': {
            'album': {
              'list': [
                {'albumMID': 'albumA', 'albumName': 'A'},
              ],
            },
          },
          'meta': {'sum': 1},
        });
      }
      expect(slot.key, 'album');
      expect(rpc['module'], 'music.musichallAlbum.AlbumSongList');
      expect(r.userAgent, contains('Mozilla/5.0 (Linux; Android'));
      expect(r.origin, isNull);
      expect(r.jsonBody!['comm'], {
        'uin': '42',
        'format': 'json',
        'ct': 19,
        'cv': 0,
        'authst': 'fixture-key',
      });
      expect(params, {
        'albumMid': 'albumA',
        'begin': methods.length == 2 ? 0 : 2,
        'num': 2,
        'order': 2,
      });
      return accountModuleResponse(r, {
        'songList': methods.length == 2
            ? [
                {'songInfo': songJson(mid: 'second')},
                {'songInfo': songJson(mid: 'first')},
              ]
            : [songJson(mid: 'last')],
        'totalNum': 3,
      });
    };
    final album = (await client.search(
      'same name',
      kind: QqSearchKind.album,
    )).items.single;
    final one = await client.collectionTracks(
      album,
      offset: 0,
      size: 2,
      cancellation: PcmCancellation(),
    );
    expect(one.tracks.map((t) => t.mid), ['second', 'first']);
    expect(one.hasMore, isTrue);
    final two = await client.collectionTracks(
      album,
      offset: one.nextOffset,
      size: 2,
      cancellation: PcmCancellation(),
    );
    expect(two.tracks.single.mid, 'last');
    expect(two.hasMore, isFalse);
    expect(methods, [
      'DoSearchForQQMusicDesktop',
      'GetAlbumSongList',
      'GetAlbumSongList',
    ]);
    expect(pub.requests, isEmpty);
  });
  test('album detail called directly retains a 104403 business refusal, with no anonymous retry or account reset', () async {
    final clock = TestClock(),
        session = await signedSession(MemoryQqVault()),
        signed = FakeQqAccountTransport(),
        pub = FakeQqTransport();
    final account = QqAccountApi(
      sessions: session,
      transport: signed,
      coordinator: clock.coordinator(),
    );
    final client = QqMusicClient(
      accountApi: account,
      transport: pub,
      coordinator: clock.coordinator(),
    );
    addTearDown(() async {
      client.close();
      account.close();
      await session.close();
    });
    signed.reply = (r) async => accountModuleResponse(r, {}, code: 104403);
    await expectLater(
      client.collectionTracks(
        const QqCatalogItem(QqSearchKind.album, 'creditAlbum', 'Album'),
        offset: 0,
        cancellation: PcmCancellation(),
      ),
      throwsA(
        isA<OnlineException>().having(
          (e) => e.toString(),
          'business error',
          contains('104403'),
        ),
      ),
    );
    expect(signed.requests.single.jsonBody, contains('album'));
    expect(pub.requests, isEmpty);
    expect(session.account, isNotNull);
  });
  test('an explicitly filtered album page is not accepted as an empty or playable album', () {
    expect(
      () => parseQqCollectionPage(
        QqSearchKind.album,
        {
          'meta': {'is_filter': -1},
          'songList': [
            {'songInfo': songJson()},
          ],
        },
        0,
        30,
      ),
      throwsA(
        isA<OnlineException>().having(
          (e) => e.kind,
          'kind',
          OnlineErrorKind.rejected,
        ),
      ),
    );
  });
  test('empty category is not a failed response; an unexpected category or fake MID is not a song', () {
    final data = {
      'body': {
        'singer': {'list': []},
      },
    };
    expect(
      parseQqSearchPage(data, 1, 20, kind: QqSearchKind.singer).hasMore,
      isFalse,
    );
    for (final body in [
      {
        'song': {
          'list': [songJson()],
        },
      },
      {
        'singer': {
          'list': [
            {'singerID': 42, 'singerName': 'no MID'},
          ],
        },
      },
    ]) {
      expect(
        () =>
            parseQqSearchPage({'body': body}, 1, 20, kind: QqSearchKind.singer),
        throwsA(isA<OnlineException>()),
      );
    }
  });
  test(
    'leaving a collection cancels a late public detail without retry',
    () async {
      final started = Completer<void>(),
          late = Completer<QqHttpResponse>(),
          owner = PcmCancellation();
      final pub = FakeQqTransport()
        ..reply = (r) {
          expect(r.cancellation, same(owner));
          started.complete();
          return late.future;
        };
      final client = testClient(pub, TestClock());
      addTearDown(client.close);
      final result = expectLater(
        client.collectionTracks(
          const QqCatalogItem(QqSearchKind.singer, 'abc', 'A'),
          offset: 0,
          cancellation: owner,
        ),
        throwsA(isA<PcmCancelled>()),
      );
      await started.future;
      owner.cancel();
      await result;
      late.complete(moduleResponse({'songlist': []}));
      expect(
        pub.requests.single.jsonBody,
        isNot(contains(qqPublicSearchModule)),
      );
    },
  );
}
