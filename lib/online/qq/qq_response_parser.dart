import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import 'qq_artwork_uri.dart';
import 'qq_catalog_item.dart';
import 'qq_track.dart';

Map<String, Object?> qqObject(Object? value) {
  if (value is! Map<String, Object?>) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  return value;
}

String? qqText(Object? value) {
  if (value is! String || value.trim().isEmpty || value == 'null') return null;
  return value.trim().replaceAllMapped(
    RegExp(r'&(?:amp|quot|apos|lt|gt|#\d{1,7}|#x[0-9a-fA-F]{1,6});'),
    (match) {
      final token = match[0]!;
      const named = {
        '&amp;': '&',
        '&quot;': '"',
        '&apos;': "'",
        '&lt;': '<',
        '&gt;': '>',
      };
      if (named.containsKey(token)) return named[token]!;
      final hex = token.startsWith('&#x');
      final code = int.tryParse(
        token.substring(hex ? 3 : 2, token.length - 1),
        radix: hex ? 16 : 10,
      );
      return code != null &&
              code > 0 &&
              code <= 0x10ffff &&
              !(code >= 0xd800 && code <= 0xdfff)
          ? String.fromCharCode(code)
          : token;
    },
  );
}

/// Catalog prose keeps paragraph breaks while removing server HTML.
String? qqDescription(Object? value) {
  final decoded = qqText(value);
  if (decoded == null) return null;
  final text = decoded
      .replaceAll(RegExp(r'<br\s*/?>|</p\s*>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<[^>]*>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('\r\n', '\n')
      .trim();
  return text.isEmpty ? null : text;
}

int? qqInt(Object? value) => switch (value) {
  int number => number,
  String text => int.tryParse(text),
  _ => null,
};

bool validQqMid(String value) => RegExp(r'^[a-zA-Z0-9]{1,64}$').hasMatch(value);

QqTrack parseQqTrack(Object? value, {bool detail = false}) {
  final item = qqObject(value);
  final mid =
      qqText(item['songmid']) ??
      qqText(item['mid']) ??
      qqText(item['song_mid']);
  // QQ's display title can include a translation absent from name/subtitle.
  var originalTitle = qqText(item['songname']) ?? qqText(item['name']);
  var title = qqText(item['title']) ?? originalTitle;
  if (mid == null || !validQqMid(mid) || title == null) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final subtitle = qqText(item['subtitle']);
  if (subtitle != null && !title.contains(subtitle)) {
    title = '$title ($subtitle)';
  }
  if (subtitle != null &&
      originalTitle != null &&
      !originalTitle.contains(subtitle)) {
    originalTitle = '$originalTitle ($subtitle)';
  }
  final album = item['album'] is Map<String, Object?>
      ? qqObject(item['album'])
      : const <String, Object?>{};
  final file = item['file'] is Map<String, Object?>
      ? qqObject(item['file'])
      : const <String, Object?>{};
  final artists = <String>[];
  final artistMids = <String, String>{};
  if (item['singer'] case final List singers) {
    for (final singer in singers.take(100)) {
      if (singer is Map<String, Object?>) {
        final name = qqText(singer['name']);
        if (name != null && !artists.contains(name)) {
          artists.add(name);
          final mid = qqText(singer['mid']);
          if (mid != null && validQqMid(mid)) artistMids[name] = mid;
        }
      }
    }
  }
  final duration = qqInt(item['interval']);
  final songId = qqInt(item['songid']) ?? qqInt(item['id']);
  final type = qqInt(item['type']) ?? qqInt(item['songtype']) ?? 0;
  final rawAlbumMid =
      qqText(item['albummid']) ?? qqText(album['mid']) ?? qqText(album['pmid']);
  final rawMediaMid = [
    file['media_mid'],
    file['mediaMid'],
    item['strMediaMid'],
    item['media_mid'],
    item['mediaMid'],
  ].map(qqText).whereType<String>().where(validQqMid).firstOrNull;
  final qualitySizes = <OnlineQuality, int>{};
  const fields = {
    OnlineQuality.standard: ['size_128mp3', 'size128mp3', 'size128'],
    OnlineQuality.high: ['size_320mp3', 'size320mp3', 'size320'],
    OnlineQuality.lossless: ['size_flac', 'sizeflac', 'sizeFlac'],
    OnlineQuality.hiRes: ['size_hires', 'sizehires', 'sizeHires'],
  };
  var listed = 0;
  for (final entry in fields.entries) {
    final sizes = [
      for (final field in entry.value) ...[
        qqInt(file[field]),
        qqInt(item[field]),
      ],
    ].whereType<int>();
    if (sizes.any((v) => v >= 0)) listed++;
    final size = sizes.where((v) => v > 0).firstOrNull;
    if (size != null) qualitySizes[entry.key] = size;
  }
  return QqTrack(
    mid: mid,
    songId: songId != null && songId > 0 ? songId : null,
    title: title,
    originalTitle: originalTitle,
    artists: artists,
    artistMids: artistMids,
    album: qqText(item['albumname']) ?? qqText(album['name']) ?? '',
    albumMid: rawAlbumMid != null && validQqMid(rawAlbumMid)
        ? rawAlbumMid
        : null,
    mediaMid: rawMediaMid != null && validQqMid(rawMediaMid)
        ? rawMediaMid
        : null,
    durationMs: duration != null && duration > 0 ? duration * 1000 : null,
    songType: type < 0 ? 0 : type,
    qualityCatalogKnown:
        qualitySizes.isNotEmpty && (detail || listed == fields.length),
    qualitySizes: qualitySizes,
  );
}

QqTrack parseQqSongDetail(
  Map<String, Object?> data, {
  required String expectedMid,
  int expectedSongId = 0,
}) {
  final track = parseQqTrack(data['track_info'], detail: true);
  // The requested type is a hint. The detail endpoint can canonicalize it.
  if ((expectedMid.isEmpty && expectedSongId <= 0) ||
      (expectedMid.isNotEmpty && track.mid != expectedMid) ||
      (expectedSongId > 0 && track.songId != expectedSongId)) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  return track;
}

QqSearchPage parseQqSearchPage(
  Map<String, Object?> root,
  int page,
  int pageSize, {
  QqSearchKind kind = QqSearchKind.song,
}) {
  final body = qqObject(root['body']);
  final song = body[kind.field];
  final Object? raw = song is List
      ? song
      : song is Map
      ? (song['list'] ?? song['items'])
      : null;
  if (raw is! List) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final tracks = <String, QqTrack>{};
  final items = <String, QqCatalogItem>{};
  for (final item in raw.take(pageSize)) {
    if (kind != QqSearchKind.song) {
      final entry = _catalogItem(kind, item);
      if (entry != null) items.putIfAbsent(entry.id, () => entry);
      continue;
    }
    try {
      final track = parseQqTrack(item);
      tracks.putIfAbsent(track.mid, () => track);
    } on OnlineException {
      // A malformed item must not erase usable siblings or fabricate identity.
    }
  }
  if (raw.isNotEmpty && tracks.isEmpty && items.isEmpty) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final meta = root['meta'] is Map<String, Object?>
      ? qqObject(root['meta'])
      : const <String, Object?>{};
  final total = qqInt(meta['sum']) ?? qqInt(root['total_num']);
  final next = qqInt(meta['nextpage']);
  return QqSearchPage(
    tracks: tracks.values.toList(),
    items: items.values.toList(),
    page: page,
    total: total != null && total >= 0 ? total : null,
    hasMore:
        raw.isNotEmpty &&
        (next != null
            ? next >= 0
            : total != null && total >= 0
            ? page * pageSize < total
            : raw.length >= pageSize),
  );
}

QqCatalogItem? _catalogItem(QqSearchKind kind, Object? raw) {
  if (raw is! Map<String, Object?>) return null;
  String? text(List<String> fields) {
    for (final key in fields) {
      final value = qqText(raw[key])?.replaceAll(RegExp(r'<[^>]*>'), '').trim();
      if (value != null && value.isNotEmpty) return value;
    }
    return null;
  }

  final (id, title, subtitle) = switch (kind) {
    QqSearchKind.singer => (
      text(['singerMID', 'singerMid', 'mid']),
      text(['singerName', 'name']),
      '',
    ),
    QqSearchKind.album => (
      text(['albumMID', 'albumMid', 'albummid', 'mid']),
      text(['albumName', 'name']),
      text(['singerName', 'singer']) ?? '',
    ),
    QqSearchKind.playlist => (
      (qqInt(raw['dissid']) ?? qqInt(raw['dissID']) ?? qqInt(raw['id']))
          ?.toString(),
      text(['dissname', 'dissName', 'name']),
      text(['creatorName', 'nickname', 'creator']) ??
          (raw['creator'] is Map
              ? qqText((raw['creator'] as Map)['name'])
              : null) ??
          '',
    ),
    QqSearchKind.song => throw StateError('Expected a collection'),
  };
  if (id == null ||
      title == null ||
      !validQqMid(id) ||
      id == '0' ||
      (kind == QqSearchKind.playlist && (int.tryParse(id) ?? 0) <= 0)) {
    return null;
  }
  return QqCatalogItem(
    kind,
    id,
    title,
    subtitle: subtitle,
    description: kind == QqSearchKind.singer
        ? ''
        : qqDescription(raw['description']) ??
              qqDescription(raw['introduction']) ??
              '',
    publishDate: kind == QqSearchKind.album
        ? text(['publish_date', 'publicTime'])
        : null,
    cover: qqArtworkUri(
      text(['imgurl', 'imgUrl', 'diss_cover', 'logo', 'pic']),
    ),
  );
}
