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
