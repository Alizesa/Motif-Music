import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../online/qq/qq_track_comments.dart';

// CDN requests are independent of the account API and carry no credentials.
const _imageHeaders = {'Referer': 'https://y.qq.com/'};

class TrackCommentAvatar extends StatelessWidget {
  const TrackCommentAvatar({super.key, required this.comment});
  final QqTrackComment comment;

  @override
  Widget build(BuildContext context) {
    final placeholder = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Center(child: Icon(Icons.person_outline_rounded, size: 22)),
    );
    final avatar = comment.avatar;
    return Semantics(
      container: true,
      label: '${comment.author}的头像',
      image: true,
      excludeSemantics: true,
      child: ClipOval(
        child: SizedBox.square(
          dimension: 36,
          child: avatar == null
              ? placeholder
              : Image.network(
                  avatar.toString(),
                  headers: _imageHeaders,
                  width: 36,
                  height: 36,
                  cacheWidth: 108,
                  fit: BoxFit.cover,
                  frameBuilder: (_, child, frame, _) =>
                      frame == null ? placeholder : child,
                  errorBuilder: (_, _, _) => placeholder,
                ),
        ),
      ),
    );
  }
}

class TrackCommentImages extends StatelessWidget {
  const TrackCommentImages({super.key, required this.images});
  final List<Uri> images;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final url in images)
          _CommentThumbnail(
            key: ValueKey(url),
            url: url,
            width: constraints.maxWidth.clamp(0.0, 180.0),
          ),
      ],
    ),
  );
}

class _CommentThumbnail extends StatefulWidget {
  const _CommentThumbnail({super.key, required this.url, required this.width});
  final Uri url;
  final double width;

  @override
  State<_CommentThumbnail> createState() => _CommentThumbnailState();
}

class _CommentThumbnailState extends State<_CommentThumbnail> {
  DialogRoute<void>? _preview;

  void _open() {
    if (_preview != null) return;
    final url = widget.url;
    final route = _preview = DialogRoute<void>(
      context: context,
      builder: (_) => _CommentPicturePreview(url: url),
    );
    unawaited(
      Navigator.of(context, rootNavigator: true).push(route).whenComplete(() {
        if (identical(_preview, route)) _preview = null;
      }),
    );
  }

  @override
  void dispose() {
    final route = _preview;
    // A song change removes the old row. Remove its preview after the current
    // frame, when the navigator is free to update its routes.
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Tooltip(
    message: '查看大图',
    child: Semantics(
      label: '查看评论图片',
      button: true,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Material(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          child: InkWell(
            onTap: _open,
            child: SizedBox(
              width: widget.width,
              height: widget.width * 0.75,
              child: _CommentPicture(url: widget.url, extent: 540),
            ),
          ),
        ),
      ),
    ),
  );
}

class _CommentPicture extends StatelessWidget {
  const _CommentPicture({required this.url, required this.extent});
  final Uri url;
  final int extent;

  @override
  Widget build(BuildContext context) => Image(
    image: ResizeImage(
      NetworkImage(url.toString(), headers: _imageHeaders),
      width: extent,
      height: extent,
      policy: ResizeImagePolicy.fit,
    ),
    fit: BoxFit.contain,
    excludeFromSemantics: true,
    frameBuilder: (_, child, frame, _) =>
        frame == null ? const _PictureStatus() : child,
    errorBuilder: (_, _, _) => const _PictureStatus(failed: true),
  );
}

class _PictureStatus extends StatelessWidget {
  const _PictureStatus({this.failed = false});
  final bool failed;

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          failed ? Icons.broken_image_outlined : Icons.image_outlined,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
        const SizedBox(height: 4),
        Text(
          failed ? '图片加载失败' : '图片加载中',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    ),
  );
}

class _CommentPicturePreview extends StatelessWidget {
  const _CommentPicturePreview({required this.url});
  final Uri url;

  @override
  Widget build(BuildContext context) => Dialog.fullscreen(
    child: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 20, right: 8, top: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '评论图片',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: '关闭大图',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          Expanded(
            child: InteractiveViewer(
              minScale: 1,
              maxScale: 5,
              child: Center(child: _CommentPicture(url: url, extent: 2048)),
            ),
          ),
        ],
      ),
    ),
  );
}
