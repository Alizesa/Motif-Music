part of 'qq_account_api.dart';

/// The player and the account page observe one complete collection per login.
/// Only reads belong to the visible routes. An accepted tap survives a pop.
class QqLikedSongs {
  QqLikedSongs._(this._api) : _session = _api.sessions.snapshot;

  final QqAccountApi _api;
  QqSessionSnapshot _session;
  late final _changes = StreamController<void>.broadcast(onCancel: _cancelRead);
  // Each new view checks freshness, even with another route still listening.
  late final Stream<void> changes = Stream.multi((events) {
    final subscription = _changes.stream.listen(
      events.addSync,
      onDone: events.closeSync,
    );
    events.onCancel = subscription.cancel;
    refreshIfStale();
  }, isBroadcast: true);
  PcmCancellation? _read;
  Future<void>? _pending;
  PcmCancellation? _write;
  List<QqTrack>? _tracks;
  DateTime? _updated;
  Object? _error;

  List<QqTrack>? get tracks =>
      _api.sessions.isSameLogin(_session) ? _tracks : null;
  Object? get error => _error;
  bool get loading => _read != null;
  bool get saving => _write != null;

  static bool _matches(QqTrack a, QqTrack b) =>
      a.mid == b.mid || (a.songId ?? 0) > 0 && a.songId == b.songId;

  bool isLiked(QqTrack track) =>
      tracks?.any((item) => _matches(item, track)) ?? false;

  /// Retry failed reads on the next entry or resume, never on every rebuild.
  void refreshIfStale() {
    if (!_changes.hasListener || _api._closed) return;
    if (!_api.sessions.isReady) {
      unawaited(_api.sessions.initialize());
      return;
    }
    final last = _updated;
    if (last == null ||
        _api._now().difference(last) >= const Duration(minutes: 2)) {
      unawaited(refresh());
    }
  }

  void _syncSession() {
    final sessions = _api.sessions;
    if (sessions.isCurrent(_session)) {
      _changes.add(null);
      return;
    }
    if (sessions.isSameLogin(_session)) {
      _session = sessions.snapshot;
      return;
    }
    _cancelRead();
    _write?.cancel();
    _write = null;
    _session = sessions.snapshot;
    _tracks = null;
    _updated = null;
    _error = null;
    _changes.add(null);
    if (_changes.hasListener) unawaited(refresh());
  }

  Future<void> refresh() {
    if (_api._closed || saving || _api.sessions.account == null) {
      return Future.value();
    }
    if (_pending case final pending?) return pending;
    final owner = _read = PcmCancellation();
    _error = null;
    _changes.add(null);
    return _pending = _load(owner);
  }

  Future<void> _load(PcmCancellation owner) async {
    final session = _api.sessions.snapshot;
    try {
      final result = await _api.likedSongs(
        session: session,
        cancellation: owner,
      );
      if (owner.cancelled || !_api.sessions.isSameLogin(session)) return;
      _tracks = result;
      _updated = _api._now();
    } catch (error) {
      if (owner.cancelled || !_api.sessions.isSameLogin(session)) return;
      _tracks = null;
      _updated = null;
      _error = error;
    } finally {
      if (_read == owner) {
        _read = null;
        _pending = null;
        _changes.add(null);
      }
    }
  }

  Future<void> setLiked(
    QqTrack track, {
    required bool liked,
    required QqSessionSnapshot session,
  }) async {
    if (_api.sessions.account == null) {
      throw const OnlineException(OnlineErrorKind.authenticationRequired);
    }
    if (!_api.sessions.isSameLogin(session)) {
      throw const OnlineException(OnlineErrorKind.sessionChanged);
    }
    final current = tracks;
    if (current == null || loading || saving) return;
    final match = current.where((item) => _matches(item, track)).firstOrNull;
    if (liked == (match != null)) return;
    final owner = _write = PcmCancellation();
    _changes.add(null);
    try {
      // Prefer the directory's own song ID and type when removing an alias.
      final saved = await _api._writeLike(
        match != null && match.songId != null ? match : track,
        liked: liked,
        session: _api.sessions.snapshot,
        cancellation: owner,
      );
      owner.check();
      if (!_api.sessions.isSameLogin(session)) return;
      _tracks = List.unmodifiable([
        if (liked) saved,
        for (final item in current)
          if (!_matches(item, saved)) item,
      ]);
    } finally {
      if (_write == owner) {
        _write = null;
        _changes.add(null);
      }
    }
  }

  void _cancelRead() {
    _read?.cancel();
    _read = null;
    _pending = null;
  }

  void _close() {
    _cancelRead();
    _write?.cancel();
    _write = null;
    unawaited(_changes.close());
  }
}
