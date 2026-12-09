import 'dart:convert';

import '../domain/online_error.dart';
import 'auth/qq_credential.dart' show qqAvatar;
import 'qq_home_models.dart';
import 'qq_response_parser.dart';
import 'qq_track.dart';

Map<String, Object?>? _object(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is String && value.length < 65536) {
    try {
      final decoded = jsonDecode(value);
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }
  return null;
}

List<Object?>? _array(Object? value) {
  if (value is List) return value.cast<Object?>();
  if (value is String && value.length < 65536) {
    try {
      final decoded = jsonDecode(value);
      return decoded is List ? decoded.cast<Object?>() : null;
    } on FormatException {
      return null;
    }
  }
  return null;
}

// The feed still advertises some QQ CDN covers as http. Upgrade the URI,
// never the transport policy, and apply the same checks as other QQ images.
Uri? _feedArtwork(Object? raw) {
  if (raw is! String || raw.length > 2048) return null;
  final text = raw.trim();
  if (!text.toLowerCase().startsWith('http://')) return qqAvatar(text);
  final http = Uri.tryParse(text);
  return http == null
      ? null
      : qqAvatar(http.replace(scheme: 'https').toString());
}

QqRecommendedSong? parseQqRecommendedSong(
  Object? value, {
  String? fallbackTitle,
  Uri? artwork,
}) {
  var item = _object(value);
  if (item == null) return null;
  item = _object(item['track']) ?? _object(item['Track']) ?? item;
  if (item.containsKey('MID')) {
    item = {
      ...item,
      'mid': item['MID'],
      'id': item['ID'],
      'name': item['Name'],
      'singer': [
        {'name': item['SingerName']},
      ],
      'albumname': item['AlbumName'],
      'albummid': item['AlbumMID'],
    };
  }
  try {
    final track = parseQqTrack(item);
    return QqRecommendedSong(
      title: track.title,
      artists: track.artists,
      album: track.album,
      track: track,
      songId: track.songId,
      artwork: _feedArtwork(item['Cover']) ?? artwork,
    );
  } on OnlineException {
    final id = qqInt(item['ID']) ?? qqInt(item['id']) ?? qqInt(item['songid']);
    final title =
        qqText(item['Name']) ??
        qqText(item['name']) ??
        qqText(item['title']) ??
        fallbackTitle;
    if (id == null || id <= 0 || title == null || title.isEmpty) return null;
    final artist = qqText(item['SingerName']) ?? qqText(item['subtitle']);
    return QqRecommendedSong(
      title: title,
      artists: artist == null ? [] : [artist],
      songId: id,
      album: qqText(item['AlbumName']) ?? '',
      artwork: _feedArtwork(item['Cover']) ?? artwork,
    );
  }
}

const qqRadioBatchSize = 20;
List<QqTrack> parseQqRadioTracks(Map<String, Object?> data) => _parseTrackList(
  _array(data['tracks']) ?? _array(data['track_list']),
  limit: qqRadioBatchSize,
  radio: true,
);

List<QqTrack> parseQqTrackList(Object? value, {required int limit}) =>
    _parseTrackList(value, limit: limit);

List<QqTrack> _parseTrackList(
  Object? value, {
  required int limit,
  bool radio = false,
}) {
  final values = _array(value);
  if (values == null) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final tracks = <String, QqTrack>{};
  for (final raw in values.take(radio ? 100 : limit)) {
    final item = _object(raw);
    if (item == null) continue;
    try {
      final row = _object(item['track']) ?? _object(item['Track']) ?? item;
      final track = parseQqTrack(
        _object(row['songInfo']) ??
            _object(row['track_info']) ??
            _object(row['songinfo']) ??
            _object(row['song']) ??
            _object(row['data']) ??
            row,
      );
      tracks.putIfAbsent(radio ? track.mid : track.identity, () => track);
      if (tracks.length == limit) break;
    } on OnlineException {
      // Preserve valid siblings without inventing missing catalog identities.
    }
  }
  if (values.isNotEmpty && tracks.isEmpty) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  return List.unmodifiable(tracks.values);
}

const qqHeartRadarLimit = 50;
const qqRecentPlaylistLimit = 500;

List<Object?>? qqRecentPlaylistEntries(Map<String, Object?> data) =>
    _array(_object(data['data'])?['geDanList'] ?? data['geDanList']);

/// Only retain the locator for the fixed radar playlist, never publish the history.
({int dissId, int dirId})? findQqHeartRadarPlaylist(Map<String, Object?> data) {
  final entries = qqRecentPlaylistEntries(data);
  if (entries == null) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  ({int dissId, int dirId})? best;
  var bestExact = false, invalidMatch = false;
  var bestIndex = 0, bestTime = 0;
  for (final raw in entries.take(qqRecentPlaylistLimit)) {
    final item = _object(raw);
    if (item == null) continue;
    final name = (_feedText(item['name']) ?? '')
        .replaceAll(_spaces, '')
        .replaceAll('紅', '红')
        .replaceAll('達', '达');
    if (!name.contains('红心雷达')) continue;
    final id = _positivePlaylistId(item['id']);
    final dir = _positivePlaylistId(item['dirid'] ?? item['dirId']);
    if (dir == 201 || dir == 202) continue; // Favorites or Daily, never Radar.
    if (id == 0 && dir == 0) {
      invalidMatch = true;
      continue;
    }
    // Prefer the canonical title over decorated copies. Within each group
    // use LX's history order: lowest index, then most recent play time.
    final exact = name == '红心雷达';
    final index = qqInt(item['index']) ?? 0x1fffffffffffff;
    final time = qqInt(item['lastTime'] ?? item['last_time']) ?? 0;
    if (best == null ||
        exact && !bestExact ||
        exact == bestExact &&
            (index < bestIndex || index == bestIndex && time > bestTime)) {
      best = dir > 0 ? (dissId: 0, dirId: dir) : (dissId: id, dirId: 0);
      bestExact = exact;
      bestIndex = index;
      bestTime = time;
    }
  }
  if (best == null && invalidMatch) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  return best;
}

QqPlaylistPage parseQqPlaylistPage(
  Map<String, Object?> data, {
  required int offset,
  required int size,
}) {
  final rows = _array(data['songlist']);
  if (rows == null) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final tracks = parseQqTrackList(rows, limit: size);
  final nextOffset = offset + rows.length.clamp(0, size);
  final total = qqInt(data['total_song_num']);
  final explicit = switch (data['hasmore']) {
    true => 1,
    false => 0,
    final value => qqInt(value),
  };
  return QqPlaylistPage(
    tracks: tracks,
    offset: offset,
    nextOffset: nextOffset,
    total: total,
    hasMore:
        rows.isNotEmpty &&
        (explicit != null
            ? explicit != 0
            : total != null
            ? nextOffset < total
            : rows.length >= size),
  );
}

const _folderStyles = {1, 2, 5, 47, 54, 55, 84, 93, 201, 205, 210, 241};
final _feedMarkup = RegExp(r'<[^<>]+>');
final _spaces = RegExp(r'\s+');
final _playlistId = RegExp(r'^\d{1,19}$');
final _statLabel = RegExp(
  r'^(?:评论|播放|收听|收藏|喜欢)?\s*\d+(?:\.\d+)?\s*(?:万|亿|w|k|m)?\+?\s*(?:评论|播放|收听|收藏|喜欢)?$',
  caseSensitive: false,
);

String? _feedText(Object? raw) {
  final text = qqText(raw)
      ?.replaceAll(_feedMarkup, '')
      .replaceAll(_spaces, ' ')
      .trim();
  return text == null || text.isEmpty ? null : text;
}

String? _feedCaption(Object? raw) {
  final text = _feedText(raw)
      ?.replaceAll(RegExp(r'^[“”" ]+|[>›→“”" ]+$'), '')
      .trim();
  return text == null ||
          text.isEmpty ||
          text == '为你推荐' ||
          _statLabel.hasMatch(text)
      ? null
      : text;
}

int _positivePlaylistId(Object? value) => switch (value) {
  int id when id > 0 => id,
  String id when _playlistId.hasMatch(id) => int.tryParse(id) ?? 0,
  _ => 0,
};

QqPlaylist? _feedPlaylist(Map<String, Object?> card, String id, String title) {
  if (_positivePlaylistId(id) == 0) {
    return null;
  }
  final misc = _object(card['miscellany']);
  final subtitle = [
    for (final key in [
      'p_Template_setTitle',
      'recommendationTitle',
      'rcmd_reason',
      'rec_reason',
    ])
      _feedCaption(misc?[key]),
    for (final raw in (_array(card['v_user']) ?? []).take(8))
      if (_object(raw) case final user?)
        _feedCaption(user['nick']) ??
            _feedCaption(user['nickname']) ??
            _feedCaption(user['name']),
    _feedCaption(card['subtitle']),
  ].whereType<String>().firstOrNull;
  return QqPlaylist(
    id: id,
    title: title.isEmpty ? '推荐歌单' : title,
    artwork: _feedArtwork(card['cover']),
    count: qqInt(card['cnt']),
    subtitle: subtitle ?? 'QQ 音乐推荐',
  );
}

bool _isPlaylistCard(int style, int type, int subtype, int? jump) {
  // An AI seed card does not carry a regular playlist ID.
  if (type == 500 && subtype == 2001) return false;
  if (style == 302) return true;
  return jump == 10014 &&
      (type == 500 || type == 0 && _folderStyles.contains(style));
}

// Only raw shelf 315 contributes v_uniq, even when some cards aren't shown.
void _recordFeedKeys(List<Object?> niches, Set<String> keys) {
  for (final niche in niches) {
    for (final raw in _array(_object(niche)?['v_card']) ?? const <Object?>[]) {
      final card = _object(raw);
      if (card == null || card['type'] == null) continue;
      keys.add(
        '${qqInt(card['type']) ?? 0}_${qqInt(card['subtype']) ?? 0}_${card['id'] ?? ''}',
      );
    }
  }
}

QqHomeFeed parseQqHomeFeed(
  Map<String, Object?> data, {
  required int page,
  QqHomeFeed? previous,
}) {
  final shelves = _array(data['v_shelf']) ?? _array(data['Shelfs']);
  if (shelves == null) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final ids = <String>{...?previous?.shelfIds};
  final keys = <String>{...?previous?.uniqueKeys};
  final results = <(String, String), QqSongShelf>{
    for (final s in previous?.shelves ?? const <QqSongShelf>[])
      (s.id, s.title): s,
  };
  final playlists = <String, QqPlaylist>{
    for (final p in previous?.playlists ?? const <QqPlaylist>[]) p.id: p,
  };
  for (final (index, raw) in shelves.indexed) {
    final shelf = _object(raw);
    if (shelf == null) continue;
    final id = '${shelf['id'] ?? ''}'.trim();
    if (id.isNotEmpty) ids.add(id);
    final niches = _array(shelf['v_niche']) ?? const <Object?>[];
    if (id == '315') _recordFeedKeys(niches, keys);
    if (index >= 40) continue;
    final title =
        (qqText(shelf['title_template']) ?? qqText(shelf['title']) ?? '')
            .replaceAll('{String}', qqText(shelf['title_content']) ?? '')
            .replaceAll('{string}', qqText(shelf['title_content']) ?? '');
    if (title.replaceAll(_spaces, '') == '今日专属精彩节目') continue;
    final pages = <List<QqRecommendedSong>>[];
    for (final nicheRaw in niches.take(30)) {
      final niche = _object(nicheRaw);
      final songs = <QqRecommendedSong>[];
      for (final cardRaw in (_array(niche?['v_card']) ?? []).take(60)) {
        final card = _object(cardRaw);
        if (card == null) continue;
        final style = qqInt(card['style']) ?? -1;
        final type = qqInt(card['type']) ?? 0;
        final subType = qqInt(card['subtype']) ?? 0;
        final cardId = '${card['id'] ?? ''}';
        if (type == 1700 || type == 400 && subType == 410) continue;
        final cardTitle = _feedText(card['title']) ?? '';
        if (style == 7 ||
            type == 500 && subType == 510 ||
            cardTitle.replaceAll(' ', '') == '每日30首' ||
            cardTitle == '每日推荐') {
          continue;
        }
        // A folder layout alone is not a playlist. Albums and AI seed cards
        // may look the same, and a real playlist may include track previews.
        if (_isPlaylistCard(style, type, subType, qqInt(card['jumptype']))) {
          if (playlists.length < QqHomeFeed.playlistLimit &&
              !playlists.containsKey(cardId)) {
            final playlist = _feedPlaylist(card, cardId, cardTitle);
            if (playlist != null) playlists[cardId] = playlist;
          }
          continue;
        }
        final extra = _object(card['card_extra_info']);
        final values =
            _array(extra?['Tracks']) ??
            _array(extra?['SongList']) ??
            (_object(card['track']) != null
                ? [card['track']]
                : _object(card['Track']) != null
                ? [card['Track']]
                : []);
        final cover = _feedArtwork(card['cover']);
        final tracks = <QqRecommendedSong>[];
        for (final value in values.take(3)) {
          final track = parseQqRecommendedSong(value, artwork: cover);
          if (track != null) tracks.add(track);
        }
        if (tracks.isNotEmpty) {
          songs.addAll(tracks);
          continue;
        }
        if (type == 200 || {208, 301, 5105}.contains(style)) {
          final song = parseQqRecommendedSong({
            'id': style == 5105 ? card['subid'] : card['id'],
            'title': card['title'],
            'subtitle': card['subtitle'],
          }, artwork: cover);
          if (song != null) songs.add(song);
        }
      }
      final seen = <String>{};
      final unique = songs
          .where((song) => seen.add(song.identity))
          .take(18)
          .toList();
      for (var start = 0; start < unique.length; start += 3) {
        pages.add(unique.skip(start).take(3).toList());
      }
    }
    if (pages.isNotEmpty) {
      final key = (id, title);
      final existing = results[key];
      final seen = {
        for (final group
            in existing?.pages ?? const <List<QqRecommendedSong>>[])
          for (final song in group) song.identity,
      };
      final additions = [
        for (final group in pages)
          group.where((song) => seen.add(song.identity)).toList(),
      ]..removeWhere((group) => group.isEmpty);
      if (additions.isNotEmpty) {
        results[key] = QqSongShelf(
          id: id,
          title: title,
          pages: [...?existing?.pages, ...additions],
        );
      }
    }
  }
  return QqHomeFeed(
    shelves: results.values.toList(),
    playlists: playlists.values.toList(),
    shelfIds: ids.toList(),
    uniqueKeys: keys.skip(keys.length > 100 ? keys.length - 100 : 0).toList(),
    shelfCount: (previous?.shelfCount ?? 0) + shelves.length,
    page: page,
    hasMore: shelves.isNotEmpty && page < QqHomeFeed.maxPages,
  );
}
