import '../../diagnostics/diagnostic_recorder.dart' show DiagnosticSource;
import '../domain/online_error.dart';
import 'lx_audio_check.dart';
import 'lx_request_error.dart';

/// Playback exhaustion may combine bad media with requests that never supplied
/// a measurable candidate. Preserve that distinction across nested selections.
final class LxPlaybackSelectionFailure extends OnlineException {
  LxPlaybackSelectionFailure._(this._failures)
    : super(OnlineErrorKind.unavailable);

  final LxSelectionFailures _failures;

  LxAudioCheckFailure? get audio => _failures._audio;
  DiagnosticSource? get source => _failures._audioSource;
  bool get timedOut => _failures._timedOut;
  int get candidates => _failures._count;
  bool get scriptFailed => _failures._scriptFailed;

  @override
  String toString() {
    final evidence = audio;
    final provider = switch (source) {
      DiagnosticSource.qq => 'QQ 音乐',
      DiagnosticSource.lx => '自定义音源',
      _ => '音源',
    };
    // A nested pure-audio result may already carry a source/exhaustion suffix.
    // This boundary owns that wording; retain only its measured audio evidence.
    final measurement = evidence == null
        ? null
        : LxAudioCheckFailure(
            evidence.issue,
            expectedMs: evidence.expectedMs,
            measuredMs: evidence.measuredMs,
          );
    final detail = evidence == null
        ? ''
        : evidence.issue == LxAudioCheckIssue.wrongDuration
        ? '$provider返回的一条$measurement'
        : '$provider有一条音频未通过校验。$measurement';
    final timeout = timedOut
        ? evidence == null
              ? '部分请求超时。'
              : '另有请求超时。'
        : '';
    return '已选音源均未能播放。$detail$timeout';
  }
}

/// Collect only failures already permitted to advance by the selection owner.
/// This does not grant retries to account, policy, cancellation or limit errors.
final class LxSelectionFailures {
  var _count = 0;
  bool get isEmpty => _count == 0;
  final _reasons = <Object>{};
  OnlineException? _last;
  LxAudioCheckFailure? _audio;
  DiagnosticSource? _audioSource;
  var _timedOut = false;
  var _scriptFailed = false;

  void record(OnlineException error, {DiagnosticSource? source}) {
    // A script-wide failure still retires the script if a preceding tier
    // already supplied audio evidence for this platform.
    _scriptFailed |= error.kind == OnlineErrorKind.scriptFailed;
    if (error is LxPlaybackSelectionFailure) {
      final nested = error._failures;
      _count += nested._count;
      _reasons.addAll(nested._reasons);
      _last = nested._last;
      _timedOut |= nested._timedOut;
      _scriptFailed |= nested._scriptFailed;
      if (nested._audio case final audio?) {
        _rememberAudio(audio, nested._audioSource ?? source);
      }
      return;
    }
    final cause = switch (error) {
      LxPlaybackCandidateFailure(:final cause) => cause,
      LxPlatformCatalogFailure(:final cause) => cause,
      _ => error,
    };
    // A scoped failure can contain another scoped failure or a nested result.
    // Keep the original outer error when a single non-audio cause is returned.
    if (!identical(cause, error)) {
      record(cause, source: source);
      _last = error;
      return;
    }
    _count++;
    _last = error;
    _reasons.add(switch (error) {
      LxAudioCheckFailure(:final issue) => issue,
      LxRequestException(:final reason) => reason,
      LxApiReplyException(:final issue) => issue,
      _ => error.kind,
    });
    if (error is LxAudioCheckFailure) {
      _rememberAudio(error, error.failedSource ?? source);
    }
    if (error is LxRequestException &&
        (error.reason == LxRequestFailure.timeout ||
            error.reason == LxRequestFailure.scriptTimeout)) {
      _timedOut = true;
    }
  }

  void _rememberAudio(LxAudioCheckFailure error, DiagnosticSource? source) {
    if (_audio == null ||
        (_audio!.measuredMs == null && error.measuredMs != null)) {
      _audio = error;
      _audioSource = source;
    }
  }

  /// [fallback] describes an empty selection; it is not an additional failure.
  OnlineException finish([OnlineException? fallback]) {
    if (_count == 0) {
      return fallback ?? const OnlineException(OnlineErrorKind.unavailable);
    }
    if (_reasons.length > 1) {
      // Snapshot the summary: a caller may keep recording after this boundary.
      final snapshot = LxSelectionFailures()
        .._count = _count
        .._reasons.addAll(_reasons)
        .._last = _last
        .._audio = _audio
        .._audioSource = _audioSource
        .._timedOut = _timedOut
        .._scriptFailed = _scriptFailed;
      return LxPlaybackSelectionFailure._(snapshot);
    }
    final audio = _audio;
    if (audio != null && _count > 1) {
      return LxAudioCheckFailure(
        audio.issue,
        failedSource: _audioSource,
        expectedMs: audio.expectedMs,
        measuredMs: audio.measuredMs,
      );
    }
    return _last!;
  }
}
