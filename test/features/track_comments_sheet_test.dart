import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/features/player/track_comments_sheet.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/online/qq/qq_track_comments.dart';

QqTrack track(String mid) => QqTrack(
  mid: mid,
  songId: 42,
  title: mid,
  artists: const ['Artist'],
  album: '',
);

QqTrackCommentPage page(
  String id, {
  int number = 1,
  int total = 1,
  bool more = false,
}) => QqTrackCommentPage(
  comments: [QqTrackComment(id: id, author: 'Listener', text: 'comment $id')],
  total: total,
  page: number,
  hasMore: more,
);

void main() {
  test('song changes cancel and isolate both count and comments', () async {
    final pending = <String, Completer<QqTrackCommentPage>>{};
    final tokens = <String, PcmCancellation>{};
    Future<QqTrackCommentPage> loader(
      QqTrack track, {
      int page = 1,
      QqTrackCommentSort sort = QqTrackCommentSort.latest,
      required PcmCancellation cancellation,
    }) {
      tokens[track.mid] = cancellation;
      return (pending[track.mid] = Completer<QqTrackCommentPage>()).future;
    }

    final controller = TrackCommentsController(
      track: track('old'),
      loadPage: loader,
    );
    addTearDown(controller.dispose);
    final old = controller.load();
    controller.setTrack(track('new'), loader);
    expect(tokens['old']!.cancelled, isTrue);
    expect(controller.total, isNull);
    pending['new']!.complete(page('new', total: 7));
    await Future<void>.delayed(Duration.zero);
    pending['old']!.complete(page('old', total: 99));
    await old;
    expect(controller.total, 7);
    expect(controller.comments.single.id, 'new');
    expect(controller.error, isNull);
  });

  test(
    'pagination deduplicates rows and a broken next page preserves loaded rows',
    () async {
      var fail = true;
      final controller = TrackCommentsController(
        track: track('song'),
        loadPage:
            (
              track, {
              int page = 1,
              QqTrackCommentSort sort = QqTrackCommentSort.latest,
              required cancellation,
            }) async {
              if (page == 1) {
                return QqTrackCommentPage(
                  comments: const [
                    QqTrackComment(id: '1', author: 'A', text: 'first'),
                  ],
                  total: 40,
                  page: 1,
                  hasMore: true,
                );
              }
              if (fail) throw const OnlineException(OnlineErrorKind.transport);
              return QqTrackCommentPage(
                comments: const [
                  QqTrackComment(id: '1', author: 'A', text: 'duplicate'),
                  QqTrackComment(id: '2', author: 'B', text: 'second'),
                ],
                total: 40,
                page: 2,
                hasMore: false,
              );
            },
      );
      addTearDown(controller.dispose);
      await controller.load();
      await controller.load();
      expect(controller.comments.single.id, '1');
      expect(controller.total, 40);
      expect(controller.error, contains('评论加载失败'));
      fail = false;
      await controller.retry();
      expect(controller.comments.map((item) => item.id), ['1', '2']);
      expect(controller.hasMore, isFalse);
      expect(controller.error, isNull);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('badge and sheet share a page in $brightness theme', (
      tester,
    ) async {
      var calls = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Scaffold(
            body: Center(
              child: TrackCommentsButton(
                track: track('song'),
                loadPage:
                    (
                      track, {
                      int page = 1,
                      QqTrackCommentSort sort = QqTrackCommentSort.latest,
                      required cancellation,
                    }) async {
                      calls++;
                      return QqTrackCommentPage(
                        comments: const [
                          QqTrackComment(
                            id: '1',
                            author: 'Listener',
                            text: 'A visible comment',
                            replies: [
                              QqTrackComment(
                                id: 'reply',
                                author: 'Another',
                                text: 'A visible reply',
                              ),
                            ],
                          ),
                        ],
                        total: 17,
                        page: 1,
                        hasMore: false,
                      );
                    },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('17'), findsOneWidget);
      expect(find.text('评论'), findsOneWidget);
      expect(tester.getSize(find.byType(TrackCommentsButton)).height, 68);
      await tester.tap(find.byIcon(Icons.chat_bubble_outline_rounded));
      await tester.pumpAndSettle();
      expect(find.text('评论 · 17'), findsOneWidget);
      expect(find.text('A visible comment'), findsOneWidget);
      expect(calls, 1);
      await tester.tap(find.text('查看 1 条回复'));
      await tester.pumpAndSettle();
      expect(find.text('A visible reply'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'unavailable API shows an explicit error and waits for manual retry',
    (tester) async {
      var calls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TrackCommentsSheet(
              track: track('song'),
              loadPage:
                  (
                    track, {
                    int page = 1,
                    QqTrackCommentSort sort = QqTrackCommentSort.latest,
                    required cancellation,
                  }) async {
                    calls++;
                    throw const OnlineException(OnlineErrorKind.rejected);
                  },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('评论 · —'), findsOneWidget);
      expect(find.text('评论接口暂不可用，来源拒绝了请求。'), findsOneWidget);
      expect(find.text('还没有评论'), findsNothing);
      await tester.pump(const Duration(seconds: 30));
      expect(calls, 1);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(calls, 2);
    },
  );

  testWidgets('only a genuine empty response displays zero and empty state', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TrackCommentsSheet(
            track: track('song'),
            loadPage:
                (
                  track, {
                  int page = 1,
                  QqTrackCommentSort sort = QqTrackCommentSort.latest,
                  required cancellation,
                }) async => const QqTrackCommentPage(
                  comments: [],
                  total: 0,
                  page: 1,
                  hasMore: false,
                ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('评论 · 0'), findsOneWidget);
    expect(find.text('还没有评论'), findsOneWidget);
  });

  testWidgets(
    'an open modal follows song changes and cancels pagination when closed',
    (tester) async {
      late StateSetter update;
      var current = track('old');
      PcmCancellation? token;
      Future<QqTrackCommentPage> loader(
        QqTrack song, {
        int page = 1,
        QqTrackCommentSort sort = QqTrackCommentSort.latest,
        required PcmCancellation cancellation,
      }) async {
        if (page == 2) {
          token = cancellation;
          return Completer<QqTrackCommentPage>().future;
        }
        return QqTrackCommentPage(
          comments: [
            QqTrackComment(
              id: song.mid,
              author: 'Listener',
              text: 'from ${song.mid}',
            ),
          ],
          total: song.mid == 'old' ? 5 : 40,
          page: 1,
          hasMore: song.mid != 'old',
        );
      }

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Scaffold(
                body: Center(
                  child: TrackCommentsButton(track: current, loadPage: loader),
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.chat_bubble_outline_rounded));
      await tester.pumpAndSettle();
      expect(find.text('from old'), findsOneWidget);
      update(() => current = track('new'));
      await tester.pumpAndSettle();
      expect(find.text('from old'), findsNothing);
      expect(find.text('from new'), findsOneWidget);
      expect(find.text('评论 · 40'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('加载更多评论'));
      await tester.pump();
      expect(token?.cancelled, isFalse);
      await tester.tap(find.byTooltip('关闭评论'));
      await tester.pumpAndSettle();
      expect(token?.cancelled, isTrue);
    },
  );

  testWidgets('local track has unknown count and a disabled button', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: TrackCommentsButton(track: null, loadPage: null)),
      ),
    );
    expect(find.text('—'), findsOneWidget);
    expect(
      tester.widget<IconButton>(find.byType(IconButton)).onPressed,
      isNull,
    );
    expect(find.byTooltip('本地歌曲没有在线歌曲 ID，暂不支持评论'), findsOneWidget);
  });

  testWidgets('closing a standalone panel cancels its request', (tester) async {
    PcmCancellation? token;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TrackCommentsSheet(
            track: track('song'),
            loadPage:
                (
                  track, {
                  int page = 1,
                  QqTrackCommentSort sort = QqTrackCommentSort.latest,
                  required cancellation,
                }) {
                  token = cancellation;
                  return Completer<QqTrackCommentPage>().future;
                },
          ),
        ),
      ),
    );
    await tester.pumpWidget(const SizedBox());
    expect(token?.cancelled, isTrue);
  });
}
