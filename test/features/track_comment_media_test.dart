import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/player/track_comment_media.dart';
import 'package:motif/features/player/track_comments_sheet.dart';
import 'package:motif/online/qq/qq_track.dart';
import 'package:motif/online/qq/qq_track_comments.dart';

Future<void> cacheImage(
  String url,
  Future<ImageInfo> pixels, {
  int? width,
}) async {
  final provider = ResizeImage.resizeIfNeeded(
    width,
    null,
    NetworkImage(url, headers: const {'Referer': 'https://y.qq.com/'}),
  );
  final key = await provider.obtainKey(ImageConfiguration.empty);
  final cache = PaintingBinding.instance.imageCache;
  cache.putIfAbsent(key, () => OneFrameImageStreamCompleter(pixels));
  addTearDown(() => cache.evict(key));
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('root and reply avatars render with fallbacks in $brightness', (
      tester,
    ) async {
      const url = 'https://images.example/avatar';
      final pixels = (await tester.runAsync(
        () => createTestImage(width: 16, height: 16, cache: false),
      ))!;
      await cacheImage(
        url,
        SynchronousFuture(ImageInfo(image: pixels)),
        width: 108,
      );
      final comment = QqTrackComment(
        id: 'root',
        author: 'Listener',
        text: 'Comment',
        avatar: Uri.parse(url),
        replies: const [
          QqTrackComment(id: 'reply', author: 'Reply user', text: 'Reply'),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Scaffold(
            body: TrackCommentsSheet(
              track: QqTrack(
                mid: 'song',
                songId: 42,
                title: 'Song',
                artists: ['Artist'],
                album: '',
              ),
              loadPage:
                  (
                    track, {
                    int page = 1,
                    QqTrackCommentSort sort = QqTrackCommentSort.latest,
                    required cancellation,
                  }) async => QqTrackCommentPage(
                    comments: [comment],
                    total: 1,
                    page: page,
                    hasMore: false,
                  ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final root = find.bySemanticsLabel('Listener的头像');
      expect(root, findsOneWidget);
      expect(
        tester
            .widget<RawImage>(
              find.descendant(of: root, matching: find.byType(RawImage)),
            )
            .image,
        isNotNull,
      );
      await tester.tap(find.text('查看 1 条回复'));
      await tester.pumpAndSettle();
      final reply = find.bySemanticsLabel('Reply user的头像');
      expect(
        find.descendant(
          of: reply,
          matching: find.byIcon(Icons.person_outline_rounded),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('loading and failed avatars keep a stable placeholder', (
    tester,
  ) async {
    const url = 'https://images.example/failing-avatar';
    final pixels = Completer<ImageInfo>();
    await cacheImage(url, pixels.future, width: 108);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: TrackCommentAvatar(
              comment: QqTrackComment(
                id: 'root',
                author: 'Listener',
                text: '',
                avatar: Uri.parse(url),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.person_outline_rounded), findsOneWidget);
    final before = tester.getSize(find.byType(TrackCommentAvatar));
    pixels.completeError(StateError('image unavailable'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.person_outline_rounded), findsOneWidget);
    expect(tester.getSize(find.byType(TrackCommentAvatar)), before);
    expect(tester.takeException(), isNull);
  });
}
