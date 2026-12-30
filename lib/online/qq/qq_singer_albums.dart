import '../domain/online_error.dart';
import 'qq_catalog_collection.dart';
import 'qq_catalog_item.dart';
import 'qq_response_parser.dart';

const qqSingerAlbumPageSize = 50;
const qqSingerAlbumMaxOffset = 10000;

class QqSingerAlbumPage {
  const QqSingerAlbumPage({
    required this.items,
    required this.nextOffset,
    required this.total,
    required this.hasMore,
  });
  final List<QqCatalogItem> items;
  final int nextOffset, total;
  final bool hasMore;
}

/// MusicOne's artist album list accepts a MID, never a numeric SingerID.
QqCollectionRpc qqSingerAlbumsRpc(QqCatalogItem singer, int offset) {
  if (singer.kind != QqSearchKind.singer ||
      !validQqMid(singer.id) ||
      singer.id == '0' ||
      offset < 0 ||
      offset > qqSingerAlbumMaxOffset) {
    throw ArgumentError('Invalid singer album page');
  }
  return (
    module: 'music.musichallAlbum.AlbumListServer',
    method: 'GetAlbumList',
    params: {
      'singerMid': singer.id,
      'order': 0,
      'num': qqSingerAlbumPageSize,
      'begin': offset,
    },
  );
}

QqSingerAlbumPage parseQqSingerAlbumPage(
  Map<String, Object?> data,
  int offset,
) {
  final meta = data['meta'];
  if (meta is Map && (qqInt(meta['is_filter']) ?? 0) < 0) {
    throw const OnlineException(OnlineErrorKind.rejected);
  }
  final totalValue = data['total'] ?? data['totalNum'];
  final reported = qqInt(totalValue);
  final raw = data['albumList'];
  if (totalValue != null && (reported == null || reported < 0) ||
      raw is! List && !(raw == null && offset == 0 && reported == 0)) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final rows = raw is List ? raw : const <Object?>[];
  if (rows.length > qqSingerAlbumPageSize) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final next = offset + rows.length;
  final total = reported ?? next;
  final items = <QqCatalogItem>[];
  final seen = <String>{};
  for (final row in rows) {
    if (row is! Map<String, Object?>) continue;
    final wrapped = row['albumInfo'];
    final info = wrapped is Map<String, Object?> ? wrapped : row;
    String? text(List<String> fields) =>
        fields.map((field) => qqDescription(info[field])).nonNulls.firstOrNull;
    final mid = text(['albumMid', 'album_mid', 'mid']);
    final title = text(['albumName', 'album_name', 'name']);
    if (mid == null ||
        mid == '0' ||
        !validQqMid(mid) ||
        title == null ||
        !seen.add(mid)) {
      continue;
    }
    items.add(
      QqCatalogItem(
        QqSearchKind.album,
        mid,
        title,
        subtitle: text(['singerName']) ?? '',
        publishDate: text(['publishDate', 'pub_time']),
        cover: Uri.https(
          'y.gtimg.cn',
          '/music/photo_new/T002R500x500M000$mid.jpg',
        ),
      ),
    );
  }
  if (rows.isNotEmpty && items.isEmpty || rows.isEmpty && next < total) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  return QqSingerAlbumPage(
    items: List.unmodifiable(items),
    nextOffset: next,
    total: total,
    hasMore: rows.isNotEmpty && next < total && next <= qqSingerAlbumMaxOffset,
  );
}
