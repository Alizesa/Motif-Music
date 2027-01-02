import 'dart:async';

import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../domain/download_source.dart';
import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import '../qq/qq_track.dart';
import 'lx_music_platform.dart';
import 'lx_backend_selection.dart';
import 'lx_audio_check.dart';
import 'lx_preload_budget.dart';
import 'lx_request_error.dart';

const lxOrderedSourceId = 'lx:ordered';

/// Only one of the failed candidates supplied this audio evidence. Other
/// sources may never have returned a URL, let alone a measurable recording.
final class _PlaybackSelectionFailure extends OnlineException {
  const _PlaybackSelectionFailure(this.source, this.audio, this.timedOut)
    : super(OnlineErrorKind.unavailable);

  final DiagnosticSource source;
  final LxAudioCheckFailure audio;
  final bool timedOut;

  @override
  String toString() {
    final provider = source == DiagnosticSource.qq ? 'QQ 音乐' : '自定义音源';
    final timeout = timedOut ? '另有请求超时。' : '';
    final detail = audio.issue == LxAudioCheckIssue.wrongDuration
        ? '$provider返回的一条$audio'
        : '$provider有一条音频未通过校验。$audio';
    return '已选音源均未能播放。$detail$timeout';
  }
}

/// A non-null platform requests one checked candidate, not a nested platform search.
abstract interface class OrderedLxSource
    implements CancellablePlaybackSource, TrackDownloadSource {
  bool supports(LxPlatform platform, OnlineQuality quality);

  @override
  Future<OnlineStream> resolveCancellable(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
    LxBackendSelection? backends,
  });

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
  });
}

/// Only managed LX sources can lease verified, cancellable audio to the
/// speculative slot. A warm candidate never searches other platforms.
abstract interface class LxPreloadSource
    implements OrderedLxSource, PreloadPlaybackSource {
  @override
  Future<ControlledOnlineStream> preload(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    required LxPreloadBudget budget,
    DiagnosticTrace? trace,
    LxPlatform? onlyPlatform,
  });
}

/// Script initialization failures apply across platforms for one selection.
/// A missing song or bad media on one platform leaves the others eligible.
final class LxScriptFailures {
  final _failed = <PlaybackUrlResolver>{};

  bool allows(PlaybackUrlResolver source) => !_failed.contains(source);

  void record(PlaybackUrlResolver source, OnlineException error) {
    if (error.kind == OnlineErrorKind.scriptFailed) _failed.add(source);
  }
}

/// Keep QQ and other explicitly selected providers in position. Within each
/// uninterrupted run of scripts, exhaust the original platform before matching
/// another one, just as for a script-only download.
Iterable<(PlaybackUrlResolver, LxPlatform?)> orderedSourceCandidates(
  List<PlaybackUrlResolver> sources,
  OnlineQuality quality, {
  bool allowQualityFallback = false,
}) sync* {
  final tiers = lxQualityCandidates(
    quality,
    allowQualityFallback: allowQualityFallback,
  );
  var i = 0;
  while (i < sources.length) {
    final source = sources[i];
    if (source is! OrderedLxSource) {
      yield (source, null);
      i++;
      continue;
    }
    final start = i;
    while (i < sources.length && sources[i] is OrderedLxSource) {
      i++;
    }
    for (final p in LxPlatform.values) {
      for (var j = start; j < i; j++) {
        final script = sources[j] as OrderedLxSource;
        if (tiers.any((q) => script.supports(p, q))) yield (script, p);
      }
    }
  }
}

/// One deadline covers selection and validation, not an accepted file transfer.
Future<T> trySourceOrder<T>({
  required List<PlaybackUrlResolver> sources,
  required OnlineQuality quality,
  required bool Function(PlaybackUrlResolver) registered,
  required PcmCancellation owner,
  bool allowQualityFallback = false,
  void Function()? checkActive,
  void Function(PlaybackUrlResolver, LxPlatform?)? onFallback,
  required Future<T> Function(
    PlaybackUrlResolver,
    LxPlatform?,
    PcmCancellation,
    void Function(),
    void Function(),
  )
  attempt,
}) async {
  final work = PcmCancellation();
  final unlink = owner.listen(work.cancel);
  const limit = Duration(seconds: 60);
  final elapsed = Stopwatch()..start();
  var timer = Timer(limit, work.cancel);
  var accepted = false;
  void check() {
    checkActive?.call();
    owner.check();
    work.check();
  }

  void accept() {
    check();
    accepted = true;
    timer.cancel();
  }

  // Staging has the same per-read timeouts as a normal transfer, but can
  // still fail validation before publishing anything to the destination.
  void stage() {
    check();
    elapsed.stop();
    timer.cancel();
  }

  try {
    OnlineException? last;
    LxAudioCheckFailure? audioFailure;
    var otherFailure = false, timedOut = false;
    final failedScripts = LxScriptFailures();
    var attempts = 0;
    DiagnosticSource? failedSource;
    for (final (source, platform) in orderedSourceCandidates(
      sources,
      quality,
      allowQualityFallback: allowQualityFallback,
    )) {
      check();
      if (!registered(source) || !failedScripts.allows(source)) continue;
      try {
        if (attempts > 0) onFallback?.call(source, platform);
        attempts++;
        final pending = attempt(source, platform, work, accept, stage);
        final result = source is CancellablePlaybackSource
            ? await pending
            : await work.until(
                pending,
                discard: (late) {
                  if (late is ControlledOnlineStream) late.input.close();
                },
              );
        try {
          check();
          if (!registered(source)) {
            throw const OnlineException(OnlineErrorKind.closed);
          }
          return result;
        } catch (_) {
          if (result is ControlledOnlineStream) result.input.close();
          rethrow;
        }
      } on OnlineException catch (e) {
        check();
        if (accepted || !canTryNextSource(e)) rethrow;
        if (!elapsed.isRunning) {
          final remaining = limit - elapsed.elapsed;
          if (remaining <= Duration.zero) {
            throw const LxRequestException(LxRequestFailure.scriptTimeout);
          }
          elapsed.start();
          timer = Timer(remaining, work.cancel);
        }
        failedScripts.record(source, e);
        if (e is LxAudioCheckFailure) {
          if (audioFailure == null) {
            audioFailure = e;
            failedSource = source.sourceId == 'qq'
                ? DiagnosticSource.qq
                : DiagnosticSource.lx;
          }
        } else {
          otherFailure = true;
          if (e is LxRequestException &&
              (e.reason == LxRequestFailure.timeout ||
                  e.reason == LxRequestFailure.scriptTimeout)) {
            timedOut = true;
          }
        }
        last = e;
      }
    }
    check();
    if (audioFailure != null && attempts > 1) {
      if (allowQualityFallback && otherFailure) {
        throw _PlaybackSelectionFailure(failedSource!, audioFailure, timedOut);
      }
      throw LxAudioCheckFailure(
        audioFailure.issue,
        failedSource: failedSource,
        expectedMs: audioFailure.expectedMs,
        measuredMs: audioFailure.measuredMs,
      );
    }
    throw audioFailure ??
        last ??
        OnlineException(
          sources.isEmpty
              ? OnlineErrorKind.unavailable
              : OnlineErrorKind.unsupportedQuality,
        );
  } on PcmCancelled {
    owner.check();
    if (!work.cancelled) rethrow;
    throw const LxRequestException(LxRequestFailure.scriptTimeout);
  } finally {
    timer.cancel();
    unlink();
    work.cancel();
  }
}
