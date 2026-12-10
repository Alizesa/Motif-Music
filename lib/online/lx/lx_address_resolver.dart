import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import '../qq/qq_track.dart';
import 'lx_music_platform.dart';
import 'lx_audio_check.dart';
import 'lx_preload_budget.dart';
import 'lx_native_worker.dart';
import 'lx_network.dart';
import 'lx_backend_selection.dart';
import 'lx_platform_catalog.dart';
import 'lx_playback_source.dart';
import 'lx_request_error.dart';
import 'lx_source_store.dart';

typedef LxRun = Future<Map<String, Object?>> Function(
  Uint8List script, {
  required Map<String, String> info,
  Map<String, Object?>? event,
  required LxRequestHandler onRequest,
  required PcmCancellation cancellation,
});
typedef LxFetch = Future<Map<String, Object?>> Function(
  LxApiRequest,
  PcmCancellation,
);
typedef LxPublicDetail = Future<QqTrack> Function(
  String mid, {
  required int songType,
});

typedef LxAudioTarget = ({Uri uri, int? durationMs});

/// Resolves candidates for one enabled script revision. Never changes the
/// requested tier or selects other imported scripts.
final class LxAddressResolver {
  const LxAddressResolver({
    required this.source,
    required this.store,
    required this.run,
    required this.fetch,
    required this.publicDetail,
    required this.catalog,
  });
  final LxStoredSource source;
  final LxSourceStore store;
  final LxRun run;
  final LxFetch fetch;
  final LxPublicDetail? publicDetail;
  final LxPlatformCatalog catalog;

  Future<LxAudioTarget> resolve(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation work,
    DiagnosticTrace? trace, {
    LxPlatform? onlyPlatform,
    bool requireDuration = false,
    required LxBackendSelection backends,
  }) => select(
    track,
    quality,
    work,
    trace,
    onlyPlatform: onlyPlatform,
    requireDuration: requireDuration,
    backends: backends,
    accept: (target, _, _) => target,
  );

  /// A playback URL is only provisional. Inspect the media before returning
  /// so a bad representation can still advance within the same script.
  Future<T> select<T>(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation work,
    DiagnosticTrace? trace, {
    LxPlatform? onlyPlatform,
    bool requireDuration = false,
    required LxBackendSelection backends,
    LxPreloadBudget? preloadBudget,
    required FutureOr<T> Function(LxAudioTarget, PcmCancellation, LxPlatform)
    accept,
  }) async {
    if (!source.qualities.contains(quality)) {
      throw const OnlineException(OnlineErrorKind.unsupportedQuality);
    }
    final scope = PcmCancellation();
    final detach = work.listen(scope.cancel);
    // One foreground deadline across metadata, all platform attempts and
    // playback validation. Workers are reaped before admitting another.
    final deadline = Timer(lxWorkerTimeout, scope.cancel);
    try {
      scope.check();
      final prepared = preloadBudget != null
          ? track
          : await _prepareTrack(track, quality, scope, trace);
      scope.check();
      if ((requireDuration || onlyPlatform != null) &&
          (prepared.durationMs ?? 0) <= 0) {
        throw const LxAudioCheckFailure.missingTrackDuration();
      }
      final script = await store.read(source);
      scope.check();
      OnlineException? firstFailure;
      OnlineException? mediaFailure;
      for (final platform
          in onlyPlatform == null ? LxPlatform.values : [onlyPlatform]) {
        if (!source.supports(platform, quality)) continue;
        scope.check();
        final Uri uri;
        try {
          Map<String, Object?>? music;
          if (platform == LxPlatform.tx) {
            music = lxQqMusicInfo(prepared);
          } else {
            trace?.record(DiagnosticEvent.lxPlatformMatch, {
              DiagnosticField.platform: platform,
              DiagnosticField.state: DiagnosticResult.started,
            });
            final LxPlatformMatch match;
            try {
              match = await catalog.match(
                platform,
                prepared,
                quality,
                scope,
                backends: backends,
              );
            } on OnlineException catch (error) {
              trace?.record(DiagnosticEvent.lxPlatformMatch, {
                DiagnosticField.platform: platform,
                DiagnosticField.state: DiagnosticResult.failed,
                ...diagnosticFailure(error),
              });
              // An unreadable catalog isn't a script/runtime failure. Skip this
              // catalog only; cancellation, policy and cooldowns still stop.
              if (error.kind == OnlineErrorKind.malformedResponse) {
                continue;
              }
              rethrow;
            }
            scope.check();
            music = match.music;
            trace?.record(DiagnosticEvent.lxPlatformMatch, {
              DiagnosticField.platform: platform,
              DiagnosticField.reason: match.reason,
              DiagnosticField.cached: match.cached,
              DiagnosticField.state:
                  match.reason == LxMatchReason.insufficientMetadata
                  ? DiagnosticResult.skipped
                  : music == null
                  ? DiagnosticResult.mismatched
                  : DiagnosticResult.succeeded,
            });
            if (music == null) continue;
          }
          uri = await _scriptAddress(
            script,
            platform,
            music,
            quality,
            scope,
            trace,
            preloadBudget: preloadBudget,
            backends: backends,
          );
        } on OnlineException catch (error) {
          scope.check();
          if (!const {
                OnlineErrorKind.unavailable,
                OnlineErrorKind.unsupported,
                OnlineErrorKind.unsupportedQuality,
                OnlineErrorKind.unsupportedRequest,
                OnlineErrorKind.transport,
              }.contains(error.kind) ||
              (error is LxRequestException && error.isTlsFailure)) {
            rethrow;
          }
          firstFailure ??= error;
          continue;
        }
        scope.check();
        try {
          return await accept(
            (uri: uri, durationMs: prepared.durationMs),
            scope,
            platform,
          );
        } on OnlineException catch (error) {
          scope.check();
          if (onlyPlatform != null || !canTryNextSource(error)) rethrow;
          if (error is LxAudioCheckFailure || mediaFailure == null) {
            mediaFailure = error;
          }
        }
      }
      throw mediaFailure ??
          firstFailure ??
          const OnlineException(OnlineErrorKind.unavailable);
    } on PcmCancelled {
      work.check();
      throw const LxRequestException(LxRequestFailure.scriptTimeout);
    } finally {
      deadline.cancel();
      detach();
      scope.cancel();
    }
  }

  Future<Uri> _scriptAddress(
    LxScriptDocument script,
    LxPlatform platform,
    Map<String, Object?> music,
    OnlineQuality quality,
    PcmCancellation work,
    DiagnosticTrace? trace, {
    LxPreloadBudget? preloadBudget,
    required LxBackendSelection backends,
  }) async {
    final broker = _LxRequestBroker(
      fetch,
      trace,
      preloadBudget,
      backends,
      source.id,
    );
    trace?.record(DiagnosticEvent.lxScript, {
      DiagnosticField.platform: platform,
      DiagnosticField.state: DiagnosticResult.started,
    });
    final Map<String, Object?> result;
    try {
      result = await run(
        script.bytes,
        info: script.info,
        event: {
          'source': platform.name,
          'action': 'musicUrl',
          'info': {'type': quality.lxValue, 'musicInfo': music},
        },
        onRequest: broker.request,
        cancellation: work,
      );
    } on OnlineException catch (error) {
      work.check();
      final failure = broker.terminal ?? error;
      trace?.record(DiagnosticEvent.lxScript, {
        DiagnosticField.platform: platform,
        DiagnosticField.state: DiagnosticResult.failed,
        ...diagnosticFailure(failure),
      });
      throw failure;
    } finally {
      broker.close();
    }
    work.check();
    final endpoint = checkedLxEndpoint(result['url']);
    final withheld =
        endpoint != null &&
        (!backends.allows(endpoint) || broker.missingIndependentReply);
    final uri = withheld ? null : endpoint?.uri;
    trace?.record(DiagnosticEvent.lxScript, {
      DiagnosticField.platform: platform,
      if (broker.terminal case final error?) ...diagnosticFailure(error),
      if (uri == null && broker.terminal == null)
        DiagnosticField.reason: withheld
            ? _backendUnavailable.reason
            : _scriptFailure(result['error']),
      DiagnosticField.state: uri == null || broker.terminal != null
          ? DiagnosticResult.failed
          : DiagnosticResult.succeeded,
    });
    if (broker.terminal != null) throw broker.terminal!;
    if (result['error'] == 'rateLimited') {
      throw const OnlineException(OnlineErrorKind.rateLimited);
    }
    if (result['error'] == 'cancelled') {
      throw const LxRequestException(LxRequestFailure.scriptCancelled);
    }
    if (withheld) throw _backendUnavailable;
    if (uri != null) return uri;
    if (result.containsKey('url')) {
      throw const LxRequestException(LxRequestFailure.mediaAddress);
    }
    if (result['error'] == 'timeout') {
      throw const LxRequestException(LxRequestFailure.scriptTimeout);
    }
    if (!broker.admitted && broker.denied != null) throw broker.denied!;
    if (broker.lastTransportFailure case final failure?) throw failure;
    if (broker.missingIndependentReply) throw _backendUnavailable;
    throw OnlineException(switch (result['error']) {
      'unsupported' => OnlineErrorKind.unsupported,
      'unavailable' => OnlineErrorKind.unavailable,
      'init' || 'script' => OnlineErrorKind.scriptFailed,
      _ => OnlineErrorKind.operationRejected,
    });
  }

  Future<QqTrack> _prepareTrack(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation work,
    DiagnosticTrace? trace,
  ) async {
    final detail = publicDetail;
    if (detail == null ||
        ((track.durationMs ?? 0) > 0 &&
            track.artists.isNotEmpty &&
            track.title.trim().isNotEmpty &&
            (!source.supports(LxPlatform.tx, quality) ||
                (track.mediaMid != null &&
                    track.qualitySizes.containsKey(quality))))) {
      trace?.record(DiagnosticEvent.lxCatalog, {
        DiagnosticField.state: DiagnosticResult.skipped,
      });
      return track;
    }
    work.check();
    trace?.record(DiagnosticEvent.lxCatalog, {
      DiagnosticField.state: DiagnosticResult.started,
    });
    try {
      // The public client owns caching, coalescing and rate limits. Do not let
      // a queued catalog lookup indefinitely delay or block script resolution.
      final extra = await work.until(
        detail(
          track.mid,
          songType: track.songType,
        ).timeout(const Duration(seconds: 5)),
      );
      work.check();
      if (extra.mid != track.mid ||
          (extra.songType != track.songType &&
              (extra.songId == null || extra.songId != track.songId)) ||
          (track.songId != null &&
              extra.songId != null &&
              extra.songId != track.songId)) {
        trace?.record(DiagnosticEvent.lxCatalog, {
          DiagnosticField.state: DiagnosticResult.mismatched,
        });
        return track;
      }
      trace?.record(DiagnosticEvent.lxCatalog, {
        DiagnosticField.state: DiagnosticResult.succeeded,
      });
      return QqTrack(
        mid: track.mid,
        title: track.title.trim().isEmpty ? extra.title : track.title,
        artists: track.artists.isEmpty ? extra.artists : track.artists,
        album: track.album.trim().isEmpty ? extra.album : track.album,
        songType: track.songType,
        songId: track.songId ?? extra.songId,
        albumMid: track.albumMid ?? extra.albumMid,
        mediaMid: track.mediaMid ?? extra.mediaMid,
        durationMs: (track.durationMs ?? 0) > 0
            ? track.durationMs
            : extra.durationMs,
        qualitySizes: {...extra.qualitySizes, ...track.qualitySizes},
      );
    } on Exception catch (error) {
      if (error is! OnlineException && error is! TimeoutException) rethrow;
      if (trace?.active == true) {
        trace!.record(DiagnosticEvent.lxCatalog, {
          DiagnosticField.state: DiagnosticResult.failed,
          ...diagnosticFailure(error),
        });
      }
      if (error is OnlineException &&
          const {
            OnlineErrorKind.rateLimited,
            OnlineErrorKind.rejected,
            OnlineErrorKind.closed,
            OnlineErrorKind.tls,
            OnlineErrorKind.certificate,
            OnlineErrorKind.trustStoreUnavailable,
            OnlineErrorKind.sessionChanged,
          }.contains(error.kind)) {
        rethrow;
      }
      // Some scripts can resolve the original sparse catalog row directly.
      return track;
    }
  }
}

enum _ScriptFailure {
  init,
  script,
  unsupported,
  unavailable,
  rateLimited,
  cancelled,
  timeout,
  unknown,
}

_ScriptFailure _scriptFailure(Object? raw) =>
    _ScriptFailure.values.where((v) => v.name == raw).firstOrNull ??
    _ScriptFailure.unknown;

// Like Android's HTTP dispatcher, queue excess work for an origin instead of
// failing the script's next candidate. The exchange separately bounds total
// live frames. A transferred slot belongs to its waiter until it unwinds.
final class _OriginSlots {
  int running = 0;
  final _waiting = <Completer<void>>{};

  Future<void> acquire(PcmCancellation scope) async {
    if (running < 5) {
      running++;
      return;
    }
    final turn = Completer<void>();
    _waiting.add(turn);
    final unlink = scope.listen(() {
      if (_waiting.remove(turn)) turn.completeError(const PcmCancelled());
    });
    try {
      await turn.future;
    } finally {
      unlink();
    }
  }

  void release() {
    if (_waiting.isEmpty) {
      running--;
    } else {
      final next = _waiting.first;
      _waiting.remove(next);
      next.complete();
    }
  }
}

const _backendUnavailable = LxRequestException(
  LxRequestFailure.upgradedBackendUnavailable,
);

/// One script-originated request, not a template to replay at another host.
/// Before any recovery it retains the normal API options. Once an upgraded
/// origin is abandoned, only an independently supplied anonymous read is eligible.
final class _ApiFlight {
  _ApiFlight(this.request) : hops = [request.endpoint];
  final LxApiRequest request;
  final List<LxEndpoint> hops;
  bool retired = false;
  bool independentPeerAnswered = false;
  bool get readOnly =>
      (request.method == 'GET' || request.method == 'HEAD') &&
      request.body == null;

  // This deliberately narrow exception is for public track lookup, not
  // authenticated query parameters, forms, or transfer of script API keys.
  static bool publicQuery(Uri uri) {
    const fields = {
      'id',
      'mid',
      'rid',
      'hash',
      'songid',
      'songmid',
      'song_id',
      'song_mid',
      'mediamid',
      'media_mid',
      'quality',
      'level',
      'br',
      'bitrate',
      'type',
      'source',
      'platform',
      'format',
      'name',
      'singer',
      'artist',
      'title',
      'album',
      'q',
      'keyword',
    };
    try {
      return uri.queryParametersAll.keys.every(
        (k) => fields.contains(k.toLowerCase()),
      );
    } on FormatException {
      return false;
    }
  }

  bool get directUpgradedLookup =>
      request.endpoint.upgraded &&
      readOnly &&
      publicQuery(request.uri) &&
      hops.length == 1;

  bool get publicHttpsRead =>
      readOnly &&
      request.headers.keys.every(
        const {'accept', 'user-agent', 'accept-language'}.contains,
      ) &&
      hops.every((e) => !e.upgraded && publicQuery(e.uri));

  bool allowed(LxBackendSelection backends, String sourceId) {
    if (!backends.recovering) return true;
    if (!hops.every(backends.allows)) return false;
    // A separately selected script supplies its own request options. Never
    // replay the failed lookup's headers, body or address at another host.
    return !backends.needsIndependentReply(sourceId) || publicHttpsRead;
  }

  void checkHop(
    LxEndpoint endpoint,
    LxBackendSelection backends,
    String sourceId,
  ) {
    if (hops.last != endpoint) hops.add(endpoint);
    if (!allowed(backends, sourceId)) throw _backendUnavailable;
  }
}

final class _LxRequestBroker {
  _LxRequestBroker(
    this.fetch,
    this.trace,
    this.preloadBudget,
    this.backends,
    this.sourceId,
  );
  final LxBackendSelection backends;
  final String sourceId;
  bool _independentReply = false, _skippedLookup = false;
  bool get missingIndependentReply =>
      (backends.needsIndependentReply(sourceId) || _skippedLookup) &&
      !_independentReply;
  final LxPreloadBudget? preloadBudget;
  final _origins = <String, _OriginSlots>{};
  int _inFlight = 0;
  final LxFetch fetch;
  final DiagnosticTrace? trace;
  bool admitted = false;
  int _candidates = 0;
  final _active = <PcmCancellation, _ApiFlight>{};
  bool _closed = false;
  int _lastObservedCandidate = 0;
  OnlineException? lastTransportFailure;
  OnlineException? denied;
  OnlineException? terminal;

  void _observe(int candidate, OnlineException? failure) {
    // Report the newest admitted candidate's outcome even if an older HTTP
    // request finished later. The delivery order to the script is unaffected.
    if (candidate < _lastObservedCandidate) return;
    _lastObservedCandidate = candidate;
    lastTransportFailure = failure;
  }

  void _stop(OnlineException cause, PcmCancellation origin) {
    terminal ??= cause;
    for (final peer in _active.keys.toList()) {
      if (!identical(peer, origin)) peer.cancel();
    }
  }

  void close() {
    _closed = true;
    for (final scope in _active.keys.toList()) {
      scope.cancel();
    }
  }

  Future<Map<String, Object?>> request(
    Map<String, Object?> message,
    PcmCancellation cancellation,
  ) async {
    const refused = {'error': 'denied'};
    cancellation.check();
    if (_closed) throw const PcmCancelled();
    final candidate = ++_candidates;
    if (terminal case final failure?) {
      trace?.record(DiagnosticEvent.lxApiFailure, {
        DiagnosticField.candidate: candidate,
        DiagnosticField.state: DiagnosticResult.skipped,
        ...diagnosticFailure(failure),
      });
      return refused;
    }
    // Keep the original prefetch accounting except for lookups already
    // excluded by this recovery: those never take a network slot.
    final reserveAfterPolicy = backends.recovering;
    if (!reserveAfterPolicy && preloadBudget?.reserveScriptRequest() == false) {
      return refused;
    }
    final uri = checkedLxUrl(message['url']);
    if (uri == null) {
      denied ??= const LxRequestException(LxRequestFailure.apiAddress);
      trace?.record(DiagnosticEvent.lxApiFailure, {
        DiagnosticField.candidate: candidate,
        DiagnosticField.reason: LxRequestFailure.apiAddress,
      });
      return refused;
    }
    final watch = trace?.active == true ? (Stopwatch()..start()) : null;
    var redirects = 0;
    final io = PcmCancellation();
    final detach = cancellation.listen(io.cancel);
    _ApiFlight? flight;
    _OriginSlots? slots;
    var acquired = false;
    var expired = false;
    var started = false;
    Timer? deadline;
    Map<String, Object?> skip() {
      _skippedLookup = true;
      trace?.record(DiagnosticEvent.lxApiFailure, {
        DiagnosticField.candidate: candidate,
        DiagnosticField.state: started
            ? DiagnosticResult.failed
            : DiagnosticResult.skipped,
        if (started) DiagnosticField.redirects: redirects,
        DiagnosticField.reason: _backendUnavailable.reason,
      });
      return refused;
    }

    try {
      final request = LxApiRequest.parse(
        message,
        beforeHop: (endpoint) {
          io.check();
          flight!.checkHop(endpoint, backends, sourceId);
        },
        onRedirect: () {
          io.check();
          redirects++;
        },
      );
      final route = flight = _ApiFlight(request);
      if (!route.allowed(backends, sourceId)) return skip();
      if (reserveAfterPolicy &&
          preloadBudget?.reserveScriptRequest() == false) {
        return refused;
      }
      _active[io] = route;
      // The LX request clock includes time spent waiting for this origin.
      deadline = Timer(request.timeout, () {
        expired = true;
        io.cancel();
      });
      slots = _origins.putIfAbsent(uri.host, _OriginSlots.new);
      await slots.acquire(io);
      acquired = true;
      _inFlight++;
      io.check();
      if (!route.allowed(backends, sourceId)) return skip();
      admitted = true;
      started = true;
      if (trace?.active == true) {
        trace!.record(DiagnosticEvent.lxApiStart, {
          DiagnosticField.candidate: candidate,
          DiagnosticField.inFlight: _inFlight,
          DiagnosticField.timeoutMs: request.timeout.inMilliseconds,
        });
      }
      final Map<String, Object?> response;
      try {
        response = await fetch(request, io);
      } finally {
        io.check();
      }
      // Deliver upstream HTTP status to the callback, but do not let an
      // access refusal/rate limit cause more requests or platform rotation.
      switch (response['statusCode']) {
        case 401 || 403 || 407:
          _stop(const OnlineException(OnlineErrorKind.rejected), io);
        case 429:
          _stop(const OnlineException(OnlineErrorKind.rateLimited), io);
      }
      if (terminal == null && !route.allowed(backends, sourceId)) return skip();
      final statusCode = response['statusCode'];
      if (terminal == null &&
          statusCode is int &&
          statusCode >= 200 &&
          statusCode < 300) {
        if (backends.recovering) {
          _independentReply =
              true; // route.allowed was rechecked after the await.
        } else if (_active.length > 1 && route.publicHttpsRead) {
          // A parallel HTTPS candidate can finish BEFORE the upgrade fails.
          // Associate that proof only with currently outstanding upgrades; a
          // completed prior lookup is not a permanent license to return a URL.
          for (final pending in _active.values) {
            if (pending.request.endpoint.upgraded &&
                route.hops.every(
                  (e) => e.uri.host != pending.request.uri.host,
                )) {
              pending.independentPeerAnswered = true;
            }
          }
        }
      }
      final result = {'response': response};
      if (watch != null) {
        final status = response['statusCode'];
        trace?.record(DiagnosticEvent.lxApiResponse, {
          DiagnosticField.candidate: candidate,
          DiagnosticField.elapsedMs: watch.elapsedMilliseconds,
          DiagnosticField.redirects: redirects,
          if (status is int && status >= 100 && status <= 599)
            DiagnosticField.status: status,
        });
      }
      _observe(candidate, null);
      // Reserve room for the exchange's one-use numeric ID in the same frame.
      if (utf8
              .encode(jsonEncode({...result, 'id': lxScriptExchangeLimit}))
              .length >
          lxMessageLimit) {
        _stop(const OnlineException(OnlineErrorKind.malformedResponse), io);
        return refused;
      }
      return result;
    } on PcmCancelled catch (error) {
      if (flight?.retired == true &&
          !cancellation.cancelled &&
          !_closed &&
          terminal == null) {
        return skip();
      }
      if (expired && !cancellation.cancelled && !_closed && terminal == null) {
        const failure = LxRequestException(LxRequestFailure.timeout);
        _recordFailure(candidate, failure, watch);
        _observe(candidate, failure);
        return refused;
      }
      _recordFailure(candidate, error, watch);
      rethrow;
    } on OnlineException catch (error) {
      io.check();
      if (backends.recovering &&
          error is LxRequestException &&
          error.reason == LxRequestFailure.upgradedBackendUnavailable) {
        return skip();
      }
      final abandon =
          error is LxRequestException &&
          error.reason == LxRequestFailure.certificate &&
          error.certificateHint == LxCertificateHint.untrustedIssuer &&
          !backends.recovering &&
          redirects == 0 &&
          acquired &&
          flight?.directUpgradedLookup == true;
      _recordFailure(candidate, error, watch, abandoned: abandon);
      if (abandon) {
        // TLS failed before any HTTP bytes on the guessed endpoint. Never
        // reopen it, resend this message, or give the script the peer certificate.
        backends.abandonUpgrade(sourceId, uri.host);
        _independentReply = flight!.independentPeerAnswered;
        for (final peer in _active.entries.toList()) {
          if (!identical(peer.key, io) &&
              !peer.value.allowed(backends, sourceId)) {
            peer.value.retired = true;
            peer.key.cancel();
          }
        }
        _observe(candidate, _backendUnavailable);
      } else if (error is LxRequestException &&
          const {
            LxRequestFailure.headers,
            LxRequestFailure.method,
            LxRequestFailure.body,
          }.contains(error.reason)) {
        denied = error;
      } else if (error is LxRequestException &&
          error.reason == LxRequestFailure.certificate) {
        _stop(error, io);
      } else if (error.kind == OnlineErrorKind.transport) {
        _observe(candidate, error);
      } else {
        _stop(error, io);
      }
      return refused;
    } on IOException catch (error) {
      io.check();
      _recordFailure(candidate, error, watch);
      _observe(candidate, const LxRequestException(LxRequestFailure.connect));
      return refused;
    } on FormatException catch (error) {
      io.check();
      _recordFailure(candidate, error, watch);
      _stop(const OnlineException(OnlineErrorKind.malformedResponse), io);
      return refused;
    } finally {
      deadline?.cancel();
      if (acquired) {
        _inFlight--;
        slots!.release();
        if (slots.running == 0) _origins.remove(uri.host);
      }
      _active.remove(io);
      detach();
      io.cancel();
    }
  }

  void _recordFailure(
    int candidate,
    Object error,
    Stopwatch? watch, {
    bool abandoned = false,
  }) {
    if (trace?.active != true) return;
    trace!.record(DiagnosticEvent.lxApiFailure, {
      DiagnosticField.candidate: candidate,
      DiagnosticField.elapsedMs: watch?.elapsedMilliseconds,
      if (abandoned) DiagnosticField.upgradedBackendAbandoned: true,
      ...diagnosticFailure(error),
    });
  }
}
