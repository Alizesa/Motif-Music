part of 'lx_audio_media.dart';

const _unknownMp3 = LxAudioCheckFailure(LxAudioCheckIssue.unknownVbrDuration);
const _mp3SampleBytes = 8192;
const _mp3SuffixBytes = _mp3SampleBytes + 128;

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

/// Verify the entire original response frame by frame. Callers budget the
/// read before entry. Only recognized trailing tags can follow the last frame.
Future<Uint8List> _countMp3(
  LxAudioCheck check,
  _Probe probe,
  Uint8List prefix,
  int size,
  _Mp3Frame first,
  int carrier,
) async {
  final inspection = probe.inspection;
  inspection?.timingStep = Mp3TimingStep.readForCount;
  final all = await probe.readForFrameCount(prefix, size);
  inspection?.timingStep = Mp3TimingStep.trailingTags;
  final end = await _mpegEnd(
    size,
    (p, n) async => Uint8List.sublistView(all, p, p + n),
  );
  inspection?.timingStep = Mp3TimingStep.countFrames;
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
  final ms = count * (first.version == 3 ? 1152 : 576) * 1000 / first.rate;
  final bps = (end - carrier) * 8000 / ms;
  inspection?.observeMp3Timing(Mp3TimingMethod.countedFrames, bps);
  check.verify('mp3', ms, bitRate: bps);
  return all;
}

/// Read a bounded window from the same strongly validated representation.
Future<Uint8List> _readMp3Range(
  _Probe probe,
  FixtureRangeTransport transport,
  String validator,
  int offset,
  int size,
  int p,
  int n,
) async {
  final work = probe.cancellation, budget = probe.budget;
  if (p < 0 ||
      n <= 0 ||
      p + n > size ||
      n > _mp3SuffixBytes ||
      (budget != null && !budget.reserveMedia(n))) {
    if (budget != null) throw const LxPreloadLimit();
    throw _unknownMp3;
  }
  final scope = PcmCancellation();
  final detach = work.listen(scope.cancel);
  final timer = Timer(_tailTimeout, scope.cancel);
  FixtureRangeResponse? r;
  try {
    r = await scope.until<FixtureRangeResponse>(
      transport.open(offset + p, validator, scope),
      discard: (late) => late.body.close(),
    );
    _requireMediaStatus(r.status, checked: true);
    if (r.status != 206) throw _unknownMp3;
    final e = _envelope(r, offset + p);
    if (e.size != offset + size || e.tag != validator) throw _unknownMp3;
    return await _Probe(r.body, scope, inspection: probe.inspection).read(n);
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
  bool constant, {
  required bool countVbr,
}) async {
  final budget = probe.budget;
  final remaining = size - prefix.length;
  // An ETag authenticates a representation but cannot establish VBR timing
  // from samples. Use the same bounded count as for files without a validator.
  final scanLimit = validator == null || countVbr
      ? lxMaximumAudioMetadata - offset
      : 512 * 1024;
  if (size <= scanLimit &&
      (budget == null ||
          (remaining <= budget.mediaBytesLeft &&
              probe.offset + remaining <= _preloadFirstResponseLimit))) {
    return _countMp3(check, probe, prefix, size, first, carrier);
  }
  final inspection = probe.inspection;
  inspection?.timingStep = Mp3TimingStep.cbrRequirements;
  if (validator == null || !constant) {
    if (budget != null) throw const LxPreloadLimit();
    throw _unknownMp3;
  }
  Future<Uint8List> read(int p, int n) =>
      _readMp3Range(probe, transport, validator, offset, size, p, n);

  inspection?.timingStep = Mp3TimingStep.trailingTags;
  // One checked range can supply both the tag delimiter and the terminal
  // frame chain, with or without ID3v1. If a large APE tag moves the end
  // outside this window, read that chain separately. With little budget
  // left, keep delimiter-only reads so a tagged file can still qualify.
  final suffixStart = size - _mp3SuffixBytes;
  final suffix =
      suffixStart >= 0 &&
          (budget == null || budget.mediaBytesLeft >= 3 * _mp3SuffixBytes + 512)
      ? await read(suffixStart, _mp3SuffixBytes)
      : null;
  Future<Uint8List> fromEnd(int p, int count) async {
    if (suffix != null && p >= suffixStart && p + count <= size) {
      return Uint8List.sublistView(
        suffix,
        p - suffixStart,
        p - suffixStart + count,
      );
    }
    return read(p, count);
  }

  final end = await _mpegEnd(size, fromEnd);
  if (end < 2 * _mp3SampleBytes || end <= carrier) throw _unknownMp3;
  // Inspect actual frame chains well beyond the prefix, including one ending
  // precisely at the verified audio boundary. Never use a single sync byte.
  final last = end - _mp3SampleBytes;
  inspection?.timingStep = Mp3TimingStep.middleFrames;
  if (!_hasCbrChain(
    await read(last ~/ 2, _mp3SampleBytes),
    reference,
    terminal: false,
  )) {
    throw _unknownMp3;
  }
  inspection?.timingStep = Mp3TimingStep.endFrames;
  if (!_hasCbrChain(
    await fromEnd(last, _mp3SampleBytes),
    reference,
    terminal: true,
  )) {
    throw _unknownMp3;
  }
  final bps = reference.kbps * 1000.0;
  inspection?.observeMp3Timing(Mp3TimingMethod.sampledCbr, bps);
  final ms = (end - carrier) * 8 / reference.kbps;
  // An estimate may admit a corroborated CBR stream, but cannot conclusively
  // identify a wrong recording. Don't cache or report it as proof of a preview.
  if (!check.durationMatches(ms)) {
    inspection?.observeMeasurement('mp3', ms);
    throw _unknownMp3;
  }
  check.verify('mp3', ms, bitRate: bps);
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
