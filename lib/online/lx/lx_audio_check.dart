import 'dart:math' as math;

import '../../diagnostics/diagnostic_recorder.dart' show DiagnosticSource;
import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import 'lx_media_inspection.dart';

/// Checked against the original track, never a URL suffix, script tier claim,
/// or the duration of a different platform's search result.
final class LxAudioCheck {
  const LxAudioCheck(
    this.expectedMs, {
    this.downloadQuality,
    this.playbackQuality,
    this.expectedCodec,
    this.allowAacPlayback = false,
    this.inspection,
  });
  final int? expectedMs;
  final OnlineQuality? downloadQuality, playbackQuality;
  final String? expectedCodec;
  final bool allowAacPlayback;
  final LxMediaInspection? inspection;

  static double toleranceMs(int expected) => math.max(2000.0, expected / 50);

  bool durationMatches(double ms) {
    final expected = expectedMs;
    return expected != null &&
        expected > 0 &&
        ms.isFinite &&
        ms > 0 &&
        (ms - expected).abs() <= toleranceMs(expected);
  }

  /// Compare the unrounded sample clock. Rounding is only for reporting.
  void verifyDuration(double ms) {
    final expected = expectedMs;
    if (expected == null || expected <= 0 || !ms.isFinite || ms <= 0) {
      throw const LxAudioCheckFailure(LxAudioCheckIssue.unknownDuration);
    }
    if (!durationMatches(ms)) {
      throw LxAudioCheckFailure(
        LxAudioCheckIssue.wrongDuration,
        expectedMs: expected,
        measuredMs: ms,
      );
    }
  }

  /// AAC [bitRate] measures encoded samples, excluding container overhead.
  void verify(
    String codec,
    double durationMs, {
    double? bitRate,
    int? depth,
    int? rate,
  }) {
    inspection?.observeMeasurement(codec, durationMs);
    // A lossy playback ticket can carry AAC in ADTS or MP4. The parser must
    // still prove its duration and actual bitrate against the requested tier.
    final alternate =
        allowAacPlayback &&
        downloadQuality == null &&
        playbackQuality != null &&
        expectedCodec == 'mp3' &&
        codec == 'aac';
    if (expectedCodec != null && expectedCodec != codec && !alternate) {
      throw const LxAudioCheckFailure(LxAudioCheckIssue.wrongCodec);
    }
    verifyDuration(durationMs);
    // PCM WAV and ALAC are playable but have no exact LX download tier.
    // Explicit codec and duration requirements still apply to playback.
    if (downloadQuality == null && (codec == 'wav' || codec == 'alac')) {
      return;
    }
    final highRes = (depth ?? 0) > 16 || (rate ?? 0) > 48000;
    final knownFlac = codec == 'flac' && (depth ?? 0) > 0 && (rate ?? 0) > 0;
    final lossy = codec == 'mp3' || codec == 'aac';
    final matches = switch (downloadQuality ?? playbackQuality) {
      null => true,
      OnlineQuality.standard =>
        lossy && bitRate != null && bitRate > 0 && bitRate <= 160000,
      OnlineQuality.high =>
        lossy && bitRate != null && bitRate > 160000 && bitRate <= 384000,
      OnlineQuality.lossless => knownFlac && !highRes,
      OnlineQuality.hiRes => knownFlac && highRes,
    };
    if (!matches) {
      throw const LxAudioCheckFailure(LxAudioCheckIssue.wrongQuality);
    }
  }
}

enum LxAudioCheckIssue {
  missingTrackDuration,
  unknownDuration,
  unknownVbrDuration,
  wrongDuration,
  incompleteFlac,
  unprovenFlacEnd,
  wrongQuality,
  wrongCodec,
}

final class LxAudioCheckFailure extends OnlineException {
  const LxAudioCheckFailure(
    this.issue, {
    this.failedSource,
    this.expectedMs,
    this.measuredMs,
  }) : super(
         issue == LxAudioCheckIssue.missingTrackDuration
             ? OnlineErrorKind.operationRejected
             : issue == LxAudioCheckIssue.wrongCodec
             ? OnlineErrorKind.unsupportedFormat
             : issue == LxAudioCheckIssue.wrongQuality
             ? OnlineErrorKind.unsupportedQuality
             : OnlineErrorKind.unavailable,
       );
  const LxAudioCheckFailure.missingTrackDuration()
    : this(LxAudioCheckIssue.missingTrackDuration);

  final LxAudioCheckIssue issue;
  final DiagnosticSource? failedSource;
  final int? expectedMs;
  final double? measuredMs;
  bool get provesBadMedia => switch (issue) {
    LxAudioCheckIssue.wrongDuration ||
    LxAudioCheckIssue.wrongQuality ||
    LxAudioCheckIssue.wrongCodec ||
    LxAudioCheckIssue.incompleteFlac => true,
    _ => false,
  };

  String _durationMessage() {
    final expected = expectedMs, measured = measuredMs;
    if (expected == null || measured == null) {
      return '音频时长与原曲不符，可能是试听片段或其他版本。';
    }
    String seconds(int ms) =>
        ms % 1000 == 0 ? '${ms ~/ 1000}' : (ms / 1000).toStringAsFixed(3);
    final cause = measured < expected ? '试听片段或其他版本' : '其他版本';
    return '音频时长不符（实测 ${seconds(measured.round())} 秒，原曲 ${seconds(expected)} 秒），可能是$cause。';
  }

  @override
  String toString() {
    final message = switch (issue) {
      LxAudioCheckIssue.missingTrackDuration => '缺少原曲时长，无法核实候选音频。',
      LxAudioCheckIssue.unknownDuration => '无法核实音频时长。',
      LxAudioCheckIssue.unknownVbrDuration => '无法核实变码率音频时长。',
      LxAudioCheckIssue.wrongDuration => _durationMessage(),
      LxAudioCheckIssue.unprovenFlacEnd => '无法在限定的探测范围内核实无损音频末帧。',
      LxAudioCheckIssue.incompleteFlac => '无损音频的帧与声明的长度不符，可能已截断或损坏。',
      LxAudioCheckIssue.wrongCodec => '实际音频格式与请求的音质不符。',
      LxAudioCheckIssue.wrongQuality => '实际音频规格与所选音质不符。',
    };
    return switch (failedSource) {
      DiagnosticSource.qq => 'QQ 音乐候选：$message 其他已选候选也未能提供合格音频。',
      DiagnosticSource.lx => '自定义音源候选：$message 其他已选候选也未能提供合格音频。',
      _ => message,
    };
  }
}
