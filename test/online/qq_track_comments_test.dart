import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_music_client.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/online/qq/qq_track_comments.dart';

import 'online_fakes.dart';
import 'qq_auth_fakes.dart';

QqTrack track({int? songId = 42, String mid = 'songMid001'}) => QqTrack(
  mid: mid,
  songId: songId,
  title: 'Song',
  artists: const ['Artist'],
  album: '',
);

Map<String, Object?> row(String id) => {
  'rootcommentid': id,
  'commentid': id,
  'rootcommentnick': '@Listener',
  'rootcommentcontent': r'A &amp; B\n[em]e400823[/em]',
  'praisenum': '12',
  'time': 1767000000,
};
Map<String, Object?> response({int total = 1, List<Object?>? rows}) => {
  'code': 0,
  'comment': {
    'commenttotal': total,
    'commentlist': rows ?? [row('1')],
  },
};
Map<String, Object?> hotRow(String id) => {
  'SeqNo': id,
  'CmId': 'comment$id',
  'Nick': '@Hot listener',
  'Content': r'Hot &amp; new\n[em]e400823[/em]',
  'Avatar': 'http://images.example/avatar',
  'Pic': '//images.example/picture',
  'PraiseNum': 23,
  'PubTime': 1767000000,
};
Map<String, Object?> hotResponse({int total = 1, List<Object?>? rows}) => {
  'code': 0,
  'req': {
    'code': 0,
    'data': {
      'CommentList': {
        'Total': total,
        'Comments': rows ?? [hotRow('1')],
      },
    },
  },
};
Matcher malformed() => isA<OnlineException>().having(
  (error) => error.kind,
  'kind',
  OnlineErrorKind.malformedResponse,
);

void main() {
  test('LX hot request preserves exact anonymous JSON, headers and page', () {
    final cancellation = PcmCancellation();
    final request = qqTrackCommentsRequest(
      42,
      page: 3,
      sort: QqTrackCommentSort.hot,
      cancellation: cancellation,
    );
    expect(request.uri.toString(), 'https://u.y.qq.com/cgi-bin/musicu.fcg');
    expect(request.cancellation, same(cancellation));
    expect(request.formBody, isNull);
    expect(request.origin, 'https://y.qq.com');
    expect(request.referer, 'https://y.qq.com/');
    expect(
      request.userAgent,
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/113.0.0.0 Safari/537.36 Edg/113.0.0.0',
    );
    expect(request.jsonBody, {
      'comm': {
        'cv': 4747474,
        'ct': 24,
        'format': 'json',
        'inCharset': 'utf-8',
        'outCharset': 'utf-8',
        'notice': 0,
        'platform': 'yqq.json',
        'needNewCode': 1,
        'uin': 0,
      },
      'req': {
        'module': 'music.globalComment.CommentRead',
        'method': 'GetHotCommentList',
        'param': {
          'BizType': 1,
          'BizId': '42',
          'LastCommentSeqNo': '',
          'PageSize': 20,
          'PageNum': 2,
          'HotType': 1,
          'WithAirborne': 0,
          'PicEnable': 1,
        },
      },
    });
    for (final page in [0, 501]) {
      expect(
        () => qqTrackCommentsRequest(
          42,
          page: page,
          sort: QqTrackCommentSort.hot,
          cancellation: cancellation,
        ),
        throwsArgumentError,
      );
    }
  });

  test('hot fields include picture-only comments and replies without stripping nicknames', () {
    final payload = hotResponse(
      total: 42,
      rows: [
        {
          ...hotRow('1'),
          'Content': '',
          'SubComments': [hotRow('2')],
        },
        hotRow('1'),
      ],
    );
    final result = parseQqTrackCommentPage(
      payload,
      2,
      sort: QqTrackCommentSort.hot,
    );
    expect(result.total, 42);
    expect(result.page, 2);
    expect(result.hasMore, isTrue);
    final comment = result.comments.single;
    expect(comment.id, '1_comment1');
    expect(comment.author, '@Hot listener');
    expect(comment.text, isEmpty);
    expect(comment.avatar, Uri.https('images.example', '/avatar'));
    expect(comment.images, [Uri.https('images.example', '/picture')]);
    expect(comment.likes, 23);
    expect(
      comment.publishedAt,
      DateTime.fromMillisecondsSinceEpoch(1767000000000, isUtc: true),
    );
    final reply = comment.replies.single;
    expect(reply.id, 'sub_2_comment2');
    expect(reply.text, 'Hot & new\n[表情]');
    expect(reply.images, comment.images);
    expect(reply.avatar, comment.avatar);
    expect(() => comment.images.clear(), throwsUnsupportedError);
  });

  test(
    'hot count is independent; missing data and invalid picture-only rows fail',
    () {
      final empty = parseQqTrackCommentPage(
        hotResponse(total: 0, rows: []),
        1,
        sort: QqTrackCommentSort.hot,
      );
      expect(empty.total, 0);
      expect(empty.comments, isEmpty);
      expect(empty.hasMore, isFalse);
      for (final payload in [
        response(),
        hotResponse(total: -1),
        hotResponse(total: 1, rows: []),
        hotResponse(total: 0),
        hotResponse(rows: [null]),
        hotResponse(
          rows: [
            {...hotRow('1'), 'Content': '', 'Pic': 'file:///picture'},
          ],
        ),
      ]) {
        expect(
          () =>
              parseQqTrackCommentPage(payload, 1, sort: QqTrackCommentSort.hot),
          throwsA(malformed()),
        );
      }
      for (final raw in [
        'file:///face',
        'https://user:secret@images.example/face',
        'javascript:bad',
        'https://images.example/face#fragment',
      ]) {
        final parsed = parseQqTrackCommentPage(
          hotResponse(
            rows: [
              {...hotRow('1'), 'Avatar': raw, 'Pic': raw},
            ],
          ),
          1,
          sort: QqTrackCommentSort.hot,
        ).comments.single;
        expect(parsed.avatar, isNull);
        expect(parsed.images, isEmpty);
      }
    },
  );

  test(
    'latest avatars stay with their actual reply and leave input unchanged',
    () {
      final payload = {...row('1'), 'avatarurl': 'http://images.example/root'};
      final first = {
        'subcommentid': '2',
        'replynick': '@Reply',
        'subcommentcontent': 'reply',
        'avatarurl': 'https://images.example/old',
      };
      final conversation = {
        ...row('1'),
        'commentid': '2',
        'avatarurl': '//images.example/reply',
        'middlecommentcontent': [
          first,
          {
            'subcommentid': '3',
            'replynick': '@Other',
            'subcommentcontent': 'other',
            'avatarurl': 'https://images.example/other',
          },
        ],
      };
      final root = parseQqTrackCommentPage(
        response(rows: [payload]),
        1,
      ).comments.single;
      expect(root.avatar, Uri.https('images.example', '/root'));
      final parsed = parseQqTrackCommentPage(
        response(rows: [conversation]),
        1,
      ).comments.single;
      expect(parsed.avatar, isNull);
      expect(parsed.replies.map((r) => r.avatar?.path), ['/other', '/reply']);
      expect(conversation['avatarurl'], '//images.example/reply');
      expect(first['avatarurl'], 'https://images.example/old');
    },
  );

  test('LX POST form uses numeric song ID and zero-based pages over HTTPS', () {
    final cancellation = PcmCancellation();
    final request = qqTrackCommentsRequest(
      42,
      page: 2,
      cancellation: cancellation,
    );
    expect(
      request.uri.toString(),
      'https://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg',
    );
    expect(request.cancellation, same(cancellation));
    expect(
      request.userAgent,
      'Mozilla/5.0 (compatible; MSIE 9.0; Windows NT 6.1; WOW64; Trident/5.0)',
    );
    expect(request.jsonBody, isNull);
    expect(request.formBody, {
      'uin': '0',
      'format': 'json',
      'cid': '205360772',
      'reqtype': '2',
      'biztype': '1',
      'topid': '42',
      'cmd': '8',
      'needmusiccrit': '1',
      'pagenum': '1',
      'pagesize': '20',
    });
    for (final page in [0, 501]) {
      expect(
        () =>
            qqTrackCommentsRequest(42, page: page, cancellation: cancellation),
        throwsArgumentError,
      );
    }
    expect(
      () => qqTrackCommentsRequest(0, cancellation: cancellation),
      throwsArgumentError,
    );
  });

  test(
    'total and raw-page cursor, text, dates, likes and nested conversation',
    () {
      final replyRow = {
        ...row('10'),
        'commentid': '12',
        'middlecommentcontent': [
          {
            'subcommentid': '12',
            'replynick': '@Second',
            'subcommentcontent': 'second',
          },
          {
            'subcommentid': '11',
            'replynick': '@First',
            'subcommentcontent': 'first',
          },
        ],
      };
      final page = parseQqTrackCommentPage(
        response(total: 45, rows: [row('1'), row('1'), replyRow, null]),
        2,
      );
      expect(page.total, 45);
      expect(page.page, 2);
      expect(page.hasMore, isTrue);
      expect(page.comments.length, 2);
      expect(page.comments.first.author, 'Listener');
      expect(page.comments.first.text, 'A & B\n[表情]');
      expect(page.comments.first.likes, 12);
      expect(page.comments.first.publishedAt?.isUtc, isTrue);
      final conversation = page.comments.last;
      expect(conversation.likes, isNull);
      expect(conversation.publishedAt, isNull);
      expect(conversation.replies.map((reply) => reply.author), [
        'First',
        'Second',
      ]);
      expect(conversation.replies.first.publishedAt, isNull);
      expect(conversation.replies.last.likes, 12);
      expect(conversation.replies.last.publishedAt, isNotNull);
      expect(
        (replyRow['middlecommentcontent'] as List).first['subcommentid'],
        '12',
      );
    },
  );

  test('genuine empty, last page and pagination cap', () {
    final empty = parseQqTrackCommentPage(response(total: 0, rows: []), 1);
    expect(empty.comments, isEmpty);
    expect(empty.total, 0);
    expect(empty.hasMore, isFalse);
    expect(parseQqTrackCommentPage(response(total: 1), 1).hasMore, isFalse);
    expect(
      parseQqTrackCommentPage(response(total: 20000), 500).hasMore,
      isFalse,
    );
  });

  test('malformed endpoints never become an empty list or a zero badge', () {
    for (final payload in <Map<String, Object?>>[
      {},
      {'comment': {}},
      {
        'comment': {'commenttotal': 'bad', 'commentlist': []},
      },
      {
        'comment': {'commenttotal': -1, 'commentlist': []},
      },
      response(total: 1, rows: []),
      response(total: 0),
      response(
        rows: [
          null,
          {'commentid': '1'},
        ],
      ),
      response(rows: List.filled(21, row('1'))),
    ]) {
      expect(() => parseQqTrackCommentPage(payload, 1), throwsA(malformed()));
    }
  });

  test(
    'public client routes exact songId, never MID, and does not cache comments',
    () async {
      final transport = FakeQqTransport();
      final client = QqMusicClient(
        transport: transport,
        coordinator: TestClock().coordinator(),
      );
      addTearDown(client.close);
      transport.reply = (_) async => jsonResponse(response());
      for (var i = 0; i < 2; i++) {
        final result = await client.trackComments(
          track(),
          cancellation: PcmCancellation(),
        );
        expect(result.total, 1);
      }
      expect(transport.requests.length, 2);
      expect(transport.requests.first.formBody?['topid'], '42');
      expect(transport.requests.first.jsonBody, isNull);
    },
  );

  test(
    'missing numeric ID resolves exact MID before comment request',
    () async {
      final transport = FakeQqTransport();
      final client = QqMusicClient(
        transport: transport,
        coordinator: TestClock().coordinator(),
      );
      addTearDown(client.close);
      transport.reply = (request) async {
        if (request.formBody != null) return jsonResponse(response());
        final requestBody = request.jsonBody!;
        final rpc = requestBody['req_1'] as Map;
        expect(rpc['module'], 'music.pf_song_detail_svr');
        expect((rpc['param'] as Map)['song_mid'], 'songMid001');
        return jsonResponse({
          'code': 0,
          'req_1': {
            'code': 0,
            'data': {'track_info': songJson()},
          },
        });
      };
      final result = await client.trackComments(
        track(songId: null),
        cancellation: PcmCancellation(),
      );
      expect(result.total, 1);
      expect(transport.requests.length, 2);
      expect(transport.requests.last.formBody?['topid'], '42');
    },
  );

  for (final sort in QqTrackCommentSort.values) {
    for (final songId in <int?>[42, null]) {
      for (final refused in [false, true]) {
        test(
          'signed-in $sort comments stay anonymous with songId=$songId, refused=$refused',
          () async {
            final sessions = await signedSession(
              MemoryQqVault(),
              id: '987654321',
            );
            final accountHttp = FakeQqAccountTransport();
            accountHttp.reply = (_) async =>
                fail('Comments used account transport');
            final account = QqAccountApi(
              sessions: sessions,
              transport: accountHttp,
            );
            final transport = FakeQqTransport();
            final client = QqMusicClient(
              transport: transport,
              accountApi: account,
              coordinator: TestClock().coordinator(),
            );
            addTearDown(() async {
              client.close();
              account.close();
              await sessions.close();
            });
            transport.reply = (request) async {
              if (request.formBody case final form?) {
                expect(form['uin'], '0');
                expect(form['topid'], '42');
                return jsonResponse(refused ? {'code': 403} : response());
              }
              final body = request.jsonBody!;
              if (sort == QqTrackCommentSort.hot && body.containsKey('req')) {
                expect((body['comm'] as Map)['uin'], 0);
                expect(((body['req'] as Map)['param'] as Map)['BizId'], '42');
                return jsonResponse(
                  refused
                      ? {
                          'code': 0,
                          'req': {'code': 403},
                        }
                      : hotResponse(),
                );
              }
              expect((body['comm'] as Map)['uin'], '0');
              expect(
                (body['req_1'] as Map)['module'],
                'music.pf_song_detail_svr',
              );
              return moduleResponse({'track_info': songJson()});
            };
            expect(sessions.snapshot.credential, isNotNull);
            final pending = client.trackComments(
              track(songId: songId),
              sort: sort,
              cancellation: PcmCancellation(),
            );
            if (refused) {
              await expectLater(
                pending,
                throwsA(
                  isA<OnlineException>().having(
                    (error) => error.kind,
                    'kind',
                    OnlineErrorKind.rejected,
                  ),
                ),
              );
            } else {
              expect((await pending).total, 1);
            }
            expect(transport.requests, hasLength(songId == null ? 2 : 1));
            expect(accountHttp.requests, isEmpty);
            expect(sessions.snapshot.credential, isNotNull);
          },
        );
      }
    }
  }

  test('cancelled metadata reply never starts a comment request', () async {
    final transport = FakeQqTransport();
    final client = QqMusicClient(
      transport: transport,
      coordinator: TestClock().coordinator(),
    );
    addTearDown(client.close);
    final pending = Completer<void>();
    transport.reply = (_) async {
      await pending.future;
      return jsonResponse({
        'code': 0,
        'req_1': {
          'code': 0,
          'data': {'track_info': songJson()},
        },
      });
    };
    final cancellation = PcmCancellation();
    final future = client.trackComments(
      track(songId: null),
      cancellation: cancellation,
    );
    await Future<void>.delayed(Duration.zero);
    final cancelled = expectLater(future, throwsA(isA<PcmCancelled>()));
    cancellation.cancel();
    pending.complete();
    await cancelled;
    expect(transport.requests.length, 1);
    expect(transport.requests.single.cancellation, same(cancellation));
  });

  test('server refusal and malformed response are explicit failures', () async {
    for (final payload in [
      {'code': 403},
      {'code': 0, 'comment': null},
    ]) {
      final transport = FakeQqTransport();
      final client = QqMusicClient(
        transport: transport,
        coordinator: TestClock().coordinator(),
      );
      addTearDown(client.close);
      transport.reply = (_) async => jsonResponse(payload);
      await expectLater(
        client.trackComments(track(), cancellation: PcmCancellation()),
        throwsA(isA<OnlineException>()),
      );
      expect(transport.requests.length, 1);
    }
  });
}
