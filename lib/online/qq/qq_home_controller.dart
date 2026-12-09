import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../audio/controlled_pcm.dart';
import '../domain/online_error.dart';
import 'auth/qq_session_manager.dart';
import 'qq_account_api.dart';
import 'qq_home_models.dart';
import 'qq_track.dart';

class QqHomeController extends ChangeNotifier {
  QqHomeController({required this.sessions, required this.api}) {
    _epoch = sessions.epoch;
    _subscription = sessions.changes.listen((_) {
      if (_epoch != sessions.epoch || sessions.account == null) {
        _epoch = sessions.epoch;
        _generation++;
        _refreshing = null;
        _daily = const [];
        _feed = null;
        _feedRequest?.cancel();
        _loading.clear();
        _errors.clear();
      }
      _notify();
      if (sessions.account != null) unawaited(refresh());
    });
  }
  final QqSessionManager sessions;
  final QqAccountApi api;
  late final StreamSubscription<QqSessionStatus> _subscription;
  late int _epoch;
  int _generation = 0;
  bool _closed = false;
  Future<void>? _refreshing;
  List<QqTrack> _daily = const [];
  QqHomeFeed? _feed;
  PcmCancellation? _feedRequest;
  final _loading = <String>{};
  final _errors = <String, String>{};

  List<QqTrack> get daily => _daily;
  QqHomeFeed? get feed => _feed;
  List<QqPlaylist> get playlists => _feed?.playlists ?? const [];
  bool loading(String section) => _loading.contains(section);
  String? error(String section) => _errors[section];

  Future<void> initialize() async {
    await sessions.initialize();
    if (!_closed && sessions.account != null) await refresh();
  }

  Future<void> refresh({bool force = false}) {
    if (_closed || sessions.account == null) return Future.value();
    if (_refreshing case final pending?) return pending;
    final generation = ++_generation;
    return _refreshing = Future<void>.microtask(
      () => _refresh(generation, force),
    );
  }

  Future<void> _refresh(int generation, bool force) async {
    if (_closed || generation != _generation || sessions.account == null) {
      return;
    }
    await Future.wait([
      _loadDaily(generation, refresh: force),
      _loadFeed(generation, restart: true),
    ]);
    if (generation == _generation) _refreshing = null;
  }

  Future<void> _loadDaily(int generation, {bool refresh = false}) =>
      _load('daily', generation, () async {
        final value = await api.daily(refresh: refresh);
        if (_current(generation)) _daily = value;
      });

  /// One signed cursor for both home sections. Publish each successful page
  /// before probing again so an empty or failed later page can't erase it.
  Future<void> _loadFeed(
    int generation, {
    bool restart = false,
    bool probe = true,
  }) async {
    _feedRequest?.cancel();
    final owner = _feedRequest = PcmCancellation();
    if (restart) _feed = null;
    try {
      await _load('feed', generation, () async {
        do {
          final next = await api.homeFeed(previous: _feed, cancellation: owner);
          if (!_current(generation) || owner.cancelled) return;
          _feed = next;
          _notify();
          if (!probe ||
              !next.hasMore ||
              next.page >= 3 ||
              next.playlists.length >= QqHomeFeed.playlistLimit) {
            return;
          }
        } while (_current(generation) && !owner.cancelled);
      });
    } finally {
      if (identical(_feedRequest, owner)) _feedRequest = null;
    }
  }

  Future<void> retry(String section) async {
    if (_closed || sessions.account == null || _loading.contains(section)) {
      return;
    }
    switch (section) {
      case 'daily':
        await _loadDaily(_generation);
      case 'feed':
        await _loadFeed(_generation);
    }
  }

  Future<void> moreFeed() async {
    if (_closed || _feed?.hasMore != true || _loading.contains('feed')) return;
    await _loadFeed(_generation, probe: false);
  }

  bool _current(int generation) =>
      !_closed &&
      generation == _generation &&
      _epoch == sessions.epoch &&
      sessions.account != null;

  Future<void> _load(
    String section,
    int generation,
    Future<void> Function() work,
  ) async {
    _loading.add(section);
    _errors.remove(section);
    _notify();
    try {
      await work();
    } catch (error) {
      if (_current(generation)) {
        _errors[section] = error is OnlineException
            ? error.toString()
            : '推荐获取失败，请重试。';
      }
    } finally {
      if (_current(generation)) {
        _loading.remove(section);
        _notify();
      }
    }
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _generation++;
    _feedRequest?.cancel();
    unawaited(_subscription.cancel());
    super.dispose();
  }
}
