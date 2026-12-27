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
    this.headerLength,
    this.samples,
  );

  factory _AdtsFrame.parse(Uint8List bytes, [int offset = 0]) {
    if (bytes.length - offset < 7) throw _formatError;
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
    final headerLength = b1 & 1 == 1 ? 7 : 9;
    if (frameLength <= headerLength || frameLength > 8191) {
      throw _formatError;
    }
    return _AdtsFrame(
      (b2 >> 6) & 3,
      _adtsRates[sampleIndex],
      ((b2 & 1) << 2) | (b3 >> 6),
      frameLength,
      headerLength,
      1024 * ((b6 & 3) + 1),
    );
  }

  final int profile, rate, channels, frameLength, headerLength, samples;
}

bool _adtsSame(_AdtsFrame left, _AdtsFrame right) =>
    left.profile == right.profile &&
    left.rate == right.rate &&
    left.channels == right.channels &&
    left.samples == right.samples;

Future<({Uint8List bytes, _AdtsFrame frame})> _readAdtsHeader(
  _Probe probe, {
  Uint8List? prefix,
}) async {
  final head = Uint8List(7);
  final known = prefix?.length ?? 0;
  if (known > 0) head.setRange(0, known, prefix!);
  head.setRange(known, 7, await probe.read(7 - known));
  var frame = _AdtsFrame.parse(head);
  if (frame.headerLength == 7) return (bytes: head, frame: frame);
  final crc = await probe.read(2);
  final full = Uint8List(9)
    ..setRange(0, 7, head)
    ..setRange(7, 9, crc);
  frame = _AdtsFrame.parse(full);
  return (bytes: full, frame: frame);
}

Future<void> _finishAdtsFrame(
  _Probe probe,
  BytesBuilder prefix,
  _AdtsFrame frame,
) async {
  final payload = frame.frameLength - frame.headerLength;
  if (payload > 0) prefix.add(await probe.read(payload));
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
  FixtureRangeTransport transport,
  String? validator,
  LxAudioCheck? check, {
  required bool sequential,
}) async {
  if (audioBytes < 7) throw _formatError;
  final firstHead = await _readAdtsHeader(probe, prefix: magic);
  final first = firstHead.frame;
  if (first.frameLength > audioBytes) throw _formatError;
  final prefix = BytesBuilder(copy: true)..add(firstHead.bytes);
  await _finishAdtsFrame(probe, prefix, first);
  final frames = [first];
  var consumed = first.frameLength;
  while (frames.length < 3 && consumed < audioBytes) {
    final head = await _readAdtsHeader(probe);
    final frame = head.frame;
    if (!_adtsSame(first, frame) || frame.frameLength > audioBytes - consumed) {
      throw _formatError;
    }
    prefix.add(head.bytes);
    await _finishAdtsFrame(probe, prefix, frame);
    consumed += frame.frameLength;
    frames.add(frame);
  }
  if (consumed > audioBytes) throw _formatError;
  // Reject incompatible tiers before a sequential download commits its sink.
  if (check?.downloadQuality == OnlineQuality.lossless ||
      check?.downloadQuality == OnlineQuality.hiRes) {
    throw const LxAudioCheckFailure(LxAudioCheckIssue.wrongQuality);
  }
  if (check == null) {
    return (prefix: prefix.takeBytes(), duration: null, completion: null);
  }
  _AdtsProbeResult verified(Uint8List bytes, double ms) {
    check.verify('aac', ms, bitRate: audioBytes * 8000 / ms);
    return (
      prefix: bytes,
      duration: Duration(microseconds: (ms * 1000).round()),
      completion: null,
    );
  }

  if (consumed == audioBytes) {
    final samples = frames.fold<int>(0, (sum, frame) => sum + frame.samples);
    return verified(prefix.takeBytes(), samples * 1000 / first.rate);
  }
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

  // A nominally constant AAC bitrate still permits different frame lengths.
  // Count the original response when range samples cannot prove the duration.
  Future<_AdtsProbeResult> scanAll() async {
    if (!canScan) {
      if (budget != null) throw const LxPreloadLimit();
      throw _unknownAdts;
    }
    final all = Uint8List(audioBytes)..setAll(0, head);
    await probe.readInto(all, head.length, remaining);
    final scan = _scanAdts(all, first);
    final ms = scan.samples * 1000 / first.rate;
    return verified(all, ms);
  }

  final reference = frames[1];
  final afterFirst = audioBytes - first.frameLength;
  if (validator == null ||
      (audioBytes <= 512 * 1024 && canScan) ||
      frames[2].frameLength != reference.frameLength ||
      afterFirst % reference.frameLength != 0) {
    return scanAll();
  }
  final afterCount = afterFirst ~/ reference.frameLength;
  if (afterCount < 2) throw _unknownAdts;
  final samples = first.samples + afterCount * reference.samples;
  final ms = samples * 1000 / reference.rate;
  if (!check.durationMatches(ms)) {
    if (canScan) return scanAll();
    probe.inspection?.observeMeasurement('aac', ms);
    throw _unknownAdts;
  }
  if (!await _adtsSample(
        probe,
        transport,
        validator,
        dataOffset,
        audioBytes,
        reference,
        terminal: false,
      ) ||
      !await _adtsSample(
        probe,
        transport,
        validator,
        dataOffset,
        audioBytes,
        reference,
        terminal: true,
      )) {
    return scanAll();
  }
  probe.inspection?.declaredFrames = afterCount + 1;
  return verified(head, ms);
}

({int frames, int samples}) _scanAdts(Uint8List bytes, _AdtsFrame first) {
  var position = 0, frames = 0, samples = 0;
  while (position < bytes.length) {
    final frame = _AdtsFrame.parse(bytes, position);
    if (frame.profile != first.profile ||
        frame.rate != first.rate ||
        frame.channels != first.channels ||
        position + frame.frameLength > bytes.length) {
      throw _formatError;
    }
    position += frame.frameLength;
    frames++;
    samples += frame.samples;
  }
  if (frames < 2 || position != bytes.length) throw _formatError;
  return (frames: frames, samples: samples);
}

Future<bool> _adtsSample(
  _Probe probe,
  FixtureRangeTransport transport,
  String validator,
  int dataOffset,
  int audioBytes,
  _AdtsFrame reference, {
  required bool terminal,
}) async {
  final window = math.min(8192, audioBytes);
  final start = terminal ? audioBytes - window : (audioBytes - window) ~/ 2;
  if (start < 0 || window < 7) return false;
  final bytes = await _readAdtsRange(
    probe,
    transport,
    validator,
    dataOffset,
    audioBytes,
    start,
    window,
  );
  return _adtsChain(bytes, reference, terminal: terminal);
}

Future<Uint8List> _readAdtsRange(
  _Probe probe,
  FixtureRangeTransport transport,
  String validator,
  int dataOffset,
  int audioBytes,
  int position,
  int count,
) async {
  final work = probe.cancellation, budget = probe.budget;
  if (position < 0 ||
      count <= 0 ||
      count > 8192 ||
      position + count > audioBytes ||
      (budget != null && count > budget.mediaBytesLeft)) {
    if (budget != null) throw const LxPreloadLimit();
    throw _unknownAdts;
  }
  final scope = PcmCancellation();
  final detach = work.listen(scope.cancel);
  final timer = Timer(const Duration(seconds: 3), scope.cancel);
  FixtureRangeResponse? response;
  try {
    response = await scope.until<FixtureRangeResponse>(
      transport.open(dataOffset + position, validator, scope),
      discard: (late) => late.body.close(),
    );
    _requireMediaStatus(response.status, checked: true);
    if (response.status != 206) throw _unknownAdts;
    final envelope = _envelope(response, dataOffset + position);
    if (envelope.size != dataOffset + audioBytes || envelope.tag != validator) {
      throw _unknownAdts;
    }
    return await _Probe(response.body, scope, budget: budget).read(count);
  } on PcmCancelled {
    work.check();
    throw _unknownAdts;
  } finally {
    timer.cancel();
    detach();
    response?.body.close();
    scope.cancel();
  }
}

bool _adtsChain(
  Uint8List data,
  _AdtsFrame reference, {
  required bool terminal,
}) {
  for (var start = 0; start < 2048 && start + 7 <= data.length; start++) {
    if (data[start] != 255) continue;
    var position = start, matched = 0;
    while (position + 7 <= data.length) {
      _AdtsFrame frame;
      try {
        frame = _AdtsFrame.parse(data, position);
      } on FixtureMediaException {
        break;
      }
      if (!_adtsSame(reference, frame) ||
          frame.frameLength != reference.frameLength ||
          position + frame.frameLength > data.length) {
        break;
      }
      position += frame.frameLength;
      matched++;
      if (matched >= 3 && (!terminal || position == data.length)) return true;
    }
  }
  return false;
}

final class _AdtsCompletion implements Sink<Uint8List> {
  _AdtsCompletion(this._check, this._skip);
  int _skip;
  final LxAudioCheck _check;
  Uint8List _buffer = Uint8List(0);
  int _start = 0, _frames = 0, _totalBytes = 0, _totalSamples = 0;
  _AdtsFrame? _reference;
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
    _totalBytes += bytes.length;
    final remaining = _buffer.length - _start;
    final next = Uint8List(remaining + bytes.length);
    if (remaining > 0) next.setRange(0, remaining, _buffer, _start);
    next.setRange(remaining, next.length, bytes);
    _buffer = next;
    _start = 0;
    while (_buffer.length - _start >= 7) {
      final frame = _AdtsFrame.parse(_buffer, _start);
      if (_buffer.length - _start < frame.frameLength) break;
      if (!_accept(frame)) throw _formatError;
      _start += frame.frameLength;
      _frames++;
      _totalSamples += frame.samples;
    }
    if (_start > 0) {
      final rest = Uint8List(_buffer.length - _start)
        ..setRange(0, _buffer.length - _start, _buffer, _start);
      _buffer = rest;
      _start = 0;
    }
  }

  bool _accept(_AdtsFrame frame) {
    final reference = _reference;
    if (reference == null) {
      _reference = frame;
      return true;
    }
    return frame.profile == reference.profile &&
        frame.rate == reference.rate &&
        frame.channels == reference.channels;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    final reference = _reference;
    if (_frames < 2 ||
        _buffer.isNotEmpty ||
        reference == null ||
        _totalBytes <= 0 ||
        _totalSamples <= 0) {
      throw _formatError;
    }
    final ms = _totalSamples * 1000 / reference.rate;
    _check.verify('aac', ms, bitRate: _totalBytes * 8000 / ms);
  }
}
