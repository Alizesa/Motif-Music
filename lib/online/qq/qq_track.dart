import '../../library/domain/library_models.dart';
import '../domain/playback_source.dart';
import 'qq_catalog_item.dart';

class QqTrack {
  QqTrack({
    required this.mid,
    required this.title,
    this.originalTitle,
    required List<String> artists,
    required this.album,
    Map<String, String> artistMids = const {},
    this.songId,
    this.albumMid,
    this.mediaMid,
    this.durationMs,
    this.songType = 0,
    this.qualityCatalogKnown = false,
    Map<OnlineQuality, int> qualitySizes = const {},
  }) : artists = List.unmodifiable(artists),
       artistMids = Map.unmodifiable(artistMids),
       qualitySizes = Map.unmodifiable(qualitySizes);

  final String mid;
  final int? songId;
  final String title;

  /// The catalog name with version markers, without display translations.
  final String? originalTitle;
  String get matchingTitle => originalTitle ?? title;
  final List<String> artists;
  final String album;
  final Map<String, String> artistMids;
  final String? albumMid;
  final String? mediaMid;
  final int? durationMs;
  final int songType;
  final bool qualityCatalogKnown;

  String get identity => 'qq:$songType:$mid';

  Uri? get artwork =>
      albumMid == null ? null : QqCatalogItem.albumArtwork(albumMid!);

  /// Availability hints from the catalog, not proven playback entitlements or
  /// bitrate/sample-rate measurements. Never use these sizes to infer quality.
  final Map<OnlineQuality, int> qualitySizes;

  /// Compare the original recording, not a title search or the returned audio.
  bool matchesDetail(QqTrack other) =>
      mid == other.mid &&
      (songId == null || other.songId == null || songId == other.songId) &&
      (mediaMid == null ||
          other.mediaMid == null ||
          mediaMid == other.mediaMid) &&
      (songType == other.songType || songId != null && songId == other.songId);

  /// Filling missing fields needs less evidence than overriding a known
  /// duration. If the row has recording IDs, require positive agreement.
  bool canCorrectDurationFrom(QqTrack other) {
    if (!matchesDetail(other)) return false;
    final sameSong = songId != null && songId == other.songId;
    final sameFile = mediaMid != null && mediaMid == other.mediaMid;
    if (songType != other.songType) return sameSong && sameFile;
    return sameSong || sameFile || (songId == null && mediaMid == null);
  }

  QqTrack withDetail(QqTrack detail) => QqTrack(
    mid: mid,
    title: title,
    originalTitle: originalTitle ?? detail.originalTitle,
    artists: artists,
    album: album,
    artistMids: artistMids,
    albumMid: albumMid ?? detail.albumMid,
    songId: songId ?? detail.songId,
    songType: detail.songType,
    mediaMid: mediaMid ?? detail.mediaMid,
    durationMs: detail.durationMs ?? durationMs,
    qualityCatalogKnown: detail.qualityCatalogKnown || qualityCatalogKnown,
    qualitySizes: detail.qualityCatalogKnown
        ? detail.qualitySizes
        : {...qualitySizes, ...detail.qualitySizes},
  );

  /// Unknown sizes don't establish a ceiling. Never upgrade a lower choice.
  OnlineQuality capPlaybackQuality(OnlineQuality preferred) {
    if (!qualityCatalogKnown) return preferred;
    final highest = OnlineQuality.values.reversed
        .where((q) => (qualitySizes[q] ?? 0) > 0)
        .firstOrNull;
    return highest != null && highest.index < preferred.index
        ? highest
        : preferred;
  }

  /// QQ tickets require an existing file, including when a tier between
  /// two available qualities is missing. Other platforms have their own files.
  OnlineQuality qqPlaybackQuality(OnlineQuality preferred) {
    if (!qualityCatalogKnown) return preferred;
    return OnlineQuality.values.reversed.firstWhere(
      (q) => q.index <= preferred.index && (qualitySizes[q] ?? 0) > 0,
      orElse: () => OnlineQuality.standard,
    );
  }

  TrackMetadata get metadata => TrackMetadata(
    title: matchingTitle,
    artist: artists.join('、'),
    album: album,
    durationMs: durationMs,
  );
}

class QqSearchPage {
  QqSearchPage({
    required List<QqTrack> tracks,
    List<QqCatalogItem> items = const [],
    required this.page,
    required this.hasMore,
    this.total,
  }) : tracks = List.unmodifiable(tracks),
       items = List.unmodifiable(items);
  final List<QqCatalogItem> items;
  final List<QqTrack> tracks;
  final int page;
  final bool hasMore;
  final int? total;
}
