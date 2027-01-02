import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import 'online_error.dart';
import 'download_source.dart';
import 'playback_deadlines.dart';
import 'playback_source.dart';
import '../qq/qq_track.dart';
import '../lx/lx_ordered_source.dart';
import '../lx/lx_backend_selection.dart';
import '../lx/lx_preload_budget.dart';
import '../lx/lx_request_error.dart';
import '../lx/lx_selection_failure.dart';
import '../lx/lx_music_platform.dart';

class MusicSourceRegistration {
  const MusicSourceRegistration({required this.name, required this.resolver});

  final String name;
  final PlaybackUrlResolver resolver;
  String get id => resolver.sourceId;
}

/// Short-lived state for one play intent, including a possible failed native
/// open. Reuse catalog work, TLS refusals and the single LX refresh allowance.
/// Already exhausted source/platform pairs must not start over on re-entry.
final class PlaybackRecovery {
  PlaybackRecovery({PlaybackMedia? previous}) : _rejected = [?previous];

  final List<PlaybackMedia> _rejected;
  final deadlines = PlaybackDeadlines();
  final _spent = <(String, LxPlatform?), OnlineException>{};
  final _retried = <String>{};
  final _retired = <String>{};
  LxBackendSelection? _backends;
  int? _registrationRevision;

  bool get reselecting => _retried.isNotEmpty || _retired.isNotEmpty;
  bool _rejects(Uri url) => _rejected.any((media) => media.contains(url));

  void reject(OnlineStream stream) {
    _rejected.add(stream.media ?? PlaybackMedia(stream.uri));
    // Only providers that can exclude the underlying URL can safely offer
    // another input. One replacement per provider leaves room for backups
    // even when a script generates a unique signed URL on every invocation.
    if (stream.media == null || !_retried.add(stream.sourceId)) {
      _retired.add(stream.sourceId);
    }
  }
}

/// Search identity always stays QQ. Only playback resolution is configurable.
class MusicSourceRegistry {
  MusicSourceRegistry({
    required PlaybackUrlResolver qq,
    this.publicDetail,
    Stream<void>? policyChanges,
    List<MusicSourceRegistration> thirdPartySources = const [],
  }) : _builtIn = List.unmodifiable([
         MusicSourceRegistration(name: 'QQ 音乐', resolver: qq),
         ...thirdPartySources,
       ]) {
    _policy = policyChanges?.listen((_) {
      if (!_closed) _changes.value++;
    });
    if (qq.sourceId != 'qq' ||
        sources.any(
          (source) =>
              source.id.isEmpty ||
              source.id == lxOrderedSourceId ||
              source.name.trim().isEmpty,
        ) ||
        sources.map((source) => source.id).toSet().length != sources.length) {
      throw ArgumentError('Invalid source registrations');
    }
  }

  final Future<QqTrack> Function(String, {int songType})? publicDetail;
  StreamSubscription<void>? _policy;
  final List<MusicSourceRegistration> _builtIn;

  final Map<String, MusicSourceRegistration> _managed = {};
  final _changes = ValueNotifier(0);
  Listenable get changes => _changes;

  // Policy changes invalidate preloads, including a membership result learned
  // from QQ itself. Only a change of providers invalidates foreground recovery.
  int _registrationRevision = 0;
  void _registrationsChanged() {
    _registrationRevision++;
    _changes.value++;
  }

  List<MusicSourceRegistration> get sources =>
      List.unmodifiable([..._builtIn, ..._managed.values]);
  Future<void> Function()? loadManaged;
  List<MusicSourceRegistration> get downloadSources => List.unmodifiable(
    sources.where((source) => source.resolver is TrackDownloadSource),
  );

  List<MusicSourceRegistration> get orderableScripts => [
    for (final s in _managed.values)
      if (s.resolver is OrderedLxSource) s,
  ];

  List<OrderedLxSource> _ordered(List<String> ids) => [
    for (final id in ids.toSet())
      if (_managed[id]?.resolver case final OrderedLxSource script) script,
  ];

  Set<OnlineQuality> orderedQualities(List<String> ids) => {
    for (final s in _ordered(ids)) ...s.downloadQualities,
  };
  bool _registered(PlaybackUrlResolver s) =>
      identical(_managed[s.sourceId]?.resolver, s) ||
      _builtIn.any((item) => identical(item.resolver, s));

  /// A download never enrolls QQ or an unchecked script. Keep an explicit
  /// single-file provider if it is first; otherwise default to the LX list.
  String downloadDefault(String preferred, List<String>? backups) {
    if (backups == null || backups.isEmpty) return preferred;
    final available = {for (final s in downloadSources) s.id: s.resolver};
    // Disabling a checked script must not silently relax the remaining LX
    // candidate from validated sequential download to manual single-source mode.
    final hasScriptBackup = backups.any(
      (id) => !_builtIn.any((s) => s.id == id),
    );
    for (final id in [preferred, ...backups]) {
      final source = available[id];
      if (source == null) continue;
      if (source is! OrderedLxSource || (id == preferred && !hasScriptBackup)) {
        return id;
      }
      return lxOrderedSourceId;
    }
    return lxOrderedSourceId; // No eligible checked source; let the user choose.
  }

  Future<String> download(
    String sourceId,
    QqTrack track,
    OnlineQuality quality, {
    required PcmCancellation cancellation,
    DiagnosticTrace? trace,
    required DownloadWrite write,
    required void Function(int) onTotal,
    List<String> scriptOrder = const [],
  }) async {
    final backends = LxBackendSelection();
    if (sourceId == lxOrderedSourceId) {
      return trySourceOrder(
        sources: _ordered(scriptOrder),
        quality: quality,
        owner: cancellation,
        registered: _registered,
        onFallback: (s, p) => _orderedFallback(trace, s.sourceId, quality, p),
        checkActive: () => _checkActive(null),
        attempt: (source, platform, work, accept, stage) => _download(
          source.sourceId,
          track,
          quality,
          cancellation: work,
          trace: trace,
          onlyPlatform: platform,
          onStaging: stage,
          backends: backends,
          write: (bytes) {
            accept();
            return write(bytes);
          },
          onTotal: (n) {
            accept();
            onTotal(n);
          },
        ),
      );
    }
    return _download(
      sourceId,
      track,
      quality,
      cancellation: cancellation,
      trace: trace,
      backends: backends,
      write: write,
      onTotal: onTotal,
    );
  }

  Future<String> _download(
    String sourceId,
    QqTrack track,
    OnlineQuality quality, {
    required PcmCancellation cancellation,
    required DownloadWrite write,
    required void Function(int) onTotal,
    void Function()? onStaging,
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
    required LxBackendSelection backends,
  }) async {
    _checkActive(null);
    cancellation.check();
    final source = downloadSources
        .where((item) => item.id == sourceId)
        .firstOrNull;
    if (source == null) throw const OnlineException(OnlineErrorKind.closed);
    final resolver = source.resolver as TrackDownloadSource;
    if (trace?.active == true) {
      trace!.record(
        DiagnosticEvent.sourceRequest,
        _sourceFacts(source.id, quality),
      );
    }
    final extension = resolver is OrderedLxSource
        ? await resolver.transfer(
            track,
            quality,
            cancellation: cancellation,
            write: write,
            onTotal: onTotal,
            onStaging: onStaging,
            trace: trace,
            onlyPlatform: onlyPlatform,
            backends: backends,
          )
        : await resolver.transfer(
            track,
            quality,
            cancellation: cancellation,
            write: write,
            onTotal: onTotal,
            trace: trace,
          );
    _checkActive(null);
    cancellation.check();
    if (!sources.any((item) => identical(item, source))) {
      throw const OnlineException(OnlineErrorKind.closed);
    }
    return extension;
  }

  bool _closed = false;

  MusicSourceRegistration? _registration(String id) =>
      _managed[id] ?? _builtIn.where((source) => source.id == id).firstOrNull;

  bool contains(String id) => _registration(id) != null;

  String effectivePrimary(String id) =>
      id == lxOrderedSourceId || contains(id) ? id : 'qq';

  void registerManaged(MusicSourceRegistration source) {
    if (_closed ||
        source.id.isEmpty ||
        source.id == lxOrderedSourceId ||
        source.name.trim().isEmpty ||
        contains(source.id)) {
      source.resolver.close();
      throw StateError('LX registration unavailable');
    }
    _managed[source.id] = source;
    _registrationsChanged();
  }

  void revokeManaged(String id) {
    final source = _managed.remove(id);
    if (source == null) return;
    source.resolver.close();
    _registrationsChanged();
  }

  List<PlaybackUrlResolver> _orderedPlaybackSources(
    String preferredSourceId,
    List<String>? fallbackOrder,
    List<String> scriptOrder,
  ) {
    if (fallbackOrder == null) return _ordered(scriptOrder);
    final registered = {for (final s in sources) s.id: s.resolver};
    return [
      for (final id in {preferredSourceId, ...fallbackOrder}) ?registered[id],
    ];
  }

  _PlaybackTiers _playbackTiers(
    QqTrack track,
    OnlineQuality quality,
    String preferred,
    List<String>? fallbackOrder,
  ) {
    final first = fallbackOrder == null
        ? effectivePrimary(preferred)
        : [preferred, ...fallbackOrder].where(contains).firstOrNull;
    return _PlaybackTiers(
      track,
      quality,
      qqFirst: first == 'qq',
      publicDetail: publicDetail,
    );
  }

  Iterable<(PlaybackUrlResolver, LxPlatform?)> _preloadCandidates(
    String preferred,
    String? fallback,
    List<String>? fallbackOrder,
    List<String> scriptOrder,
    OnlineQuality quality,
  ) sync* {
    if (fallbackOrder != null || preferred == lxOrderedSourceId) {
      yield* orderedSourceCandidates(
        _orderedPlaybackSources(preferred, fallbackOrder, scriptOrder),
        quality,
        allowQualityFallback: true,
      );
      return;
    }
    // In the old two-source mode each provider exhausts its own platforms
    // before the next provider. scriptOrder may only describe downloads.
    for (final id in {effectivePrimary(preferred), ?fallback}) {
      final source = _registration(id)?.resolver;
      if (source == null) continue;
      yield* orderedSourceCandidates(
        [source],
        quality,
        allowQualityFallback: true,
      );
    }
  }

  /// Prepare the foreground order until one candidate yields a checked input.
  /// Eligible candidate failures advance to later enabled sources.
  Future<ControlledOnlineStream?> preload(
    QqTrack track,
    OnlineQuality quality, {
    required String preferredSourceId,
    String? fallbackSourceId,
    required List<String>? fallbackOrder,
    required List<String> scriptOrder,
    required PcmCancellation cancellation,
    required Future<bool> Function() mayUseOnline,
    DiagnosticTrace? trace,
  }) async {
    _checkActive(null);
    cancellation.check();
    if ((track.durationMs ?? 0) <= 0) {
      return null;
    }
    if (loadManaged case final load?
        when preferredSourceId != 'qq' ||
            fallbackSourceId != null ||
            (fallbackOrder?.isNotEmpty ?? false)) {
      await cancellation.until(load());
      _checkActive(null);
      cancellation.check();
    }
    final tiers = _playbackTiers(
      track,
      quality,
      preferredSourceId,
      fallbackOrder,
    );
    final failedScripts = LxScriptFailures();
    // Only warm a prefix of the real order. Never jump over an unsupported
    // provider, or a QQ request that needs foreground preparation.
    final selected =
        _preloadCandidates(
              preferredSourceId,
              fallbackSourceId,
              fallbackOrder,
              scriptOrder,
              tiers.ceiling,
            )
            .takeWhile((entry) {
              final (source, platform) = entry;
              if (platform != null) return source is LxPreloadSource;
              return identical(source, _builtIn.first.resolver) &&
                  source is PreloadPlaybackSource &&
                  (track.mediaMid?.isNotEmpty ?? false);
            })
            .where((entry) => failedScripts.allows(entry.$1))
            .iterator;
    if (!selected.moveNext()) return null;
    final revision = _changes.value;
    if (!await mayUseOnline()) return null;
    final budget = LxPreloadBudget();
    final failures = LxSelectionFailures();
    do {
      final (resolver, platform) = selected.current;
      final source = resolver as PreloadPlaybackSource;
      _checkActive(null);
      cancellation.check();
      if (platform != null && tiers.qqFirst && tiers.needsDetail) {
        await tiers.prepareDetail(budget.backends, cancellation);
        _checkActive(null);
        cancellation.check();
      }
      if (revision != _changes.value || !_registered(source)) return null;
      if (!budget.beginCandidate()) throw const LxPreloadLimit();
      final target = tiers.ceiling;
      if (!failures.isEmpty) {
        _orderedFallback(trace, source.sourceId, target, platform);
      }
      trace?.record(
        DiagnosticEvent.sourceRequest,
        _sourceFacts(source.sourceId, target),
      );
      ControlledOnlineStream? stream;
      var accepted = false;
      try {
        stream = source is LxPreloadSource
            ? await source.preload(
                track,
                target,
                cancellation,
                budget: budget,
                trace: trace,
                onlyPlatform: platform,
              )
            : await source.preload(
                track,
                target,
                cancellation,
                budget: budget,
                trace: trace,
              );
        _checkActive(null);
        cancellation.check();
        if (revision != _changes.value ||
            !_registered(source) ||
            stream.owner.cancelled) {
          throw const OnlineException(OnlineErrorKind.closed);
        }
        if (stream.sourceId != source.sourceId ||
            stream.requestedQuality != target ||
            stream.uri.scheme != 'motif-controlled') {
          throw const OnlineException(OnlineErrorKind.malformedResponse);
        }
        trace?.record(DiagnosticEvent.sourceReady);
        accepted = true;
        return stream.forPreference(quality);
      } on OnlineException catch (error) {
        trace?.record(DiagnosticEvent.sourceFailure, diagnosticFailure(error));
        cancellation.check();
        if (!canTryNextSource(error)) rethrow;
        failedScripts.record(source, error);
        failures.record(error, source: _sourceKind(source.sourceId));
      } finally {
        if (!accepted && stream != null) {
          stream.owner.cancel();
          stream.input.close();
        }
      }
    } while (selected.moveNext());
    throw failures.finish();
  }

  Future<OnlineStream> resolve(
    QqTrack track,
    OnlineQuality quality, {
    String preferredSourceId = 'qq',
    String? fallbackSourceId,
    List<String>? fallbackOrder,
    List<String> scriptOrder = const [],
    bool manualRetry = false,
    PlaybackRecovery? recovery,
    void Function()? checkActive,
    PcmCancellation? cancellation,
    DiagnosticTrace? trace,
  }) async {
    _checkActive(checkActive);
    cancellation?.check();
    final ensureSources = loadManaged;
    if (ensureSources != null &&
        (preferredSourceId != 'qq' ||
            fallbackSourceId != null ||
            (fallbackOrder?.isNotEmpty ?? false))) {
      final pending = ensureSources();
      await (cancellation?.until(pending) ?? pending);
      _checkActive(checkActive);
      cancellation?.check();
    }
    if (recovery?._registrationRevision case final previous?
        when previous != _registrationRevision) {
      throw const OnlineException(OnlineErrorKind.closed);
    }
    recovery?._registrationRevision = _registrationRevision;
    final deadlines = recovery?.deadlines ?? PlaybackDeadlines();
    final backends =
        recovery?._backends ??
        LxBackendSelection(
          manualRetry: manualRetry,
          isRejected: recovery?._rejects,
        );
    recovery?._backends = backends;
    final tiers = _playbackTiers(
      track,
      quality,
      preferredSourceId,
      fallbackOrder,
    );

    Future<OnlineStream> play(
      String id,
      PcmCancellation? scope, {
      LxPlatform? platform,
    }) async {
      final pair = (id, platform);
      if (recovery?._spent[pair] case final error?) throw error;
      if (recovery?._retired.contains(id) == true) {
        throw const PlaybackOpenFailure();
      }
      final source = _registration(id)?.resolver;
      final legacy = id != 'qq' && source is! OrderedLxSource;
      if (id != 'qq' && (tiers.qqFirst || legacy) && tiers.needsDetail) {
        await tiers.prepareDetail(backends, scope);
        _checkActive(checkActive);
        scope?.check();
      }
      try {
        final stream = await _attempt(
          id,
          // A managed resolver enriches the original row itself. It must keep
          // the original recording's duration even when detail timing differs.
          legacy ? tiers.track : track,
          legacy ? tiers.scriptQuality : tiers.ceiling,
          checkActive,
          scope,
          trace,
          onlyPlatform: platform,
          backends: backends,
          deadlines: deadlines,
        );
        return stream.forPreference(quality);
      } on OnlineException catch (error) {
        if (recovery != null) recovery._spent[pair] = error;
        rethrow;
      }
    }

    if (fallbackOrder != null && fallbackOrder.isEmpty) {
      if (!contains(preferredSourceId)) {
        throw const OnlineException(OnlineErrorKind.unavailable);
      }
      return play(preferredSourceId, cancellation);
    }
    if (fallbackOrder != null || preferredSourceId == lxOrderedSourceId) {
      final selected = _orderedPlaybackSources(
        preferredSourceId,
        fallbackOrder,
        scriptOrder,
      );
      return trySourceOrder(
        sources: selected,
        quality: tiers.ceiling,
        allowQualityFallback: true,
        deadlines: deadlines,
        owner: cancellation ?? PcmCancellation(),
        registered: _registered,
        onFallback: (s, p) =>
            _orderedFallback(trace, s.sourceId, tiers.ceiling, p),
        checkActive: () => _checkActive(checkActive),
        attempt: (s, p, work, _, _) => play(s.sourceId, work, platform: p),
      );
    }
    final primary = effectivePrimary(preferredSourceId);
    try {
      return await play(primary, cancellation);
    } on OnlineException catch (e) {
      _checkActive(checkActive);
      cancellation?.check();
      final id = fallbackSourceId;
      if (id == null ||
          id == primary ||
          !contains(id) ||
          !canTryNextSource(e)) {
        rethrow;
      }
      _orderedFallback(trace, id, tiers.ceiling, null);
      final failures = LxSelectionFailures()
        ..record(e, source: _sourceKind(primary));
      try {
        return await play(id, cancellation);
      } on OnlineException catch (error) {
        _checkActive(checkActive);
        cancellation?.check();
        if (!canTryNextSource(error)) rethrow;
        failures.record(error, source: _sourceKind(id));
        throw failures.finish();
      }
    }
  }

  void _orderedFallback(
    DiagnosticTrace? trace,
    String id,
    OnlineQuality quality,
    LxPlatform? platform,
  ) {
    if (trace?.active == true) {
      trace!.record(DiagnosticEvent.sourceFallback, {
        ..._sourceFacts(id, quality),
        DiagnosticField.platform: ?platform,
      });
    }
  }

  DiagnosticSource _sourceKind(String id) => id == 'qq'
      ? DiagnosticSource.qq
      : _managed.containsKey(id)
      ? DiagnosticSource.lx
      : DiagnosticSource.other;

  DiagnosticFacts _sourceFacts(String id, OnlineQuality quality) => {
    DiagnosticField.source: _sourceKind(id),
    // List position (1-based), never a user-chosen name, ID, or script hash.
    DiagnosticField.sourceIndex:
        sources.indexWhere((source) => source.id == id) + 1,
    DiagnosticField.quality: quality,
  };

  Future<OnlineStream> _attempt(
    String id,
    QqTrack track,
    OnlineQuality quality,
    void Function()? checkActive,
    PcmCancellation? cancellation,
    DiagnosticTrace? trace, {
    LxPlatform? onlyPlatform,
    required LxBackendSelection backends,
    required PlaybackDeadlines deadlines,
  }) async {
    final facts = trace?.active == true ? _sourceFacts(id, quality) : null;
    if (facts != null) trace!.record(DiagnosticEvent.sourceRequest, facts);
    try {
      final stream = await _resolve(
        id,
        track,
        quality,
        checkActive,
        cancellation,
        trace,
        onlyPlatform: onlyPlatform,
        backends: backends,
        deadlines: deadlines,
      );
      trace?.record(DiagnosticEvent.sourceReady);
      return stream;
    } on OnlineException catch (error) {
      if (trace?.active == true) {
        trace!.record(DiagnosticEvent.sourceFailure, diagnosticFailure(error));
      }
      rethrow;
    }
  }

  Future<OnlineStream> _resolve(
    String id,
    QqTrack track,
    OnlineQuality quality,
    void Function()? checkActive,
    PcmCancellation? cancellation,
    DiagnosticTrace? trace, {
    LxPlatform? onlyPlatform,
    required LxBackendSelection backends,
    required PlaybackDeadlines deadlines,
  }) async {
    _checkActive(checkActive);
    cancellation?.check();
    final managed = _managed[id];
    final source = _registration(id);
    if (source == null) throw const OnlineException(OnlineErrorKind.closed);
    final resolver = source.resolver;
    final stream = resolver is OrderedLxSource
        ? await resolver.resolveCancellable(
            track,
            quality,
            cancellation ?? PcmCancellation(),
            trace: trace,
            onlyPlatform: onlyPlatform,
            backends: backends,
          )
        : resolver is RetryablePlaybackSource
        ? await resolver.resolveCancellable(
            track,
            quality,
            cancellation ?? PcmCancellation(),
            trace: trace,
            manualRetry: backends.manualRetry,
            isRejected: backends.isRejected,
            deadlines: deadlines,
          )
        : resolver is CancellablePlaybackSource
        ? await resolver.resolveCancellable(
            track,
            quality,
            cancellation ?? PcmCancellation(),
            trace: trace,
          )
        : await resolver.resolve(track, quality);
    try {
      _checkActive(checkActive);
      cancellation?.check();
      final controlled = stream is ControlledOnlineStream;
      if (managed != null && !identical(_managed[id], managed)) {
        throw const OnlineException(OnlineErrorKind.closed);
      }
      if (stream.sourceId != id ||
          stream.requestedQuality != quality ||
          (controlled
              ? stream.uri.scheme != 'motif-controlled' ||
                    stream.owner.cancelled
              : managed != null ||
                    parsePlaybackUri(stream.uri.toString()) == null)) {
        throw const OnlineException(OnlineErrorKind.malformedResponse);
      }
      // Also cover legacy resolvers that cannot filter a rejected address
      // before returning it, including aliases shared with another source.
      final rejected = backends.isRejected;
      if (rejected != null &&
          (stream.media?.matches(rejected) ?? rejected(stream.uri))) {
        if (controlled) stream.owner.cancel();
        throw const PlaybackOpenFailure();
      }
      return stream;
    } catch (_) {
      if (stream is ControlledOnlineStream) stream.input.close();
      rethrow;
    }
  }

  void _checkActive(void Function()? check) {
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    check?.call();
  }

  /// The application owns the shared QQ client; this registry owns its adapters.
  void close() {
    if (_closed) return;
    _closed = true;
    for (final source in sources.skip(1)) {
      source.resolver.close();
    }
    unawaited(_policy?.cancel());
    _managed.clear();
    _registrationsChanged();
    _changes.dispose();
  }
}

/// A catalog ceiling is shared by all backups when QQ is first. Account
/// entitlements remain private to the QQ ticket request.
final class _PlaybackTiers {
  _PlaybackTiers(
    this.track,
    this.preferred, {
    required this.qqFirst,
    required Future<QqTrack> Function(String, {int songType})? publicDetail,
  }) {
    if (publicDetail != null &&
        preferred != OnlineQuality.standard &&
        !track.qualityCatalogKnown &&
        !track.qualitySizes.entries.any(
          (e) => e.value > 0 && e.key.index >= preferred.index,
        )) {
      _lookup = () => publicDetail(track.mid, songType: track.songType);
    }
  }

  QqTrack track;
  final OnlineQuality preferred;
  final bool qqFirst;
  Future<QqTrack> Function()? _lookup;

  // A sparse list row can omit higher tiers. Wait for a matching detail
  // before narrowing the set of eligible scripts.
  OnlineQuality get scriptQuality =>
      _lookup != null ? preferred : track.capPlaybackQuality(preferred);
  OnlineQuality get ceiling => qqFirst ? scriptQuality : preferred;
  bool get needsDetail => _lookup != null;

  Future<void> prepareDetail(
    LxBackendSelection backends,
    PcmCancellation? cancellation,
  ) async {
    final lookup = _lookup!;
    _lookup = null;
    try {
      final pending = backends.catalog.detail(track, lookup);
      final detail = await (cancellation?.until(pending) ?? pending);
      if (track.matchesDetail(detail) && detail.qualitySizes.isNotEmpty) {
        track = track.withDetail(detail);
      }
    } on TimeoutException {
      // Continue with the original catalog row.
    } on OnlineException catch (e) {
      if (e.kind != OnlineErrorKind.unavailable &&
          e.kind != OnlineErrorKind.transport &&
          e.kind != OnlineErrorKind.malformedResponse) {
        rethrow;
      }
    }
  }
}
