import 'dart:convert';

import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import 'lx_http_connection.dart' show checkedLxUrl;

typedef _Failure = ({Duration until, OnlineException error});

/// Shared by the scripts in one store. Only verified playback addresses
/// survive a restart. Cooldowns use elapsed time and never go to disk.
final class LxUrlCache {
  LxUrlCache({
    required Future<String?> Function() read,
    required Future<void> Function(String) write,
    Duration Function()? elapsed,
  }) : _read = read,
       _write = write,
       _elapsed = elapsed;

  final Future<String?> Function() _read;
  final Future<void> Function(String) _write;
  final Duration Function()? _elapsed;
  final _clock = Stopwatch()..start();
  Duration get _now => _elapsed?.call() ?? _clock.elapsed;
  final _entries = <String, ({Uri url, String actualQuality})>{};
  final _failedUrls = <(Uri, OnlineQuality?), _Failure>{};
  final _failedSources = <String, _Failure>{};
  final _sourceUrls = <String, (Uri, OnlineQuality)>{};
  late final Future<void> _loaded = _load();
  Future<void> _pending = Future.value();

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

  Future<void> _save() => _pending = _pending.then((_) async {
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

  Future<Uri?> lookup(String key, OnlineQuality quality) async {
    await _loaded;
    final failure = _failedSources[key];
    if (failure != null && failure.until > _now) throw failure.error;
    final entry = _entries[key];
    return entry?.actualQuality == quality.name ? entry?.url : null;
  }

  void candidate(String key, Uri url, OnlineQuality quality) {
    for (final tier in [null, quality]) {
      final failure = _failedUrls[(url, tier)];
      if (failure != null && failure.until > _now) {
        _remember(_failedSources, key, failure);
        throw failure.error;
      }
    }
    _remember(_sourceUrls, key, (url, quality));
  }

  void fail(
    String key,
    OnlineException error, [
    Uri? url,
    OnlineQuality? onlyQuality,
  ]) {
    final failure = (until: _now + const Duration(seconds: 30), error: error);
    _remember(_failedSources, key, failure);
    if (url == null) return;
    _remember(_failedUrls, (url, onlyQuality), failure);
    for (final entry in _sourceUrls.entries) {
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

  Future<void> accept(String key, Uri url, OnlineQuality quality) async {
    _failedSources.remove(key);
    final entry = (url: url, actualQuality: quality.name);
    if (_entries[key] == entry) return;
    _remember(_entries, key, entry);
    await _save();
  }
}
