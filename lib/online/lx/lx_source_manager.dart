import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../audio/controlled_audio_lease.dart';
import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../domain/music_source_registry.dart';
import '../domain/download_source.dart';
import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import '../qq/qq_track.dart';
import 'fixture/lx_fixture_wave.dart';
import 'lx_native_worker.dart';
import 'lx_audio_media.dart';
import 'lx_audio_check.dart';
import 'lx_ordered_source.dart';
import 'lx_preload_budget.dart';
import 'lx_download.dart';
import 'lx_network.dart';
import 'lx_request_error.dart';
import 'lx_address_resolver.dart';
import 'lx_backend_selection.dart';
import 'lx_source_store.dart';
import 'lx_source_remote.dart';
import 'lx_source_identity.dart';
import 'lx_script_file.dart' show LxScriptFileError, lxScriptLimit;
import 'lx_music_platform.dart';
import 'lx_platform_catalog.dart';

typedef LxOpen = Future<ControlledAudioInput> Function(
  Uri,
  PcmCancellation,
  PcmCancellation,
);

typedef LxDownload = Future<String> Function(
  Uri,
  PcmCancellation,
  DownloadWrite,
  void Function(int),
);

final class LxSourceManager extends ChangeNotifier {
  LxSourceManager({
    required this.store,
    required this.registry,
    LxRun? run,
    LxFetch? fetch,
    LxSourceFetch? sourceFetch,
    this._open,
    this._download,
    this._mediaOpen,
    this._publicDetail,
    LxPlatformCatalog? catalog,
  }) : _catalog = catalog ?? LxPlatformCatalog(),
       _run = run ?? const LxNativeWorker().run,
       _sourceFetch = sourceFetch ?? const LxSourceHttpClient().fetch,
       _fetch = fetch ?? const LxScriptHttpTransport().api;

  final LxSourceStore store;
  final MusicSourceRegistry registry;
  final LxRun _run;
  final LxFetch _fetch;
  final LxSourceFetch _sourceFetch;
  final LxOpen? _open;
  final LxDownload? _download;
  final LxMediaOpen? _mediaOpen;
  final LxPublicDetail? _publicDetail;
  final LxPlatformCatalog _catalog;
  final _closing = PcmCancellation();
  Future<void>? _initializing;
  List<LxStoredSource> _sources = const [];
  List<LxStoredSource> get sources => _sources;
  bool _ready = false;
  bool get ready => _ready;
  bool _busy = false;
  bool get busy => _busy;
  String? _error;
  String? get error => _error;
  String? _notice;
  String? get notice => _notice;

  Future<void> initialize() {
    if (_ready || _closing.cancelled) return Future.value();
    return _initializing ??= _load();
  }

  Future<void> _load() async {
    try {
      final loaded = await _upgradeCatalog(await store.load());
      if (_closing.cancelled) return;
      _apply(loaded);
      _ready = true;
      _error = null;
    } catch (_) {
      _error = '无法读取音源，请重试。';
    } finally {
      _initializing = null;
      _notify();
    }
  }

  /// Old manifests only remembered tx. Re-probe verified, enabled blobs
  /// offline without changing IDs or preferences. Bound startup work; entries
  /// not upgraded retain their old capabilities and can be retried later.
  Future<List<LxStoredSource>> _upgradeCatalog(
    List<LxStoredSource> loaded,
  ) async {
    if (!loaded.any((s) => s.enabled && s.needsProbe)) return loaded;
    final scope = PcmCancellation();
    final detach = _closing.listen(scope.cancel);
    final timer = Timer(const Duration(seconds: 5), scope.cancel);
    final next = loaded.toList();
    var changed = false;
    try {
      for (var i = 0; i < next.length && !scope.cancelled; i++) {
        final source = next[i];
        if (!source.enabled || !source.needsProbe) continue;
        try {
          final script = await store.read(source);
          scope.check();
          final caps = await _capabilities(script, scope);
          next[i] = source.configure(
            enabled: true,
            capabilities: caps,
            platform: source.platform,
            bumpVersion: false,
          );
          changed = true;
        } on Exception {
          // A failed upgrade must not revoke a previously usable tx channel.
        }
      }
      _closing.check();
      if (changed) {
        try {
          await store.save(next);
        } on FileSystemException {
          // Use the verified capabilities this session; retry saving next launch.
        }
      }
      return next;
    } finally {
      timer.cancel();
      detach();
      scope.cancel();
    }
  }

  Future<bool> import(Uint8List bytes, {String? replaceId}) =>
      _change(() => _import(bytes, replaceId: replaceId));

  Future<bool> importUrl(String value, {String? replaceId}) =>
      _change(() async {
        final uri = parseLxSourceUri(value);
        final bytes = await _sourceFetch(
          uri,
          cancellation: _closing,
          maximum: lxScriptLimit,
        );
        _closing.check();
        await _import(bytes, replaceId: replaceId, origin: uri);
      });

  Future<void> _import(
    Uint8List bytes, {
    String? replaceId,
    Uri? origin,
  }) async {
    final document = await LxScriptDocument.verify(bytes);
    _closing.check();
    final matches = replaceId == null
        ? _sources
              .where(
                (source) => matchesLxSource(source, document, origin: origin),
              )
              .toList()
        : <LxStoredSource>[_byId(replaceId)];
    if (matches.length > 1) {
      throw const _SourceChangeError('匹配到多个同源音源，请在详情中选择要替换的音源。');
    }
    final previous = matches.firstOrNull;
    if (_sources.any((item) => item.digest == document.digest)) {
      throw const _SourceChangeError('已导入相同内容的脚本。');
    }
    if (previous == null && _sources.length >= lxSourceCountLimit) {
      throw const _SourceChangeError('音源数量已达上限。');
    }
    // Import is the user's action to use this version. Validate without
    // networking before changing any existing source or playback lease.
    final capabilities = await _capabilities(document);
    _closing.check();
    final pin = previous?.platform;
    if (pin != null && !capabilities.byPlatform.containsKey(pin)) {
      throw const _SourceChangeError('新脚本不支持当前固定通道。请先选“自动换源”，或作为新音源导入。');
    }
    final source = LxStoredSource.newScript(
      document,
      capabilities,
      previous: previous,
      origin: origin,
    );
    await store.import(document);
    try {
      await _save([
        for (final item in _sources)
          if (item.id == previous?.id) source else item,
        if (previous == null) source,
      ], revoke: previous);
    } catch (_) {
      await _discard(document.digest);
      rethrow;
    }
    if (previous != null) await _discard(previous.digest);
    final version = source.info['version']!;
    final oldVersion = previous?.info['version'] ?? '';
    _notice = previous == null
        ? '已导入「${source.name}」${version.isEmpty ? '' : '（$version）'}。'
        : version != oldVersion
        ? '已更新「${source.name}」：${oldVersion.isEmpty ? '未标注版本' : oldVersion} → ${version.isEmpty ? '未标注版本' : version}。'
        : '已更新「${source.name}」的脚本内容（${version.isEmpty ? '未标注版本' : version}）。';
  }

  Future<bool> configure(String id, {required bool enable}) =>
      _change(() async {
        final current = _byId(id);
        final capabilities = enable && (!current.enabled || current.needsProbe)
            ? await _capabilities(await store.read(current))
            : current.capabilities;
        final next = current.configure(
          enabled: enable,
          capabilities: capabilities,
          platform: current.platform,
          needsProbe: current.needsProbe && !enable,
        );
        await _save(_replace(next), revoke: current);
      });

  Future<bool> selectPlatform(String id, LxPlatform? platform) =>
      _change(() async {
        final current = _byId(id);
        if (current.platform == platform) return;
        if (platform != null &&
            !current.capabilities.byPlatform.containsKey(platform)) {
          throw const _SourceChangeError('该脚本未声明此平台通道。');
        }
        // Stop the old lease before publishing a different routing policy.
        await _save(
          _replace(
            current.configure(
              enabled: current.enabled,
              capabilities: current.capabilities,
              needsProbe: current.needsProbe,
              platform: platform,
            ),
          ),
          revoke: current,
        );
      });

  Future<bool> remove(String id) => _change(() async {
    final current = _byId(id);
    await _save(
      _sources.where((item) => item.id != id).toList(),
      revoke: current,
    );
    await _discard(current.digest);
  });

  Future<void> _discard(String digest) async {
    try {
      await store.discardBlob(digest);
    } on FileSystemException {
      // The source catalog no longer references these bytes.
    }
  }

  LxStoredSource _byId(String id) =>
      _sources.firstWhere((item) => item.id == id);
  List<LxStoredSource> _replace(LxStoredSource source) => [
    for (final item in _sources)
      if (item.id == source.id) source else item,
  ];

  Future<LxMusicCapabilities> _capabilities(
    LxScriptDocument document, [
    PcmCancellation? scope,
  ]) async {
    final result = await _run(
      document.bytes,
      info: document.info,
      onRequest: (_, _) async => const {'error': 'denied'},
      cancellation: scope ?? _closing,
    );
    (scope ?? _closing).check();
    if (!result.containsKey('capabilities')) {
      throw const _SourceChangeError('脚本初始化失败。');
    }
    try {
      return LxMusicCapabilities.fromInit(result['capabilities']);
    } on OnlineException {
      throw const _SourceChangeError('脚本未声明可用的 QQ、酷我或酷狗 musicUrl 通道及音质。');
    }
  }

  Future<bool> _change(Future<void> Function() change) async {
    if (_busy || _closing.cancelled) return false;
    _busy = true;
    _error = null;
    _notice = null;
    _notify();
    try {
      await initialize();
      if (!_ready) return false;
      _closing.check();
      await change();
      return true;
    } on _SourceChangeError catch (error) {
      _error = error.message;
      return false;
    } on LxScriptFileError catch (error) {
      _error = error.message;
      return false;
    } on LxSourceRemoteError catch (error) {
      _error = error.message;
      return false;
    } on FormatException {
      _error = '脚本格式有误。';
      return false;
    } catch (_) {
      _error = '无法更新音源，请重试。';
      return false;
    } finally {
      _busy = false;
      _notify();
    }
  }

  Future<void> _save(
    List<LxStoredSource> sources, {
    LxStoredSource? revoke,
  }) async {
    _closing.check();
    if (revoke != null) registry.revokeManaged(revoke.id);
    try {
      await store.save(sources);
    } catch (_) {
      if (!_closing.cancelled && revoke?.enabled == true) _register(revoke!);
      rethrow;
    }
    if (!_closing.cancelled) _apply(sources);
  }

  void _apply(List<LxStoredSource> next) {
    for (final source in _sources) {
      if (!next.any((item) => identical(item, source))) {
        registry.revokeManaged(source.id);
      }
    }
    _sources = List.unmodifiable(next);
    for (final source in next) {
      if (source.enabled && !registry.contains(source.id)) _register(source);
    }
  }

  void _register(LxStoredSource source) => registry.registerManaged(
    MusicSourceRegistration(
      name: source.name,
      resolver: _ManagedLxSource(
        LxAddressResolver(
          source: source,
          store: store,
          run: _run,
          fetch: _fetch,
          publicDetail: _publicDetail,
          catalog: _catalog,
        ),
        _open,
        _download,
        _mediaOpen,
      ),
    ),
  );

  void _notify() {
    if (!_closing.cancelled) notifyListeners();
  }

  @override
  void dispose() {
    _closing.cancel();
    for (final source in _sources) {
      registry.revokeManaged(source.id);
    }
    super.dispose();
  }
}

final class _SourceChangeError implements Exception {
  const _SourceChangeError(this.message);
  final String message;
}

final class _ManagedLxSource implements LxPreloadSource {
  _ManagedLxSource(this.address, this.open, this.download, this.mediaOpen);
  final LxMediaOpen? mediaOpen;
  @override
  bool supports(LxPlatform p, OnlineQuality q) => source.supports(p, q);
  final LxAddressResolver address;
  LxStoredSource get source => address.source;
  final LxOpen? open;
  final LxDownload? download;
  final _lifetime = PcmCancellation();
  static int _nextIdentity = 0;

  @override
  String get sourceId => source.id;

  @override
  Set<OnlineQuality> get downloadQualities => source.qualities;

  @override
  Future<String> transfer(
    QqTrack track,
    OnlineQuality quality, {
    required PcmCancellation cancellation,
    required DownloadWrite write,
    required void Function(int) onTotal,
    void Function()? onStaging,
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
    LxBackendSelection? backends,
  }) async {
    if (!source.qualities.contains(quality)) {
      throw const OnlineException(OnlineErrorKind.unsupportedQuality);
    }
    final selection = backends ?? LxBackendSelection();
    final work = PcmCancellation();
    final release = _lifetime.listen(work.cancel);
    final detach = cancellation.listen(work.cancel);
    try {
      final LxAudioTarget target;
      try {
        // The worker observes cancellation and reaps its process before returning.
        target = await address.resolve(
          track,
          quality,
          work,
          trace,
          onlyPlatform: onlyPlatform,
          requireDuration: download == null || onlyPlatform != null,
          backends: selection,
        );
      } on OnlineException catch (error) {
        if (trace?.active == true) {
          trace!.record(
            DiagnosticEvent.sourceFailure,
            diagnosticFailure(error),
          );
        }
        if (error is LxRequestException ||
            error is LxApiReplyException ||
            error is LxAudioCheckFailure ||
            (error.kind != OnlineErrorKind.unavailable &&
                error.kind != OnlineErrorKind.operationRejected &&
                error.kind != OnlineErrorKind.scriptFailed)) {
          rethrow;
        }
        throw _DownloadAddressException(error.kind);
      }
      trace?.record(DiagnosticEvent.sourceReady);
      final override = download;
      final format = await (override == null || onlyPlatform != null
          ? downloadLxAudio(
              LxMediaTransport.download(
                target.uri,
                work,
                open: mediaOpen,
                backends: selection,
                trace: trace,
              ),
              work,
              write,
              onTotal,
              onStaging: onStaging,
              check: LxAudioCheck(target.durationMs, downloadQuality: quality),
            )
          : override(target.uri, work, write, onTotal));
      trace?.record(DiagnosticEvent.lxMediaReady, {
        DiagnosticField.medium: switch (format) {
          'mp3' => DiagnosticMedium.mp3,
          'flac' => DiagnosticMedium.flac,
          'wav' => DiagnosticMedium.wave,
          'm4a' => DiagnosticMedium.m4a,
          'aac' => DiagnosticMedium.aac,
          _ => null,
        },
      });
      return format;
    } on PcmCancelled {
      if (cancellation.cancelled) rethrow;
      throw const OnlineException(OnlineErrorKind.closed);
    } on LxAudioCheckFailure catch (error) {
      trace?.record(DiagnosticEvent.lxMediaFailure, diagnosticFailure(error));
      rethrow;
    } on FixtureMediaException catch (error) {
      trace?.record(DiagnosticEvent.lxMediaFailure, {
        DiagnosticField.reason: error.kind,
      });
      throw OnlineException(switch (error.kind) {
        FixtureMediaFailure.format => OnlineErrorKind.unsupportedFormat,
        FixtureMediaFailure.denied => OnlineErrorKind.rejected,
        FixtureMediaFailure.range =>
          onlyPlatform == null
              ? OnlineErrorKind.malformedResponse
              : OnlineErrorKind.unsupportedFormat,
        FixtureMediaFailure.transport ||
        FixtureMediaFailure.truncated => OnlineErrorKind.transport,
      });
    } finally {
      work.cancel();
      release();
      detach();
    }
  }

  @override
  Future<OnlineStream> resolve(QqTrack track, OnlineQuality quality) =>
      resolveCancellable(track, quality, PcmCancellation());

  @override
  Future<OnlineStream> resolveCancellable(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
    LxBackendSelection? backends,
  }) => _resolvePlayback(
    track,
    quality,
    cancellation,
    trace: trace,
    onlyPlatform: onlyPlatform,
    backends: backends,
  );

  @override
  Future<ControlledOnlineStream> preload(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    required LxPreloadBudget budget,
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
  }) => _resolvePlayback(
    track,
    quality,
    cancellation,
    trace: trace,
    onlyPlatform: onlyPlatform,
    preloadBudget: budget,
  );

  Future<ControlledOnlineStream> _resolvePlayback(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
    LxBackendSelection? backends,
    LxPreloadBudget? preloadBudget,
  }) async {
    final selection =
        backends ?? preloadBudget?.backends ?? LxBackendSelection();
    final owner = PcmCancellation();
    final release = _lifetime.listen(owner.cancel);
    final work = PcmCancellation();
    final unlink = owner.listen(work.cancel);
    final detach = cancellation.listen(work.cancel);
    var handedOff = false;
    try {
      work.check();
      final useMediaChecks =
          open == null || onlyPlatform != null || preloadBudget != null;
      final (input, effectiveQuality) = await address.select(
        track,
        quality,
        work,
        trace,
        onlyPlatform: onlyPlatform,
        requireDuration: useMediaChecks,
        allowQualityFallback: true,
        backends: selection,
        preloadBudget: preloadBudget,
        accept: (target, scope, platform) async => (
          await _probePlayback(
            target,
            owner,
            scope,
            platform,
            trace,
            useMediaChecks: useMediaChecks,
            backends: selection,
            preloadBudget: preloadBudget,
          ),
          target.quality,
        ),
      );
      if (work.cancelled) {
        input.close();
        work.check();
      }
      final owned = bindControlledAudioLease(input, release);
      if (owned == null) {
        input.close();
        throw const OnlineException(OnlineErrorKind.unsupportedFormat);
      }
      handedOff = true;
      return ControlledOnlineStream(
        uri: Uri(
          scheme: 'motif-controlled',
          path: '$sourceId/${++_nextIdentity}',
        ),
        sourceId: sourceId,
        requestedQuality: quality,
        effectiveQuality: effectiveQuality,
        input: owned,
        owner: owner,
      );
    } on PcmCancelled {
      if (cancellation.cancelled) rethrow;
      if (_lifetime.cancelled) {
        throw const OnlineException(OnlineErrorKind.closed);
      }
      throw const OnlineException(OnlineErrorKind.transport);
    } finally {
      detach();
      unlink();
      if (!handedOff) {
        work.cancel();
        owner.cancel();
        release();
      }
    }
  }

  Future<ControlledAudioInput> _probePlayback(
    LxAudioTarget target,
    PcmCancellation owner,
    PcmCancellation selection,
    LxPlatform platform,
    DiagnosticTrace? trace, {
    required bool useMediaChecks,
    required LxBackendSelection backends,
    required LxPreloadBudget? preloadBudget,
  }) async {
    if (preloadBudget != null && !preloadBudget.reserveMediaCandidate()) {
      throw const LxPreloadLimit();
    }
    final probe = PcmCancellation();
    final unlink = selection.listen(probe.cancel);
    var accepted = false;
    try {
      probe.check();
      final input = await probe.until(
        useMediaChecks
            ? openLxAudio(
                LxMediaTransport(
                  target.uri,
                  owner,
                  onRedirect: target.onRedirect,
                  open: mediaOpen,
                  backends: backends,
                  trace: trace,
                ),
                probe,
                check: LxAudioCheck(
                  target.durationMs,
                  playbackQuality: target.quality,
                ),
                preload: preloadBudget,
              )
            : open!(target.uri, owner, probe),
        discard: (late) => late.close(),
      );
      if (probe.cancelled) {
        input.close();
        probe.check();
      }
      accepted = true;
      return input;
    } on LxAudioCheckFailure catch (error) {
      trace?.record(DiagnosticEvent.lxMediaFailure, {
        DiagnosticField.platform: platform,
        ...diagnosticFailure(error),
      });
      if (preloadBudget != null &&
          const {
            LxAudioCheckIssue.unknownDuration,
            LxAudioCheckIssue.unknownVbrDuration,
            LxAudioCheckIssue.unprovenFlacEnd,
          }.contains(error.issue)) {
        throw const LxPreloadLimit();
      }
      rethrow;
    } on FixtureMediaException catch (error) {
      trace?.record(DiagnosticEvent.lxMediaFailure, {
        DiagnosticField.platform: platform,
        DiagnosticField.reason: error.kind,
      });
      throw OnlineException(switch (error.kind) {
        FixtureMediaFailure.format ||
        FixtureMediaFailure.range => OnlineErrorKind.unsupportedFormat,
        FixtureMediaFailure.transport ||
        FixtureMediaFailure.truncated => OnlineErrorKind.transport,
        FixtureMediaFailure.denied => OnlineErrorKind.rejected,
      });
    } on IOException {
      throw const OnlineException(OnlineErrorKind.transport);
    } finally {
      // Keep the winning HTTP body attached to the source owner, not to the
      // selection deadline that is cancelled as soon as a winner is found.
      unlink();
      if (!accepted) probe.cancel();
    }
  }

  @override
  void close() => _lifetime.cancel();
}

final class _DownloadAddressException extends OnlineException {
  const _DownloadAddressException(super.kind);

  @override
  String toString() => kind == OnlineErrorKind.unavailable
      ? '所选音源未提供这首歌在该档位的下载地址。可换音源或音质。'
      : '获取下载地址失败：所选音源未能完成取址，请稍后重试。';
}
