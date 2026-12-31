import '../../online/application/recommendation_queue.dart';
import '../../online/domain/online_error.dart';
import '../../online/qq/qq_home_models.dart';
import '../../online/qq/qq_track.dart' show QqTrack;

/// A repeated page must not cause an endless series of automatic requests.
List<T> appendCatalogItems<T>(
  List<T> current,
  List<T> incoming,
  String Function(T) identity, {
  required bool hasMore,
}) {
  final seen = current.map(identity).toSet();
  final added = incoming.where((item) => seen.add(identity(item))).toList();
  if (added.isEmpty && hasMore) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  return [...current, ...added];
}

/// Advance by raw server rows, even if some tracks were filtered or repeated.
QqPlaylistPage appendTrackPage(QqPlaylistPage? previous, QqPlaylistPage page) {
  if (page.offset != (previous?.nextOffset ?? 0) ||
      page.hasMore && page.nextOffset <= page.offset) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  const limit = RecommendationQueue.catalogMaxTracks;
  final tracks = appendCatalogItems(
    previous?.tracks ?? const <QqTrack>[],
    page.tracks,
    (track) => track.identity,
    hasMore: page.hasMore,
  );
  return QqPlaylistPage(
    tracks: tracks.length > limit ? tracks.sublist(0, limit) : tracks,
    offset: 0,
    nextOffset: page.nextOffset,
    hasMore: page.hasMore && page.nextOffset <= 10000 && tracks.length < limit,
    total: page.total ?? previous?.total,
    description: page.description ?? previous?.description,
  );
}
