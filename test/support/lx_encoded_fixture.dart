import 'dart:async';
import 'dart:typed_data';

import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';

// Self-generated silent MPEG-1 Layer III frames, with no third-party recording.
Uint8List mp3Fixture({
  bool id3 = true,
  int frames = 460,
  int kbps = 128,
  bool timing = false,
}) {
  assert(kbps == 128 || kbps == 320);
  final offset = id3 ? 74 : 0, len = 144000 * kbps ~/ 44100;
  final data = Uint8List(offset + frames * len);
  if (id3) data.setAll(0, [73, 68, 51, 4, 0, 0, 0, 0, 0, 64]);
  for (var p = offset; p < data.length; p += len) {
    data.setAll(p, [255, 251, kbps == 128 ? 144 : 224, 0]);
  }
  if (timing) {
    data.setAll(offset + 36, 'Info'.codeUnits);
    ByteData.sublistView(data)
      ..setUint32(offset + 40, 3)
      ..setUint32(offset + 44, frames)
      ..setUint32(offset + 48, frames * len);
  }
  return data;
}

// A Xing carrier after ID3v2, then 920 alternating 128k/320k frames and
// ID3v1. Only the total file size is known, including both tags.
Uint8List xingVbrFixture({bool zeroFrames = false}) {
  final header = mp3Fixture(frames: 1, kbps: 320);
  final low = mp3Fixture(id3: false, frames: 1);
  final high = mp3Fixture(id3: false, frames: 1, kbps: 320);
  final out = BytesBuilder(copy: false)..add(header);
  for (var i = 0; i < 460; i++) {
    out
      ..add(low)
      ..add(high);
  }
  out.add(Uint8List(128)..setAll(0, 'TAG'.codeUnits));
  final bytes = out.takeBytes();
  final start = header.length - high.length;
  bytes.setAll(start + 36, 'Xing'.codeUnits);
  ByteData.sublistView(bytes, start)
    ..setUint32(40, zeroFrames ? 3 : 2)
    ..setUint32(zeroFrames ? 48 : 44, bytes.length);
  return bytes;
}

// Self-generated native FLAC, no third-party recordings. Three verbatim
// frames put the file beyond a small whole-prefix probe without large tests.
Uint8List flacFixture({
  bool metadata = true,
  int depth = 16,
  int samples = 44100 * 12,
  bool variable = false,
  bool withVerbatimFrames = false,
  int verbatimFrames = 3,
  bool frameSizes = true,
}) {
  final frames = BytesBuilder();
  var smallest = 0xffffff;
  var largest = 0;
  var left = samples;
  for (var frame = 0; left > 0; frame++) {
    final block = left.clamp(0, variable && frame.isOdd ? 3072 : 4096);
    final header = <int>[
      255,
      variable ? 249 : 248,
      block == 4096 ? 201 : 121,
      depth == 24 ? 28 : 24,
      ..._flacNumber(variable ? samples - left : frame),
      if (block != 4096) ...[(block - 1) >> 8, (block - 1) & 255],
    ];
    header.add(_crc(header, 8, 7));
    final verbatim = withVerbatimFrames && frame < verbatimFrames;
    final channelBytes = (verbatim ? block : 1) * (depth ~/ 8);
    final encoded = <int>[
      ...header,
      for (var channel = 0; channel < 2; channel++) ...[
        verbatim ? 2 : 0,
        ...Uint8List(channelBytes),
      ],
    ];
    final crc = _crc(encoded, 16, 0x8005);
    frames.add([...encoded, crc >> 8, crc & 255]);
    final size = encoded.length + 2;
    if (size < smallest) smallest = size;
    if (size > largest) largest = size;
    left -= block;
  }
  final info = Uint8List(34);
  final data = ByteData.sublistView(info);
  data.setUint16(0, variable ? 3072 : 4096);
  data.setUint16(2, 4096);
  if (frameSizes) {
    info[4] = smallest >> 16;
    data.setUint16(5, smallest & 0xffff);
    info[7] = largest >> 16;
    data.setUint16(8, largest & 0xffff);
  }
  data.setUint64(10, (44100 << 44) | (1 << 41) | ((depth - 1) << 36) | samples);
  return (BytesBuilder()
        ..add([102, 76, 97, 67, metadata ? 0 : 128, 0, 0, 34, ...info])
        // An application metadata block is ignored by the single-file bridge.
        ..add([
          if (metadata) ...[130, 0, 0, 12, ...Uint8List(12)],
        ])
        ..add(frames.takeBytes()))
      .takeBytes();
}

// Self-generated silent ADTS AAC frames, with no third-party recording.
Uint8List aacFixture({
  int frames = 518,
  int payloadBytes = 4,
  bool crc = false,
}) {
  assert(payloadBytes >= 4);
  final frameLength = (crc ? 9 : 7) + payloadBytes;
  final data = Uint8List(frames * frameLength);
  for (var pos = 0; pos < data.length; pos += frameLength) {
    data.setAll(pos, [
      255,
      crc ? 240 : 241,
      80,
      64 | ((frameLength >> 11) & 3),
      (frameLength >> 3) & 255,
      ((frameLength & 7) << 5) | 31,
      252,
      if (crc) ...[0, 0],
      0,
      0,
      32,
      7,
    ]);
  }
  return data;
}

// Self-generated M4A with silent AAC-LC tracks, no third-party data.
Uint8List m4aFixture({
  int frames = 518,
  int sampleSize = 4,
  bool moovAtEnd = false,
  bool secondAudio = false,
  List<(int, int)> edits = const [],
  bool wideEdits = false,
  bool wideOffsets = false,
  List<int>? sampleSizes,
  List<int>? chunkSamples,
  int lastOffsetDelta = 0,
  List<int>? flacConfig,
}) {
  assert(sampleSize >= 4);
  final durationTs = frames * 1024;
  final durationMs = (durationTs * 1000 / 44100).round();
  final samples = Uint8List(frames * sampleSize);
  for (var pos = 0; pos < samples.length; pos += sampleSize) {
    samples.setAll(pos, const [0, 0, 32, 7]);
  }
  final ftyp = _mp4Box('ftyp', _hexBytes('4d3441200000000069736f6d6d703432'));
  final mdat = _mp4Box('mdat', samples);

  Uint8List buildMoov(int mdatDataOffset) {
    final mvhd = _mp4Box(
      'mvhd',
      _patchU32(_hexBytes(_mvhdBodyHex), 16, durationMs),
    );
    final tkhd = _mp4Box(
      'tkhd',
      _patchU32(_hexBytes(_tkhdBodyHex), 20, durationMs),
    );
    final mdhd = _mp4Box('mdhd', [
      ...List.filled(12, 0),
      ..._u32(44100),
      ..._u32(durationTs),
      0x55,
      0xc4,
      0,
      0,
    ]);
    final hdlr = _mp4Box('hdlr', [
      ...List.filled(8, 0),
      ...'soun'.codeUnits,
      ...List.filled(12, 0),
      ...'SoundHandler'.codeUnits,
      0,
    ]);
    final smhd = _mp4Box('smhd', List.filled(8, 0));
    final esds = _mp4Box(
      'esds',
      _hexBytes('00000000031600010004114015000000000000000000000005021208'),
    );
    final entry = _mp4Box(flacConfig == null ? 'mp4a' : 'fLaC', [
      ..._hexBytes('000000000000000100000000000000000001001000000000ac440000'),
      if (flacConfig == null) ...esds else ..._mp4Box('dfLa', flacConfig),
    ]);
    final stsd = _mp4Box('stsd', [0, 0, 0, 0, 0, 0, 0, 1, ...entry]);
    final stts = _mp4Box('stts', [
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      1,
      ..._u32(frames),
      ..._u32(1024),
    ]);
    final chunks = chunkSamples ?? [frames];
    final stsc = _mp4Box('stsc', [
      ..._u32(0),
      ..._u32(chunks.length),
      for (var i = 0; i < chunks.length; i++) ...[
        ..._u32(i + 1),
        ..._u32(chunks[i]),
        ..._u32(1),
      ],
    ]);
    final stsz = _mp4Box('stsz', [
      ..._u32(0),
      ..._u32(sampleSizes == null ? sampleSize : 0),
      ..._u32(frames),
      if (sampleSizes != null)
        for (final size in sampleSizes) ..._u32(size),
    ]);
    final offsets = <int>[];
    var offset = mdatDataOffset, sample = 0;
    for (final count in chunks) {
      offsets.add(offset);
      for (var i = 0; i < count; i++) {
        offset += sampleSizes?[sample++] ?? sampleSize;
      }
    }
    offsets.last += lastOffsetDelta;
    final stco = _mp4Box(wideOffsets ? 'co64' : 'stco', [
      ..._u32(0),
      ..._u32(offsets.length),
      for (final start in offsets) ...[
        if (wideOffsets) ..._u32(start >> 32),
        ..._u32(start),
      ],
    ]);
    final stbl = _mp4Box('stbl', [...stsd, ...stts, ...stsc, ...stsz, ...stco]);
    final minf = _mp4Box('minf', [...smhd, ...stbl]);
    final mdia = _mp4Box('mdia', [...mdhd, ...hdlr, ...minf]);
    final trak = _mp4Box('trak', [
      ...tkhd,
      if (edits.isNotEmpty)
        ..._mp4Box(
          'edts',
          _mp4Box('elst', [
            wideEdits ? 1 : 0,
            0,
            0,
            0,
            ..._u32(edits.length),
            for (final (ticks, start) in edits) ...[
              if (wideEdits) ..._u32(ticks >> 32),
              ..._u32(ticks),
              if (wideEdits) ..._u32(start >> 32),
              ..._u32(start),
              ..._u32(0x10000),
            ],
          ]),
        ),
      ...mdia,
    ]);
    return _mp4Box('moov', [
      ...mvhd, ...trak,
      if (secondAudio) ..._patchU32(trak, 28, 2), // Distinct tkhd track ID.
    ]);
  }

  final placeholder = buildMoov(0);
  final mdatDataOffset = moovAtEnd
      ? ftyp.length + 8
      : ftyp.length + placeholder.length + 8;
  final moov = buildMoov(mdatDataOffset);
  return (BytesBuilder()
        ..add(ftyp)
        ..add(moovAtEnd ? mdat : moov)
        ..add(moovAtEnd ? moov : mdat))
      .takeBytes();
}

const _mvhdBodyHex =
    '000000000000000000000000000003e8000000000001000001000000000000000000000000010000000000000000000000000000000100000000000000000000000000004000000000000000000000000000000000000000000000000000000000000002';

const _tkhdBodyHex =
    '000000030000000000000000000000010000000000000000000000000000000000000000010000000001000000000000000000000000000000010000000000000000000000000000400000000000000000000000';

List<int> _hexBytes(String value) => [
  for (var index = 0; index < value.length; index += 2)
    int.parse(value.substring(index, index + 2), radix: 16),
];

List<int> _patchU32(List<int> body, int offset, int value) {
  final result = Uint8List.fromList(body);
  ByteData.sublistView(result).setUint32(offset, value);
  return result;
}

List<int> _u32(int value) => [
  (value >> 24) & 255,
  (value >> 16) & 255,
  (value >> 8) & 255,
  value & 255,
];

Uint8List _mp4Box(String type, List<int> body) {
  final data = Uint8List(8 + body.length);
  ByteData.sublistView(data).setUint32(0, data.length);
  data.setAll(4, type.codeUnits);
  data.setAll(8, body);
  return data;
}

List<int> _flacNumber(int value) {
  if (value < 128) return [value];
  final length = value < 2048
      ? 2
      : value < 65536
      ? 3
      : 4;
  return [
    ((255 << (8 - length)) & 255) | (value >> (6 * (length - 1))),
    for (var i = length - 2; i >= 0; i--) 128 | ((value >> (6 * i)) & 63),
  ];
}

int _crc(List<int> bytes, int width, int polynomial) {
  var value = 0;
  for (final byte in bytes) {
    value ^= byte << (width - 8);
    for (var bit = 0; bit < 8; bit++) {
      value =
          ((value << 1) ^
              ((value & (1 << (width - 1))) != 0 ? polynomial : 0)) &
          ((1 << width) - 1);
    }
  }
  return value;
}

final class EncodedFixtureTransport implements FixtureRangeTransport {
  EncodedFixtureTransport(this.bytes);
  final Uint8List bytes;
  final opens = <(int, String?)>[];
  final readers = <EncodedFixtureRead>[];
  String? tag = '"same-file"';
  bool ranges = true;
  String? fault;
  Completer<void>? pending;

  @override
  Future<FixtureRangeResponse> open(
    int offset,
    String? validator,
    PcmCancellation cancellation,
  ) async {
    opens.add((offset, validator));
    if (pending case final wait?) await wait.future;
    final reader = EncodedFixtureRead(bytes, offset);
    readers.add(reader);
    final length = bytes.length - offset;
    return FixtureRangeResponse(
      status: int.tryParse(fault ?? '') ?? (!ranges ? 200 : 206),
      headers: {
        'content-type': ['application/octet-stream'],
        'content-length': ['$length'],
        if (ranges && fault != '200')
          'content-range': [
            'bytes ${fault == 'offset' ? offset + 1 : offset}-${bytes.length - 1}/${bytes.length}',
          ],
        if (tag != null) 'etag': [fault == 'etag' ? '"new-file"' : tag!],
      },
      body: reader,
    );
  }
}

final class EncodedFixtureRead implements ControlledPcmRead {
  EncodedFixtureRead(this.bytes, this.offset);
  final Uint8List bytes;
  int offset;
  bool closed = false;
  @override
  Future<Uint8List> read(int maximum) async {
    if (closed) throw const PcmCancelled();
    final end = (offset + maximum).clamp(offset, bytes.length);
    final next = Uint8List.sublistView(bytes, offset, end);
    offset = end;
    return next;
  }

  @override
  void close() => closed = true;
}
