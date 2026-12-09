import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// QQ's public lyric field may carry the legacy QRC wire encoding even when
// the requested crypt flag is zero. This is a format decoder for that field
// only, not a cipher or a ticket/key service for audio.
const qqLyricFieldLimit = 256 * 1024;
final _hex = RegExp(r'^[0-9a-fA-F]+$');
bool isPackedQqLyric(String s) =>
    s.length >= 16 &&
    s.length <= qqLyricFieldLimit &&
    s.length % 16 == 0 &&
    _hex.hasMatch(s);

// Bit positions use the published DES numbering (MSB=1). The QRC wire
// variant uses little-endian 32-bit halves, two differing substitution entries,
// and a one-bit displacement of the right half in the round-key selection.
// dart format off
const _pc1 = [
  57, 49, 41, 33, 25, 17,  9,
   1, 58, 50, 42, 34, 26, 18,
  10,  2, 59, 51, 43, 35, 27,
  19, 11,  3, 60, 52, 44, 36,
  63, 55, 47, 39, 31, 23, 15,
   7, 62, 54, 46, 38, 30, 22,
  14,  6, 61, 53, 45, 37, 29,
  21, 13,  5, 28, 20, 12,  4,
];
const _pc2 = [
  14, 17, 11, 24,  1,  5,
   3, 28, 15,  6, 21, 10,
  23, 19, 12,  4, 26,  8,
  16,  7, 27, 20, 13,  2,
  41, 52, 31, 37, 47, 55,
  30, 40, 51, 45, 33, 48,
  44, 49, 39, 56, 34, 53,
  46, 42, 50, 36, 29, 32,
];
const _p = [
  16,  7, 20, 21, 29, 12, 28, 17,
   1, 15, 23, 26,  5, 18, 31, 10,
   2,  8, 24, 14, 32, 27,  3,  9,
  19, 13, 30,  6, 22, 11,  4, 25,
];
// dart format on
const _boxes = [
  'e4d12fb83a6c59070f74e2d1a6cb953841e8d62bfc973a50fc8249175b3ea06d',
  'f18e6b34972dc05a3d47f28fc01a69b50e7ba4d158c6932fd8a13f42b67c05e9',
  'a09e63f51dc7b428d709346a285ecbf1d6498f30b12c5ae71ad069874fe3b52c',
  '7de3069a1285bc4fd8b56f03472c1ae9a690cb7df13e52843f06aad8945bc72e',
  '2c417ab6853fd0e9eb2c47d150fa3986421bad78f9c5630eb8c71e2d6f09a453',
  'c1af92680d34e75baf427c9561de0b389ef528c3704a1db6432c95fabe17608d',
  '4b2ef08d3c975a61d0b7491ae35c2f8614bdc37eaf6805926bd814a7950fe23c',
  'd2846fb1a93e50c71fd8a374c56b0e927b419ce206adf35821e74a8dfc90356b',
];
final _ip = [
  for (final column in [2, 4, 6, 8, 1, 3, 5, 7])
    for (var row = 7; row >= 0; row--) row * 8 + column,
];
final _fp = [for (var i = 1; i <= 64; i++) _ip.indexOf(i) + 1];
int _permute(int x, int bits, List<int> order) {
  var result = 0;
  for (final n in order) {
    result = (result << 1) | ((x >>> (bits - n)) & 1);
  }
  return result;
}

final _sp = [
  for (var box = 0; box < 8; box++)
    [
      for (var input = 0; input < 64; input++)
        _permute(
          int.parse(
                _boxes[box][(input & 32) |
                    ((input & 1) << 4) |
                    ((input >> 1) & 15)],
                radix: 16,
              ) <<
              ((7 - box) * 4),
          32,
          _p,
        ),
    ],
];
int _block(ByteData data, int offset) =>
    (data.getUint32(offset, Endian.little) << 32) |
    data.getUint32(offset + 4, Endian.little);
List<int> _roundKeys(int key) {
  const mask = 0xfffffff;
  final key56 = _permute(key, 64, _pc1);
  var c = key56 >>> 28, d = key56 & mask;
  final out = <int>[];
  for (final r in [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1]) {
    c = ((c << r) | (c >>> (28 - r))) & mask;
    d = ((d << r) | (d >>> (28 - r))) & mask;
    out.add(_permute((c << 28) | ((d << 1) & mask), 56, _pc2));
  }
  return out;
}

final _stages = () {
  final key = ByteData.sublistView(
    Uint8List.fromList(ascii.encode(r'!@#)(*$%123ZXC!@!@#)(NHL')),
  );
  return [
    _roundKeys(_block(key, 16)).reversed.toList(),
    _roundKeys(_block(key, 8)),
    _roundKeys(_block(key, 0)).reversed.toList(),
  ];
}();
int _unpack(int block) {
  final state = _permute(block, 64, _ip);
  var left = state >>> 32, right = state & 0xffffffff;
  for (final stage in _stages) {
    for (final k in stage) {
      final extended = ((right & 1) << 33) | (right << 1) | (right >>> 31);
      var f = 0;
      for (var i = 0; i < 8; i++) {
        f |= _sp[i][((extended >>> (28 - 4 * i)) ^ (k >>> (42 - 6 * i))) & 63];
      }
      final next = left ^ f;
      left = right;
      right = next;
    }
    final swap = left;
    left = right;
    right = swap;
  }
  return _permute((left << 32) | right, 64, _fp);
}

class _LimitedBytes implements Sink<List<int>> {
  final bytes = BytesBuilder();
  @override
  void add(List<int> value) {
    if (bytes.length + value.length > qqLyricFieldLimit) {
      throw const FormatException('Oversized lyric');
    }
    bytes.add(value);
  }

  @override
  void close() {}
}

String unpackQqLyric(String hex) {
  if (!isPackedQqLyric(hex)) return '';
  try {
    final bytes = Uint8List(hex.length ~/ 2);
    final view = ByteData.sublistView(bytes);
    for (var i = 0; i < bytes.length; i += 8) {
      for (var j = i; j < i + 8; j++) {
        bytes[j] = int.parse(hex.substring(j * 2, j * 2 + 2), radix: 16);
      }
      final value = _unpack(_block(view, i));
      view.setUint32(i, value >>> 32, Endian.little);
      view.setUint32(i + 4, value & 0xffffffff, Endian.little);
      if (i == 0 &&
          ((bytes[0] & 15) != 8 || ((bytes[0] << 8) + bytes[1]) % 31 != 0)) {
        return '';
      }
    }
    final out = _LimitedBytes();
    final sink = zlib.decoder.startChunkedConversion(out);
    for (var pos = 0; pos < bytes.length; pos += 256) {
      sink.addSlice(bytes, pos, (pos + 256).clamp(0, bytes.length), false);
    }
    sink.close();
    return utf8.decode(out.bytes.takeBytes());
  } on FormatException {
    return '';
  } on IOException {
    return '';
  }
}
