part of 'lx_audio_media.dart';

const _adtsRates = [
  96000,
  88200,
  64000,
  48000,
  44100,
  32000,
  24000,
  22050,
  16000,
  12000,
  11025,
  8000,
  7350,
];
const _unknownAdts = LxAudioCheckFailure(LxAudioCheckIssue.unknownVbrDuration);
const _adtsHeaderBytes = 7;

bool _isAdts(Uint8List magic) =>
    magic.length >= 4 && magic[0] == 255 && magic[1] & 0xf6 == 0xf0;

bool _isMpeg(Uint8List magic) =>
    magic.length >= 4 && magic[0] == 255 && magic[1] & 0xe0 == 0xe0;

final class _AdtsFrame {
  const _AdtsFrame(
    this.profile,
    this.rate,
    this.channels,
    this.frameLength,
    this.payloadBytes,
    this.samples,
  );

  factory _AdtsFrame.parse(Uint8List bytes, [int offset = 0]) {
    if (bytes.length - offset < _adtsHeaderBytes) throw _formatError;
    final b0 = bytes[offset];
    final b1 = bytes[offset + 1];
    final b2 = bytes[offset + 2];
    final b3 = bytes[offset + 3];
    final b4 = bytes[offset + 4];
    final b5 = bytes[offset + 5];
    final b6 = bytes[offset + 6];
    if (b0 != 255 || b1 & 0xf6 != 0xf0) throw _formatError;
    final sampleIndex = (b2 >> 2) & 15;
    if (sampleIndex >= _adtsRates.length) throw _formatError;
    final frameLength = ((b3 & 3) << 11) | (b4 << 3) | (b5 >> 5);
    final blocks = (b6 & 3) + 1;
    var overhead = _adtsHeaderBytes;
    if (b1 & 1 == 0) {
      // A protected single block has one CRC. Multiple blocks have position
      // words, a header CRC and one CRC per block, all 16 bits each.
      overhead += blocks == 1 ? 2 : blocks * 4;
    }
    final payloadBytes = frameLength - overhead;
    if (payloadBytes < blocks || frameLength > 8191) {
      throw _formatError;
    }
    return _AdtsFrame(
      (b2 >> 6) & 3,
      _adtsRates[sampleIndex],
      ((b2 & 1) << 2) | (b3 >> 6),
      frameLength,
      payloadBytes,
      1024 * blocks,
    );
  }

  final int profile, rate, channels, frameLength, payloadBytes, samples;
}

// Count only complete frames, both in memory and across download chunks.
final class _AdtsCount {
  _AdtsFrame? _first;
  int frames = 0, _samples = 0, _payloadBytes = 0;

  void add(_AdtsFrame frame) {
    final first = _first ??= frame;
    if (frame.profile != first.profile ||
        frame.rate != first.rate ||
        frame.channels != first.channels ||
        (frames < 3 && frame.samples != first.samples)) {
      throw _formatError;
    }
    frames++;
    _samples += frame.samples;
    _payloadBytes += frame.payloadBytes;
  }

  int consume(Uint8List bytes, int position) {
    while (bytes.length - position >= _adtsHeaderBytes) {
      final frame = _AdtsFrame.parse(bytes, position);
      if (frame.frameLength > bytes.length - position) break;
      add(frame);
      position += frame.frameLength;
    }
    return position;
  }

  double verify(LxAudioCheck check) {
    final first = _first;
    if (first == null || _samples <= 0 || _payloadBytes <= 0) {
      throw _formatError;
    }
    final ms = _samples * 1000 / first.rate;
    check.verify(
      'aac',
      ms,
      bitRate: _sampleBitRate(_payloadBytes, first.rate, _samples),
    );
    return ms;
  }
}

typedef _AdtsProbeResult = ({
  Uint8List prefix,
  Duration? duration,
  Sink<Uint8List> Function()? completion,
});

Future<_AdtsProbeResult> _probeAdts(
  _Probe probe,
  Uint8List magic,
  int audioBytes,
  int dataOffset,
  LxAudioCheck? check, {
  required bool sequential,
}) async {
  if (audioBytes < _adtsHeaderBytes) throw _formatError;
  final prefix = BytesBuilder();
  final count = _AdtsCount();
  while (count.frames < 3 && prefix.length < audioBytes) {
    final remaining = audioBytes - prefix.length;
    if (remaining < _adtsHeaderBytes) throw _formatError;
    final header = count.frames == 0
        ? Uint8List.fromList([
            ...magic,
            ...await probe.read(_adtsHeaderBytes - magic.length),
          ])
        : await probe.read(_adtsHeaderBytes);
    final frame = _AdtsFrame.parse(header);
    if (frame.frameLength > remaining) throw _formatError;
    count.add(frame);
    prefix.add(header);
    prefix.add(await probe.read(frame.frameLength - _adtsHeaderBytes));
  }
  // Reject incompatible tiers before a sequential download commits its sink.
  if (check?.downloadQuality == OnlineQuality.lossless ||
      check?.downloadQuality == OnlineQuality.hiRes) {
    throw const LxAudioCheckFailure(LxAudioCheckIssue.wrongQuality);
  }
  if (check == null) {
    return (prefix: prefix.takeBytes(), duration: null, completion: null);
  }
  _AdtsProbeResult verified(Uint8List bytes) {
    final ms = count.verify(check);
    return (
      prefix: bytes,
      duration: Duration(microseconds: (ms * 1000).round()),
      completion: null,
    );
  }

  if (prefix.length == audioBytes) return verified(prefix.takeBytes());
  if (sequential && dataOffset + audioBytes > 512 * 1024) {
    return (
      prefix: prefix.takeBytes(),
      duration: null,
      completion: () => _AdtsCompletion(check, dataOffset),
    );
  }
  final head = prefix.takeBytes();
  final remaining = audioBytes - head.length;
  final budget = probe.budget;
  final canScan =
      audioBytes <= lxMaximumAudioMetadata - dataOffset &&
      (budget == null ||
          (remaining <= budget.mediaBytesLeft &&
              probe.offset + remaining <= _preloadFirstResponseLimit));

  // Matching prefix, middle and tail frames cannot prove the sample count
  // between them. Only publish timing for a fully counted response.
  if (!canScan) {
    if (budget != null) throw const LxPreloadLimit();
    throw _unknownAdts;
  }
  final all = await probe.readForFrameCount(head, audioBytes);
  if (count.consume(all, head.length) != all.length) throw _formatError;
  return verified(all);
}

final class _AdtsCompletion implements Sink<Uint8List> {
  _AdtsCompletion(this._check, this._skip);
  int _skip;
  final LxAudioCheck _check;
  Uint8List _buffer = Uint8List(0);
  final _count = _AdtsCount();
  bool _closed = false;

  @override
  void add(Uint8List bytes) {
    if (_closed || bytes.isEmpty) return;
    // The download tap preserves all leading ID3 bytes, including artwork.
    if (_skip > 0) {
      final skipped = math.min(_skip, bytes.length);
      _skip -= skipped;
      if (skipped == bytes.length) return;
      bytes = Uint8List.sublistView(bytes, skipped);
    }
    if (_buffer.isNotEmpty) {
      bytes = Uint8List(_buffer.length + bytes.length)
        ..setAll(0, _buffer)
        ..setAll(_buffer.length, bytes);
    }
    final end = _count.consume(bytes, 0);
    _buffer = bytes.sublist(end);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    if (_skip != 0 || _count.frames < 2 || _buffer.isNotEmpty) {
      throw _formatError;
    }
    _count.verify(_check);
  }
}
