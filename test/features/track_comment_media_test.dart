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
  int? extent,
}) async {
  final network = NetworkImage(
    url,
    headers: const {'Referer': 'https://y.qq.com/'},
  );
  final provider = extent != null
      ? ResizeImage(
          network,
          width: extent,
          height: extent,
          policy: ResizeImagePolicy.fit,
        )
      : ResizeImage.resizeIfNeeded(width, null, network);
  final key = await provider.obtainKey(ImageConfiguration.empty);
  final cache = PaintingBinding.instance.imageCache;
  cache.putIfAbsent(key, () => OneFrameImageStreamCompleter(pixels));
  addTearDown(() => cache.evict(key));
}

Future<void> cachePicture(WidgetTester tester, String url) async {
  for (final extent in [540, 2048]) {
    final pixels = (await tester.runAsync(
      () => createTestImage(width: 16, height: 16, cache: false),
    ))!;
    await cacheImage(
      url,
      SynchronousFuture(ImageInfo(image: pixels)),
      extent: extent,
    );
  }
}

QqTrack song(String mid) => QqTrack(
  mid: mid,
  songId: 42,
  title: mid,
  artists: const ['Artist'],
  album: '',
);

NetworkImage imageSource(Image image) =>
    (image.image as ResizeImage).imageProvider as NetworkImage;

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

    testWidgets(
      'picture-only comments and replies open zoom previews in $brightness',
      (tester) async {
        const rootUrl = 'https://images.example/root-picture';
        const replyUrl = 'https://images.example/reply-picture';
        await cachePicture(tester, rootUrl);
        await cachePicture(tester, replyUrl);
        final comment = QqTrackComment(
          id: 'root',
          author: 'Listener',
          text: '',
          images: [Uri.parse(rootUrl)],
          replies: [
            QqTrackComment(
              id: 'reply',
              author: 'Reply user',
              text: '',
              images: [Uri.parse(replyUrl)],
            ),
          ],
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: TrackCommentsSheet(
                track: song('song'),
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
        expect(find.byType(TrackCommentImages), findsOneWidget);
        expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
        final thumbnail = tester.widget<Image>(find.byType(Image));
        expect(imageSource(thumbnail).url, rootUrl);
        expect(imageSource(thumbnail).headers, {
          'Referer': 'https://y.qq.com/',
        });
        await tester.tap(find.byTooltip('查看大图'));
        await tester.pumpAndSettle();
        final viewer = find.byType(InteractiveViewer);
        expect(viewer, findsOneWidget);
        final center = tester.getCenter(viewer);
        final left = await tester.startGesture(
          center - const Offset(20, 0),
          pointer: 1,
        );
        final right = await tester.startGesture(
          center + const Offset(20, 0),
          pointer: 2,
        );
        await tester.pump();
        await left.moveTo(center - const Offset(90, 0));
        await right.moveTo(center + const Offset(90, 0));
        await tester.pump();
        final transform = tester.widget<Transform>(
          find.descendant(of: viewer, matching: find.byType(Transform)).first,
        );
        expect(transform.transform.getMaxScaleOnAxis(), greaterThan(1));
        await left.up();
        await right.up();
        await tester.tap(find.byTooltip('关闭大图'));
        await tester.pumpAndSettle();
        expect(find.byType(InteractiveViewer), findsNothing);
        await tester.tap(find.text('查看 1 条回复'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byTooltip('查看大图').last);
        await tester.tap(find.byTooltip('查看大图').last);
        await tester.pumpAndSettle();
        final previewImage = tester.widget<Image>(
          find.descendant(
            of: find.byType(InteractiveViewer),
            matching: find.byType(Image),
          ),
        );
        expect(imageSource(previewImage).url, replyUrl);
        expect((previewImage.image as ResizeImage).width, 2048);
        await tester.tap(find.byTooltip('关闭大图'));
        await tester.pumpAndSettle();
        expect(find.byType(TrackCommentsSheet), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'failed pictures retain placeholders and the preview can be dismissed with back',
    (tester) async {
      const url = 'https://images.example/failing-picture';
      final thumbnail = Completer<ImageInfo>();
      final preview = Completer<ImageInfo>();
      await cacheImage(url, thumbnail.future, extent: 540);
      await cacheImage(url, preview.future, extent: 2048);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 180,
                child: TrackCommentImages(images: [Uri.parse(url)]),
              ),
            ),
          ),
        ),
      );
      expect(find.text('图片加载中'), findsOneWidget);
      final size = tester.getSize(find.byType(TrackCommentImages));
      thumbnail.completeError(StateError('thumbnail unavailable'));
      await tester.pumpAndSettle();
      expect(find.text('图片加载失败'), findsOneWidget);
      expect(tester.getSize(find.byType(TrackCommentImages)), size);
      await tester.tap(find.byTooltip('查看大图'));
      await tester.pumpAndSettle();
      expect(find.text('图片加载中'), findsOneWidget);
      preview.completeError(StateError('preview unavailable'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(InteractiveViewer),
          matching: find.text('图片加载失败'),
        ),
        findsOneWidget,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsNothing);
      expect(find.text('图片加载失败'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('song changes remove the old image preview with the old feed', (
    tester,
  ) async {
    await cachePicture(tester, 'https://images.example/old');
    await cachePicture(tester, 'https://images.example/new');
    var current = song('old');
    late StateSetter update;
    Future<QqTrackCommentPage> loader(
      QqTrack track, {
      int page = 1,
      QqTrackCommentSort sort = QqTrackCommentSort.latest,
      required cancellation,
    }) async => QqTrackCommentPage(
      comments: [
        QqTrackComment(
          id: track.mid,
          author: 'Listener',
          text: '',
          images: [Uri.https('images.example', '/${track.mid}')],
        ),
      ],
      total: 1,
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
    await tester.tap(find.byTooltip('查看大图'));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    update(() => current = song('new'));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(find.text('new'), findsOneWidget);
    expect(
      imageSource(tester.widget<Image>(find.byType(Image))).url,
      'https://images.example/new',
    );
    expect(tester.takeException(), isNull);
  });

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
