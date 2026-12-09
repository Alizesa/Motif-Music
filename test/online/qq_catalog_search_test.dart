import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_catalog_item.dart';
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
