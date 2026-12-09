import 'dart:convert';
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
      'public searches and album tracks stay anonymous with signedIn=$signedIn; other details retain their route',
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
            expect(kind, isNot(QqSearchKind.album));
            expect(
              (r.jsonBody!.entries.singleWhere((e) => e.key != 'comm').value
                  as Map)['method'],
              isNot('DoSearchForQQMusicDesktop'),
            );
            expect(r.cookie, contains('musickey=fixture-key'));
            return accountModuleResponse(r, answer(r.jsonBody!));
          };
          pub.reply = (r) async {
            expect(jsonEncode(r.jsonBody), isNot(contains('fixture-key')));
            expect((r.jsonBody!['comm'] as Map)['uin'], '0');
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
        expect(pub.requests, hasLength(signedIn ? 4 : 6));
        expect(auth.requests, hasLength(signedIn ? 2 : 0));
      },
    );
  }
  test('logged-in album credits and name search use the LX public bodies, actual offset and untouched disc order', () async {
    final session = await signedSession(MemoryQqVault()),
        auth = FakeQqAccountTransport(),
        pub = FakeQqTransport(),
        clock = TestClock();
    final account = QqAccountApi(
      sessions: session,
      transport: auth,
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
    pub.reply = (r) async {
      final slot = r.jsonBody!.entries.singleWhere((e) => e.key != 'comm'),
          rpc = slot.value as Map,
          params = rpc['param'] as Map;
      expect(r.uri.scheme, 'https');
      expect(r.uri.host, 'u.y.qq.com');
      expect(r.uri.queryParameters.keys, ['sign']);
      expect(r.userAgent, 'QQMusic 14090508(android 12)');
      final comm = r.jsonBody!['comm'] as Map;
      expect(comm['uin'], '0');
      expect(comm['tmeLoginType'], 0);
      expect(comm.containsKey('authst'), isFalse);
      expect(jsonEncode(r.jsonBody), isNot(contains('fixture-key')));
      methods.add(rpc['method'] as String);
      Map<String, Object?> data;
      if (slot.key == qqPublicSearchModule) {
        expect(r.uri.path, '/cgi-bin/musics.fcg');
        expect(params['search_type'], 2);
        data = {
          'body': {
            'album': {
              'list': [
                {'albumMID': 'albumA', 'albumName': 'same name'},
              ],
            },
          },
          'meta': {'sum': 1},
        };
      } else {
        expect(r.uri.path, '/cgi-bin/musicu.fcg');
        expect(slot.key, 'req_0');
        expect(rpc['module'], 'music.musichallAlbum.AlbumSongList');
        expect(params, {
          'albumMid': 'albumA',
          'begin': methods.length == 2 ? 0 : 2,
          'num': 2,
        });
        data = {
          'songList': methods.length == 2
              ? [
                  {'songInfo': songJson(mid: 'second')},
                  {'songInfo': songJson(mid: 'first')},
                ]
              : [songJson(mid: 'last')],
          'totalNum': 3,
        };
      }
      return jsonResponse({
        'code': 0,
        slot.key: {'code': 0, 'data': data},
      });
    };
    final album = (await client.search(
      'same name',
      kind: QqSearchKind.album,
    )).items.single;
    final first = await client.collectionTracks(
      album,
      offset: 0,
      size: 2,
      cancellation: PcmCancellation(),
    );
    expect(first.tracks.map((t) => t.mid), ['second', 'first']);
    expect(first.hasMore, isTrue);
    await session.logout();
    final second = await client.collectionTracks(
      album,
      offset: first.nextOffset,
      size: 2,
      cancellation: PcmCancellation(),
    );
    expect(second.tracks.single.mid, 'last');
    expect(second.hasMore, isFalse);
    expect(methods, [
      'DoSearchForQQMusicDesktop',
      'GetAlbumSongList',
      'GetAlbumSongList',
    ]);
    expect(auth.requests, isEmpty);
  });
  test('public album 104403 retains numeric evidence and does not contact or expire the account', () async {
    final session = await signedSession(MemoryQqVault()),
        signed = FakeQqAccountTransport(),
        pub = FakeQqTransport()
          ..reply = (_) async => jsonResponse({
            'code': 0,
            'req_0': {'code': 104403},
          });
    final account = QqAccountApi(sessions: session, transport: signed);
    final client = QqMusicClient(
      transport: pub,
      accountApi: account,
      coordinator: TestClock().coordinator(),
    );
    addTearDown(() async {
      client.close();
      account.close();
      await session.close();
    });
    await expectLater(
      client.collectionTracks(
        const QqCatalogItem(QqSearchKind.album, 'creditAlbum', 'Album'),
        offset: 0,
        cancellation: PcmCancellation(),
      ),
      throwsA(
        isA<OnlineException>().having(
          (e) => e.toString(),
          'reason',
          contains('104403'),
        ),
      ),
    );
    expect(pub.requests, hasLength(1));
    expect(signed.requests, isEmpty);
    expect(session.account?.id, '42');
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
