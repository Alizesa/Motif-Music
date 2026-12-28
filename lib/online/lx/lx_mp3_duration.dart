part of 'lx_audio_media.dart';

const _unknownMp3 = LxAudioCheckFailure(LxAudioCheckIssue.unknownVbrDuration);
const _mp3SampleBytes = 8192;

bool _sig(Uint8List b, int pos, String name) {
  if (pos < 0 || pos + name.length > b.length) return false;
  for (var i = 0; i < name.length; i++) {
    if (b[pos + i] != name.codeUnitAt(i)) return false;
  }
  return true;
}

/// End is relative to this MP3 payload (leading ID3 was already verified).
/// Read only the tag delimiters, never an embedded picture. APEv2's size
/// includes the footer but excludes its optional 32-byte header.
Future<int> _mpegEnd(int size, Future<Uint8List> Function(int, int) at) async {
  var end = size;
  for (var n = 0; n < 4; n++) {
    if (end < 128) return end;
    final suffix = await at(end - 128, 128);
    if (_sig(suffix, 0, 'TAG')) {
      end -= 128;
      continue;
    }
    const off = 96;
    if (!_sig(suffix, off, 'APETAGEX')) return end;
    final f = ByteData.sublistView(suffix, off);
    int le(int i) => f.getUint32(i, Endian.little);
    final bytes = le(12),
        items = le(16),
        flags = le(20),
        hasHead = flags == 0x80000000;
    if (le(8) != 2000 ||
        (!hasHead && flags != 0) ||
        bytes < 32 ||
        bytes > lxMaximumAudioMetadata ||
        items > (bytes - 32) ~/ 10 ||
        (items == 0 && bytes != 32) ||
        le(24) != 0 ||
        le(28) != 0) {
      throw _unknownMp3;
    }
    final start = end - bytes - (hasHead ? 32 : 0);
    if (start < 0) throw _unknownMp3;
    if (hasHead) {
      final h = await at(start, 32);
      for (var i = 0; i < 32; i++) {
        if (h[i] != (i == 23 ? suffix[off + i] | 0x20 : suffix[off + i])) {
          throw _unknownMp3;
        }
      }
    }
    end = start;
  }
  throw _unknownMp3;
}

Future<int> _bufferedMpegEnd(Uint8List bytes) => _mpegEnd(
  bytes.length,
  (p, n) async => Uint8List.sublistView(bytes, p, p + n),
);

/// Verify the entire original response frame by frame. Callers budget the
/// read before entry. Only recognized trailing tags can follow the last frame.
Future<Uint8List> _countMp3(
  LxAudioCheck check,
  _Probe probe,
  Uint8List prefix,
  int size,
  _Mp3Frame first,
  int carrier, {
  int? declaredFrames,
  int? requiredEnd,
}) async {
  final all = await probe.readForFrameCount(prefix, size);
  final end = await _bufferedMpegEnd(all);
  if (requiredEnd != null && end != requiredEnd) {
    probe.inspection?.timingIssue = Mp3TimingIssue.byteCount;
    throw _formatError;
  }
  var count = 0, pos = carrier;
  while (pos + 4 <= end) {
    final f = _Mp3Frame.parse(Uint8List.sublistView(all, pos, pos + 4));
    if (f.rate != first.rate ||
        f.version != first.version ||
        pos + f.size > end) {
      throw _formatError;
    }
    pos += f.size;
    count++;
  }
  if (count < 3 || pos != end) throw _formatError;
  // Some encoders count the Info/Xing/VBRI carrier as a frame. Never play a
  // shorter stream merely because the remaining frames have valid headers.
  if (declaredFrames != null &&
      count != declaredFrames &&
      count + 1 != declaredFrames) {
    probe.inspection?.timingIssue = Mp3TimingIssue.countSizeMismatch;
    throw _formatError;
  }
  final ms = count * (first.version == 3 ? 1152 : 576) * 1000 / first.rate;
  probe.inspection?.timingMethod = Mp3TimingMethod.countedFrames;
  check.verify('mp3', ms, bitRate: (end - carrier) * 8000 / ms);
  return all;
}

Future<Uint8List> _withoutCount(
  LxAudioCheck check,
  _Probe probe,
  FixtureRangeTransport transport,
  String? validator,
  Uint8List prefix,
  int offset,
  int size,
  _Mp3Frame first,
  _Mp3Frame reference,
  int carrier,
  bool constant,
) async {
  final work = probe.cancellation, budget = probe.budget;
  final remaining = size - prefix.length;
  // Use exact frame durations when the entire file fits an explicitly bounded
  // lookahead. Replay this original prefix to the decoder, not another GET.
  final scanLimit = validator == null
      ? lxMaximumAudioMetadata - offset
      : 512 * 1024;
  if (size <= scanLimit &&
      (budget == null ||
          (remaining <= budget.mediaBytesLeft &&
              probe.offset + remaining <= _preloadFirstResponseLimit))) {
    return _countMp3(check, probe, prefix, size, first, carrier);
  }
  if (validator == null || !constant) {
    if (budget != null) throw const LxPreloadLimit();
    throw _unknownMp3;
  }
  final total = offset + size;
  Future<Uint8List> read(int p, int n) async {
    if (p < 0 ||
        n <= 0 ||
        p + n > size ||
        n > _mp3SampleBytes ||
        (budget != null && !budget.reserveMedia(n))) {
      if (budget != null) throw const LxPreloadLimit();
      throw _unknownMp3;
    }
    final scope = PcmCancellation();
    final detach = work.listen(scope.cancel);
    final timer = Timer(const Duration(seconds: 3), scope.cancel);
    FixtureRangeResponse? r;
    try {
      r = await scope.until<FixtureRangeResponse>(
        transport.open(offset + p, validator, scope),
        discard: (late) => late.body.close(),
      );
      _requireMediaStatus(r.status, checked: true);
      if (r.status != 206) throw _unknownMp3;
      final e = _envelope(r, offset + p);
      if (e.size != total || e.tag != validator) throw _unknownMp3;
      return await _Probe(r.body, scope).read(n);
    } on PcmCancelled {
      work.check();
      throw _unknownMp3;
    } finally {
      timer.cancel();
      detach();
      r?.body.close();
      scope.cancel();
    }
  }

  final end = await _mpegEnd(size, read);
  if (end < 2 * _mp3SampleBytes || end <= carrier) throw _unknownMp3;
  // Inspect actual frame chains well beyond the prefix, including one ending
  // precisely at the verified audio boundary. Never use a single sync byte.
  final last = end - _mp3SampleBytes;
  if (!_hasCbrChain(
        await read(last ~/ 2, _mp3SampleBytes),
        reference,
        terminal: false,
      ) ||
      !_hasCbrChain(
        await read(last, _mp3SampleBytes),
        reference,
        terminal: true,
      )) {
    throw _unknownMp3;
  }
  probe.inspection?.timingMethod = Mp3TimingMethod.sampledCbr;
  final ms = (end - carrier) * 8 / reference.kbps;
  // An estimate may admit a corroborated CBR stream, but cannot conclusively
  // identify a wrong recording. Don't cache or report it as proof of a preview.
  if (!check.durationMatches(ms)) {
    probe.inspection?.observeMeasurement('mp3', ms);
    throw _unknownMp3;
  }
  check.verify('mp3', ms, bitRate: reference.kbps * 1000.0);
  return prefix;
}

bool _hasCbrChain(
  Uint8List data,
  _Mp3Frame reference, {
  required bool terminal,
}) {
  for (var start = 0; start < 2048 && start + 4 <= data.length; start++) {
    if (data[start] != 255) continue;
    var pos = start, matched = 0;
    while (pos + 4 <= data.length) {
      _Mp3Frame frame;
      try {
        frame = _Mp3Frame.parse(Uint8List.sublistView(data, pos, pos + 4));
      } on FixtureMediaException {
        break;
      }
      if (frame.version != reference.version ||
          frame.rate != reference.rate ||
          frame.kbps != reference.kbps) {
        break;
      }
      if (pos + frame.size > data.length) break;
      pos += frame.size;
      matched++;
      if (matched >= 3 && (!terminal || pos == data.length)) return true;
    }
  }
  return false;
}
