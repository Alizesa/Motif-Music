import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_catalog_item.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_response_parser.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

TypeMatcher<OnlineException> failure(OnlineErrorKind kind) =>
    isA<OnlineException>().having((error) => error.kind, 'kind', kind);

void main() {
  const singer = QqCatalogItem(QqSearchKind.singer, 'artistA', 'Artist');
  const album = QqCatalogItem(QqSearchKind.album, 'albumA', 'Album');
  const emptyBiography = '<root><code>0</code><info/></root>';

  for (final (source, item) in [
    ('singer biography', singer),
    ('singer wiki', singer),
    ('album introduction', album),
  ]) {
    group(source, () {
      late TestClock clock;
      late FakeQqTransport http;
      late FakeQqAccountTransport signedHttp;
      late QqSessionManager sessions;
      late QqAccountApi account;
      late QqMusicClient client;
      late Future<QqHttpResponse> Function(QqHttpRequest) proseReply;

      setUp(() async {
        clock = TestClock();
        sessions = await signedSession(MemoryQqVault());
        signedHttp = FakeQqAccountTransport();
        account = QqAccountApi(
          sessions: sessions,
          transport: signedHttp,
          coordinator: clock.coordinator(),
        );
        http = FakeQqTransport();
        client = QqMusicClient(
          transport: http,
          accountApi: account,
          coordinator: clock.coordinator(),
          now: clock.now,
        );
        signedHttp.reply = (request) async {
          expect(
            (request.jsonBody!['artist'] as Map)['method'],
            'GetAlbumList',
          );
          return accountModuleResponse(request, {
            'albumList': [
              {'albumMid': album.id, 'albumName': album.title},
            ],
            'total': 1,
          });
        };
        http.reply = (request) async {
          if (request.jsonBody?.containsKey('req_0') == true) {
            return jsonResponse({
              'code': 0,
              'req_0': {
                'code': 0,
                'data': {
                  'songList': [
                    {'songInfo': songJson()},
                  ],
                  'totalNum': 1,
                },
              },
            });
          }
          if (request.jsonBody?.containsKey('lyric') == true) {
            return jsonResponse({
              'code': 0,
              'lyric': {
                'code': 0,
                'data': {'lyric': '[00:01]Synthetic regression line'},
              },
            });
          }
          if (source == 'singer wiki' && request.jsonBody == null) {
            return QqHttpResponse(statusCode: 200, body: emptyBiography);
          }
          return proseReply(request);
        };
      });

      tearDown(() async {
        client.close();
        account.close();
        await sessions.close();
      });

      int getProseReads() => http.requests
          .where((r) => r.jsonBody == null || r.jsonBody!.containsKey('req_1'))
          .length;

      Future<void> openAlbumAndReadLyrics() async {
        final albums = await client.singerAlbums(
          singer,
          offset: 0,
          cancellation: PcmCancellation(),
        );
        final page = await client
            .collectionTracks(
              albums.items.single,
              offset: 0,
              cancellation: PcmCancellation(),
            )
            .timeout(const Duration(seconds: 2));
        expect(page.tracks.single.mid, 'songMid001');
        final lyrics = await client
            .lyrics(page.tracks.single, PcmCancellation())
            .timeout(const Duration(seconds: 2));
        expect(lyrics.lines.single.text, 'Synthetic regression line');
        expect(signedHttp.requests, hasLength(1));
      }

      test(
        'hung prose leaves album songs and uncached lyrics usable',
        () async {
          final started = Completer<void>();
          final reply = Completer<QqHttpResponse>();
          proseReply = (_) {
            started.complete();
            return reply.future;
          };
          final owner = PcmCancellation();
          final pending = expectLater(
            client.collectionMetadata(item, cancellation: owner),
            throwsA(isA<PcmCancelled>()),
          );
          await started.future;
          try {
            await openAlbumAndReadLyrics();
            expect(reply.isCompleted, isFalse);
            expect(owner.cancelled, isFalse);
            expect(getProseReads(), source == 'singer wiki' ? 2 : 1);
          } finally {
            owner.cancel();
            reply.complete(
              QqHttpResponse(statusCode: 200, body: emptyBiography),
            );
            await pending;
          }
        },
      );

      for (final refusal in ['HTTP 403', 'business rejection']) {
        test(
          '$refusal leaves album songs and uncached lyrics usable',
          () async {
            proseReply = (_) async => refusal == 'HTTP 403'
                ? QqHttpResponse(statusCode: 403, body: '')
                : source == 'singer biography'
                ? QqHttpResponse(
                    statusCode: 200,
                    body: '<root><code>104403</code></root>',
                  )
                : moduleResponse({}, code: 104403);
            await expectLater(
              client.collectionMetadata(item, cancellation: PcmCancellation()),
              throwsA(
                failure(OnlineErrorKind.rejected).having(
                  (error) => error.retryAt,
                  'no global cooldown',
                  isNull,
                ),
              ),
            );
            await openAlbumAndReadLyrics();
            expect(getProseReads(), source == 'singer wiki' ? 2 : 1);
          },
        );
      }

      for (final (code, isHttp) in [
        (429, true),
        (503, true),
        (429, false),
        (100001, false),
        (104604, false),
      ]) {
        test(
          '${isHttp ? 'HTTP' : 'business'} limit $code still pauses every public read',
          () async {
            proseReply = (_) async => isHttp
                ? QqHttpResponse(statusCode: code, body: '', retryAfter: '180')
                : source == 'singer biography'
                ? QqHttpResponse(
                    statusCode: 200,
                    body: '<root><code>$code</code></root>',
                  )
                : moduleResponse({}, code: code);
            final cooldown = Duration(seconds: isHttp ? 180 : 60);
            final limited = isA<OnlineException>()
                .having((e) => e.kind, 'kind', OnlineErrorKind.rateLimited)
                .having(
                  (e) => e.retryAt?.difference(clock.now()),
                  'remaining cooldown',
                  cooldown,
                );
            await expectLater(
              client.collectionMetadata(item, cancellation: PcmCancellation()),
              throwsA(limited),
            );
            final reads = http.requests.length;
            await expectLater(
              client.collectionTracks(
                album,
                offset: 0,
                cancellation: PcmCancellation(),
              ),
              throwsA(limited),
            );
            await expectLater(
              client.lyrics(parseQqTrack(songJson()), PcmCancellation()),
              throwsA(limited),
            );
            await expectLater(
              client.collectionMetadata(item, cancellation: PcmCancellation()),
              throwsA(limited),
            );
            expect(http.requests, hasLength(reads));
            expect(getProseReads(), source == 'singer wiki' ? 2 : 1);
          },
        );
      }
    });
  }
}
