import '../../diagnostics/diagnostic_recorder.dart' show DiagnosticMedium;
import 'lx_media_type.dart';

/// Observations about checks which the reader already performs. Nothing in
/// this object participates in admission, and no raw headers or bytes survive.
enum LxMediaProbeStage {
  openResponse,
  httpStatus,
  responseHeaders,
  encoding,
  contentType,
  contentLength,
  contentRange,
  signature,
  id3Metadata,
  waveHeader,
  flacMetadata,
  flacFrames,
  mp3FirstFrame,
  mp3NextFrame,
  mp3Timing,
  mp4Boxes,
  mp4Metadata,
  aacFrames,
  payloadBounds,
  preloadPrefix,
  cachedRejection,
  streamBinding,
}

enum LxMediaSignature { riff, flac, ogg, adtsSync, mpegSync, other }

enum Mp3TimingMethod { header, countedFrames, sampledCbr }

enum Mp3TimingHeader { xing, info, vbri }

enum Mp3TimingIssue {
  headerFields,
  frameCount,
  byteCount,
  frameHeader,
  frameSequence,
  payloadBounds,
  countSizeMismatch,
  frameDensity,
}

enum LxProbeReadIssue { earlyEnd, oversizedChunk }

final class LxMediaInspection {
  LxMediaProbeStage stage = LxMediaProbeStage.openResponse;
  LxDeclaredMediaType? contentType;
  LxMediaSignature? signature;
  LxProbeReadIssue? readIssue;
  int? contentLength, rangeStart, rangeEnd, rangeTotal;
  int probeBytes = 0;
  int? audioOffset, declaredFrames, declaredBytes;
  Mp3TimingMethod? timingMethod;
  Mp3TimingHeader? timingHeader;
  Mp3TimingIssue? timingIssue;
  DiagnosticMedium? measuredMedium;
  int? measuredMs;

  void observeMeasurement(String codec, double ms) {
    measuredMedium = switch (codec) {
      'mp3' => DiagnosticMedium.mp3,
      'flac' => DiagnosticMedium.flac,
      'wav' => DiagnosticMedium.wave,
      'm4a' => DiagnosticMedium.m4a,
      'aac' => DiagnosticMedium.aac,
      _ => null,
    };
    measuredMs = ms.isFinite && ms >= 0 && ms <= 0x1fffffffffffff
        ? ms.round()
        : null;
  }

  void observeSignature(List<int> magic) {
    signature = switch (magic) {
      [82, 73, 70, 70] => LxMediaSignature.riff,
      [102, 76, 97, 67] => LxMediaSignature.flac,
      [79, 103, 103, 83] => LxMediaSignature.ogg,
      [255, final b, _, _] when b & 0xf6 == 0xf0 => LxMediaSignature.adtsSync,
      [255, final b, _, _] when b & 0xe0 == 0xe0 => LxMediaSignature.mpegSync,
      _ => LxMediaSignature.other,
    };
  }
}
