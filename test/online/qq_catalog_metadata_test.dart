import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_catalog_collection.dart';
import 'package:motif/online/qq/qq_catalog_item.dart';
import 'package:motif/online/qq/qq_catalog_metadata.dart';
import 'package:motif/online/qq/qq_home_parser.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_response_parser.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

void main() {
  const singer = QqCatalogItem(QqSearchKind.singer, 'artistA', 'Artist');
  const album = QqCatalogItem(QqSearchKind.album, 'albumA', 'Album');

  test(
    'biography preserves prose, basic fields, members and other sections',
    () {
      const xml = '''<root><code>0</code><data><info>
      <id>123</id><desc><![CDATA[First<br/>Second &amp; third]]></desc>
      <basic><item><key>地区</key><value>中国</value></item>
        <item><key></key><value>独立资料</value></item></basic>
      <group><member><item><key>姓名</key><value>成员甲</value></item></member>
        <member><item><key>姓名</key><value>成员乙</value></item></member></group>
      <career>真实经历</career>
    </info></data></root>''';
      expect(
        parseQqArtistBiography(xml),
        'First\nSecond & third\n\n基本资料\n\n地区：中国\n\n独立资料'
        '\n\n成员资料\n\n姓名：成员甲\n\n姓名：成员乙\n\n真实经历',
      );
    },
  );

  test('biography rejects nonzero codes, malformed XML and document types', () {
    for (final xml in [
      '<root><code>1</code><info><desc>refused</desc></info></root>',
      '<root>',
      '<!DOCTYPE root [<!ENTITY external SYSTEM "file:///invalid">]>'
          '<root><code>0</code><info><desc>&external;</desc></info></root>',
    ]) {
      expect(
        () => parseQqArtistBiography(xml),
        throwsA(isA<OnlineException>()),
      );
    }
    expect(parseQqArtistBiography('<root><code>0</code></root>'), isEmpty);
  });

  test(
    'playlist prose comes from dirinfo, including explicit empty playlists',
    () {
      for (final parse in [
        (Map<String, Object?> data) =>
            parseQqPlaylistPage(data, offset: 0, size: 30),
        (Map<String, Object?> data) =>
            parseQqCollectionPage(QqSearchKind.playlist, data, 0, 30),
      ]) {
        final page = parse({
          'total_song_num': 0,
          'dirinfo': {'desc': '&lt;p&gt;真实歌单&lt;/p&gt;<br />A &amp; B'},
          'desc': 'wrong location',
        });
        expect(page.description, '真实歌单\n\nA & B');
        expect(page.tracks, isEmpty);
        expect(page.hasMore, isFalse);
        expect(
          parse({
            'songlist': [],
            'dirinfo': {'desc': '<br/>&nbsp;'},
          }).description,
          isNull,
        );
      }
    },
  );

  test(
    'search retains prose and release date as distinct catalog metadata',
    () {
      for (final kind in [QqSearchKind.album, QqSearchKind.playlist]) {
        final page = parseQqSearchPage(
          {
            'body': {
              kind.field: {
                'list': [
                  {
                    if (kind == QqSearchKind.album) ...{
                      'albumMID': 'albumA',
                      'albumName': 'Album',
                    } else ...{
                      'dissid': 42,
                      'dissname': 'Playlist',
                    },
                    'introduction': 'A<br>B',
                    'publish_date': '2026-11-20',
                  },
                ],
              },
            },
          },
          1,
          30,
          kind: kind,
        );
        expect(page.items.single.description, 'A\nB');
        expect(
          page.items.single.publishDate,
          kind == QqSearchKind.album ? '2026-11-20' : isNull,
        );
      }
    },
  );

  test(
    'album detail uses real identity and public transport even when signed in',
    () async {
      final sessions = await signedSession(MemoryQqVault());
      final accountHttp = FakeQqAccountTransport();
      final account = QqAccountApi(sessions: sessions, transport: accountHttp);
      final http = FakeQqTransport();
      final client = QqMusicClient(
        transport: http,
        accountApi: account,
        coordinator: TestClock().coordinator(),
      );
      addTearDown(() async {
        client.close();
        account.close();
        await sessions.close();
      });
      http.reply = (request) async {
        expect(request.uri.host, 'u.y.qq.com');
        final body = request.jsonBody!;
        expect((body['comm'] as Map)['uin'], '0');
        expect(body['req_1'], {
          'module': 'music.musichallAlbum.AlbumInfoServer',
          'method': 'GetAlbumDetail',
          'param': {'albumMid': 'albumA'},
        });
        return moduleResponse({
          'basicInfo': {
            'albumName': 'Server name',
            'desc': '专辑<br/>介绍',
            'publishDate': '2026-10-31',
          },
        });
      };
      final result = await client.collectionMetadata(
        album,
        cancellation: PcmCancellation(),
      );
      expect(result.description, '专辑\n介绍');
      expect(result.publishDate, '2026-10-31');
      expect(accountHttp.requests, isEmpty);
    },
  );

  test(
    'full singer biography has exact query and needs no wiki request',
    () async {
      final http = FakeQqTransport();
      final client = QqMusicClient(
        transport: http,
        coordinator: TestClock().coordinator(),
      );
      addTearDown(client.close);
      http.reply = (request) async {
        expect(request.uri.host, 'c.y.qq.com');
        expect(request.uri.path, '/splcloud/fcgi-bin/fcg_get_singer_desc.fcg');
        expect(request.uri.queryParameters, {
          'singermid': 'artistA',
          'utf8': '1',
          'outCharset': 'utf-8',
          'format': 'xml',
        });
        expect(request.jsonBody, isNull);
        return QqHttpResponse(
          statusCode: 200,
          body: '<root><code>0</code><info><desc>歌手真实资料</desc></info></root>',
        );
      };
      expect(
        (await client.collectionMetadata(
          singer,
          cancellation: PcmCancellation(),
        )).description,
        '歌手真实资料',
      );
      expect(http.requests, hasLength(1));
    },
  );

  test('only successful empty biographies use wiki and preserve every content paragraph', () async {
    final http = FakeQqTransport();
    final client = QqMusicClient(
      transport: http,
      coordinator: TestClock().coordinator(),
    );
    addTearDown(client.close);
    http.reply = (request) async {
      if (request.jsonBody == null) {
        return QqHttpResponse(
          statusCode: 200,
          body: '<root><code>0</code><info><desc> </desc></info></root>',
        );
      }
      expect(request.jsonBody!['req_1'], {
        'module': 'music.UnifiedHomepage.UnifiedHomepageSrv',
        'method': 'GetHomepageTabDetail',
        'param': {
          'SingerMid': 'artistA',
          'IsQueryTabDetail': 1,
          'TabID': 'wiki',
          'PageNum': 0,
          'PageSize': 10,
          'Order': 0,
        },
      });
      expect(request.jsonBody!['comm'], containsPair('ct', 11));
      return moduleResponse({
        'IntroductionTab': {
          'List': [
            {
              'SingerInfoList': [
                {'Content': '第一段<br/>第二行'},
                {'Content': ' '},
              ],
            },
            {
              'SingerInfoList': [
                {'Content': '第三段'},
              ],
            },
          ],
        },
      });
    };
    expect(
      (await client.collectionMetadata(
        singer,
        cancellation: PcmCancellation(),
      )).description,
      '第一段\n第二行\n\n第三段',
    );
    expect(http.requests, hasLength(2));
  });

  test('a refused biography never triggers wiki or a retry', () async {
    final http = FakeQqTransport();
    final client = QqMusicClient(
      transport: http,
      coordinator: TestClock().coordinator(),
    );
    addTearDown(client.close);
    http.reply = (_) async => QqHttpResponse(statusCode: 429, body: '');
    await expectLater(
      client.collectionMetadata(singer, cancellation: PcmCancellation()),
      throwsA(isA<OnlineException>()),
    );
    expect(http.requests, hasLength(1));
  });

  test(
    'leaving metadata cancels the read and suppresses late wiki work',
    () async {
      final response = Completer<QqHttpResponse>();
      final started = Completer<void>();
      final http = FakeQqTransport();
      final client = QqMusicClient(
        transport: http,
        coordinator: TestClock().coordinator(),
      );
      addTearDown(client.close);
      http.reply = (_) {
        started.complete();
        return response.future;
      };
      final owner = PcmCancellation();
      final result = client.collectionMetadata(singer, cancellation: owner);
      final assertion = expectLater(result, throwsA(isA<PcmCancelled>()));
      await started.future;
      owner.cancel();
      response.complete(
        QqHttpResponse(
          statusCode: 200,
          body: '<root><code>0</code><info/></root>',
        ),
      );
      await assertion;
      expect(http.requests.single.cancellation, same(owner));
    },
  );

  test('missing prose is empty and never replaced by release date or invented fields', () {
    expect(
      parseQqCatalogMetadata(QqSearchKind.album, {
        'basicInfo': {
          'publishDate': '2026-10-31',
          'description': 'unsupported',
        },
      }).description,
      isEmpty,
    );
    expect(
      parseQqCatalogMetadata(QqSearchKind.singer, {
        'singer_brief': 'unsupported',
      }).description,
      isEmpty,
    );
    expect(
      () => qqCatalogMetadataRpc(
        const QqCatalogItem(QqSearchKind.playlist, '42', 'P'),
      ),
      throwsArgumentError,
    );
  });
}
