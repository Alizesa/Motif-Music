import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../audio/controlled_pcm.dart';
import '../../settings/qq_radio_cache.dart';
import '../domain/online_error.dart';
import 'auth/qq_session_manager.dart';
import 'qq_account_api.dart';
import 'qq_home_models.dart';
import 'qq_track.dart';

class QqHomeController extends ChangeNotifier {
  QqHomeController({
    required this.sessions,
    required this.api,
    this.radioCache,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    _session = sessions.snapshot;
    _subscription = sessions.changes.listen((_) {
      _syncSession();
      _notify();
      if (sessions.account != null) unawaited(refresh());
    });
  }
  final QqSessionManager sessions;
  final QqAccountApi api;
  final QqRadioCache? radioCache;
  final DateTime Function() _now;
  late final StreamSubscription<QqSessionStatus> _subscription;
  late QqSessionSnapshot _session;
  int _generation = 0;
  bool _closed = false;
  Future<void>? _refreshing;
  List<QqTrack> _daily = const [];
  List<QqTrack> _radio = const [];
  DateTime? _radioDay;
  Timer? _midnight;
  PcmCancellation? _radioRequest;
  Future<void>? _radioPending;
  QqHomeFeed? _feed;
  PcmCancellation? _feedRequest;
  final _loading = <String>{};
  final _errors = <String, String>{};

  List<QqTrack> get daily => _daily;
  List<QqTrack> get radio =>
      sessions.isSameLogin(_session) && _radioDay == _date(_now().toLocal())
      ? _radio
      : const [];
  QqHomeFeed? get feed => _feed;
  List<QqPlaylist> get playlists => _feed?.playlists ?? const [];
  bool loading(String section) => _loading.contains(section);
  String? error(String section) => _errors[section];

  // A login can finish before its change event reaches this controller.
  void _syncSession() {
    if (sessions.isCurrent(_session)) return;
    _cancelRadio();
    if (!sessions.isSameLogin(_session)) _radio = const [];
    _session = sessions.snapshot;
    _generation++;
    _refreshing = null;
    _daily = const [];
    _feed = null;
    _feedRequest?.cancel();
    _loading.clear();
    _errors.clear();
  }

  Future<void> initialize() async {
    await sessions.initialize();
    if (!_closed && sessions.account != null) await refresh();
  }

  Future<void> refresh({bool force = false}) {
    if (_closed || sessions.account == null) return Future.value();
    _syncSession();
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
      refreshRadio(),
    ]);
    if (generation == _generation) _refreshing = null;
  }

  Future<void> _loadDaily(int generation, {bool refresh = false}) =>
      _load('daily', generation, () async {
        final value = await api.daily(refresh: refresh);
        if (_current(generation)) _daily = value;
      });

  static DateTime _date(DateTime now) => DateTime(now.year, now.month, now.day);

  /// The preview, a tap during loading and repeated plays share one initial
  /// batch. Further draws belong solely to the playing queue.
  Future<void> refreshRadio({bool interactive = false}) {
    if (_closed || sessions.account == null) return Future.value();
    _syncSession();
    final now = _now().toLocal();
    final day = _date(now);
    if (_radioDay != day) {
      _cancelRadio();
      _radioDay = day;
      _radio = const [];
    }
    _midnight?.cancel();
    final next = DateTime(now.year, now.month, now.day + 1);
    _midnight = Timer(next.difference(now), () => unawaited(refreshRadio()));
    if (_radio.isNotEmpty) return Future.value();
    if (_radioPending case final pending?) return pending;
    final owner = _radioRequest = PcmCancellation();
    final session = _session;
    _loading.add('radio');
    _errors.remove('radio');
    return _radioPending = Future<void>.microtask(() async {
      if (owner.cancelled) return;
      _notify();
      try {
        final id = session.credential!.accountId;
        final cached = await radioCache?.read(id, day);
        owner.check();
        final tracks =
            cached ??
            await api.radioBatch(
              session: session,
              cancellation: owner,
              background: !interactive,
            );
        if (owner.cancelled ||
            !sessions.isCurrent(session) ||
            day != _date(_now().toLocal())) {
          return;
        }
        _radio = tracks;
        if (cached == null && tracks.isNotEmpty) {
          await radioCache?.write(id, day, tracks);
        }
      } catch (error) {
        if (!owner.cancelled && sessions.isCurrent(session)) {
          _errors['radio'] = error is OnlineException
              ? error.toString()
              : '推荐获取失败，请重试。';
        }
      } finally {
        if (_radioRequest == owner) {
          _radioRequest = null;
          _radioPending = null;
          _loading.remove('radio');
          _notify();
        }
      }
    });
  }

  void _cancelRadio() {
    _midnight?.cancel();
    _radioRequest?.cancel();
    _radioRequest = null;
    _radioPending = null;
  }

  /// One signed cursor for both home sections. Publish each successful page
  /// before probing again so an empty or failed later page can't erase it.
  Future<void> _loadFeed(int generation, {bool restart = false}) async {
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
          if (!next.hasMore ||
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
    if (_closed ||
        sessions.account == null ||
        _loading.contains(section) ||
        !_errors.containsKey(section)) {
      return;
    }
    switch (section) {
      case 'daily':
        await _loadDaily(_generation);
      case 'feed':
        await _loadFeed(_generation);
    }
  }

  bool _current(int generation) =>
      !_closed &&
      generation == _generation &&
      sessions.isCurrent(_session) &&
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
    _cancelRadio();
    _feedRequest?.cancel();
    unawaited(_subscription.cancel());
    super.dispose();
  }
}
