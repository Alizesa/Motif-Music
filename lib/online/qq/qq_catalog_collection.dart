import '../domain/online_error.dart';
import 'qq_catalog_item.dart';
import 'qq_home_models.dart';
import 'qq_home_parser.dart';
import 'qq_response_parser.dart';

typedef QqCollectionRpc = ({
  String module,
  String method,
  Map<String, Object?> params,
});

QqCollectionRpc qqCollectionRpc(
  QqCatalogItem item, {
  required int offset,
  required int size,
}) {
  if (offset < 0 ||
      offset > 10000 ||
      size < 1 ||
      size > 50 ||
      !validQqMid(item.id) ||
      item.id == '0') {
    throw ArgumentError('Invalid collection page');
  }
  switch (item.kind) {
    case QqSearchKind.singer:
      return (
        module: 'music.web_singer_info_svr',
        method: 'get_singer_detail_info',
        params: {'singermid': item.id, 'sort': 5, 'sin': offset, 'num': size},
      );
    case QqSearchKind.album:
      return (
        module: 'music.musichallAlbum.AlbumSongList',
        method: 'GetAlbumSongList',
        params: {'albumMid': item.id, 'begin': offset, 'num': size},
      );
    case QqSearchKind.playlist:
      final id = int.tryParse(item.id);
      if (id == null || id <= 0) throw ArgumentError('Invalid playlist ID');
      return (
        module: 'music.srfDissInfo.DissInfo',
        method: 'CgiGetDiss',
        params: qqDissParameters(id, 0, offset, size),
      );
    case QqSearchKind.song:
      throw ArgumentError('A song is not a collection');
  }
}

Map<String, Object?> qqDissParameters(
  int dissId,
  int dirId,
  int offset,
  int size,
) => {
  'disstid': dissId,
  'dirid': dirId,
  'song_begin': offset,
  'song_num': size,
  'tag': true,
  'userinfo': true,
  'orderlist': true,
  'onlysonglist': false,
};

QqPlaylistPage parseQqCollectionPage(
  QqSearchKind kind,
  Map<String, Object?> data,
  int offset,
  int size,
) {
  final meta = data['meta'];
  if (kind == QqSearchKind.album &&
      meta is Map &&
      (qqInt(meta['is_filter']) ?? 0) < 0) {
    throw const OnlineException(OnlineErrorKind.rejected);
  }
  return parseQqPlaylistPage(
    switch (kind) {
      QqSearchKind.album => {
        'songlist': data['songList'],
        'total_song_num': data['totalNum'],
      },
      QqSearchKind.singer => {
        'songlist': data['songlist'],
        'total_song_num': data['total_song'],
      },
      QqSearchKind.playlist => data,
      QqSearchKind.song => throw ArgumentError('Expected a collection'),
    },
    offset: offset,
    size: size,
  );
}
