import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../audio/controlled_encoded.dart';
import '../../audio/controlled_pcm.dart';
import 'fixture/lx_fixture_wave.dart';
import '../domain/online_error.dart';
import '../domain/playback_source.dart' show OnlineQuality;
import 'lx_audio_check.dart';
import 'lx_flac_integrity.dart';
import 'lx_media_inspection.dart';
import 'lx_media_type.dart';
import 'lx_preload_budget.dart';
import 'lx_request_error.dart'
    show
        LxExpiredMediaAddress,
        LxMediaServerFailure,
        LxRequestException,
        LxRequestFailure;

part 'lx_mp3_duration.dart';
part 'lx_mp4_duration.dart';
part 'lx_adts_duration.dart';
part 'lx_segmented_media.dart';

const _maximumMediaBytes = 512 * 1024 * 1024;
const _flacEndBudget = 32 * 1024;
const _tailTimeout = Duration(seconds: 3);
const lxPreloadHeadBytes = 64 * 1024;
const _preloadFirstResponseLimit = 128 * 1024;
const lxMaximumAudioMetadata = 16 * 1024 * 1024;
const _formatError = FixtureMediaException(FixtureMediaFailure.format);
const _rangeError = FixtureMediaException(FixtureMediaFailure.range);

/// Detect actual bytes, never a URL suffix or the requested quality tier.
Future<ControlledAudioInput> openLxAudio(
  FixtureRangeTransport transport,
  PcmCancellation cancellation, {
  bool sequential = false,
  bool keepCountedMp3 = false,
  Duration? frameCountTimeout,
  LxPreloadBudget? preload,
  LxAudioCheck? check,
}) async {
  final inspection = check?.inspection;
  if (!sequential) transport = _SegmentedTransport(transport, inspection);
  final first = await cancellation.until(
    transport.open(0, null, cancellation),
    discard: (late) => late.body.close(),
  );
  try {
    inspection?.stage = LxMediaProbeStage.httpStatus;
    _requireMediaStatus(first.status, checked: check != null);
    final envelope = _envelope(first, 0, inspection: inspection);
    final probe = _Probe(
      first.body,
      cancellation,
      limit: preload == null ? null : _preloadFirstResponseLimit,
      budget: preload,
      frameCountTimeout: frameCountTimeout,
      inspection: inspection,
    );
    final magic = await _audioMagic(probe);
    inspection?.observeSignature(magic);
    inspection?.audioOffset = probe.offset - magic.length;
    Duration? verifiedDuration;
    Sink<Uint8List> Function()? completion;
    if (_text(magic) == 'RIFF') {
      inspection?.stage = LxMediaProbeStage.waveHeader;
      if (probe.offset != 4) throw _formatError;
      // The WAV reader checks a fixed header; its first four bytes have
      // already been read and charged by the probe above.
      if (preload?.reserveMedia(FixtureWave.headerBytes - magic.length) ==
          false) {
        throw const LxPreloadLimit();
      }
      final wave = await FixtureWave.openManaged(
        _FirstResponse(
          transport,
          FixtureRangeResponse(
            status: first.status,
            headers: first.headers,
            body: _PrefixRead(magic, first.body),
          ),
        ),
        cancellation,
        sequential: sequential || first.status == 200 || envelope.tag == null,
      );
      try {
        inspection?.probeBytes += FixtureWave.headerBytes - magic.length;
        check?.verify(
          'wav',
          wave.frames * 1000 / wave.sampleRate,
          depth: 16,
          rate: wave.sampleRate,
        );
        return wave;
      } catch (_) {
        wave.close();
        rethrow;
      }
    }
    final ControlledAudioFormat format;
    final Uint8List header;
    final Uint8List audio;
    final int dataOffset;
    var seekable = envelope.ranges && envelope.tag != null;
    if (_isAdts(magic)) {
      inspection?.stage = LxMediaProbeStage.aacFrames;
      format = ControlledAudioFormat.aac;
      dataOffset = probe.offset - magic.length;
      final adts = await _probeAdts(
        probe,
        magic,
        envelope.size - dataOffset,
        dataOffset,
        check,
        sequential: sequential,
      );
      header = Uint8List(0);
      audio = adts.prefix;
      verifiedDuration = adts.duration;
      completion = adts.completion;
    } else if (_text(magic) == 'fLaC') {
      inspection?.stage = LxMediaProbeStage.flacMetadata;
      format = ControlledAudioFormat.flac;
      var block = await probe.read(4);
      if ((block[0] & 0x7f) != 0 || _size24(block, 1) != 34) throw _formatError;
      final info = await probe.read(34);
      final flac = LxFlacIntegrity(info);
      if (!flac.validStreamInfo) throw _formatError;
      void checkDuration(int samples) => check?.verify(
        'flac',
        samples * 1000 / flac.rate,
        depth: flac.depth,
        rate: flac.rate,
      );
      // STREAMINFO can already rule out a playback candidate. Large picture
      // blocks must not spend the preload budget on a known wrong track.
      final early =
          !sequential && check?.downloadQuality == null && flac.samples > 0;
      if (early) checkDuration(flac.samples);
      var blocks = 1;
      while (block[0] & 0x80 == 0) {
        if (++blocks > 128) throw _formatError;
        block = await probe.read(4);
        if ((block[0] & 0x7f) == 0 || (block[0] & 0x7f) == 127) {
          throw _formatError;
        }
        await probe.skip(_size24(block, 1));
        if (probe.offset > lxMaximumAudioMetadata) throw _formatError;
      }
      dataOffset = probe.offset;
      inspection?.stage = LxMediaProbeStage.flacFrames;
      final audioBytes = envelope.size - dataOffset;
      if (check == null) {
        audio = await probe.read(4);
        if (audio[0] != 255 || (audio[1] & 0xfe) != 0xf8) throw _formatError;
      } else {
        if (!early && flac.samples > 0) checkDuration(flac.samples);
        flac.verifySize(audioBytes);
        // Without a trustworthy range, check small playback responses in
        // place. A clip can retain the full recording's STREAMINFO. Downloads
        // still infer only missing totals here and check completion on write.
        final canReadWhole =
            (flac.samples == 0 ||
                !sequential && check.downloadQuality == null) &&
            audioBytes <= LxFlacIntegrity.sequentialInferenceLimit &&
            envelope.size <= lxMaximumAudioMetadata + _flacEndBudget;
        final whole =
            audioBytes <= _flacEndBudget ||
            (sequential || !seekable) && canReadWhole;

        var prefix = await probe.read(
          whole ? audioBytes : LxFlacIntegrity.maxHeaderBytes,
        );
        final start = flac.verifyStart(prefix, audioBytes);
        int samples = flac.samples;
        if (whole) {
          samples = flac.verifyEnd(prefix, start, audioBytes);
        } else if (!sequential && seekable) {
          final count = flac.probeBytes(audioBytes);
          if (preload != null &&
              (count > _flacEndBudget || !preload.reserveMedia(count))) {
            throw const LxPreloadLimit();
          }
          final tail = await _readValidatedTail(
            transport,
            envelope.size,
            count,
            envelope.tag!,
            cancellation,
            inspection,
          );
          if (tail == null) {
            seekable = false;
            if (canReadWhole) {
              final rest = await probe.read(audioBytes - prefix.length);
              prefix = Uint8List(audioBytes)
                ..setAll(0, prefix)
                ..setAll(prefix.length, rest);
              samples = flac.verifyEnd(prefix, start, audioBytes);
            }
          } else {
            try {
              samples = flac.verifyEnd(tail, start, audioBytes);
            } on LxAudioCheckFailure catch (e) {
              if (e.issue != LxAudioCheckIssue.unprovenFlacEnd) rethrow;
              if (preload != null) throw const LxPreloadLimit();
              if (samples == 0) rethrow;
              seekable = false; // Only play the original sequential response.
            }
          }
        }
        audio = prefix;
        if (flac.samples == 0) checkDuration(samples);
        // A separately probed tail is never proof that a completed download
        // or scratch file actually received those bytes.
        completion = () => flac.completion(start, audioBytes, samples);
      }
      // Drop optional tags, artwork and reference metadata. The decoder only
      // needs STREAMINFO and the audio frames, all read from this one resource.
      header = Uint8List.fromList([...magic, 0x80, 0, 0, 34, ...info]);
    } else if (_isMpeg(magic)) {
      format = ControlledAudioFormat.mp3;
      final frame = magic;
      dataOffset = probe.offset - 4;
      inspection?.stage = LxMediaProbeStage.mp3FirstFrame;
      final firstFrame = _Mp3Frame.parse(frame);
      inspection
        ?..stage = LxMediaProbeStage.mp3NextFrame
        ..strongEtag = envelope.tag != null
        ..sampleRate = firstFrame.rate
        ..prefixFrames = 1;
      final following = await probe.read(firstFrame.size);
      final next = _Mp3Frame.parse(following.sublist(following.length - 4));
      if (next.version != firstFrame.version || next.rate != firstFrame.rate) {
        inspection?.timingIssue = Mp3TimingIssue.frameSequence;
        throw _formatError;
      }
      final prefix = Uint8List.fromList([...frame, ...following]);
      inspection?.stage = LxMediaProbeStage.mp3Timing;
      audio = check == null
          ? prefix
          : await _checkMp3(
              check,
              probe,
              prefix,
              firstFrame,
              next,
              envelope.size - dataOffset,
              transport,
              sequential || !seekable ? null : envelope.tag,
              sequential: sequential,
            );
      header = Uint8List(0);
    } else {
      final extraMagic = await probe.read(4);
      if (_text(extraMagic) != 'ftyp' || probe.offset != 8) {
        throw _formatError;
      }
      inspection?.stage = LxMediaProbeStage.mp4Boxes;
      final fallback = envelope.tag == null
          ? null
          : _Mp4RangeSource(
              // Only auxiliary ranges may be joined during a whole-file GET.
              transport: sequential
                  ? _SegmentedTransport(transport, inspection)
                  : transport,
              baseOffset: 0,
              fullSize: envelope.size,
              size: envelope.size,
              validator: envelope.tag!,
              cancellation: cancellation,
              budget: preload,
              inspection: inspection,
            );
      final source = _Mp4SequentialSource(
        probe,
        Uint8List.fromList([...magic, ...extraMagic]),
        size: envelope.size,
        fallback: fallback,
      );
      final info = await _readMp4(source, inspection: inspection);
      // With mdat before moov the decoder must read backwards. A 200 head
      // can qualify only through a verified If-Range read of this same file.
      if (!sequential && info.requiresSeek && !seekable) {
        if (fallback?.hasVerifiedRange != true) throw _rangeError;
        seekable = true;
      }
      format = ControlledAudioFormat.m4a;
      dataOffset = 0;
      header = Uint8List(0);
      audio = source.bytes;
      check?.verify(
        info.codec,
        info.durationMs,
        bitRate: info.bitRate,
        depth: info.depth,
        rate: info.rate,
      );
      // Empty edits supply no samples. Repeating an edit must not turn a
      // short media track into a full-length playback candidate either.
      final audioMs = !sequential && check?.downloadQuality == null
          ? math.min(info.audioMs, info.mediaMs)
          : info.audioMs;
      if (check != null && !check.durationMatches(audioMs)) {
        inspection?.observeMeasurement(info.codec, audioMs);
        check.verifyDuration(audioMs);
      }
    }
    inspection?.stage = LxMediaProbeStage.payloadBounds;
    if (dataOffset + audio.length > envelope.size ||
        (check == null &&
            format != ControlledAudioFormat.m4a &&
            format != ControlledAudioFormat.aac &&
            dataOffset + audio.length == envelope.size)) {
      throw _formatError;
    }
    inspection?.stage = LxMediaProbeStage.preloadPrefix;
    final extra = preload != null
        ? await probe.read(
            (lxPreloadHeadBytes - audio.length)
                .clamp(0, envelope.size - probe.offset)
                .clamp(0, _preloadFirstResponseLimit - probe.offset)
                .clamp(0, preload.mediaBytesLeft),
          )
        : const <int>[];
    cancellation.check();
    // Playback can seek in a fully counted MP3 or ADTS response, even when
    // the CDN supplied no validator. Never reopen it under another format.
    final complete =
        !sequential &&
        ((format == ControlledAudioFormat.mp3 && keepCountedMp3) ||
            (format == ControlledAudioFormat.aac &&
                check?.playbackQuality != null &&
                check?.downloadQuality == null &&
                verifiedDuration != null)) &&
        audio.length == envelope.size - dataOffset;
    if (complete) first.body.close();
    return _EncodedAudio(
      transport,
      format,
      envelope.size,
      dataOffset,
      header,
      envelope.tag,
      complete || seekable,
      verifiedDuration,
      completion,
      complete
          ? null
          : _PrefixRead(
              header.isEmpty && extra.isEmpty
                  ? audio
                  : (Uint8List(header.length + audio.length + extra.length)
                      ..setAll(0, header)
                      ..setAll(header.length, audio)
                      ..setAll(header.length + audio.length, extra)),
              first.body,
            ),
      complete ? audio : null,
    );
  } catch (_) {
    first.body.close();
    rethrow;
  }
}

/// Leading ID3 tags describe metadata, not the audio codec. Keep both the
/// total metadata cap and the smaller speculative read budget in force.
Future<Uint8List> _audioMagic(_Probe probe) async {
  probe.inspection?.stage = LxMediaProbeStage.signature;
  var magic = await probe.read(4);
  for (var n = 0; _text(magic.sublist(0, 3)) == 'ID3'; n++) {
    probe.inspection?.stage = LxMediaProbeStage.id3Metadata;
    final version = magic[3];
    if (n >= 8 || version < 2 || version > 4) throw _formatError;
    final rest = await probe.read(6);
    if (rest[0] == 255 ||
        rest[1] & (0xff >> version) != 0 ||
        rest.skip(2).any((b) => b >= 128)) {
      throw _formatError;
    }
    final size = rest.skip(2).fold<int>(0, (s, b) => (s << 7) | b);
    final footer = version == 4 && rest[1] & 16 != 0;
    if (probe.offset + size + (footer ? 10 : 0) > lxMaximumAudioMetadata) {
      throw _formatError;
    }
    await probe.skip(size);
    if (footer) {
      final end = await probe.read(10);
      if (_text(end.sublist(0, 3)) != '3DI' || end[3] != version) {
        throw _formatError;
      }
      for (var i = 0; i < rest.length; i++) {
        if (end[4 + i] != rest[i]) throw _formatError;
      }
    }
    probe.inspection?.stage = LxMediaProbeStage.signature;
    magic = await probe.read(4);
  }
  return magic;
}

void _requireMediaStatus(int status, {required bool checked}) {
  if (status == 429) {
    throw const OnlineException(OnlineErrorKind.rateLimited);
  }
  if (checked && (status == 404 || status == 410)) {
    throw const LxExpiredMediaAddress();
  }
  if (checked && status >= 500 && status < 600) {
    throw const LxMediaServerFailure();
  }
  if (status != 200 && status != 206) {
    throw const OnlineException(OnlineErrorKind.operationRejected);
  }
}

Future<Uint8List?> _readValidatedTail(
  FixtureRangeTransport transport,
  int size,
  int count,
  String tag,
  PcmCancellation cancellation,
  LxMediaInspection? inspection,
) async {
  cancellation.check();
  final work = PcmCancellation();
  final unlink = cancellation.listen(work.cancel);
  final timer = Timer(_tailTimeout, work.cancel);
  FixtureRangeResponse? tail;
  try {
    final offset = size - count;
    tail = await work.until<FixtureRangeResponse>(
      transport.open(offset, tag, work),
      discard: (late) => late.body.close(),
    );
    // An origin that ignored If-Range hasn't proven these bytes belong to the
    // open representation.
    if (tail.status == 200 || tail.status == 416) return null;
    _requireMediaStatus(tail.status, checked: true);
    try {
      final envelope = _envelope(tail, offset);
      if (envelope.size != size || envelope.tag != tag) return null;
    } on FixtureMediaException {
      return null;
    }
    return await _Probe(tail.body, work, inspection: inspection).read(count);
  } on PcmCancelled {
    cancellation.check();
    if (!work.cancelled) rethrow;
    return null;
  } finally {
    timer.cancel();
    unlink();
    tail?.body.close();
    work.cancel();
  }
}

String _text(List<int> bytes) => String.fromCharCodes(bytes);
int _size24(List<int> bytes, int offset) =>
    (bytes[offset] << 16) | (bytes[offset + 1] << 8) | bytes[offset + 2];

// Use the encoded sample clock so edits and rounding cannot change the tier.
double _sampleBitRate(int payloadBytes, int timescale, int ticks) =>
    payloadBytes * 8.0 * timescale / ticks;

final class _Mp3Frame {
  const _Mp3Frame(
    this.version,
    this.rate,
    this.baseSize,
    this.padding,
    this.kbps,
  );
  final int version, rate, baseSize, padding, kbps;
  int get size => baseSize + padding;
  factory _Mp3Frame.parse(List<int> bytes) {
    if (bytes.length != 4 ||
        bytes[0] != 255 ||
        bytes[1] & 0xe0 != 0xe0 ||
        (bytes[1] >> 1) & 3 != 1) {
      throw _formatError;
    }
    final version = (bytes[1] >> 3) & 3;
    final bitrate = bytes[2] >> 4;
    final sample = (bytes[2] >> 2) & 3;
    if (version == 1 || bitrate == 0 || bitrate == 15 || sample == 3) {
      throw _formatError;
    }
    final rate =
        const [44100, 48000, 32000][sample] ~/
        (version == 3
            ? 1
            : version == 2
            ? 2
            : 4);
    final kbps = (version == 3
        ? const [
            0,
            32,
            40,
            48,
            56,
            64,
            80,
            96,
            112,
            128,
            160,
            192,
            224,
            256,
            320,
          ]
        : const [
            0,
            8,
            16,
            24,
            32,
            40,
            48,
            56,
            64,
            80,
            96,
            112,
            128,
            144,
            160,
          ])[bitrate];
    final base = (version == 3 ? 144000 : 72000) * kbps ~/ rate;
    final frame = _Mp3Frame(version, rate, base, (bytes[2] >> 1) & 1, kbps);
    if (frame.size < 24 || frame.size > 2048) throw _formatError;
    return frame;
  }
}

/// Use Xing/Info or VBRI frame counts for timing. Without a count, inspect
/// bounded whole media or corroborate CBR with middle and terminal frames.
Future<Uint8List> _checkMp3(
  LxAudioCheck check,
  _Probe probe,
  Uint8List prefix,
  _Mp3Frame first,
  _Mp3Frame next,
  int audioBytes,
  FixtureRangeTransport transport,
  String? validator, {
  required bool sequential,
}) async {
  final inspection = probe.inspection;
  inspection
    ?..timingStep = Mp3TimingStep.header
    ..prefixFrames = 2;
  final playback =
      !sequential &&
      check.playbackQuality != null &&
      check.downloadQuality == null &&
      (check.expectedCodec == null || check.expectedCodec == 'mp3');
  final frameClock = playback && probe.budget == null;
  final data = ByteData.sublistView(prefix, 0, first.size);
  final mono = prefix[3] >> 6 == 3;
  final side = first.version == 3 ? (mono ? 17 : 32) : (mono ? 9 : 17);
  int? frames;
  int? declaredBytes;
  Mp3TimingHeader? tag;
  Never invalid(Mp3TimingIssue why, {bool optionalSize = false}) {
    inspection?.timingIssue = why;
    // A strict speculative size check can fail on a retagged file that
    // foreground playback can verify. Do not cool it or promote a backup.
    if (optionalSize &&
        playback &&
        probe.budget != null &&
        check.expectedCodec == null) {
      throw const LxPreloadLimit();
    }
    throw _formatError;
  }

  for (final at in {4 + side, if (prefix[1] & 1 == 0) 6 + side}) {
    if (at + 8 > data.lengthInBytes) continue;
    tag = switch (data.getUint32(at)) {
      0x58696e67 => Mp3TimingHeader.xing,
      0x496e666f => Mp3TimingHeader.info,
      _ => null,
    };
    if (tag == null) continue;
    inspection?.timingHeader = tag;
    final flags = data.getUint32(at + 4);
    var field = at + 8;
    if (flags & 1 != 0) {
      if (field + 4 > data.lengthInBytes) invalid(Mp3TimingIssue.headerFields);
      frames = data.getUint32(field);
      field += 4;
    }
    if (flags & 2 != 0) {
      if (field + 4 <= data.lengthInBytes) {
        declaredBytes = data.getUint32(field);
      } else if (!frameClock) {
        invalid(Mp3TimingIssue.headerFields, optionalSize: true);
      }
    }
    break;
  }
  if (tag == null && first.size >= 54 && data.getUint32(36) == 0x56425249) {
    tag = Mp3TimingHeader.vbri;
    inspection?.timingHeader = tag;
    frames = data.getUint32(50);
    declaredBytes = data.getUint32(46);
  }
  inspection
    ?..declaredFrames = frames
    ..declaredBytes = declaredBytes;
  if (frames == 0) frames = null;
  if (frames != null && frames < 4) invalid(Mp3TimingIssue.frameCount);
  // Either provider can retag a stream without updating its optional byte
  // count. Foreground reads and seeks are bounded by the HTTP representation.
  final sizeHint = frameClock ? null : declaredBytes;
  final id3Bytes = probe.offset - prefix.length;
  final includesId3 = id3Bytes > 0 && declaredBytes == audioBytes + id3Bytes;
  if (sizeHint != null && sizeHint > audioBytes && !includesId3) {
    invalid(Mp3TimingIssue.byteCount, optionalSize: true);
  }
  inspection?.timingStep = Mp3TimingStep.prefix;
  final parts = BytesBuilder()..add(prefix);
  // The Info/Xing carrier can use a different bitrate from the audio frames.
  final audioFrame = tag == null ? first : next;
  var constant = audioFrame.kbps == next.kbps;
  final sampleFrames = frameClock && frames != null ? 4 : 8;
  var sampled = 2;
  while (sampled < sampleFrames && parts.length + next.size <= audioBytes) {
    final bytes = await probe.read(next.size);
    try {
      next = _Mp3Frame.parse(bytes.sublist(bytes.length - 4));
    } on FixtureMediaException {
      invalid(Mp3TimingIssue.frameHeader);
    }
    if (next.rate != first.rate || next.version != first.version) {
      invalid(Mp3TimingIssue.frameSequence);
    }
    constant = constant && next.kbps == audioFrame.kbps;
    parts.add(bytes);
    sampled++;
    inspection?.prefixFrames = sampled;
  }
  inspection?.timingStep = Mp3TimingStep.bounds;
  if (sampled < 4 || parts.length + next.size - 4 > audioBytes) {
    invalid(Mp3TimingIssue.payloadBounds);
  }
  final checkCount =
      !frameClock && (includesId3 || (sizeHint == 0 && frames != null));
  if (checkCount &&
      (!constant ||
          frames == null ||
          !_fitsCbrCount(audioBytes - first.size, frames, audioFrame))) {
    invalid(Mp3TimingIssue.countSizeMismatch, optionalSize: true);
  }
  final payload = sizeHint == null || sizeHint == 0 || includesId3
      ? audioBytes
      : sizeHint;
  if (payload < parts.length + next.size - 4) {
    invalid(Mp3TimingIssue.payloadBounds, optionalSize: true);
  }
  if (frames == null) {
    return _withoutCount(
      check,
      probe,
      transport,
      validator,
      parts.takeBytes(),
      id3Bytes,
      audioBytes,
      first,
      audioFrame,
      tag == null ? 0 : first.size,
      constant,
      countVbr:
          frameClock &&
          (!constant ||
              tag == Mp3TimingHeader.xing ||
              tag == Mp3TimingHeader.vbri),
    );
  }
  // Info signals CBR. A Xing/VBRI stream can start with equal-rate frames
  // even when the rest of the track uses a different bitrate.
  final cbrInfo = playback && tag == Mp3TimingHeader.info && constant;
  if (cbrInfo) {
    // A preview can retain the full track's frame count. Allow one slot for
    // the carrier in that count and one for a partial last frame. Padding is
    // optional, and the carrier itself may have a different bitrate.
    final minimum = first.size + (frames - 2) * audioFrame.baseSize;
    if (audioBytes < minimum) invalid(Mp3TimingIssue.countSizeMismatch);
  }
  final ms = frames * (first.version == 3 ? 1152 : 576) * 1000 / first.rate;
  // VBR intros can run much faster or slower than the rest. A retained
  // whole-file size is a reason to count frames only if the unexplained
  // deficit at the declared mean rate exceeds the timing tolerance. Allow
  // for encoders that counted the ID3 tag. Never time audio by this hint.
  if (frameClock &&
      !cbrInfo &&
      declaredBytes != null &&
      declaredBytes > audioBytes &&
      check.durationMatches(ms)) {
    final gap = declaredBytes - audioBytes;
    final missing = math.min(gap, (gap - id3Bytes).abs());
    if (missing * ms / declaredBytes >
        LxAudioCheck.toleranceMs(check.expectedMs!)) {
      if (audioBytes > lxMaximumAudioMetadata - id3Bytes) throw _unknownMp3;
      return _countMp3(
        check,
        probe,
        parts.takeBytes(),
        audioBytes,
        first,
        first.size,
      );
    }
  }
  var bitrateBytes = payload;
  if (playback && !cbrInfo) {
    if (!check.durationMatches(ms)) {
      inspection?.observeMeasurement('mp3', ms);
      check.verifyDuration(ms);
    }
    // VBR has no single frame bitrate. Verify its audio boundary before using
    // the response size, which can include a large APEv2 picture and ID3v1.
    if (validator == null) {
      final remaining = audioBytes - parts.length;
      final budget = probe.budget;
      if (budget != null &&
          (remaining > budget.mediaBytesLeft ||
              probe.offset + remaining > _preloadFirstResponseLimit)) {
        throw const LxPreloadLimit();
      }
      if (audioBytes > lxMaximumAudioMetadata - id3Bytes) throw _unknownMp3;
      return _countMp3(
        check,
        probe,
        parts.takeBytes(),
        audioBytes,
        first,
        first.size,
      );
    }
    inspection?.timingStep = Mp3TimingStep.trailingTags;
    final end = await _mpegEnd(
      audioBytes,
      (p, n) => _readMp3Range(
        probe,
        transport,
        validator,
        id3Bytes,
        audioBytes,
        p,
        n,
      ),
    );
    bitrateBytes = math.min(payload, end);
    if (bitrateBytes < parts.length + next.size - 4) {
      invalid(Mp3TimingIssue.payloadBounds);
    }
  }
  // Trailing artwork contributes to the response size, never the audio tier.
  final bps = cbrInfo ? audioFrame.kbps * 1000.0 : bitrateBytes * 8000 / ms;
  inspection?.observeMp3Timing(Mp3TimingMethod.header, bps);
  if (bps < (first.version == 3 ? 32000 : 8000) * .98) {
    invalid(Mp3TimingIssue.frameDensity);
  }
  check.verify('mp3', ms, bitRate: bps);
  return parts.takeBytes();
}

bool _fitsCbrCount(int bytes, int frames, _Mp3Frame frame) {
  final base = frame.baseSize;
  // Encoders may include or exclude the timing header in the frame count.
  bool fits(int count) => bytes >= count * base && bytes <= count * (base + 1);
  return fits(frames) || fits(frames - 1);
}

({int size, String? tag, bool ranges}) _envelope(
  FixtureRangeResponse response,
  int offset, {
  LxMediaInspection? inspection,
}) {
  inspection?.stage = LxMediaProbeStage.responseHeaders;
  String? single(String name) {
    final values = response.headers[name];
    if (values == null) return null;
    if (values.length != 1) throw _rangeError;
    return values.single;
  }

  final encoding = single('content-encoding');
  final type = single('content-type')?.split(';').first.trim().toLowerCase();
  final declaredType = lxDeclaredMediaType(type);
  inspection?.contentType = declaredType;
  inspection?.stage = LxMediaProbeStage.encoding;
  if ((encoding != null && encoding != 'identity') ||
      single('transfer-encoding') != null) {
    throw _formatError;
  }
  inspection?.stage = LxMediaProbeStage.contentType;
  if (!const {
    LxDeclaredMediaType.missing,
    LxDeclaredMediaType.mpeg,
    LxDeclaredMediaType.flac,
    LxDeclaredMediaType.wave,
    LxDeclaredMediaType.binary,
    LxDeclaredMediaType.mp4,
    LxDeclaredMediaType.aac,
  }.contains(declaredType)) {
    throw _formatError;
  }
  inspection?.stage = LxMediaProbeStage.contentLength;
  final length = int.tryParse(single('content-length') ?? '');
  // A capped 206 has already recorded the wire headers in _segment. The
  // joined stream's logical bounds must not replace those observations.
  inspection?.contentLength ??= length;
  if (length == null || length < 1 || length > _maximumMediaBytes) {
    throw _rangeError;
  }
  int size;
  inspection?.stage = LxMediaProbeStage.contentRange;
  if (response.status == 206) {
    final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
        .firstMatch(single('content-range') ?? '');
    final start = range == null ? null : int.tryParse(range[1]!);
    final end = range == null ? null : int.tryParse(range[2]!);
    final total = range == null ? null : int.tryParse(range[3]!);
    inspection
      ?..rangeStart ??= start
      ..rangeEnd ??= end
      ..rangeTotal ??= total;
    if (start != offset ||
        end != offset + length - 1 ||
        total != offset + length) {
      throw _rangeError;
    }
    size = offset + length;
  } else if (response.status == 200 &&
      offset == 0 &&
      single('content-range') == null) {
    size = length;
  } else {
    throw _rangeError;
  }
  if (size > _maximumMediaBytes) throw _rangeError;
  inspection?.stage = LxMediaProbeStage.responseHeaders;
  final etag = single('etag');
  final tag =
      etag != null && RegExp(r'^"[\x21\x23-\x7e]{1,126}"$').hasMatch(etag)
      ? etag
      : null;
  return (
    size: size,
    tag: tag,
    // The initial request already asked for bytes=0-. A full response
    // advertising ranges is not evidence that the CDN honored it.
    ranges: response.status == 206,
  );
}

final class _EncodedAudio
    implements
        ControlledEncodedInput,
        CompletionCheckedAudio,
        VerifiedAudioDuration {
  _EncodedAudio(
    this._transport,
    this.format,
    this._remoteSize,
    this._dataOffset,
    this._header,
    this._tag,
    this.seekable,
    this.verifiedDuration,
    this._completion,
    this._initial,
    this._complete,
  );
  final FixtureRangeTransport _transport;
  @override
  final ControlledAudioFormat format;
  @override
  final Duration? verifiedDuration;
  final Sink<Uint8List> Function()? _completion;
  @override
  Sink<Uint8List>? checkCompleteBytes() => _completion?.call();
  final int _remoteSize, _dataOffset;
  final Uint8List _header;
  final String? _tag;
  @override
  final bool seekable;
  final _closing = PcmCancellation();
  final _readers = <_AudioRead>{};
  ControlledPcmRead? _initial;
  Uint8List? _complete;
  @override
  int get size => _remoteSize - _dataOffset + _header.length;

  @override
  Future<ControlledPcmRead> openAt(
    int offset,
    PcmCancellation cancellation,
  ) async {
    _closing.check();
    cancellation.check();
    if (offset < 0 || offset >= size) throw _rangeError;
    final work = PcmCancellation();
    final unlink = _closing.listen(work.cancel);
    final detach = cancellation.listen(work.cancel);
    ControlledPcmRead? reader;
    var attached = false;
    try {
      if (_complete case final bytes?) {
        reader = _PrefixRead(Uint8List.sublistView(bytes, offset), null);
      } else if (offset == 0 && _initial != null) {
        reader = _initial;
        _initial = null;
      } else {
        _initial?.close();
        _initial = null;
        if (!seekable) throw _rangeError;
        final headerOffset = offset.clamp(0, _header.length);
        final remote =
            _dataOffset + (offset - _header.length).clamp(0, _remoteSize);
        final reply = await work.until(
          _transport.open(remote, _tag, work),
          discard: (late) => late.body.close(),
        );
        reader = reply.body;
        final envelope = _envelope(reply, remote);
        if (envelope.size != _remoteSize ||
            envelope.tag != _tag ||
            reply.status != 206) {
          throw _rangeError;
        }
        if (headerOffset < _header.length) {
          reader = _PrefixRead(
            Uint8List.sublistView(_header, headerOffset),
            reader,
          );
        }
      }
      work.check();
      final result = _AudioRead(reader!, size - offset, work, () {
        unlink();
        detach();
      });
      _readers.add(result);
      result.onClose = () => _readers.remove(result);
      attached = true;
      return result;
    } finally {
      if (!attached) {
        reader?.close();
        unlink();
        detach();
        work.cancel();
      }
    }
  }

  @override
  void close() {
    if (_closing.cancelled) return;
    _closing.cancel();
    _complete = null;
    _initial?.close();
    _initial = null;
    for (final reader in _readers.toList()) {
      reader.close();
    }
  }
}

final class _AudioRead implements ControlledPcmRead {
  _AudioRead(this._body, this._remaining, this._scope, this._release) {
    _unlisten = _scope.listen(close);
  }
  final ControlledPcmRead _body;
  int _remaining;
  final PcmCancellation _scope;
  final void Function() _release;
  void Function()? _unlisten;
  void Function()? onClose;
  bool _closed = false;
  @override
  Future<Uint8List> read(int maximum) async {
    _scope.check();
    if (_remaining == 0) return Uint8List(0);
    if (_closed || maximum < 1 || maximum > 32 * 1024) throw _rangeError;
    final limit = maximum.clamp(1, _remaining);
    final bytes = await _scope.until(_body.read(limit));
    if (bytes.isEmpty || bytes.length > limit) {
      throw const FixtureMediaException(FixtureMediaFailure.truncated);
    }
    _remaining -= bytes.length;
    if (_remaining == 0) _body.close();
    return bytes;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _unlisten?.call();
    _release();
    onClose?.call();
    _body.close();
    _scope.cancel();
  }
}

final class _Probe {
  _Probe(
    this.body,
    this.cancellation, {
    this.limit,
    this.budget,
    this.frameCountTimeout,
    this.inspection,
  });
  final LxMediaInspection? inspection;
  final int? limit;
  final LxPreloadBudget? budget;
  final Duration? frameCountTimeout;
  final ControlledPcmRead body;
  final PcmCancellation cancellation;
  int offset = 0;
  Future<Uint8List> read(int count) async {
    _checkBudget(count);
    final result = Uint8List(count);
    await _consume(count, cancellation, result: result);
    return result;
  }

  // One deadline for the entire remaining response, even if individual
  // chunks keep arriving. A slow candidate must not cancel its siblings.
  Future<Uint8List> readForFrameCount(Uint8List prefix, int size) async {
    final result = Uint8List(size)..setAll(0, prefix);
    final timeout = frameCountTimeout;
    if (timeout == null) {
      await _consume(
        size - prefix.length,
        cancellation,
        result: result,
        start: prefix.length,
      );
      return result;
    }
    final scope = PcmCancellation();
    final detach = cancellation.listen(scope.cancel);
    final timer = Timer(timeout, scope.cancel);
    try {
      await _consume(
        size - prefix.length,
        scope,
        result: result,
        start: prefix.length,
      );
      return result;
    } on PcmCancelled {
      cancellation.check();
      if (!scope.cancelled) rethrow;
      throw const LxRequestException(LxRequestFailure.timeout);
    } finally {
      timer.cancel();
      detach();
    }
  }

  Future<void> _consume(
    int count,
    PcmCancellation scope, {
    Uint8List? result,
    int start = 0,
  }) async {
    _checkBudget(count);
    var done = 0;
    while (done < count) {
      scope.check();
      final limit = (count - done).clamp(1, 32 * 1024);
      final chunk = await scope.until(body.read(limit));
      if (chunk.isEmpty || chunk.length > limit) {
        inspection?.readIssue = chunk.isEmpty
            ? LxProbeReadIssue.earlyEnd
            : LxProbeReadIssue.oversizedChunk;
        throw _formatError;
      }
      if (budget?.reserveMedia(chunk.length) == false) {
        throw const LxPreloadLimit();
      }
      result?.setRange(start + done, start + done + chunk.length, chunk);
      done += chunk.length;
      offset += chunk.length;
      inspection?.probeBytes += chunk.length;
    }
  }

  Future<void> skip(int count) async {
    if (count > lxMaximumAudioMetadata) throw _formatError;
    await _consume(count, cancellation);
  }

  void _checkBudget(int count) {
    if (count < 0) throw _formatError;
    if ((limit != null && count > limit! - offset) ||
        (budget != null && count > budget!.mediaBytesLeft)) {
      throw const LxPreloadLimit();
    }
  }
}

final class _PrefixRead implements ControlledPcmRead {
  _PrefixRead(this._prefix, this._body);
  Uint8List _prefix;
  final ControlledPcmRead? _body;
  bool _closed = false;
  @override
  Future<Uint8List> read(int maximum) async {
    if (_closed) throw const PcmCancelled();
    if (_prefix.isEmpty) return await _body?.read(maximum) ?? Uint8List(0);
    final count = maximum.clamp(1, _prefix.length);
    final result = Uint8List.sublistView(_prefix, 0, count);
    _prefix = Uint8List.sublistView(_prefix, count);
    return result;
  }

  @override
  void close() {
    _closed = true;
    _prefix = Uint8List(0);
    _body?.close();
  }
}

final class _FirstResponse implements FixtureRangeTransport {
  _FirstResponse(this.transport, this._first);
  final FixtureRangeTransport transport;
  FixtureRangeResponse? _first;
  @override
  Future<FixtureRangeResponse> open(
    int offset,
    String? validator,
    PcmCancellation cancellation,
  ) async {
    final first = _first;
    _first = null;
    return first ?? await transport.open(offset, validator, cancellation);
  }
}
