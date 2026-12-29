import '../../audio/controlled_pcm.dart';
import '../domain/online_error.dart';
import '../qq/qq_track.dart';

/// A bounded catalog queue. Future entries contain identities, never URLs.
class RecommendationQueue {
  static const defaultMaxTracks = 200;
  static const catalogMaxTracks = 10000;
  RecommendationQueue({
    int maxTracks = defaultMaxTracks,
    this.maxSeenIdentities = 1000,
  }) : _boundedMaxTracks = maxTracks {
    if (maxTracks < 20 || maxSeenIdentities < maxTracks) {
      throw ArgumentError('Invalid queue limits');
    }
  }

  final int _boundedMaxTracks;
  final int maxSeenIdentities;
  bool _largeCatalog = false;

  /// Fixed catalog opt-in never changes the budget of a later radio queue.
  int get maxTracks => _largeCatalog ? catalogMaxTracks : _boundedMaxTracks;
  // Keep bounded full identities for queue dedup, and their real source MIDs
  // for the radio provider. No URLs or full history tracks are retained.
  final _seen = <String, String>{};
  List<QqTrack> _tracks = const [];
  int _index = 0;
  (String, Object)? _pin;

  /// Appending a radio page can trim played entries. Keep the foreground
  /// selection alive until its async media open either commits or fails.
  Future<T> retainSelection<T>(
    String identity,
    Future<T> Function() open,
  ) async {
    final pin = _pin = (identity, Object());
    try {
      return await open();
    } finally {
      if (_pin == pin) _pin = null;
    }
  }

  List<QqTrack> get tracks => _tracks;
  int get currentIndex => _index;
  int get remaining => _tracks.isEmpty ? 0 : _tracks.length - _index - 1;

  void replace(
    List<QqTrack> tracks, {
    int startIndex = 0,
    bool allowLargeCatalog = false,
  }) {
    if (tracks.isEmpty || startIndex < 0 || startIndex >= tracks.length) {
      throw ArgumentError('Invalid queue');
    }
    final limit = allowLargeCatalog ? catalogMaxTracks : _boundedMaxTracks;
    if (tracks.length > limit) {
      throw const OnlineException(OnlineErrorKind.queueFull);
    }
    final selected = tracks[startIndex].identity;
    final unique = <String, QqTrack>{};
    for (final track in tracks) {
      unique.putIfAbsent(track.identity, () => track);
    }
    _largeCatalog = allowLargeCatalog;
    _tracks = List.unmodifiable(unique.values);
    _index = _tracks.indexWhere((track) => track.identity == selected);
    _seen.clear();
    _seen.addEntries(unique.entries.map((e) => MapEntry(e.key, e.value.mid)));
  }

  void select(int index) {
    if (index < 0 || index >= _tracks.length) {
      throw RangeError.index(index, _tracks);
    }
    _index = index;
  }

  int append(List<QqTrack> incoming, {bool allowLargeCatalog = false}) {
    final limit = allowLargeCatalog ? catalogMaxTracks : maxTracks;
    final unique = <String, QqTrack>{};
    for (final track in incoming) {
      if (!_seen.containsKey(track.identity)) {
        unique.putIfAbsent(track.identity, () => track);
        if (unique.length == limit) break;
      }
    }
    if (unique.isEmpty) return 0;
    if (allowLargeCatalog) _largeCatalog = true;
    final overflow = _tracks.length + unique.length - maxTracks;
    final pin = _pin;
    final pinnedIndex = pin == null
        ? -1
        : _tracks.indexWhere((t) => t.identity == pin.$1);
    final trim = overflow.clamp(
      0,
      pinnedIndex < 0 || _index < pinnedIndex ? _index : pinnedIndex,
    );
    final retained = _tracks.skip(trim).toList();
    final added = unique.values.take(maxTracks - retained.length).toList();
    _tracks = List.unmodifiable([...retained, ...added]);
    _index -= trim;
    _seen.addEntries(added.map((track) => MapEntry(track.identity, track.mid)));
    final seenLimit = maxSeenIdentities < maxTracks
        ? maxTracks
        : maxSeenIdentities;
    while (_seen.length > seenLimit) {
      _seen.remove(_seen.keys.first);
    }
    return added.length;
  }

  void clear() {
    _largeCatalog = false;
    _tracks = const [];
    _index = 0;
    _seen.clear();
  }
}

typedef NextRecommendationBatch = Future<List<QqTrack>> Function(
  Set<String> existingMids,
  PcmCancellation cancellation,
);

/// Only an explicitly started recommendation flow can append more batches.
class RecommendationContinuation {
  RecommendationContinuation({
    required this.queue,
    required this.onChanged,
    this.remaining,
  });

  final RecommendationQueue queue;
  final void Function() onChanged;
  final int Function()? remaining;
  NextRecommendationBatch? _next;
  PcmCancellation? _request;
  Future<void>? _pending;
  int _generation = 0;
  bool _active = false;
  OnlineException? _error;

  bool get isActive => _active;
  bool get isLoading => _pending != null;
  OnlineException? get error => _error;

  void begin(NextRecommendationBatch nextBatch) {
    stop();
    _next = nextBatch;
    _active = true;
  }

  Future<void> check({bool retry = false}) {
    if (!_active ||
        _next == null ||
        queue.tracks.isEmpty ||
        (remaining?.call() ?? queue.remaining) > 5 ||
        (_error != null && !retry)) {
      return Future.value();
    }
    if (_pending != null) return _pending!;
    final generation = _generation;
    final next = _next!;
    _error = null;
    final request = _request = PcmCancellation();
    final pending = Future<void>.microtask(
      () => _load(generation, next, request),
    );
    _pending = pending;
    onChanged();
    return pending;
  }

  Future<void> _load(
    int generation,
    NextRecommendationBatch next,
    PcmCancellation request,
  ) async {
    if (generation != _generation) return;
    try {
      final incoming = await request.until(
        next(Set.unmodifiable(queue._seen.values), request),
      );
      if (generation != _generation) return;
      if (queue.append(incoming.take(20).toList()) == 0) _active = false;
    } on OnlineException catch (error) {
      if (generation == _generation) _error = error;
    } catch (_) {
      if (generation == _generation) {
        _error = const OnlineException(OnlineErrorKind.transport);
      }
    } finally {
      if (generation == _generation) {
        _request = null;
        _pending = null;
        onChanged();
      }
    }
  }

  void stop() {
    _generation++;
    _request?.cancel();
    _request = null;
    _next = null;
    _active = false;
    _error = null;
    _pending = null;
  }
}
