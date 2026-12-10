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
