import '../../audio/controlled_pcm.dart';
import '../domain/online_error.dart';
import '../network/qq_http_transport.dart';
import 'qq_artwork_uri.dart';
import 'qq_response_parser.dart';
import 'qq_track.dart';

const qqTrackCommentsPageSize = 20;

enum QqTrackCommentSort { hot, latest }

typedef QqTrackCommentsLoader = Future<QqTrackCommentPage> Function(
  QqTrack track, {
  int page,
  QqTrackCommentSort sort,
  required PcmCancellation cancellation,
});

class QqTrackComment {
  const QqTrackComment({
    required this.id,
    required this.author,
    required this.text,
    this.publishedAt,
    this.likes,
    this.avatar,
    this.images = const [],
    this.replies = const [],
  });

  final String id, author, text;
  final DateTime? publishedAt;
  final int? likes;
  final Uri? avatar;
  final List<Uri> images;
  final List<QqTrackComment> replies;
}

class QqTrackCommentPage {
  const QqTrackCommentPage({
    required this.comments,
    required this.total,
    required this.page,
    required this.hasMore,
  });

  final List<QqTrackComment> comments;
  final int total, page;
  final bool hasMore;
}

/// Grounding: LX Music X 074b0b53, src/utils/musicSdk/tx/comment.js,
/// getComment/getHotComment and their filters. Both use anonymous POSTs;
/// latest uses the same endpoint over HTTPS. The ID is numeric, never a MID.
/// See doc/qq_track_comments_comparison.md for the source and limitations.
QqHttpRequest qqTrackCommentsRequest(
  int songId, {
  int page = 1,
  QqTrackCommentSort sort = QqTrackCommentSort.latest,
  required PcmCancellation cancellation,
}) {
  if (songId <= 0 || page < 1 || page > 500) {
    throw ArgumentError('Invalid comment page or song ID');
  }
  if (sort == QqTrackCommentSort.hot) {
    return QqHttpRequest(
      uri: Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg'),
      cancellation: cancellation,
      userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/113.0.0.0 Safari/537.36 Edg/113.0.0.0',
      origin: 'https://y.qq.com',
      jsonBody: {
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
            'BizId': '$songId',
            'LastCommentSeqNo': '',
            'PageSize': qqTrackCommentsPageSize,
            'PageNum': page - 1,
            'HotType': 1,
            'WithAirborne': 0,
            'PicEnable': 1,
          },
        },
      },
    );
  }
  return QqHttpRequest(
    uri: Uri.https('c.y.qq.com', '/base/fcgi-bin/fcg_global_comment_h5.fcg'),
    cancellation: cancellation,
    userAgent: 'Mozilla/5.0 (compatible; MSIE 9.0; Windows NT 6.1; WOW64; Trident/5.0)',
    formBody: {
      'uin': '0',
      'format': 'json',
      'cid': '205360772',
      'reqtype': '2',
      'biztype': '1',
      'topid': '$songId',
      'cmd': '8',
      'needmusiccrit': '1',
      'pagenum': '${page - 1}',
      'pagesize': '$qqTrackCommentsPageSize',
    },
  );
}

QqTrackCommentPage parseQqTrackCommentPage(
  Map<String, Object?> root,
  int page, {
  QqTrackCommentSort sort = QqTrackCommentSort.latest,
}) {
  final hot = sort == QqTrackCommentSort.hot;
  final data = hot
      ? qqObject(qqObject(qqObject(root['req'])['data'])['CommentList'])
      : qqObject(root['comment']);
  final total = qqInt(data[hot ? 'Total' : 'commenttotal']);
  final raw = data[hot ? 'Comments' : 'commentlist'];
  if (total == null ||
      total < 0 ||
      page < 1 ||
      page > 500 ||
      raw is! List ||
      raw.length > qqTrackCommentsPageSize ||
      total == 0 && raw.isNotEmpty) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final comments = <QqTrackComment>[];
  final seen = <String>{};
  for (final row in raw) {
    if (row is! Map<String, Object?>) continue;
    if (hot) {
      final comment = _hotComment(row);
      if (comment != null && seen.add(comment.id)) comments.add(comment);
      continue;
    }
    final rootId = _id(row['rootcommentid']);
    final commentId = _id(row['commentid']);
    if (rootId == null || commentId == null) continue;
    final id = '${rootId}_$commentId';
    if (!seen.add(id)) continue;
    final time = _time(row['time']);
    final middle = row['middlecommentcontent'];
    if (middle != null && middle is! List) continue;
    final replies = <QqTrackComment>[];
    if (middle is List) {
      // LX reverses the intermediate replies to display the conversation.
      final limited = middle.take(100).toList();
      for (var index = limited.length - 1; index >= 0; index--) {
        final reply = limited[index];
        if (reply is! Map<String, Object?>) continue;
        final replyId = _id(reply['subcommentid']);
        final text = _text(reply['subcommentcontent']);
        if (replyId == null || text.isEmpty) continue;
        replies.add(
          QqTrackComment(
            id: 'sub_${rootId}_$replyId',
            author: _nickname(reply['replynick']),
            text: text,
            publishedAt: replyId == commentId ? time : null,
            likes: replyId == commentId ? _likes(row['praisenum']) : null,
            // LX moves the row avatar to the first intermediate reply before
            // reversing, and leaves the root avatar unknown. Do not mutate it.
            avatar: qqArtworkUri(
              index == 0 ? row['avatarurl'] : reply['avatarurl'],
            ),
          ),
        );
      }
    }
    final text = _text(row['rootcommentcontent']);
    if (text.isEmpty && replies.isEmpty) continue;
    comments.add(
      QqTrackComment(
        id: id,
        author: _nickname(row['rootcommentnick']),
        text: text,
        publishedAt: rootId == commentId ? time : null,
        likes: middle is List && middle.isNotEmpty
            ? null
            : _likes(row['praisenum']),
        avatar: middle is List && middle.isNotEmpty
            ? null
            : qqArtworkUri(row['avatarurl']),
        replies: List.unmodifiable(replies),
      ),
    );
  }
  // A broken/challenged endpoint must never become a fictitious empty list.
  if (raw.isNotEmpty && comments.isEmpty ||
      raw.isEmpty && (page - 1) * qqTrackCommentsPageSize < total) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  return QqTrackCommentPage(
    comments: List.unmodifiable(comments),
    total: total,
    page: page,
    hasMore:
        raw.isNotEmpty && page * qqTrackCommentsPageSize < total && page < 500,
  );
}

QqTrackComment? _hotComment(Map<String, Object?> row, {bool reply = false}) {
  final sequence = _id(row['SeqNo']);
  final commentId = _id(row['CmId']);
  if (sequence == null || commentId == null) return null;
  final text = _text(row['Content']);
  final image = qqArtworkUri(row['Pic']);
  final rawReplies = row['SubComments'];
  if (!reply && rawReplies != null && rawReplies is! List) return null;
  final replies = <QqTrackComment>[];
  final seen = <String>{};
  if (!reply && rawReplies is List) {
    for (final item in rawReplies.take(100)) {
      if (item is! Map<String, Object?>) continue;
      final parsed = _hotComment(item, reply: true);
      if (parsed != null && seen.add(parsed.id)) replies.add(parsed);
    }
  }
  if (text.isEmpty && image == null && replies.isEmpty) return null;
  return QqTrackComment(
    id: '${reply ? 'sub_' : ''}${sequence}_$commentId',
    author: qqText(row['Nick']) ?? 'QQ 音乐用户',
    text: text,
    publishedAt: _time(row['PubTime']),
    likes: _likes(row['PraiseNum']),
    avatar: qqArtworkUri(row['Avatar']),
    images: image == null ? const [] : List.unmodifiable([image]),
    replies: List.unmodifiable(replies),
  );
}

String? _id(Object? value) {
  final text = value is int ? '$value' : qqText(value);
  return text != null &&
          text.length <= 128 &&
          !RegExp(r'[\x00-\x20]').hasMatch(text)
      ? text
      : null;
}

// The legacy protocol prefixes nickname values with one marker character.
String _nickname(Object? value) {
  final name = qqText(value);
  return name != null && name.length > 1 ? name.substring(1) : 'QQ 音乐用户';
}

String _text(Object? value) => (qqText(value) ?? '')
    .replaceAll(r'\n', '\n')
    .replaceAll(RegExp(r'\[em\]e\d+\[/em\]'), '[表情]');

int? _likes(Object? value) {
  final count = qqInt(value);
  return count != null && count >= 0 ? count : null;
}

DateTime? _time(Object? value) {
  final seconds = qqInt(value);
  return seconds != null && seconds >= 1000000000 && seconds < 4102444800
      ? DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true)
      : null;
}
