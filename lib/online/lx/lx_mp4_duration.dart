part of 'lx_audio_media.dart';

const _mp4BlockBytes = 16 * 1024;
const _mp4MetadataLimit = 1024 * 1024;
const _mp4BoxLimit = 512;
const _mp4TimingLimit = 8192;
const _mp4SampleLimit = 131072;

const _mp4Moov = 0x6d6f6f76;
const _mp4Mvhd = 0x6d766864;
const _mp4Edts = 0x65647473;
const _mp4Elst = 0x656c7374;
const _mp4Mdat = 0x6d646174;
const _mp4Moof = 0x6d6f6f66;
const _mp4Trak = 0x7472616b;
const _mp4Mvex = 0x6d766578;
const _mp4Mdia = 0x6d646961;
const _mp4Minf = 0x6d696e66;
const _mp4Stbl = 0x7374626c;
const _mp4Hdlr = 0x68646c72;
const _mp4Mdhd = 0x6d646864;
const _mp4Stsd = 0x73747364;
const _mp4Stts = 0x73747473;
const _mp4Stsc = 0x73747363;
const _mp4Stco = 0x7374636f;
const _mp4Co64 = 0x636f3634;
const _mp4Stsz = 0x7374737a;
const _mp4Soun = 0x736f756e;
const _mp4Vide = 0x76696465;
const _mp4Mp4a = 0x6d703461;
const _mp4Alac = 0x616c6163;
const _mp4Flac = 0x664c6143;
const _mp4Opus = 0x4f707573;
const _mp4Ac3 = 0x61632d33;
const _mp4Ec3 = 0x65632d33;
const _mp4Esds = 0x65736473;
const _mp4Wave = 0x77617665;
const _mp4Dfla = 0x64664c61;

const _mimeAac = 'audio/mp4a-latm';
const _mimeMp3 = 'audio/mpeg';

final class _Mp4Info {
  const _Mp4Info(
    this.codec,
    this.durationMs,
    this.audioMs,
    this.bitRate, {
    required this.mediaMs,
    required this.requiresSeek,
    this.depth,
    this.rate,
  });
  final String codec;
  final double durationMs, audioMs, mediaMs, bitRate;
  final bool requiresSeek;
  final int? depth, rate;
}

abstract interface class _Mp4Source {
  int get size;
  bool get canRequestRanges;
  Future<Uint8List> readAt(int position, int length);
}

final class _Mp4RangeSource implements _Mp4Source {
  _Mp4RangeSource({
    required this.transport,
    required this.baseOffset,
    required this.fullSize,
    required this.size,
    required this.validator,
    required this.cancellation,
    this.budget,
    this.inspection,
  });
  final FixtureRangeTransport transport;
  final int baseOffset, fullSize;
  final String validator;
  final PcmCancellation cancellation;
  final LxPreloadBudget? budget;
  final LxMediaInspection? inspection;
  final _blocks = <int, Uint8List>{};
  int _transferred = 0;

  @override
  final int size;
  @override
  bool get canRequestRanges => true;

  // Only complete blocks from a matching, validated 206 enter the cache.
  bool get hasVerifiedRange => _blocks.isNotEmpty;

  @override
  Future<Uint8List> readAt(int position, int length) async {
    if (position < 0 || length < 0 || position + length > size) {
      throw _formatError;
    }
    if (length == 0) return Uint8List(0);
    final result = Uint8List(length);
    var written = 0, cursor = position;
    while (written < length) {
      final index = cursor ~/ _mp4BlockBytes;
      final block = await _block(index);
      final within = cursor - index * _mp4BlockBytes;
      final count = math.min(length - written, block.length - within);
      if (count <= 0) throw _formatError;
      result.setRange(written, written + count, block, within);
      written += count;
      cursor += count;
    }
    return result;
  }

  Future<Uint8List> _block(int index) async {
    final cached = _blocks.remove(index);
    if (cached != null) {
      _blocks[index] = cached;
      return cached;
    }
    final start = index * _mp4BlockBytes;
    final count = math.min(_mp4BlockBytes, size - start);
    if (count <= 0 || _transferred + count > _mp4MetadataLimit) {
      throw _formatError;
    }
    if (budget?.reserveMedia(count) == false) throw const LxPreloadLimit();
    final scope = PcmCancellation();
    final detach = cancellation.listen(scope.cancel);
    FixtureRangeResponse? response;
    try {
      response = await scope.until<FixtureRangeResponse>(
        transport.open(baseOffset + start, validator, scope),
        discard: (late) => late.body.close(),
      );
      _requireMediaStatus(response.status, checked: true);
      if (response.status != 206) throw _rangeError;
      final envelope = _envelope(
        response,
        baseOffset + start,
        inspection: inspection,
      );
      if (envelope.size != fullSize || envelope.tag != validator) {
        throw _rangeError;
      }
      final bytes = Uint8List(count);
      var filled = 0;
      while (filled < count) {
        final chunk = await scope.until(
          response.body.read(math.min(32 * 1024, count - filled)),
        );
        if (chunk.isEmpty || chunk.length > count - filled) {
          throw _formatError;
        }
        bytes.setRange(filled, filled + chunk.length, chunk);
        filled += chunk.length;
        _transferred += chunk.length;
        inspection?.probeBytes += chunk.length;
      }
      if (_blocks.length >= 4) _blocks.remove(_blocks.keys.first);
      _blocks[index] = bytes;
      return bytes;
    } finally {
      response?.body.close();
      detach();
      scope.cancel();
    }
  }
}

final class _Mp4SequentialSource implements _Mp4Source {
  _Mp4SequentialSource(
    this._probe,
    Uint8List initial, {
    required this.size,
    this.fallback,
  }) {
    _append(initial);
  }
  final _Probe _probe;
  final _Mp4RangeSource? fallback;
  @override
  final int size;
  Uint8List _buffer = Uint8List(4096);
  int _length = 0;

  @override
  bool get canRequestRanges => fallback != null;

  Uint8List get bytes =>
      Uint8List.fromList(Uint8List.sublistView(_buffer, 0, _length));

  void _append(Uint8List data) {
    final needed = _length + data.length;
    if (needed > _buffer.length) {
      var capacity = _buffer.length;
      while (capacity < needed) {
        capacity *= 2;
      }
      final next = Uint8List(capacity)..setRange(0, _length, _buffer);
      _buffer = next;
    }
    _buffer.setRange(_length, needed, data);
    _length = needed;
  }

  @override
  Future<Uint8List> readAt(int position, int length) async {
    if (position < 0 || length < 0 || position + length > size) {
      throw _formatError;
    }
    if (length == 0) return Uint8List(0);
    final target = position + length;
    if (target <= _length) {
      return Uint8List.fromList(
        Uint8List.sublistView(_buffer, position, target),
      );
    }
    final fallback = this.fallback;
    if (fallback != null &&
        (position - _length > _mp4BlockBytes || target > _mp4MetadataLimit)) {
      return fallback.readAt(position, length);
    }
    if (target > _mp4MetadataLimit) throw _formatError;
    while (_length < target) {
      final count = math.min(target - _length, 32 * 1024);
      _append(await _probe.read(count));
    }
    return Uint8List.fromList(Uint8List.sublistView(_buffer, position, target));
  }
}

final class _Mp4Box {
  const _Mp4Box(this.type, this.data, this.end);
  final int type, data, end;
}

final class _Mp4State {
  int boxes = 0;
  int? movieScale;
}

final class _Mp4Track {
  int handler = 0;
  List<({int ticks, int start})>? edits;
  String? codec, mime;
  int timescale = 0, duration = 0, sampleDuration = 0;
  int sampleBytes = 0, sampleCount = 0, sizeCount = 0;
  int descriptionCount = 0, fixedSize = 0, offsetWidth = 0;
  ByteData? sizes, chunkRuns, offsets;
  int? depth, rate;
}

Future<_Mp4Info> _readMp4(
  _Mp4Source source, {
  LxMediaInspection? inspection,
}) async {
  if (source.size < 8) throw _formatError;
  inspection?.stage = LxMediaProbeStage.mp4Boxes;
  final state = _Mp4State();
  var movie = false, fragmented = false, hasVideo = false;
  var requiresSeek = false;
  final media = <_Mp4Box>[];
  _Mp4Track? audio;
  for (var position = 0; position < source.size;) {
    final box = await _mp4Box(source, position, source.size, state);
    if (box.type == _mp4Moov) {
      if (movie) throw _formatError;
      movie = true;
      final parsed = await _mp4Movie(source, box, state);
      audio = parsed.audio;
      hasVideo = hasVideo || parsed.hasVideo;
      fragmented = fragmented || parsed.fragmented;
    } else if (box.type == _mp4Mdat) {
      if (!movie) {
        if (!source.canRequestRanges) throw _rangeError;
        requiresSeek = true;
      }
      media.add(box);
    } else if (box.type == _mp4Moof) {
      fragmented = true;
    }
    position = box.end;
  }
  final track = audio;
  if (!movie ||
      media.isEmpty ||
      fragmented ||
      hasVideo ||
      track == null ||
      track.handler != _mp4Soun ||
      track.codec == null ||
      track.timescale <= 0 ||
      track.sampleDuration <= 0 ||
      track.sampleBytes <= 0 ||
      track.sampleCount != track.sizeCount) {
    throw _formatError;
  }
  inspection?.stage = LxMediaProbeStage.mp4Metadata;
  _validateMp4Chunks(track, media);
  final trackDuration = track.duration > 0
      ? math.min(track.duration, track.sampleDuration)
      : track.sampleDuration;
  final (durationMs, audioMs) = _mp4PresentationMs(
    track,
    trackDuration,
    state.movieScale,
  );
  // Edits trim or repeat media without changing its encoded bitrate.
  final bitRate = _sampleBitRate(
    track.sampleBytes,
    track.timescale,
    track.sampleDuration,
  );
  if (!durationMs.isFinite || durationMs <= 0 || !bitRate.isFinite) {
    throw _formatError;
  }
  return _Mp4Info(
    track.codec!,
    durationMs,
    audioMs,
    bitRate,
    mediaMs: trackDuration * 1000.0 / track.timescale,
    requiresSeek: requiresSeek,
    depth: track.depth,
    rate: track.rate,
  );
}

Future<({_Mp4Track? audio, bool hasVideo, bool fragmented})> _mp4Movie(
  _Mp4Source source,
  _Mp4Box parent,
  _Mp4State state,
) async {
  _Mp4Track? audio;
  var hasVideo = false, fragmented = false;
  for (var position = parent.data; position < parent.end;) {
    final box = await _mp4Box(source, position, parent.end, state);
    if (box.type == _mp4Mvhd) {
      if (state.movieScale != null || box.end - box.data < 20) {
        throw _formatError;
      }
      final version = (await source.readAt(box.data, 1))[0];
      if (version > 1 || (version == 1 && box.end - box.data < 32)) {
        throw _formatError;
      }
      final offset = version == 0 ? 12 : 20;
      state.movieScale = _be32(await source.readAt(box.data + offset, 4), 0);
    } else if (box.type == _mp4Trak) {
      final track = _Mp4Track();
      await _mp4Track(source, box, track, state, 0);
      if (track.handler == _mp4Vide) hasVideo = true;
      if (track.handler == _mp4Soun) {
        // The decoder can select any audio track in the original container.
        if (audio != null) throw _formatError;
        audio = track;
      }
    } else if (box.type == _mp4Mvex) {
      fragmented = true;
    }
    position = box.end;
  }
  return (audio: audio, hasVideo: hasVideo, fragmented: fragmented);
}

Future<void> _mp4Edits(
  _Mp4Source source,
  _Mp4Box parent,
  _Mp4Track track,
  _Mp4State state,
) async {
  for (var position = parent.data; position < parent.end;) {
    final box = await _mp4Box(source, position, parent.end, state);
    position = box.end;
    if (box.type != _mp4Elst) continue;
    if (track.edits != null || box.end - box.data < 8) throw _formatError;
    final header = await source.readAt(box.data, 8);
    final count = _be32(header, 4);
    final wide = header[0] == 1;
    final stride = wide ? 20 : 12;
    if (header[0] > 1 ||
        _size24(header, 1) != 0 ||
        count == 0 ||
        count > _mp4TimingLimit ||
        box.end - box.data != 8 + count * stride) {
      throw _formatError;
    }
    final data = ByteData.sublistView(
      await source.readAt(box.data + 8, count * stride),
    );
    final edits = <({int ticks, int start})>[];
    for (var i = 0; i < data.lengthInBytes; i += stride) {
      final ticks = wide ? data.getUint64(i) : data.getUint32(i);
      final start = wide ? data.getInt64(i + 8) : data.getInt32(i + 4);
      // Only normal-rate edits and empty intervals have a proven timeline.
      if (ticks <= 0 ||
          start < -1 ||
          data.getUint32(i + stride - 4) != 0x10000) {
        throw _formatError;
      }
      edits.add((ticks: ticks, start: start));
    }
    track.edits = edits;
  }
}

(double, double) _mp4PresentationMs(
  _Mp4Track track,
  int mediaTicks,
  int? movieScale,
) {
  final edits = track.edits;
  if (edits == null) {
    final ms = mediaTicks * 1000.0 / track.timescale;
    return (ms, ms);
  }
  if (movieScale == null || movieScale <= 0) throw _formatError;
  var total = 0;
  var audible = 0;
  for (final edit in edits) {
    if (edit.ticks > 0x7fffffffffffffff - total) throw _formatError;
    total += edit.ticks;
    if (edit.start == -1) continue;
    // Segment lengths use the movie clock, starts use the media clock.
    // Allow rounding to the next movie tick at the end of a track.
    final available = (mediaTicks - edit.start) / track.timescale * movieScale;
    if (edit.start >= mediaTicks || edit.ticks > available.ceil()) {
      throw _formatError;
    }
    audible += edit.ticks;
  }
  if (audible == 0) throw _formatError;
  return (total * 1000.0 / movieScale, audible * 1000.0 / movieScale);
}

Future<void> _mp4Track(
  _Mp4Source source,
  _Mp4Box parent,
  _Mp4Track track,
  _Mp4State state,
  int level,
) async {
  for (var position = parent.data; position < parent.end;) {
    final box = await _mp4Box(source, position, parent.end, state);
    if (level == 0 && box.type == _mp4Edts) {
      await _mp4Edits(source, box, track, state);
    } else if ((level == 0 && box.type == _mp4Mdia) ||
        (level == 1 && box.type == _mp4Minf) ||
        (level == 2 && box.type == _mp4Stbl)) {
      await _mp4Track(source, box, track, state, level + 1);
    } else if (level == 1 && box.type == _mp4Hdlr) {
      if (box.end - box.data < 12) throw _formatError;
      final data = await source.readAt(box.data, 12);
      track.handler = _be32(data, 8);
    } else if (level == 1 && box.type == _mp4Mdhd) {
      final version = (await source.readAt(box.data, 1))[0];
      if (version == 0) {
        if (box.end - box.data < 20) throw _formatError;
        final data = await source.readAt(box.data, 20);
        track.timescale = _be32(data, 12);
        final duration = _be32(data, 16);
        track.duration = duration == 0xffffffff ? 0 : duration;
      } else if (version == 1) {
        if (box.end - box.data < 32) throw _formatError;
        final data = await source.readAt(box.data, 32);
        track.timescale = _be32(data, 20);
        if (data[24] & 0x80 != 0) throw _formatError;
        track.duration = _be64(data, 24);
      } else {
        throw _formatError;
      }
    } else if (level == 3 && box.type == _mp4Stsd) {
      if (track.descriptionCount != 0) throw _formatError;
      await _mp4Descriptions(source, box, track, state);
    } else if (level == 3 && box.type == _mp4Stts) {
      if (track.sampleCount != 0) throw _formatError;
      await _mp4Timing(source, box, track);
    } else if (level == 3 && box.type == _mp4Stsz) {
      if (track.sizeCount != 0) throw _formatError;
      await _mp4SampleSizes(source, box, track);
    } else if (level == 3 && box.type == _mp4Stsc) {
      if (track.chunkRuns != null) throw _formatError;
      track.chunkRuns = await _mp4Table(source, box, 12);
    } else if (level == 3 && (box.type == _mp4Stco || box.type == _mp4Co64)) {
      if (track.offsets != null) throw _formatError;
      track.offsetWidth = box.type == _mp4Co64 ? 8 : 4;
      track.offsets = await _mp4Table(source, box, track.offsetWidth);
    }
    position = box.end;
  }
}

Future<void> _mp4Descriptions(
  _Mp4Source source,
  _Mp4Box parent,
  _Mp4Track track,
  _Mp4State state,
) async {
  if (parent.end - parent.data < 8) throw _formatError;
  final header = await source.readAt(parent.data, 8);
  final count = _be32(header, 4);
  if (count == 0 || count > 16) throw _formatError;
  track.descriptionCount = count;
  var position = parent.data + 8;
  String? codec, mime;
  int? depth, rate;
  var supported = true;
  for (var index = 0; index < count; index++) {
    final entry = await _mp4Box(source, position, parent.end, state);
    if (entry.end - entry.data < 28) supported = false;
    final info = entry.end - entry.data >= 28
        ? await _mp4Entry(source, entry, state)
        : null;
    if (info == null) {
      supported = false;
    } else if (codec == null) {
      codec = info.codec;
      mime = info.mime;
      depth = info.depth;
      rate = info.rate;
    } else if (codec != info.codec || mime != info.mime) {
      supported = false;
    } else if (depth != info.depth || rate != info.rate) {
      depth = null;
      rate = null;
    }
    position = entry.end;
  }
  if (position != parent.end) throw _formatError;
  if (supported) {
    track.codec = codec;
    track.mime = mime;
    track.depth = depth;
    track.rate = rate;
  }
}

Future<({String codec, String mime, int? depth, int? rate})?> _mp4Entry(
  _Mp4Source source,
  _Mp4Box entry,
  _Mp4State state,
) async {
  switch (entry.type) {
    case _mp4Mp4a:
      final header = await source.readAt(entry.data, 28);
      final version = (header[8] << 8) | header[9];
      if (version > 1) return null;
      final start = entry.data + (version == 1 ? 44 : 28);
      if (start > entry.end) return null;
      final mime = await _mp4Codec(
        source,
        start,
        entry.end,
        state,
        allowWave: true,
      );
      return switch (mime) {
        _mimeAac => (codec: 'aac', mime: mime!, depth: null, rate: null),
        _mimeMp3 => (codec: 'mp3', mime: mime!, depth: null, rate: null),
        _ => null,
      };
    case _mp4Alac:
      return (codec: 'alac', mime: 'audio/alac', depth: null, rate: null);
    case _mp4Flac:
      final config = await _mp4FlacConfig(source, entry, state);
      return (
        codec: 'flac',
        mime: 'audio/flac',
        depth: config?.depth,
        rate: config?.rate,
      );
    case _mp4Opus:
      return (codec: 'opus', mime: 'audio/opus', depth: null, rate: null);
    case _mp4Ac3:
      return (codec: 'ac3', mime: 'audio/ac3', depth: null, rate: null);
    case _mp4Ec3:
      return (codec: 'eac3', mime: 'audio/eac3', depth: null, rate: null);
    default:
      return null;
  }
}

Future<String?> _mp4Codec(
  _Mp4Source source,
  int start,
  int end,
  _Mp4State state, {
  required bool allowWave,
}) async {
  for (var position = start; position < end;) {
    final box = await _mp4Box(source, position, end, state);
    if (box.type == _mp4Esds) {
      if (box.end - box.data < 5) throw _formatError;
      final es = await _mp4Descriptor(source, box.data + 4, box.end, 3);
      if (es.end - es.start < 3) throw _formatError;
      final header = await source.readAt(es.start, 3);
      final flags = header[2];
      var cursor = es.start + 3;
      if (flags & 0x80 != 0) cursor += 2;
      if (cursor > es.end) throw _formatError;
      if (flags & 0x40 != 0) {
        if (cursor >= es.end) throw _formatError;
        final length = (await source.readAt(cursor, 1))[0];
        cursor += 1 + length;
        if (cursor > es.end) throw _formatError;
      }
      if (flags & 0x20 != 0) cursor += 2;
      if (cursor > es.end) throw _formatError;
      final decoder = await _mp4Descriptor(source, cursor, es.end, 4);
      if (decoder.end - decoder.start < 13) throw _formatError;
      final config = await source.readAt(decoder.start, 13);
      if (((config[1] & 0xff) >> 2) != 5) return null;
      final object = config[0] & 0xff;
      if (const {0x40, 0x66, 0x67, 0x68}.contains(object)) return _mimeAac;
      if (object == 0x69 || object == 0x6b) return _mimeMp3;
      return null;
    }
    if (allowWave && box.type == _mp4Wave) {
      final mime = await _mp4Codec(
        source,
        box.data,
        box.end,
        state,
        allowWave: false,
      );
      if (mime != null) return mime;
    }
    position = box.end;
  }
  return null;
}

Future<({int start, int end})> _mp4Descriptor(
  _Mp4Source source,
  int position,
  int end,
  int expected,
) async {
  if (position >= end) throw _formatError;
  if ((await source.readAt(position, 1))[0] != expected) {
    throw _formatError;
  }
  var cursor = position + 1, size = 0;
  for (var index = 0; index < 4; index++) {
    if (cursor >= end) throw _formatError;
    final value = (await source.readAt(cursor++, 1))[0];
    size = (size << 7) | (value & 0x7f);
    if (value & 0x80 == 0) {
      if (size > end - cursor) throw _formatError;
      return (start: cursor, end: cursor + size);
    }
  }
  throw _formatError;
}

Future<({int depth, int rate})?> _mp4FlacConfig(
  _Mp4Source source,
  _Mp4Box entry,
  _Mp4State state,
) async {
  final header = await source.readAt(entry.data, 28);
  final version = (header[8] << 8) | header[9];
  if (version > 1) return null;
  var position = entry.data + (version == 1 ? 44 : 28);
  if (position > entry.end) return null;
  while (position < entry.end) {
    final child = await _mp4Box(source, position, entry.end, state);
    if (child.type == _mp4Dfla) {
      // FullBox version/flags, then the FLAC block header and STREAMINFO.
      if (child.end - child.data < 42) return null;
      final config = await source.readAt(child.data, 42);
      if (_be32(config, 0) != 0 ||
          (config[4] & 0x7f) != 0 ||
          _size24(config, 5) != 34) {
        return null;
      }
      final integrity = LxFlacIntegrity(Uint8List.sublistView(config, 8, 42));
      if (!integrity.validStreamInfo) return null;
      return (depth: integrity.depth, rate: integrity.rate);
    }
    position = child.end;
  }
  return null;
}

Future<void> _mp4Timing(_Mp4Source source, _Mp4Box box, _Mp4Track track) async {
  if (box.end - box.data < 8) throw _formatError;
  final header = await source.readAt(box.data, 8);
  final count = _be32(header, 4);
  if (count == 0 || count > _mp4TimingLimit) throw _formatError;
  if (box.end - box.data != 8 + count * 8) throw _formatError;
  var duration = 0, samplesTotal = 0;
  for (var first = 0; first < count; first += 128) {
    final entries = math.min(128, count - first);
    final data = await source.readAt(box.data + 8 + first * 8, entries * 8);
    for (var index = 0; index < entries; index++) {
      final samples = _be32(data, index * 8);
      final delta = _be32(data, index * 8 + 4);
      if (samples == 0 || delta == 0) throw _formatError;
      if (samples > (0x7fffffffffffffff - duration) ~/ delta) {
        throw _formatError;
      }
      duration += samples * delta;
      samplesTotal += samples;
      if (samplesTotal > 0xffffffff) {
        throw _formatError;
      }
    }
  }
  track.sampleDuration = duration;
  track.sampleCount += samplesTotal;
}

Future<void> _mp4SampleSizes(
  _Mp4Source source,
  _Mp4Box box,
  _Mp4Track track,
) async {
  if (box.end - box.data < 12) throw _formatError;
  final header = await source.readAt(box.data, 12);
  final size = _be32(header, 4);
  final count = _be32(header, 8);
  if (_be32(header, 0) != 0 || count == 0) throw _formatError;
  track.sizeCount = count;
  if (size != 0) {
    if (box.end - box.data != 12) throw _formatError;
    if (size > source.size ~/ count) throw _formatError;
    track.fixedSize = size;
    track.sampleBytes = size * count;
    return;
  }
  if (count > _mp4SampleLimit || box.end - box.data != 12 + count * 4) {
    throw _formatError;
  }
  final sizes = ByteData.sublistView(
    await source.readAt(box.data + 12, count * 4),
  );
  track.sizes = sizes;
  for (var i = 0; i < sizes.lengthInBytes; i += 4) {
    final bytes = sizes.getUint32(i);
    if (bytes == 0) throw _formatError;
    track.sampleBytes += bytes;
  }
}

Future<ByteData> _mp4Table(_Mp4Source source, _Mp4Box box, int width) async {
  if (box.end - box.data < 8) throw _formatError;
  final header = await source.readAt(box.data, 8);
  final count = _be32(header, 4);
  if (_be32(header, 0) != 0 ||
      count == 0 ||
      count > _mp4SampleLimit ||
      count * width > _mp4MetadataLimit ||
      box.end - box.data != 8 + count * width) {
    throw _formatError;
  }
  return ByteData.sublistView(await source.readAt(box.data + 8, count * width));
}

void _validateMp4Chunks(_Mp4Track track, List<_Mp4Box> media) {
  final runs = track.chunkRuns, offsets = track.offsets;
  if (runs == null || offsets == null || runs.getUint32(0) != 1) {
    throw _formatError;
  }
  final width = track.offsetWidth;
  final chunks = offsets.lengthInBytes ~/ width;
  final spans = <({int start, int bytes})>[];
  var sample = 0;
  // stsc uses one-based chunk and description indices. Each run ends at
  // the next first_chunk, or immediately after the last offset.
  for (var i = 0; i < runs.lengthInBytes; i += 12) {
    final first = runs.getUint32(i);
    final perChunk = runs.getUint32(i + 4);
    final description = runs.getUint32(i + 8);
    final next = i + 12 < runs.lengthInBytes
        ? runs.getUint32(i + 12)
        : chunks + 1;
    if (first >= next ||
        next > chunks + 1 ||
        perChunk == 0 ||
        description == 0 ||
        description > track.descriptionCount) {
      throw _formatError;
    }
    for (var chunk = first; chunk < next; chunk++) {
      if (perChunk > track.sizeCount - sample) throw _formatError;
      final index = (chunk - 1) * width;
      final start = width == 4
          ? offsets.getUint32(index)
          : offsets.getUint64(index);
      var bytes = perChunk * track.fixedSize;
      if (track.sizes case final sizes?) {
        for (var j = sample; j < sample + perChunk; j++) {
          bytes += sizes.getUint32(j * 4);
        }
      }
      spans.add((start: start, bytes: bytes));
      sample += perChunk;
    }
  }
  if (sample != track.sizeCount) throw _formatError;
  // Physical chunk order may differ from decode order. No chunk may span
  // metadata, cross mdat boundaries or reuse another chunk's bytes.
  spans.sort((a, b) => a.start.compareTo(b.start));
  var mdat = 0, previousEnd = 0;
  for (final span in spans) {
    while (mdat < media.length && span.start >= media[mdat].end) {
      mdat++;
    }
    if (mdat == media.length ||
        span.start < previousEnd ||
        span.start < media[mdat].data ||
        span.bytes > media[mdat].end - span.start) {
      throw _formatError;
    }
    previousEnd = span.start + span.bytes;
  }
}

Future<_Mp4Box> _mp4Box(
  _Mp4Source source,
  int position,
  int end,
  _Mp4State state,
) async {
  if (++state.boxes > _mp4BoxLimit ||
      position < 0 ||
      position > end ||
      end > source.size ||
      end - position < 8) {
    throw _formatError;
  }
  final header = await source.readAt(position, 8);
  var size = _be32(header, 0);
  var headerSize = 8;
  if (size == 1) {
    if (end - position < 16) throw _formatError;
    final extended = await source.readAt(position + 8, 8);
    if (extended[0] & 0x80 != 0) throw _formatError;
    size = _be64(extended, 0);
    headerSize = 16;
  } else if (size == 0) {
    size = end - position;
  }
  if (size < headerSize || size > end - position) throw _formatError;
  return _Mp4Box(_be32(header, 4), position + headerSize, position + size);
}

int _be32(Uint8List bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];

int _be64(Uint8List bytes, int offset) =>
    (_be32(bytes, offset) << 32) | _be32(bytes, offset + 4);
