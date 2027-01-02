import 'dart:async';
import 'dart:collection';

import '../../audio/controlled_pcm.dart';
import '../domain/online_error.dart';

/// One instance is shared by a source's search, detail and playback operations.
/// Cache hits and in-flight joins never consume a network slot. No auto-retry.
class RequestCoordinator {
  RequestCoordinator({
    this.minimumInterval = const Duration(milliseconds: 1500),
    this.negativeTtl = const Duration(seconds: 30),
    this.maxCacheEntries = 128,
    this.maxPendingRequests = 24,
    DateTime Function()? now,
    Future<void> Function(Duration)? wait,
  }) : _now = now ?? DateTime.now,
       _wait = wait ?? Future<void>.delayed {
    if (minimumInterval.isNegative ||
        negativeTtl.isNegative ||
        maxCacheEntries < 1 ||
        maxPendingRequests < 1) {
      throw ArgumentError('Invalid request limits');
    }
  }

  final Duration minimumInterval;
  final Duration negativeTtl;
  final int maxCacheEntries;
  // Optional reads have their own bound so hung prose cannot fill this queue.
  final int maxPendingRequests;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _wait;
  final _cache = <Object, _Cached>{};
  final _pending = <Object, _Request>{};
  final _queue = Queue<_Request>();
  bool _draining = false;
  bool _closed = false;
  int _rejections = 0;
  int _generation = 0;
  DateTime? _lastStarted;
  DateTime? _blockedUntil;
  OnlineErrorKind _blockKind = OnlineErrorKind.rateLimited;

  Future<T> run<T extends Object>(
    String key, {
    required Duration ttl,
    required Future<T> Function() request,
    PcmCancellation? speculative,
    bool refresh = false,
    bool retrySoftFailure = false,
  }) {
    if (_closed) {
      return Future.error(const OnlineException(OnlineErrorKind.closed));
    }
    if (ttl.isNegative) throw ArgumentError.value(ttl, 'ttl');
    if (speculative?.cancelled == true) {
      return Future.error(const PcmCancelled());
    }
    if (speculative != null && _isBlocked) return Future.error(_blockedError);
    final cached = _cache[key];
    // Playback retries can revisit a transient miss. Refusals, account
    // failures and source-wide cooldowns retain their normal protection.
    final error = cached?.error;
    final retryableFailure =
        retrySoftFailure &&
        speculative == null &&
        error != null &&
        error.canRetryPlaybackFailure &&
        !(error.retryAt?.isAfter(_now()) ?? false);
    if (cached != null &&
        _now().isBefore(cached.until) &&
        (!refresh || error != null && !retryableFailure)) {
      _cache.remove(key);
      _cache[key] = cached;
      return error != null
          ? Future.error(error)
          : Future.value(cached.value as T);
    }
    // A blocked refresh cannot replace the old response. Leave ordinary
    // cache reads available until the original expiry.
    if (_isBlocked) return Future.error(_blockedError);
    _cache.remove(key);
    if (speculative != null) {
      // Background work doesn't displace an existing user request or join a
      // transport with a different cancellation owner.
      if (_pending.values.any((job) => job.lane != _Lane.collection)) {
        return Future.error(const OnlineException(OnlineErrorKind.queueFull));
      }
    } else {
      _preemptSpeculation();
      final pending = _pending[key];
      if (pending != null) {
        return pending.done.future.then((value) => value as T);
      }
    }
    return _enqueue(key, ttl, request, speculative: speculative);
  }

  /// A visible page owns this read. Do not share another page's cancellation
  /// token or cache the raw payload, but do share source-wide pacing/cooldowns.
  Future<T> runTransient<T extends Object>({
    required PcmCancellation cancellation,
    required Future<T> Function() request,
  }) => _runTransient(cancellation: cancellation, request: request);

  /// Optional prose shares source-wide start pacing and rate-limit cooldowns,
  /// but releases the serial slot after sending. Ordinary refusals stay local.
  Future<T> runOptional<T extends Object>({
    required PcmCancellation cancellation,
    required Future<T> Function() request,
  }) => _runTransient(
    cancellation: cancellation,
    request: request,
    lane: _Lane.optional,
  );

  /// One cursor-driven collection sync can progress alongside playback. Its
  /// pages are strictly serial and share account cooldowns and invalidation,
  /// without taking a paced playback slot for every 100 rows.
  Future<T> runCollectionPage<T extends Object>({
    required PcmCancellation cancellation,
    required Future<T> Function() request,
  }) => _runTransient(
    cancellation: cancellation,
    request: request,
    lane: _Lane.collection,
  );

  Future<T> _runTransient<T extends Object>({
    required PcmCancellation cancellation,
    required Future<T> Function() request,
    _Lane lane = _Lane.foreground,
  }) {
    if (_closed) {
      return Future.error(const OnlineException(OnlineErrorKind.closed));
    }
    if (cancellation.cancelled) return Future.error(const PcmCancelled());
    if (_isBlocked) return Future.error(_blockedError);
    if (lane != _Lane.collection) _preemptSpeculation();
    return _enqueue(
      Object(),
      Duration.zero,
      request,
      owner: cancellation,
      lane: lane,
    );
  }

  Future<T> _enqueue<T extends Object>(
    Object key,
    Duration ttl,
    Future<T> Function() request, {
    PcmCancellation? speculative,
    PcmCancellation? owner,
    _Lane lane = _Lane.foreground,
  }) {
    if (_isBlocked) return Future.error(_blockedError);
    final limit = lane == _Lane.collection ? 1 : maxPendingRequests;
    if (_pending.values.where((job) => job.lane == lane).length >= limit) {
      return Future.error(const OnlineException(OnlineErrorKind.queueFull));
    }
    final job = _Request(
      key,
      ttl,
      request,
      _generation,
      speculative,
      owner,
      lane,
    );
    _pending[key] = job;
    final detach = owner?.listen(() {
      _queue.remove(job);
      _pending.remove(job.key);
      if (!job.done.isCompleted) job.done.completeError(const PcmCancelled());
    });
    final result = job.done.future.then((value) => value as T);
    if (lane == _Lane.collection) {
      scheduleMicrotask(() => unawaited(_run(job, null)));
    } else {
      _queue.add(job);
    }
    if (!_draining && _queue.isNotEmpty) {
      _draining = true;
      scheduleMicrotask(() => unawaited(_drain()));
    }
    return detach == null ? result : result.whenComplete(detach);
  }

  void _preemptSpeculation() {
    for (final job in _pending.values.toList()) {
      final scope = job.speculative;
      if (scope == null) continue;
      _pending.remove(job.key);
      _queue.remove(job);
      scope.cancel();
      if (!job.done.isCompleted) job.done.completeError(const PcmCancelled());
    }
  }

  bool get _isBlocked =>
      _blockedUntil != null && _now().isBefore(_blockedUntil!);
  OnlineException get _blockedError =>
      OnlineException(_blockKind, retryAt: _blockedUntil);

  Future<void> _drain() async {
    try {
      while (_queue.isNotEmpty && !_closed) {
        final job = _queue.firstWhere(
          (job) => !job.optional,
          orElse: () => _queue.first,
        );
        _queue.remove(job);
        if (job.generation != _generation) continue;
        final started = job.optional ? Completer<void>() : null;
        final running = _run(job, started);
        if (started == null) {
          await running;
        } else {
          unawaited(running);
          await started.future;
        }
      }
    } finally {
      _draining = false;
    }
  }

  Future<void> _run(_Request job, Completer<void>? started) async {
    try {
      final scope = job.speculative ?? job.owner;
      scope?.check();
      if (_isBlocked) throw _blockedError;
      final paced = job.lane != _Lane.collection;
      if (paced && _lastStarted != null) {
        final delay = _lastStarted!.add(minimumInterval).difference(_now());
        if (delay > Duration.zero) {
          final waiting = _wait(delay);
          await (scope?.until(waiting) ?? waiting);
        }
      }
      if (_closed || job.generation != _generation) return;
      if (_isBlocked) throw _blockedError;
      scope?.check();
      if (paced) _lastStarted = _now();
      final pending = job.request();
      started?.complete();
      final value = await (scope?.until(pending) ?? pending);
      scope?.check();
      if (_closed || job.generation != _generation) return;
      // A response sent before a concurrent limit must not reset its backoff.
      if (!_isBlocked) _rejections = 0;
      if (job.owner == null) {
        _remember(job.key, _Cached.value(value, _now().add(job.ttl)));
      }
      job.done.complete(value);
    } on PcmCancelled catch (error) {
      if (!job.done.isCompleted) job.done.completeError(error);
    } on OnlineException catch (error) {
      if (_closed) return;
      final stale = job.generation != _generation;
      var reported = error;
      if (error.kind == OnlineErrorKind.rateLimited ||
          (!stale && !job.optional && error.kind == OnlineErrorKind.rejected)) {
        // A failed queued request does not extend the same cooldown.
        if (!_isBlocked) {
          final seconds = (60 * (1 << _rejections.clamp(0, 4))).clamp(60, 900);
          _rejections++;
          var until = _now().add(Duration(seconds: seconds));
          if (error.retryAt != null && error.retryAt!.isAfter(until)) {
            until = error.retryAt!;
          }
          _blockedUntil = until;
          _blockKind = error.kind;
        } else if (error.kind == OnlineErrorKind.rateLimited) {
          // Concurrent responses may carry a longer server deadline. A queued
          // blocked error only repeats the current deadline, so never extends it.
          final retryAt = error.retryAt;
          if (retryAt != null && retryAt.isAfter(_blockedUntil!)) {
            _blockedUntil = retryAt;
          }
          _blockKind = OnlineErrorKind.rateLimited;
        }
        reported = error.withRetryAt(_blockedUntil!);
      }
      if (stale) return;
      var until = _now().add(negativeTtl);
      if (reported.retryAt != null && reported.retryAt!.isAfter(until)) {
        until = reported.retryAt!;
      }
      if (job.speculative == null &&
          job.owner == null &&
          reported.cacheFailure) {
        _remember(job.key, _Cached.error(reported, until));
      }
      if (!job.done.isCompleted) job.done.completeError(reported);
    } catch (_) {
      if (_closed || job.generation != _generation) return;
      const error = OnlineException(OnlineErrorKind.transport);
      if (job.speculative == null && job.owner == null) {
        _remember(job.key, _Cached.error(error, _now().add(negativeTtl)));
      }
      if (!job.done.isCompleted) job.done.completeError(error);
    } finally {
      if (started != null && !started.isCompleted) started.complete();
      if (job.done.isCompleted && identical(_pending[job.key], job)) {
        _pending.remove(job.key);
      }
    }
  }

  void _remember(Object key, _Cached value) {
    _cache.remove(key);
    _cache[key] = value;
    while (_cache.length > maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _cache.clear();
    _queue.clear();
    for (final job in _pending.values.toList()) {
      job.speculative?.cancel();
      if (!job.done.isCompleted) {
        job.done.completeError(const OnlineException(OnlineErrorKind.closed));
      }
      job.owner?.cancel();
    }
    _pending.clear();
  }

  /// Account changes discard data/queued work, without bypassing rate limits.
  void invalidate({OnlineErrorKind reason = OnlineErrorKind.sessionChanged}) {
    if (_closed) return;
    _generation++;
    _cache.clear();
    _queue.clear();
    for (final job in _pending.values.toList()) {
      job.speculative?.cancel();
      if (!job.done.isCompleted) {
        job.done.completeError(OnlineException(reason));
      }
      job.owner?.cancel();
    }
    _pending.clear();
  }
}

enum _Lane { foreground, optional, collection }

class _Request {
  _Request(
    this.key,
    this.ttl,
    this.request,
    this.generation,
    this.speculative,
    this.owner,
    this.lane,
  );
  final Object key;
  final Duration ttl;
  final Future<Object> Function() request;
  final int generation;
  final PcmCancellation? speculative, owner;
  final _Lane lane;
  bool get optional => lane == _Lane.optional;
  final done = Completer<Object>();
}

class _Cached {
  _Cached.value(this.value, this.until) : error = null;
  _Cached.error(this.error, this.until) : value = null;
  final Object? value;
  final OnlineException? error;
  final DateTime until;
}
