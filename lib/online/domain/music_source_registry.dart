import 'package:flutter/foundation.dart';

import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import 'online_error.dart';
import 'download_source.dart';
import 'playback_source.dart';
import '../qq/qq_track.dart';
import '../lx/lx_ordered_source.dart';
import '../lx/lx_preload_budget.dart';
import '../lx/lx_request_error.dart';
import '../lx/lx_music_platform.dart';

class MusicSourceRegistration {
  const MusicSourceRegistration({required this.name, required this.resolver});

  final String name;
  final PlaybackUrlResolver resolver;
  String get id => resolver.sourceId;
}

/// Search identity always stays QQ. Only playback resolution is configurable.
class MusicSourceRegistry {
  MusicSourceRegistry({
    required PlaybackUrlResolver qq,
    List<MusicSourceRegistration> thirdPartySources = const [],
  }) : _builtIn = List.unmodifiable([
         MusicSourceRegistration(name: 'QQ 音乐', resolver: qq),
         ...thirdPartySources,
       ]) {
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

  final List<MusicSourceRegistration> _builtIn;
  final Map<String, MusicSourceRegistration> _managed = {};
  final _changes = ValueNotifier(0);
  Listenable get changes => _changes;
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
    if (sourceId == lxOrderedSourceId) {
      return trySourceOrder(
        sources: _ordered(scriptOrder),
        quality: quality,
        owner: cancellation,
        registered: _registered,
        onFallback: (s, p) => _orderedFallback(trace, s.sourceId, quality, p),
        checkActive: () => _checkActive(null),
        attempt: (source, platform, work, accept) => _download(
          source.sourceId,
          track,
          quality,
          cancellation: work,
          trace: trace,
          onlyPlatform: platform,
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
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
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
    final extension = onlyPlatform != null
        ? await (resolver as OrderedLxSource).transfer(
            track,
            quality,
            cancellation: cancellation,
            write: write,
            onTotal: onTotal,
            trace: trace,
            onlyPlatform: onlyPlatform,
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

  bool contains(String id) => sources.any((source) => source.id == id);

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
    _changes.value++;
  }

  void revokeManaged(String id) {
    final source = _managed.remove(id);
    if (source == null) return;
    source.resolver.close();
    _changes.value++;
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

  Iterable<PreloadPlaybackSource> _preloadCandidates(
    String preferred,
    List<String>? fallbackOrder,
    List<String> scriptOrder,
    OnlineQuality quality,
  ) sync* {
    final ordered = fallbackOrder == null
        ? preferred == lxOrderedSourceId
        : fallbackOrder.isNotEmpty;
    if (ordered) {
      // Only a prefix of the real order may be prepared. Do not jump over
      // a provider without safe preload support or a cross-platform match.
      final selected = _orderedPlaybackSources(
        preferred,
        fallbackOrder,
        scriptOrder,
      );
      for (final (source, platform) in orderedSourceCandidates(
        selected,
        quality,
      )) {
        if (source is! PreloadPlaybackSource) return;
        if (!(source is LxPreloadSource && platform == LxPlatform.tx) &&
            !(platform == null && identical(source, _builtIn.first.resolver))) {
          return;
        }
        yield source;
      }
      return;
    }
    // The legacy single-source dispatch tries other platforms inside the
    // primary before considering its one fallback; leave that to the foreground.
    final id = fallbackOrder == null ? effectivePrimary(preferred) : preferred;
    final source = id == 'qq'
        ? _builtIn.first.resolver
        : _managed[id]?.resolver;
    if (source is PreloadPlaybackSource &&
        (id == 'qq' ||
            (source is LxPreloadSource &&
                source.supports(LxPlatform.tx, quality)))) {
      yield source;
    }
  }

  /// Prepare at most a short prefix of the foreground order.
  Future<ControlledOnlineStream?> preload(
    QqTrack track,
    OnlineQuality quality, {
    required String preferredSourceId,
    required List<String>? fallbackOrder,
    required List<String> scriptOrder,
    required PcmCancellation cancellation,
    required Future<bool> Function() mayUseOnline,
    DiagnosticTrace? trace,
  }) async {
    _checkActive(null);
    cancellation.check();
    if ((track.durationMs ?? 0) <= 0 || (track.mediaMid?.isEmpty ?? true)) {
      return null;
    }
    final selected = _preloadCandidates(
      preferredSourceId,
      fallbackOrder,
      scriptOrder,
      quality,
    ).take(LxPreloadBudget.maxCandidates).toList(growable: false);
    if (selected.isEmpty) return null;
    final revision = _changes.value;
    if (!await mayUseOnline()) return null;
    final budget = LxPreloadBudget();
    OnlineException? failure;
    for (final source in selected) {
      _checkActive(null);
      cancellation.check();
      if (revision != _changes.value ||
          !_registered(source) ||
          !budget.canProbe) {
        break;
      }
      if (failure != null) {
        _orderedFallback(
          trace,
          source.sourceId,
          quality,
          source is LxPreloadSource ? LxPlatform.tx : null,
        );
      }
      trace?.record(
        DiagnosticEvent.sourceRequest,
        _sourceFacts(source.sourceId, quality),
      );
      ControlledOnlineStream? stream;
      var accepted = false;
      try {
        stream = await source.preload(
          track,
          quality,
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
            stream.requestedQuality != quality ||
            stream.uri.scheme != 'motif-controlled') {
          throw const OnlineException(OnlineErrorKind.malformedResponse);
        }
        trace?.record(DiagnosticEvent.sourceReady);
        accepted = true;
        return stream;
      } on OnlineException catch (error) {
        trace?.record(DiagnosticEvent.sourceFailure, diagnosticFailure(error));
        cancellation.check();
        if (!canTryNextSource(error)) rethrow;
        failure = error;
      } finally {
        if (!accepted && stream != null) {
          stream.owner.cancel();
          stream.input.close();
        }
      }
    }
    if (failure != null) throw failure;
    return null;
  }

  Future<OnlineStream> resolve(
    QqTrack track,
    OnlineQuality quality, {
    String preferredSourceId = 'qq',
    String? fallbackSourceId,
    List<String>? fallbackOrder,
    List<String> scriptOrder = const [],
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
      await ensureSources();
      _checkActive(checkActive);
    }
    if (fallbackOrder != null && fallbackOrder.isEmpty) {
      if (!contains(preferredSourceId)) {
        throw const OnlineException(OnlineErrorKind.unavailable);
      }
      return _attempt(
        preferredSourceId,
        track,
        quality,
        checkActive,
        cancellation,
        trace,
      );
    }
    if (fallbackOrder != null || preferredSourceId == lxOrderedSourceId) {
      final selected = _orderedPlaybackSources(
        preferredSourceId,
        fallbackOrder,
        scriptOrder,
      );
      return trySourceOrder(
        sources: selected,
        quality: quality,
        owner: cancellation ?? PcmCancellation(),
        registered: _registered,
        onFallback: (s, p) => _orderedFallback(trace, s.sourceId, quality, p),
        checkActive: () => _checkActive(checkActive),
        attempt: (s, p, work, _) => _attempt(
          s.sourceId,
          track,
          quality,
          checkActive,
          work,
          trace,
          onlyPlatform: p,
        ),
      );
    }
    final primary = effectivePrimary(preferredSourceId);
    final fallback =
        fallbackSourceId != primary &&
            fallbackSourceId != null &&
            contains(fallbackSourceId)
        ? fallbackSourceId
        : null;
    try {
      return await _attempt(
        primary,
        track,
        quality,
        checkActive,
        cancellation,
        trace,
      );
    } on OnlineException catch (error) {
      _checkActive(checkActive);
      cancellation?.check();
      // Account rejection, unsafe media and cooldowns don't permit fallback.
      if (fallback == null || !canTryNextSource(error)) {
        rethrow;
      }
      if (trace?.active == true) {
        trace!.record(
          DiagnosticEvent.sourceFallback,
          _sourceFacts(fallback, quality),
        );
      }
      return _attempt(
        fallback,
        track,
        quality,
        checkActive,
        cancellation,
        trace,
      );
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

  DiagnosticFacts _sourceFacts(String id, OnlineQuality quality) => {
    DiagnosticField.source: id == 'qq'
        ? DiagnosticSource.qq
        : _managed.containsKey(id)
        ? DiagnosticSource.lx
        : DiagnosticSource.other,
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
  }) async {
    _checkActive(checkActive);
    cancellation?.check();
    final managed = _managed[id];
    final source =
        managed ?? _builtIn.where((source) => source.id == id).firstOrNull;
    if (source == null) throw const OnlineException(OnlineErrorKind.closed);
    final resolver = source.resolver;
    final stream = onlyPlatform != null
        ? await (resolver as OrderedLxSource).resolveCancellable(
            track,
            quality,
            cancellation!,
            trace: trace,
            onlyPlatform: onlyPlatform,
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
    _managed.clear();
    _changes.value++;
    _changes.dispose();
  }
}
