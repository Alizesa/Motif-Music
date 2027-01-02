import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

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
import 'lx_selection_failure.dart';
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

typedef LxAudioTarget = ({
  Uri uri,
  bool cached,
  int? durationMs,
  OnlineQuality quality,
  void Function(Uri)? onRedirect,
});

/// Cancel a script URL request after twelve seconds, then await worker cleanup
/// before admitting another candidate. The worker and source-order deadlines
/// remain wider.
const lxSourceRequestTimeout = Duration(seconds: 12);

/// Resolves candidates for one enabled script revision.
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
  final LxRun? run;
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
    playback: false,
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
    bool allowQualityFallback = false,
    LxPreloadBudget? preloadBudget,
    bool playback = true,
    required FutureOr<T> Function(LxAudioTarget, PcmCancellation, LxPlatform)
    accept,
  }) async {
    final tiers = lxQualityCandidates(
      quality,
      allowQualityFallback: playback && allowQualityFallback,
    );
    if (!tiers.any(source.qualities.contains)) {
      throw const OnlineException(OnlineErrorKind.unsupportedQuality);
    }
    final scope = PcmCancellation();
    final detach = work.listen(scope.cancel);
    // One foreground deadline across metadata, all platform attempts and
    // playback validation. Workers are reaped before admitting another.
    final deadline = Timer(lxWorkerTimeout, scope.cancel);
    try {
      scope.check();
      final prepared = await _prepareTrack(
        track,
        onlyPlatform != null && onlyPlatform != LxPlatform.tx
            ? null
            : tiers.where((q) => source.supports(LxPlatform.tx, q)).firstOrNull,
        scope,
        trace,
        backends.catalog,
      );
      scope.check();
      if ((requireDuration || onlyPlatform != null) &&
          (prepared.durationMs ?? 0) <= 0) {
        throw const LxAudioCheckFailure.missingTrackDuration();
      }
      late final script = store.read(source);
      final cache = playback ? store.urls : null;
      final canRefresh = playback && preloadBudget == null;
      final manualRetry = canRefresh && backends.manualRetry;
      final durationScope = (
        prepared.identity,
        prepared.songId,
        prepared.mediaMid,
        prepared.durationMs,
      );
      OnlineException? firstDownloadFailure;
      final failures = LxSelectionFailures();
      for (final platform
          in onlyPlatform == null ? LxPlatform.values : [onlyPlatform]) {
        final supported = tiers.where((q) => source.supports(platform, q));
        if (supported.isEmpty) continue;
        // LX permits 128k on sparse QQ rows without size hints. A tier that
        // cannot be requested isn't an additional failed media candidate.
        final available =
            platform == LxPlatform.tx && playback && allowQualityFallback
            ? supported.where(
                (q) =>
                    q == OnlineQuality.standard ||
                    (prepared.qualitySizes[q] ?? 0) > 0,
              )
            : supported;
        if (available.isEmpty) {
          failures.record(
            const OnlineException(OnlineErrorKind.unsupportedQuality),
            source: DiagnosticSource.lx,
          );
          continue;
        }
        // A catalog tier is provisional until its media passes validation.
        // Playback may descend within this script/platform; downloads supply
        // exactly one tier and never enter a lower-quality request.
        for (final actual in available) {
          scope.check();
          late final String key;
          var requesting = false;
          try {
            Map<String, Object?>? music;
            if (platform == LxPlatform.tx) {
              music = lxQqMusicInfo(prepared);
            } else {
              trace?.record(DiagnosticEvent.lxPlatformMatch, {
                DiagnosticField.platform: platform,
                DiagnosticField.quality: actual,
                DiagnosticField.state: DiagnosticResult.started,
              });
              final LxPlatformMatch match;
              try {
                match = await catalog.match(
                  platform,
                  prepared,
                  actual,
                  scope,
                  playback: playback,
                  refreshMiss: manualRetry,
                  selection: backends.catalog,
                );
              } on OnlineException catch (error) {
                trace?.record(DiagnosticEvent.lxPlatformMatch, {
                  DiagnosticField.platform: platform,
                  DiagnosticField.quality: actual,
                  DiagnosticField.state: DiagnosticResult.failed,
                  ...diagnosticFailure(error),
                });
                // Retain the exact-tier download behavior. During playback a
                // bad page is scoped to this platform by the catalog.
                if (!playback &&
                    error.kind == OnlineErrorKind.malformedResponse) {
                  break;
                }
                rethrow;
              }
              scope.check();
              music = match.music;
              trace?.record(DiagnosticEvent.lxPlatformMatch, {
                DiagnosticField.platform: platform,
                DiagnosticField.quality: actual,
                DiagnosticField.reason: match.reason,
                DiagnosticField.cached: match.cached,
                DiagnosticField.state:
                    match.reason == LxMatchReason.insufficientMetadata
                    ? DiagnosticResult.skipped
                    : music == null
                    ? DiagnosticResult.mismatched
                    : DiagnosticResult.succeeded,
              });
              if (music == null) {
                if (playback) {
                  failures.record(
                    OnlineException(
                      match.reason == LxMatchReason.missingQuality
                          ? OnlineErrorKind.unsupportedQuality
                          : OnlineErrorKind.unavailable,
                    ),
                    source: DiagnosticSource.lx,
                  );
                }
                if (match.reason != LxMatchReason.missingQuality) break;
                continue;
              }
            }
            // A fallback shares the cache and cooldown of its actual tier.
            key = cache == null
                ? ''
                : _cacheKey(prepared, platform, music, actual);
            void recordCooldown(OnlineException error) {
              trace?.record(DiagnosticEvent.lxCooldown, {
                DiagnosticField.platform: platform,
                DiagnosticField.quality: actual,
                ...diagnosticFailure(error),
              });
            }

            void checkCandidate(String? binding, Uri url) {
              try {
                backends.checkProbe(url);
                cache?.candidate(
                  binding,
                  url,
                  actual,
                  durationScope: durationScope,
                );
              } on OnlineException catch (error) {
                recordCooldown(error);
                rethrow;
              }
            }

            Uri? cached;
            if (cache != null) {
              try {
                cached = await scope.until(
                  cache.lookup(key, actual, manualRetry: manualRetry),
                );
              } on OnlineException catch (error) {
                recordCooldown(error);
                rethrow;
              }
            }
            while (true) {
              final Uri uri;
              scope.check();
              if (cached != null) {
                backends.check(cached);
                uri = cached;
              } else {
                // Check the digest immediately before executing. A catalog miss,
                // cooldown or verified URL hit needs no script bytes at all.
                final LxScriptDocument document;
                try {
                  document = await scope.until(script);
                } on FileSystemException {
                  throw const OnlineException(OnlineErrorKind.scriptFailed);
                } on FormatException {
                  throw const OnlineException(OnlineErrorKind.scriptFailed);
                }
                scope.check();
                uri = await _scriptAddress(
                  document,
                  platform,
                  music,
                  actual,
                  scope,
                  trace,
                  onDispatch: () => requesting = true,
                  preloadBudget: preloadBudget,
                  backends: backends,
                );
              }
              requesting = false;
              var destination = uri;
              var alreadyCooled = false;
              void redirect(Uri next) {
                destination = next;
                alreadyCooled = true;
                checkCandidate(null, next);
                alreadyCooled = false;
              }

              try {
                // A peer may already have rejected the cached URL. Treat that
                // cooldown exactly like a rejected probe so this binding can
                // refresh, without reopening the known bad representation.
                alreadyCooled = true;
                // Do not bind a peer's cooldown to a speculative lookup. The
                // foreground may get a new address from this same script.
                checkCandidate(preloadBudget == null ? key : null, uri);
                alreadyCooled = false;
                scope.check();
                final result = await accept(
                  (
                    uri: uri,
                    cached: cached != null,
                    durationMs: prepared.durationMs,
                    quality: actual,
                    onRedirect: cache == null ? null : redirect,
                  ),
                  scope,
                  platform,
                );
                deadline.cancel();
                if (cache != null && !scope.cancelled) {
                  // accept publishes in memory synchronously. Disk persistence
                  // is serialized by the cache and may finish after playback.
                  unawaited(
                    cache.accept(
                      key,
                      uri,
                      actual,
                      durationScope: durationScope,
                      resolvedUrl: destination,
                    ),
                  );
                }
                return result;
              } on OnlineException catch (error) {
                scope.check();
                if (cache == null ||
                    !canTryNextSource(error) ||
                    error.kind == OnlineErrorKind.scriptFailed) {
                  rethrow;
                }
                // Keep evidence even if the replacement lookup itself fails.
                failures.record(error, source: DiagnosticSource.lx);
                final inconclusive =
                    error is LxInconclusiveRange ||
                    error.kind == OnlineErrorKind.transport ||
                    error is LxAudioCheckFailure && !error.provesBadMedia;
                if (inconclusive) {
                  if (!alreadyCooled &&
                      !(error is LxRequestException && error.isTlsFailure)) {
                    backends.failedProbe(destination, error);
                  }
                } else if (!alreadyCooled && !cache.superseded(key, uri)) {
                  // A relay can choose another destination on its next GET.
                  final failedKey = destination == uri ? key : null;
                  if (error is LxAudioCheckFailure &&
                      error.issue == LxAudioCheckIssue.wrongDuration) {
                    // A clip is bad for this recording across all tiers. A
                    // speculative or cached result must not prevent the next
                    // foreground lookup from obtaining a different URL.
                    unawaited(
                      cache.rejectDuration(
                        cached == null && preloadBudget == null
                            ? failedKey
                            : null,
                        destination,
                        durationScope,
                        error,
                      ),
                    );
                  } else if (preloadBudget != null &&
                      cached != null &&
                      error is LxExpiredMediaAddress) {
                    unawaited(cache.discard(destination));
                  } else {
                    // The same representation can still satisfy another tier.
                    final onlyQuality =
                        error.kind == OnlineErrorKind.unsupportedQuality
                        ? actual
                        : null;
                    if (_coolDown(error)) {
                      cache.fail(failedKey, error, destination, onlyQuality);
                    }
                    unawaited(cache.discard(destination, onlyQuality));
                  }
                }
                // A preloaded or peer-cooled binding can be discarded without
                // spending the one foreground refresh. Retain the URL cooldown.
                if (cached != null && !cache.superseded(key, uri)) {
                  final refresh =
                      canRefresh &&
                      (!inconclusive || error is LxMediaServerFailure) &&
                      backends.takeCachedRefresh();
                  if (refresh || !inconclusive) {
                    unawaited(
                      cache.discardBinding(
                        key,
                        uri,
                        releaseSourceFailure: true,
                      ),
                    );
                  }
                  if (refresh) {
                    cached = null;
                    continue;
                  }
                }
                break;
              }
            }
          } on OnlineException catch (caught) {
            scope.check();
            if (!playback) {
              if (onlyPlatform != null ||
                  caught.kind == OnlineErrorKind.scriptFailed ||
                  !canTryNextSource(caught)) {
                rethrow;
              }
              firstDownloadFailure ??= caught;
              continue;
            }
            final error = lxPlaybackCandidateFailure(caught);
            if (!canTryNextSource(error)) throw error;
            if (requesting && _coolDown(error)) cache?.fail(key, error);
            failures.record(error, source: DiagnosticSource.lx);
            if (error.kind == OnlineErrorKind.scriptFailed) {
              throw failures.finish();
            }
            // Don't spend the next script's deadline repeating a stalled
            // action or querying the same refused catalog for a lower tier.
            if (error is LxPlatformCatalogFailure ||
                error is LxRequestException &&
                    error.reason == LxRequestFailure.scriptTimeout) {
              break;
            }
          }
        }
      }
      if (playback) throw failures.finish();
      throw firstDownloadFailure ??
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

  String _cacheKey(
    QqTrack track,
    LxPlatform platform,
    Map<String, Object?> music,
    OnlineQuality quality,
  ) {
    // Catalog refreshes can rematch the same QQ song to a different file.
    final types = music['_types'] as Map;
    final tier = types[quality.lxValue];
    final context = jsonEncode([
      2,
      source.id,
      source.version,
      source.digest,
      source.platform?.name,
      platform.name,
      track.identity,
      track.songId,
      track.mediaMid,
      track.durationMs,
      music['songmid'],
      music['hash'],
      quality.name,
      if (tier is Map) tier['hash'],
    ]);
    return sha256.convert(utf8.encode(context)).toString();
  }

  // An inconclusive probe cannot establish a bad address. TLS refusals
  // belong to the current backend selection, never to a later operation.
  bool _coolDown(OnlineException error) =>
      (error is! LxAudioCheckFailure || error.provesBadMedia) &&
      !(error is LxRequestException && error.isTlsFailure) &&
      canTryNextSource(error);

  Future<Uri> _scriptAddress(
    LxScriptDocument script,
    LxPlatform platform,
    Map<String, Object?> music,
    OnlineQuality quality,
    PcmCancellation work,
    DiagnosticTrace? trace, {
    required void Function() onDispatch,
    LxPreloadBudget? preloadBudget,
    required LxBackendSelection backends,
  }) async {
    final requestScope = PcmCancellation();
    final unlink = work.listen(requestScope.cancel);
    var timedOut = false;
    void expire() {
      timedOut = true;
      requestScope.cancel();
    }

    // LX bounds the wait for the serial worker and starts a fresh action
    // clock at dispatch. The outer selection and preload clocks never reset.
    var deadline = Timer(lxSourceRequestTimeout, expire);
    void dispatched() {
      requestScope.check();
      onDispatch();
      deadline.cancel();
      deadline = Timer(lxSourceRequestTimeout, expire);
    }

    final broker = _LxRequestBroker(fetch, trace, preloadBudget, backends);
    trace?.record(DiagnosticEvent.lxScript, {
      DiagnosticField.platform: platform,
      DiagnosticField.quality: quality,
      DiagnosticField.state: DiagnosticResult.started,
    });
    final Map<String, Object?> result;
    try {
      try {
        // The runner finishes only after native cleanup. Cancellation starts
        // at the deadline, but the next script must wait for that cleanup.
        final invoke = run ?? LxNativeWorker(onDispatch: dispatched).run;
        if (run != null) dispatched();
        result = await invoke(
          script.bytes,
          info: script.info,
          event: {
            'source': platform.name,
            'action': 'musicUrl',
            'info': {'type': quality.lxValue, 'musicInfo': music},
          },
          onRequest: broker.request,
          cancellation: requestScope,
        );
        if (timedOut) {
          work.check();
          throw const LxRequestException(LxRequestFailure.scriptTimeout);
        }
        work.check();
      } on PcmCancelled {
        work.check();
        if (broker.terminal case final failure?) throw failure;
        if (!timedOut) rethrow;
        throw const LxRequestException(LxRequestFailure.scriptTimeout);
      } on OnlineException catch (error) {
        work.check();
        if (timedOut) {
          throw const LxRequestException(LxRequestFailure.scriptTimeout);
        }
        throw broker.terminal ?? error;
      }
    } on OnlineException catch (error) {
      work.check();
      final failure = broker.terminal ?? error;
      trace?.record(DiagnosticEvent.lxScript, {
        DiagnosticField.platform: platform,
        DiagnosticField.quality: quality,
        DiagnosticField.state: DiagnosticResult.failed,
        ...diagnosticFailure(failure),
      });
      throw failure;
    } finally {
      deadline.cancel();
      unlink();
      broker.close();
      requestScope.cancel();
    }
    work.check();
    final uri = checkedLxUrl(result['url'], allowPublicIp: true);
    final refusal = uri == null ? null : backends.refusal(uri);
    final rejected =
        result['error'] == 'rateLimited' || result['error'] == 'cancelled';
    trace?.record(DiagnosticEvent.lxScript, {
      DiagnosticField.platform: platform,
      DiagnosticField.quality: quality,
      if (broker.terminal case final error?) ...diagnosticFailure(error),
      if (refusal != null) ...diagnosticFailure(refusal),
      if ((uri == null || rejected) && broker.terminal == null)
        DiagnosticField.reason: _scriptFailure(result['error']),
      DiagnosticField.state:
          uri == null || refusal != null || broker.terminal != null || rejected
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
    if (refusal != null) throw refusal;
    if (uri != null) return uri;
    if (result.containsKey('url')) {
      throw const LxRequestException(LxRequestFailure.mediaAddress);
    }
    if (result['error'] == 'timeout') {
      throw const LxRequestException(LxRequestFailure.scriptTimeout);
    }
    if (!broker.admitted && broker.denied != null) throw broker.denied!;
    if (broker.lastTransportFailure case final failure?) throw failure;
    throw OnlineException(switch (result['error']) {
      'unsupported' => OnlineErrorKind.unsupported,
      'unavailable' => OnlineErrorKind.unavailable,
      'init' || 'script' => OnlineErrorKind.scriptFailed,
      _ => OnlineErrorKind.operationRejected,
    });
  }

  Future<QqTrack> _prepareTrack(
    QqTrack track,
    OnlineQuality? quality,
    PcmCancellation work,
    DiagnosticTrace? trace,
    LxCatalogSelection selection,
  ) async {
    final detail = publicDetail;
    // Split platform attempts must carry forward any QQ evidence already
    // requested for TX, even when KW/KG need no quality lookup of their own.
    if (detail == null ||
        (!selection.hasDetailRequest(track) &&
            (track.durationMs ?? 0) > 0 &&
            track.artists.isNotEmpty &&
            track.matchingTitle.trim().isNotEmpty &&
            (quality == null ||
                (track.mediaMid != null &&
                    (track.qualityCatalogKnown ||
                        track.qualitySizes.containsKey(quality)))))) {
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
        selection.detail(
          track,
          () => detail(track.mid, songType: track.songType),
        ),
      );
      work.check();
      if (!track.matchesDetail(extra)) {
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
        originalTitle: track.originalTitle ?? extra.originalTitle,
        artists: track.artists.isEmpty ? extra.artists : track.artists,
        album: track.album.trim().isEmpty ? extra.album : track.album,
        songType: track.songType,
        songId: track.songId ?? extra.songId,
        albumMid: track.albumMid ?? extra.albumMid,
        mediaMid: track.mediaMid ?? extra.mediaMid,
        durationMs: (track.durationMs ?? 0) > 0
            ? track.durationMs
            : extra.durationMs,
        qualitySizes: track.qualityCatalogKnown
            ? track.qualitySizes
            : {...extra.qualitySizes, ...track.qualitySizes},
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

final class _LxRequestBroker {
  _LxRequestBroker(this.fetch, this.trace, this.preloadBudget, this.backends);
  final LxBackendSelection backends;
  final LxPreloadBudget? preloadBudget;
  final _origins = <String, _OriginSlots>{};
  int _inFlight = 0;
  final LxFetch fetch;
  final DiagnosticTrace? trace;
  bool admitted = false;
  int _candidates = 0;
  final _active = <PcmCancellation>{};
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
    for (final peer in _active.toList()) {
      if (!identical(peer, origin)) peer.cancel();
    }
  }

  void close() {
    _closed = true;
    for (final scope in _active.toList()) {
      scope.cancel();
    }
  }

  Future<Map<String, Object?>> request(
    Map<String, Object?> message,
    PcmCancellation cancellation,
  ) async {
    const refused = {'error': 'denied'};
    const aborted = {'error': 'timeout'};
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
    final uri = checkedLxUrl(message['url'], allowPublicIp: true);
    if (uri == null) {
      denied ??= const LxRequestException(LxRequestFailure.apiAddress);
      trace?.record(DiagnosticEvent.lxApiFailure, {
        DiagnosticField.candidate: candidate,
        DiagnosticField.reason: LxRequestFailure.apiAddress,
      });
      return refused;
    }
    if (backends.refusal(uri) case final failure?) {
      _observe(candidate, failure);
      trace?.record(DiagnosticEvent.lxApiFailure, {
        DiagnosticField.candidate: candidate,
        DiagnosticField.state: DiagnosticResult.skipped,
        DiagnosticField.https: false,
        ...diagnosticFailure(failure),
      });
      return refused;
    }
    if (preloadBudget?.reserveScriptRequest() == false) {
      terminal ??= const LxPreloadLimit();
      return refused;
    }
    var currentHop = uri;
    final plainHops = <Uri>{if (uri.scheme == 'http') uri};
    final watch = trace?.active == true ? (Stopwatch()..start()) : null;
    var redirects = 0;
    final io = PcmCancellation();
    final detach = cancellation.listen(io.cancel);
    _active.add(io);
    _OriginSlots? slots;
    var acquired = false;
    var expired = false;
    Timer? deadline;
    try {
      final request = LxApiRequest.parse(
        message,
        beforeHop: (hop) {
          io.check();
          currentHop = hop;
          backends.check(hop);
          if (hop.scheme == 'http') plainHops.add(hop);
        },
        onRedirect: () {
          io.check();
          redirects++;
        },
      );
      // The LX request clock includes time spent waiting for this origin.
      deadline = Timer(request.timeout, () {
        expired = true;
        io.cancel();
      });
      slots = _origins.putIfAbsent(uri.origin, _OriginSlots.new);
      await slots.acquire(io);
      acquired = true;
      _inFlight++;
      io.check();
      backends.check(uri);
      admitted = true;
      if (trace?.active == true) {
        trace!.record(DiagnosticEvent.lxApiStart, {
          DiagnosticField.candidate: candidate,
          DiagnosticField.inFlight: _inFlight,
          DiagnosticField.https: uri.scheme == 'https',
          DiagnosticField.timeoutMs: request.timeout.inMilliseconds,
        });
      }
      final Map<String, Object?> response;
      try {
        response = await fetch(request, io);
      } on FormatException {
        throw const LxApiReplyException(LxApiReplyIssue.invalidReply);
      } on OnlineException catch (error) {
        if (error.kind == OnlineErrorKind.malformedResponse) {
          throw const LxApiReplyException(LxApiReplyIssue.invalidReply);
        }
        rethrow;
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
      for (final hop in plainHops) {
        backends.check(hop);
      }
      final result = {'response': response};
      // Reserve room for the exchange's one-use numeric ID in the same frame.
      if (utf8
              .encode(jsonEncode({...result, 'id': lxScriptExchangeLimit}))
              .length >
          lxMessageLimit) {
        final status = response['statusCode'];
        throw terminal ??
            LxApiReplyException(
              LxApiReplyIssue.frameLimit,
              status: status is int && status >= 100 && status <= 599
                  ? status
                  : null,
            );
      }
      if (watch != null) {
        final status = response['statusCode'];
        trace?.record(DiagnosticEvent.lxApiResponse, {
          DiagnosticField.candidate: candidate,
          DiagnosticField.elapsedMs: watch.elapsedMilliseconds,
          DiagnosticField.redirects: redirects,
          DiagnosticField.https: currentHop.scheme == 'https',
          if (status is int && status >= 100 && status <= 599)
            DiagnosticField.status: status,
        });
      }
      _observe(candidate, null);
      return result;
    } on PcmCancelled catch (error) {
      if (expired && !cancellation.cancelled && !_closed && terminal == null) {
        const failure = LxRequestException(LxRequestFailure.timeout);
        _recordFailure(candidate, failure, watch, currentHop, redirects);
        _observe(candidate, failure);
        return aborted;
      }
      _recordFailure(candidate, error, watch, currentHop, redirects);
      rethrow;
    } on OnlineException catch (error) {
      io.check();
      _recordFailure(candidate, error, watch, currentHop, redirects);
      if (error is LxRequestException &&
          const {
            LxRequestFailure.headers,
            LxRequestFailure.method,
            LxRequestFailure.body,
          }.contains(error.reason)) {
        denied = error;
      } else if (error is LxRequestException && error.isTlsFailure) {
        final failure = error.isScriptTls
            ? error
            : LxRequestException.scriptTls(error);
        backends.rejectTls(currentHop, failure);
        _observe(candidate, failure);
      } else if (error is LxApiReplyException ||
          error.kind == OnlineErrorKind.transport) {
        _observe(candidate, error);
        if (error is LxRequestException &&
            error.reason == LxRequestFailure.timeout) {
          return aborted;
        }
      } else {
        _stop(error, io);
      }
      return refused;
    } on IOException catch (error) {
      io.check();
      _recordFailure(candidate, error, watch, currentHop, redirects);
      _observe(candidate, const LxRequestException(LxRequestFailure.connect));
      return refused;
    } on LxRequestBodyLimit {
      // Encoding JSON, percent-escaped fields or multipart can push a valid
      // IPC request over the HTTP body limit. Only this callback fails.
      io.check();
      const failure = LxRequestException(LxRequestFailure.body);
      _recordFailure(candidate, failure, watch, currentHop, redirects);
      denied = failure;
      return refused;
    } on FormatException catch (error) {
      io.check();
      _recordFailure(candidate, error, watch, currentHop, redirects);
      _stop(const OnlineException(OnlineErrorKind.malformedResponse), io);
      return refused;
    } finally {
      deadline?.cancel();
      if (acquired) {
        _inFlight--;
        slots!.release();
        if (slots.running == 0) _origins.remove(uri.origin);
      }
      _active.remove(io);
      detach();
      io.cancel();
    }
  }

  void _recordFailure(
    int candidate,
    Object error,
    Stopwatch? watch,
    Uri hop,
    int redirects,
  ) {
    if (trace?.active != true) return;
    trace!.record(DiagnosticEvent.lxApiFailure, {
      DiagnosticField.https: hop.scheme == 'https',
      DiagnosticField.redirects: redirects,
      DiagnosticField.candidate: candidate,
      DiagnosticField.elapsedMs: watch?.elapsedMilliseconds,
      ...diagnosticFailure(error),
    });
  }
}
