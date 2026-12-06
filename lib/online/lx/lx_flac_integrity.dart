import 'dart:typed_data';

import 'lx_audio_check.dart';

const _incomplete = LxAudioCheckFailure(LxAudioCheckIssue.incompleteFlac);

/// Bounded structural evidence, not a decoder or a stream MD5 check. See
/// RFC 9639 sections 8.2 and 9.1-9.3 for STREAMINFO and the two frame CRCs.
final class LxFlacIntegrity {
  LxFlacIntegrity(Uint8List info) {
    final data = ByteData.sublistView(info);
    minBlock = data.getUint16(0);
    maxBlock = data.getUint16(2);
    minFrame = (info[4] << 16) | data.getUint16(5);
    maxFrame = (info[7] << 16) | data.getUint16(8);
    final packed = data.getUint64(10);
    rate = (packed >> 44) & 0xfffff;
    channels = ((packed >> 41) & 7) + 1;
    depth = ((packed >> 36) & 31) + 1;
    samples = packed & 0xfffffffff;
  }

  late final int minBlock, maxBlock, minFrame, maxFrame;
  late final int rate, channels, depth, samples;
  static const maxHeaderBytes = 16;

  bool get validStreamInfo =>
      minBlock >= 16 &&
      maxBlock >= minBlock &&
      (maxFrame == 0 || maxFrame >= minFrame) &&
      rate >= 8000 &&
      rate <= 384000 &&
      depth >= 8 &&
      depth <= 32;

  void verifySize(int audioBytes) {
    // Frame sync, coded number, header CRC, one subframe header per channel,
    // and the frame CRC. STREAMINFO can give a tighter lower bound.
    final minimum = minFrame < 8 + channels ? 8 + channels : minFrame;
    final frames = (samples + maxBlock - 1) ~/ maxBlock;
    if (audioBytes < frames * minimum) throw _incomplete;
  }

  bool verifyStart(Uint8List prefix, int audioBytes) {
    final frame = _header(prefix, 0);
    if (frame == null ||
        frame.number != 0 ||
        frame.samples > samples ||
        (frame.samples < samples &&
            (frame.samples < minBlock ||
                !frame.variable && frame.samples != maxBlock)) ||
        audioBytes < frame.headerBytes + channels + 2) {
      throw _incomplete;
    }
    return frame.variable;
  }

  /// The window either holds all audio or covers the largest declared frame.
  /// Verify the real final sample and its frame CRC, not just sync bytes or
  /// the duration the first metadata block claims.
  void verifyEnd(Uint8List tail, {required bool variable}) {
    final end = tail.length;
    if (_hasEnd(tail, end, variable)) return;
    // Some tagged resources append ID3v1 after the native FLAC stream.
    if (end > 128 &&
        tail[end - 128] == 84 &&
        tail[end - 127] == 65 &&
        tail[end - 126] == 71 &&
        _hasEnd(tail, end - 128, variable)) {
      return;
    }
    throw _incomplete;
  }

  bool _hasEnd(Uint8List tail, int end, bool variable) {
    var crcAttempts = 0;
    for (var start = end - (8 + channels); start >= 0; start--) {
      if (tail[start] != 255) continue;
      final frame = _header(tail, start);
      if (frame == null || frame.variable != variable) continue;
      final sampleStart = variable ? frame.number : frame.number * maxBlock;
      final bytes = end - start;
      if (sampleStart + frame.samples != samples ||
          bytes < frame.headerBytes + channels + 2 ||
          bytes < minFrame ||
          (maxFrame != 0 && bytes > maxFrame)) {
        continue;
      }
      // A malicious tail can't turn the linear search into a quadratic CRC
      // walk by embedding plausible headers at many offsets.
      if (++crcAttempts > 8) break;
      if (_crc(tail, start, end, width: 16, poly: 0x8005) == 0) return true;
    }
    return false;
  }

  _FlacFrame? _header(Uint8List bytes, int start) {
    if (bytes.length - start < 6 ||
        bytes[start] != 255 ||
        bytes[start + 1] & 0xfe != 0xf8 ||
        bytes[start + 3] & 1 != 0) {
      return null;
    }
    final variable = bytes[start + 1] & 1 != 0;
    final blockCode = bytes[start + 2] >> 4;
    final rateCode = bytes[start + 2] & 15;
    final assignment = bytes[start + 3] >> 4;
    if (blockCode == 0 ||
        rateCode == 15 ||
        assignment > 10 ||
        (assignment < 8 ? assignment + 1 : 2) != channels ||
        (const [null, 8, 12, 0, 16, 20, 24, 32][(bytes[start + 3] >> 1) & 7] ??
                depth) !=
            depth) {
      return null;
    }

    var at = start + 4;
    var number = bytes[at++];
    // The FLAC coded number uses extended UTF-8 widths, not Unicode rules.
    if (number >= 128) {
      var digits = 0;
      for (var mask = 0x80; number & mask != 0; mask >>= 1) {
        digits++;
      }
      if (digits < 2 ||
          digits > (variable ? 7 : 6) ||
          at + digits - 1 >= bytes.length) {
        return null;
      }
      number &= 127 >> digits;
      for (var i = 1; i < digits; i++) {
        final digit = bytes[at++];
        if (digit & 0xc0 != 0x80) return null;
        number = (number << 6) | (digit & 63);
      }
      if (number < (1 << const [0, 0, 7, 11, 16, 21, 26, 31][digits])) {
        return null;
      }
    }
    final blockBytes = blockCode == 6
        ? 1
        : blockCode == 7
        ? 2
        : 0;
    final rateBytes = rateCode < 12
        ? 0
        : rateCode == 12
        ? 1
        : 2;
    if (at + blockBytes + rateBytes >= bytes.length) return null;
    final block = switch (blockCode) {
      1 => 192,
      >= 2 && <= 5 => 576 << (blockCode - 2),
      6 => bytes[at] + 1,
      7 => ((bytes[at] << 8) | bytes[at + 1]) + 1,
      _ => 256 << (blockCode - 8),
    };
    at += blockBytes;
    final hz = switch (rateCode) {
      0 => rate,
      12 => bytes[at] * 1000,
      13 => (bytes[at] << 8) | bytes[at + 1],
      14 => ((bytes[at] << 8) | bytes[at + 1]) * 10,
      _ => const [
        0,
        88200,
        176400,
        192000,
        8000,
        16000,
        22050,
        24000,
        32000,
        44100,
        48000,
        96000,
      ][rateCode],
    };
    at += rateBytes;
    if (block > maxBlock ||
        rate != hz ||
        _crc(bytes, start, at + 1, width: 8, poly: 7) != 0) {
      return null;
    }
    return _FlacFrame(number, block, variable, at + 1 - start);
  }
}

final class _FlacFrame {
  const _FlacFrame(this.number, this.samples, this.variable, this.headerBytes);
  final int number, samples, headerBytes;
  final bool variable;
}

int _crc(
  Uint8List bytes,
  int start,
  int end, {
  required int width,
  required int poly,
}) {
  var value = 0;
  final highBit = 1 << (width - 1);
  final mask = (highBit << 1) - 1;
  for (var i = start; i < end; i++) {
    value ^= bytes[i] << (width - 8);
    for (var bit = 0; bit < 8; bit++) {
      value = ((value << 1) ^ (value & highBit == 0 ? 0 : poly)) & mask;
    }
  }
  return value;
}
