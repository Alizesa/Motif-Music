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
  test(
    'feeds paginate and retry independently without replacing the latest badge',
    () async {
      final calls = <(QqTrackCommentSort, int)>[];
      var rejectHot = true;
      final controller = TrackCommentsController(
        track: track('song'),
        loadPage:
            (
              song, {
              int page = 1,
              QqTrackCommentSort sort = QqTrackCommentSort.latest,
              required cancellation,
            }) async {
              calls.add((sort, page));
              if (sort == QqTrackCommentSort.hot && page == 2 && rejectHot) {
                throw const OnlineException(OnlineErrorKind.transport);
              }
              return QqTrackCommentPage(
                comments: [
                  const QqTrackComment(
                    id: 'shared',
                    author: 'A',
                    text: 'shared ID across feeds',
                  ),
                  if (page == 2)
                    QqTrackComment(
                      id: '${sort.name}2',
                      author: 'B',
                      text: 'second page',
                    ),
                ],
                total: sort == QqTrackCommentSort.hot ? 25 : 50,
                page: page,
                hasMore: page == 1,
              );
            },
      );
      addTearDown(controller.dispose);
      await Future.wait([
        controller.load(),
        controller.load(sort: QqTrackCommentSort.hot),
      ]);
      expect(controller.total, 50);
      final hot = controller.feed(QqTrackCommentSort.hot);
      expect(hot.total, 25);
      await controller.load(sort: QqTrackCommentSort.hot);
      expect(hot.error, isNotNull);
      expect(hot.comments.single.id, 'shared');
      await controller.load();
      expect(controller.comments.map((c) => c.id), ['shared', 'latest2']);
      expect(controller.error, isNull);
      expect(hot.error, isNotNull);
      rejectHot = false;
      await controller.retry(sort: QqTrackCommentSort.hot);
      expect(hot.comments.map((c) => c.id), ['shared', 'hot2']);
      expect(hot.error, isNull);
      expect(controller.total, 50);
      expect(calls, [
        (QqTrackCommentSort.latest, 1),
        (QqTrackCommentSort.hot, 1),
        (QqTrackCommentSort.hot, 2),
        (QqTrackCommentSort.latest, 2),
        (QqTrackCommentSort.hot, 2),
      ]);
    },
  );

  test(
    'song changes and panel close cancel both feeds and isolate late replies',
    () async {
      final pending =
          <(String, QqTrackCommentSort), Completer<QqTrackCommentPage>>{};
      final tokens = <(String, QqTrackCommentSort), PcmCancellation>{};
      Future<QqTrackCommentPage> loader(
        QqTrack song, {
        int page = 1,
        QqTrackCommentSort sort = QqTrackCommentSort.latest,
        required PcmCancellation cancellation,
      }) {
        tokens[(song.mid, sort)] = cancellation;
        return (pending[(song.mid, sort)] = Completer<QqTrackCommentPage>())
            .future;
      }

      final controller = TrackCommentsController(
        track: track('old'),
        loadPage: loader,
      );
      addTearDown(controller.dispose);
      final old = Future.wait([
        controller.load(),
        controller.load(sort: QqTrackCommentSort.hot),
      ]);
      controller.setTrack(track('new'), loader);
      final newHot = controller.load(sort: QqTrackCommentSort.hot);
      for (final sort in QqTrackCommentSort.values) {
        expect(tokens[('old', sort)]!.cancelled, isTrue);
        expect(controller.feed(sort).total, isNull);
        pending[('old', sort)]!.complete(page('old', total: 99));
      }
      await old;
      expect(controller.total, isNull);
      controller.cancelPending();
      for (final sort in QqTrackCommentSort.values) {
        expect(tokens[('new', sort)]!.cancelled, isTrue);
        pending[('new', sort)]!.complete(page('cancelled', total: 80));
      }
      await newHot;
      await Future<void>.delayed(Duration.zero);
      for (final sort in QqTrackCommentSort.values) {
        expect(controller.feed(sort).comments, isEmpty);
        expect(controller.feed(sort).error, isNull);
      }
      final restarted = controller.load(sort: QqTrackCommentSort.hot);
      pending[('new', QqTrackCommentSort.hot)]!.complete(page('hot', total: 3));
      await restarted;
      expect(controller.feed(QqTrackCommentSort.hot).total, 3);
      expect(controller.total, isNull);
    },
  );

  testWidgets('tabs and swipes preserve independent pages and totals', (
    tester,
  ) async {
    final calls = <(QqTrackCommentSort, int)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TrackCommentsSheet(
            track: track('song'),
            loadPage:
                (
                  song, {
                  int page = 1,
                  QqTrackCommentSort sort = QqTrackCommentSort.latest,
                  required cancellation,
                }) async {
                  calls.add((sort, page));
                  return QqTrackCommentPage(
                    comments: [
                      QqTrackComment(
                        id: '$page',
                        author: 'Listener',
                        text: '${sort.name} page $page',
                      ),
                    ],
                    total: sort == QqTrackCommentSort.hot ? 30 : 50,
                    page: page,
                    hasMore: page == 1,
                  );
                },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('hot page 1'), findsOneWidget);
    expect(find.text('latest page 1'), findsNothing);
    expect(find.text('热门 · 30'), findsOneWidget);
    expect(find.text('最新 · 50'), findsOneWidget);
    expect(find.text('评论 · 50'), findsOneWidget);
    await tester.tap(find.text('加载更多评论'));
    await tester.pumpAndSettle();
    expect(find.text('hot page 2'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('comments-tab-latest')));
    await tester.pumpAndSettle();
    expect(find.text('latest page 1'), findsOneWidget);
    expect(find.text('hot page 1'), findsNothing);
    await tester.tap(find.text('加载更多评论'));
    await tester.pumpAndSettle();
    expect(find.text('latest page 2'), findsOneWidget);
    await tester.drag(find.byType(TabBarView), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.text('hot page 2'), findsOneWidget);
    expect(find.text('latest page 2'), findsNothing);
    expect(
      calls
          .where((call) => call.$1 == QqTrackCommentSort.hot)
          .map((call) => call.$2),
      [1, 2],
    );
    expect(
      calls
          .where((call) => call.$1 == QqTrackCommentSort.latest)
          .map((call) => call.$2),
      [1, 2],
    );
  });

  testWidgets(
    'each tab restores its scroll position and song changes reset both',
    (tester) async {
      late StateSetter update;
      var current = track('old');
      Future<QqTrackCommentPage> loader(
        QqTrack song, {
        int page = 1,
        QqTrackCommentSort sort = QqTrackCommentSort.latest,
        required PcmCancellation cancellation,
      }) async => QqTrackCommentPage(
        comments: List.generate(
          20,
          (index) => QqTrackComment(
            id: '$index',
            author: 'Listener',
            text: '${song.mid} ${sort.name} $index',
          ),
        ),
        total: 20,
        page: page,
        hasMore: false,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Scaffold(
                body: TrackCommentsSheet(track: current, loadPage: loader),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView), const Offset(0, -450));
      await tester.pumpAndSettle();
      final hotOffset = tester
          .widget<ListView>(find.byType(ListView))
          .controller!
          .offset;
      expect(hotOffset, greaterThan(0));
      await tester.tap(find.byKey(const ValueKey('comments-tab-latest')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ListView>(find.byType(ListView)).controller!.offset,
        0,
      );
      await tester.drag(find.byType(ListView), const Offset(0, -250));
      await tester.pumpAndSettle();
      final latestOffset = tester
          .widget<ListView>(find.byType(ListView))
          .controller!
          .offset;
      await tester.tap(find.byKey(const ValueKey('comments-tab-hot')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ListView>(find.byType(ListView)).controller!.offset,
        hotOffset,
      );
      await tester.tap(find.byKey(const ValueKey('comments-tab-latest')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ListView>(find.byType(ListView)).controller!.offset,
        latestOffset,
      );
      update(() => current = track('new'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ListView>(find.byType(ListView)).controller!.offset,
        0,
      );
      expect(find.text('new latest 0'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('comments-tab-hot')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ListView>(find.byType(ListView)).controller!.offset,
        0,
      );
      expect(find.text('new hot 0'), findsOneWidget);
    },
  );

  for (final sort in QqTrackCommentSort.values) {
    testWidgets(
      'reply expansion stays with each comment after scrolling in ${sort.name}',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TrackCommentsSheet(
                track: track('song'),
                loadPage:
                    (
                      song, {
                      int page = 1,
                      QqTrackCommentSort sort = QqTrackCommentSort.latest,
                      required cancellation,
                    }) async => QqTrackCommentPage(
                      comments: List.generate(
                        20,
                        (index) => QqTrackComment(
                          id: '$index',
                          author: 'Listener',
                          text: '${sort.name} comment $index',
                          replies: [
                            QqTrackComment(
                              id: 'reply-$index',
                              author: 'Reply author',
                              text: '${sort.name} reply $index',
                            ),
                          ],
                        ),
                      ),
                      total: 20,
                      page: page,
                      hasMore: false,
                    ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (sort != QqTrackCommentSort.hot) {
          await tester.tap(find.byKey(ValueKey('comments-tab-${sort.name}')));
          await tester.pumpAndSettle();
        }

        Finder repliesToggle(int index) => find.descendant(
          of: find.byKey(ValueKey('$index')),
          matching: find.text('查看 1 条回复'),
        );
        Future<void> scrollTo(int index, double delta) async {
          await tester.scrollUntilVisible(
            find.text('${sort.name} comment $index'),
            delta,
            scrollable: find.descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            ),
          );
          await tester.pumpAndSettle();
        }

        expect(find.text('${sort.name} reply 0'), findsNothing);
        await tester.tap(repliesToggle(0));
        await tester.pumpAndSettle();
        expect(find.text('${sort.name} reply 0'), findsOneWidget);

        await scrollTo(15, 400);
        expect(find.text('${sort.name} comment 0'), findsNothing);
        expect(find.text('${sort.name} reply 15'), findsNothing);
        await tester.tap(repliesToggle(15));
        await tester.pumpAndSettle();
        expect(find.text('${sort.name} reply 15'), findsOneWidget);

        await scrollTo(0, -400);
        expect(find.text('${sort.name} comment 15'), findsNothing);
        expect(find.text('${sort.name} reply 0'), findsOneWidget);
        await tester.tap(repliesToggle(0));
        await tester.pumpAndSettle();
        expect(find.text('${sort.name} reply 0'), findsNothing);

        await scrollTo(15, 400);
        expect(find.text('${sort.name} reply 15'), findsOneWidget);
        await scrollTo(0, -400);
        expect(find.text('${sort.name} reply 0'), findsNothing);
      },
    );
  }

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
      expect(calls, 2);
      await tester.tap(find.byKey(const ValueKey('comments-tab-latest')));
      await tester.pumpAndSettle();
      expect(calls, 2);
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
      expect(calls, 2);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(calls, 3);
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

  testWidgets('unresolved feeds show loading and close cancels both requests', (
    tester,
  ) async {
    final tokens = <QqTrackCommentSort, PcmCancellation>{};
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
                  tokens[sort] = cancellation;
                  return Completer<QqTrackCommentPage>().future;
                },
          ),
        ),
      ),
    );
    expect(find.text('还没有评论'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    expect(tokens, hasLength(2));
    expect(tokens.values.map((token) => token.cancelled), everyElement(isTrue));
  });
}
