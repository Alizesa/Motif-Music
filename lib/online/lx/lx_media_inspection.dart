import '../../diagnostics/diagnostic_recorder.dart' show DiagnosticMedium;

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
  payloadBounds,
  preloadPrefix,
  cachedRejection,
  streamBinding,
}

enum LxDeclaredMediaType {
  missing,
  mpeg,
  flac,
  wave,
  binary,
  mp4,
  aac,
  ogg,
  text,
  json,
  otherAudio,
  other,
}

enum LxMediaSignature { riff, flac, ogg, adtsSync, mpegSync, other }

enum LxProbeReadIssue { earlyEnd, oversizedChunk }

final class LxMediaInspection {
  LxMediaProbeStage stage = LxMediaProbeStage.openResponse;
  LxDeclaredMediaType? contentType;
  LxMediaSignature? signature;
  LxProbeReadIssue? readIssue;
  int? contentLength, rangeStart, rangeEnd, rangeTotal;
  int probeBytes = 0;
  DiagnosticMedium? measuredMedium;
  int? measuredMs;

  void observeMeasurement(String codec, double ms) {
    measuredMedium = switch (codec) {
      'mp3' => DiagnosticMedium.mp3,
      'flac' => DiagnosticMedium.flac,
      'wav' => DiagnosticMedium.wave,
      _ => null,
    };
    measuredMs = ms.isFinite && ms >= 0 && ms <= 0x1fffffffffffff
        ? ms.round()
        : null;
  }

  void observeType(String? normalized) {
    contentType = switch (normalized) {
      null => LxDeclaredMediaType.missing,
      'audio/mpeg' || 'audio/mp3' => LxDeclaredMediaType.mpeg,
      'audio/flac' || 'audio/x-flac' => LxDeclaredMediaType.flac,
      'audio/wav' || 'audio/wave' || 'audio/x-wav' => LxDeclaredMediaType.wave,
      'application/octet-stream' ||
      'binary/octet-stream' => LxDeclaredMediaType.binary,
      'audio/mp4' || 'video/mp4' || 'audio/x-m4a' => LxDeclaredMediaType.mp4,
      'audio/aac' || 'audio/aacp' => LxDeclaredMediaType.aac,
      'audio/ogg' || 'application/ogg' => LxDeclaredMediaType.ogg,
      'application/json' => LxDeclaredMediaType.json,
      String v when v.startsWith('text/') => LxDeclaredMediaType.text,
      String v when v.startsWith('audio/') => LxDeclaredMediaType.otherAudio,
      _ => LxDeclaredMediaType.other,
    };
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
