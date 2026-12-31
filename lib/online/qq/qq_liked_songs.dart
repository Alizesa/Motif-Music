part of 'qq_account_api.dart';

/// One complete collection per login, shared by the player and the list.
class QqLikedSongs {
  QqLikedSongs._(this._api) : _session = _api.sessions.snapshot;

  final QqAccountApi _api;
  QqSessionSnapshot _session;
  bool _keepWarm = false;
  late final _changes = StreamController<void>.broadcast(
    onCancel: () {
      // Only a silent app preload may outlive the last interested view.
      if (!_keepWarm || !_backgroundRead) _cancelRead();
    },
  );
  // A cold view can join the preload or retry a failed initial read. Opening
  // the player with a complete snapshot never starts a network request.
  late final Stream<void> changes = Stream.multi((events) {
    final subscription = _changes.stream.listen(
      events.addSync,
      onDone: events.closeSync,
    );
    events.onCancel = subscription.cancel;
    if (tracks == null) refreshIfStale();
  }, isBroadcast: true);
  PcmCancellation? _read;
  bool _backgroundRead = false;
  Future<void>? _pending;
  PcmCancellation? _write;
  List<QqTrack>? _tracks;
  final _byMid = <String, QqTrack>{};
  final _byId = <int, QqTrack>{};
  DateTime? _updated;
  Object? _error;

  List<QqTrack>? get tracks =>
      _api.sessions.isSameLogin(_session) ? _tracks : null;
  Object? get error => _error;
  bool get loading => _read != null;
  bool get saving => _write != null;

  static bool _matches(QqTrack a, QqTrack b) =>
      a.mid == b.mid || (a.songId ?? 0) > 0 && a.songId == b.songId;

  void _publish(List<QqTrack>? tracks) {
    _tracks = tracks;
    _byMid.clear();
    _byId.clear();
    if (tracks == null) return;
    for (final track in tracks) {
      _byMid[track.mid] = track;
      final id = track.songId;
      if (id != null && id > 0) _byId.putIfAbsent(id, () => track);
    }
  }

  QqTrack? _match(QqTrack track) => _byMid[track.mid] ?? _byId[track.songId];

  bool isLiked(QqTrack track) => tracks != null && _match(track) != null;

  /// The app owns the preload across route changes, including future logins.
  void startPreloading() {
    _keepWarm = true;
    refreshIfStale();
  }

  /// Check freshness on playback changes, resume and opening the collection.
  void refreshIfStale() {
    if (_api._closed || (!_keepWarm && !_changes.hasListener)) return;
    if (!_api.sessions.isReady) {
      unawaited(_api.sessions.initialize());
      return;
    }
    final last = _updated;
    if (last == null ||
        _api._now().difference(last) >= const Duration(minutes: 2)) {
      unawaited(refresh(background: !_changes.hasListener || tracks != null));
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
    _publish(null);
    _updated = null;
    _error = null;
    _changes.add(null);
    refreshIfStale();
  }

  Future<void> refresh({bool background = false}) {
    if (_api._closed || saving || _api.sessions.account == null) {
      return Future.value();
    }
    if (_pending case final pending?) return pending;
    final owner = _read = PcmCancellation();
    _backgroundRead = background;
    _error = null;
    _changes.add(null);
    return _pending = _load(owner, background: background);
  }

  Future<void> _load(PcmCancellation owner, {required bool background}) async {
    final session = _api.sessions.snapshot;
    try {
      final result = await _api.likedSongs(
        session: session,
        cancellation: owner,
        background: background,
      );
      if (owner.cancelled || !_api.sessions.isSameLogin(session)) return;
      _publish(result);
      _updated = _api._now();
    } catch (error) {
      if (owner.cancelled || !_api.sessions.isSameLogin(session)) return;
      // Never replace a complete snapshot with a failed or partial read.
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
    if (current == null || saving) return;
    final match = _match(track);
    if (liked == (match != null)) return;
    // A refresh started before this tap must not overwrite a successful write.
    _cancelRead();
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
      _publish(
        List.unmodifiable([
          if (liked) saved,
          for (final item in current)
            if (!_matches(item, saved)) item,
        ]),
      );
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
