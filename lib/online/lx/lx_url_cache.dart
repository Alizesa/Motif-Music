import 'dart:convert';

import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import 'lx_http_connection.dart' show checkedLxUrl;

/// Original track identity, song ID, media ID and expected duration in ms.
typedef LxDurationScope = (String, int?, String?, int?);

final class _Failure {
  _Failure(Duration now, this.error, {this.url, this.quality, this.scope})
    : until = now + const Duration(seconds: 30);
  final Duration until;
  final OnlineException error;
  final Uri? url;
  final OnlineQuality? quality;
  final LxDurationScope? scope;
}

/// Shared by the scripts in one store. Only verified playback addresses
/// survive a restart. Cooldowns use elapsed time and never go to disk.
final class LxUrlCache {
  LxUrlCache({required this._read, required this._write, this._elapsed});

  final Future<String?> Function() _read;
  final Future<void> Function(String) _write;
  final Duration Function()? _elapsed;
  final _clock = Stopwatch()..start();
  Duration get _now => _elapsed?.call() ?? _clock.elapsed;
  final _entries = <String, ({Uri url, String actualQuality})>{};
  final _failedUrls = <(Uri, OnlineQuality?), _Failure>{};
  final _failedDurations = <(Uri, LxDurationScope), _Failure>{};
  final _failedSources = <String, _Failure>{};
  // A failed fresh lookup can cool peers that just returned the same URL.
  // An older verified binding is not evidence of what a script returns now.
  final _provisionalUrls = <String, (Uri, OnlineQuality)>{};
  late final Future<void> _loaded = _load();
  Future<void> _pending = Future.value();
  bool _queued = false;

  /// Call before removing the store. Playback never waits for an fsync.
  Future<void> flush() => _pending;

  void _remember<K, V>(Map<K, V> map, K key, V value) {
    map.remove(key);
    map[key] = value;
    if (map.length > 128) map.remove(map.keys.first);
  }

  Future<void> _load() async {
    try {
      final data = await _read();
      if (data == null) return;
      final rows = jsonDecode(data);
      if (rows is! List) return;
      for (final row in rows.take(128)) {
        if (row case {
          'context': String key,
          'actualQuality': String quality,
          'url': String raw,
        }) {
          final url = checkedLxUrl(raw, allowPublicIp: true);
          if (url != null && key.length == 64 && quality.length <= 16) {
            _remember(_entries, key, (url: url, actualQuality: quality));
          }
        }
      }
    } on Exception {
      // Missing or damaged cache data must never block script resolution.
    }
  }

  // One write in progress and at most one queued snapshot. A burst of
  // invalidations and replacements needs only the latest in-memory state.
  Future<void> _save() {
    if (_queued) return _pending;
    _queued = true;
    return _pending = _pending.then((_) async {
      _queued = false;
      try {
        await _write(
          jsonEncode([
            for (final entry in _entries.entries)
              {
                'context': entry.key,
                'actualQuality': entry.value.actualQuality,
                'url': entry.value.url.toString(),
              },
          ]),
        );
      } on Exception {
        // Playback still owns the validated stream if persistence fails.
      }
    });
  }

  Future<Uri?> lookup(
    String key,
    OnlineQuality quality, {
    bool manualRetry = false,
  }) async {
    await _loaded;
    final failure = _failedSources[key];
    if (failure != null && failure.until > _now) {
      // Give the script a chance to issue a different URL. candidate() still
      // rejects a known bad representation, even for a manual retry.
      if (manualRetry) return null;
      throw failure.error;
    }
    final entry = _entries[key];
    return entry?.actualQuality == quality.name ? entry?.url : null;
  }

  // A parallel validation may already have committed a different address
  // while this script or media probe was awaiting I/O.
  bool superseded(String key, Uri? url) {
    final current = _entries[key];
    return current != null && current.url != url;
  }

  // Redirect hops share URL cooldowns but never bind the script to a CDN.
  void candidate(
    String? key,
    Uri url,
    OnlineQuality quality, {
    LxDurationScope? durationScope,
  }) {
    for (final failure in [
      _failedUrls[(url, null)],
      _failedUrls[(url, quality)],
      if (durationScope != null) _failedDurations[(url, durationScope)],
    ]) {
      if (failure != null && failure.until > _now) {
        if (key != null && !superseded(key, url)) {
          _remember(_failedSources, key, failure);
        }
        throw failure.error;
      }
    }
    if (key != null && !_entries.containsKey(key)) {
      _remember(_provisionalUrls, key, (url, quality));
    }
  }

  // The URL can still be valid for a different song or corrected metadata.
  Future<void> rejectDuration(
    String? key,
    Uri url,
    LxDurationScope scope,
    OnlineException error,
  ) async {
    if (key != null && superseded(key, url)) return;
    final failure = _Failure(_now, error, url: url, scope: scope);
    if (key != null) _remember(_failedSources, key, failure);
    _remember(_failedDurations, (url, scope), failure);
    if (key != null) await discardBinding(key, url);
  }

  // Forget only this lookup result. Other scripts may still use the relay.
  Future<void> discardBinding(
    String key,
    Uri url, {
    bool releaseSourceFailure = false,
  }) async {
    // A peer/preload may discover that this verified binding is now bad.
    // Release its source lookup while preserving the URL/recording cooldown,
    // so the foreground can ask that script for a different address.
    if (releaseSourceFailure && _failedSources[key]?.url == url) {
      _failedSources.remove(key);
    }
    if (_entries[key]?.url == url) {
      _entries.remove(key);
      await _save();
    }
  }

  void fail(
    String? key,
    OnlineException error, [
    Uri? url,
    OnlineQuality? onlyQuality,
  ]) {
    if (key != null && superseded(key, url)) return;
    final failure = _Failure(_now, error, url: url, quality: onlyQuality);
    if (key != null) _remember(_failedSources, key, failure);
    if (url == null) return;
    _remember(_failedUrls, (url, onlyQuality), failure);
    for (final entry in _provisionalUrls.entries) {
      final (otherUrl, quality) = entry.value;
      if (otherUrl == url && (onlyQuality == null || onlyQuality == quality)) {
        _remember(_failedSources, entry.key, failure);
      }
    }
  }

  Future<void> discard(Uri url, [OnlineQuality? onlyQuality]) async {
    final count = _entries.length;
    _entries.removeWhere(
      (_, entry) =>
          entry.url == url &&
          (onlyQuality == null || entry.actualQuality == onlyQuality.name),
    );
    if (count != _entries.length) await _save();
  }

  Future<void> accept(
    String key,
    Uri url,
    OnlineQuality quality, {
    LxDurationScope? durationScope,
    Uri? resolvedUrl,
  }) async {
    // An in-flight validation can succeed after a peer recorded a failure.
    // Clear matching aliases even when the persisted row is unchanged.
    final verified = {url, ?resolvedUrl};
    for (final target in verified) {
      _failedUrls.remove((target, null));
      _failedUrls.remove((target, quality));
      if (durationScope != null) {
        _failedDurations.remove((target, durationScope));
      }
    }
    _failedSources.removeWhere(
      (source, failure) =>
          source == key ||
          (verified.contains(failure.url) &&
              (failure.quality == null || failure.quality == quality) &&
              (failure.scope == null || failure.scope == durationScope)),
    );
    _provisionalUrls.remove(key);
    final entry = (url: url, actualQuality: quality.name);
    if (_entries[key] == entry) return;
    _remember(_entries, key, entry);
    await _save();
  }
}
