part of 'lx_flac_integrity.dart';

/// Keep the last [capacity] bytes, irrespective of disk or transport chunking.
final class _TailCollector implements Sink<Uint8List> {
  _TailCollector(int capacity, this.verify) : _ring = Uint8List(capacity);
  final Uint8List _ring;
  final void Function(Uint8List) verify;
  int _next = 0, _filled = 0;
  @override
  void add(Uint8List bytes) {
    final cap = _ring.length;
    if (bytes.length >= cap) {
      _ring.setRange(0, cap, bytes, bytes.length - cap);
      _next = 0;
      _filled = cap;
      return;
    }
    final n = math.min(bytes.length, cap - _next);
    _ring.setRange(_next, _next + n, bytes);
    _ring.setRange(0, bytes.length - n, bytes, n);
    _next = (_next + bytes.length) % cap;
    _filled = math.min(cap, _filled + bytes.length);
  }

  @override
  void close() {
    if (_filled != _ring.length) throw _incomplete;
    if (_next == 0) {
      verify(_ring);
      return;
    }
    final suffix = _ring.length - _next;
    final ordered = Uint8List(_ring.length)
      ..setRange(0, suffix, _ring, _next)
      ..setRange(suffix, _ring.length, _ring);
    verify(ordered);
  }
}

bool _signature(Uint8List bytes, int at, String text) {
  if (at < 0 || at + text.length > bytes.length) return false;
  for (var i = 0; i < text.length; i++) {
    if (bytes[at + i] != text.codeUnitAt(i)) return false;
  }
  return true;
}

/// Work only inside the established representation and bounded tail. If a tag
/// points before the window, lack of proof is not evidence of damaged music.
int _audioEnd(Uint8List tail) {
  var end = tail.length;
  final fields = ByteData.sublistView(tail);
  for (var i = 0; i < 8; i++) {
    if (_signature(tail, end - 128, 'TAG')) {
      end -= 128;
      continue;
    }
    final id = end - 10;
    if (_signature(tail, id, '3DI') &&
        tail[id + 3] == 4 &&
        tail[id + 4] != 255 &&
        (tail[id + 5] & 31) == 16) {
      var size = 0;
      for (var p = id + 6; p < end; p++) {
        if (tail[p] >= 128) throw _unproven;
        size = (size << 7) | tail[p];
      }
      final head = end - size - 20;
      if (!_signature(tail, head, 'ID3')) throw _unproven;
      for (var j = 3; j < 10; j++) {
        if (tail[head + j] != tail[id + j]) throw _unproven;
      }
      end = head;
      continue;
    }
    final ape = end - 32;
    if (_signature(tail, ape, 'APETAGEX') &&
        fields.getUint32(ape + 8, Endian.little) == 2000) {
      final size = fields.getUint32(ape + 12, Endian.little);
      final flags = fields.getUint32(ape + 20, Endian.little);
      final hasHead = (flags & 0x80000000) != 0;
      final head = end - size - (hasHead ? 32 : 0);
      if (size < 32 || head < 0 || (flags & 0x60000000) != 0) throw _unproven;
      if (hasHead) {
        if (!_signature(tail, head, 'APETAGEX') ||
            fields.getUint32(head + 20, Endian.little) !=
                (flags | 0x20000000)) {
          throw _unproven;
        }
        for (var j = 8; j < 20; j++) {
          if (tail[head + j] != tail[ape + j]) throw _unproven;
        }
      }
      end = head;
      continue;
    }
    return end;
  }
  throw _unproven;
}

/// Walk only the terminal FLAC frame (RFC 9639 §9). Skipping residuals gives
/// the actual CRC position, rather than guessing it from the HTTP length.
int? _frameEnd(
  Uint8List bytes,
  int start,
  int end,
  _FlacFrame h,
  int depth,
  int maxFrame,
) {
  final limit = maxFrame == 0 ? end : math.min(end, start + maxFrame);
  final cursor = _Bits(bytes, (start + h.headerBytes) * 8, (limit - 2) * 8);
  final assignment = bytes[start + 3] >> 4;
  try {
    for (var c = 0; c < (assignment < 8 ? assignment + 1 : 2); c++) {
      final side = (assignment == 8 || assignment == 10)
          ? c == 1
          : assignment == 9 && c == 0;
      var width = depth + (side ? 1 : 0);
      final code = cursor.read(8);
      if (code & 128 != 0) return null;
      if (code & 1 != 0) width -= cursor.unary() + 1;
      if (width <= 0) return null;
      final type = code >> 1;
      if (type == 0 || type == 1) {
        cursor.skip(width * (type == 0 ? 1 : h.samples));
        continue;
      }
      final order = type >= 32 ? type - 31 : type - 8;
      if ((type < 8 || (type > 12 && type < 32)) || order > h.samples) {
        return null;
      }
      cursor.skip(order * width);
      if (type >= 32) {
        final bits = cursor.read(4) + 1;
        if (bits == 16) return null;
        cursor.skip(5 + order * bits);
      }
      final method = cursor.read(2);
      if (method > 1) return null;
      final partitions = 1 << cursor.read(4);
      if (h.samples % partitions != 0 || h.samples ~/ partitions < order) {
        return null;
      }
      final riceBits = 4 + method;
      for (var p = 0; p < partitions; p++) {
        final count = h.samples ~/ partitions - (p == 0 ? order : 0);
        final rice = cursor.read(riceBits);
        if (rice == (1 << riceBits) - 1) {
          cursor.skip(count * cursor.read(5));
          continue;
        }
        for (var i = 0; i < count; i++) {
          cursor.unary();
          cursor.skip(rice);
        }
      }
    }
    if (cursor.read((-cursor.pos) & 7) != 0) return null;
    final after = (cursor.pos >> 3) + 2;
    return _crc(bytes, start, after, width: 16, poly: 0x8005) == 0
        ? after
        : null;
  } on _EndOfBits {
    return null;
  }
}

final class _EndOfBits implements Exception {
  const _EndOfBits();
}

final class _Bits {
  _Bits(this.bytes, this.pos, this.limit);
  final Uint8List bytes;
  int pos;
  final int limit;
  void skip(int count) {
    if (count > limit - pos) throw const _EndOfBits();
    pos += count;
  }

  int read(int count) {
    if (count > limit - pos) throw const _EndOfBits();
    var result = 0;
    while (count > 0) {
      final left = 8 - (pos & 7);
      final n = math.min(count, left);
      result =
          (result << n) | ((bytes[pos >> 3] >> (left - n)) & ((1 << n) - 1));
      pos += n;
      count -= n;
    }
    return result;
  }

  int unary() {
    final start = pos;
    while (pos < limit) {
      final left = 8 - (pos & 7);
      final bits = bytes[pos >> 3] & ((1 << left) - 1);
      if (bits != 0) {
        skip(left - bits.bitLength + 1);
        return pos - start - 1;
      }
      skip(left);
    }
    throw const _EndOfBits();
  }
}
