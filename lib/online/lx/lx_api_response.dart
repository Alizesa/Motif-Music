import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../domain/online_error.dart';
import 'lx_http_connection.dart';
import 'lx_request_error.dart';

bool _noBody(String method, int status) =>
    method == 'HEAD' || status == 204 || status == 304;

/// LX Mobile reads a JSON-or-text entity (or bytes for binary), not an audio
/// stream or a fabricated URL. OkHttp transparently removes gzip metadata.
Future<Map<String, Object?>> decodeLxApiReply(
  LxWireResponse reply,
  String method, {
  required int maximum,
  required bool binary,
  required bool desktopBytes,
}) async {
  LxApiReplyException invalid(LxApiReplyIssue issue) =>
      LxApiReplyException(issue, status: reply.status);
  final encodings = reply.headers['content-encoding'];
  final hasBody = !_noBody(method, reply.status);
  final encoding = encodings == null || !hasBody
      ? 'identity'
      : encodings.singleOrNull?.toLowerCase();
  final compressed = encoding == 'gzip';
  if (!compressed && encoding != 'identity') {
    throw invalid(LxApiReplyIssue.contentEncoding);
  }
  final entityLimit = desktopBytes && !binary ? 256 * 1024 : maximum;
  Uint8List bytes;
  try {
    bytes = await readLxResponseBody(
      reply,
      method,
      maximum: compressed ? maximum : entityLimit,
      onInvalid: invalid,
    );
  } on FormatException {
    throw invalid(LxApiReplyIssue.bodyFraming);
  }
  if (compressed) bytes = _gunzip(bytes, entityLimit, reply.status);
  Object? body;
  if (!binary) {
    final text = desktopBytes
        ? utf8.decode(bytes, allowMalformed: true)
        : _mobileText(bytes, reply.headers['content-type']?.singleOrNull);
    try {
      body = jsonDecode(text);
    } on FormatException {
      body = text;
    }
  }
  return {
    'statusCode': reply.status,
    'statusMessage': reply.reason,
    'headers': {
      for (final e in reply.headers.entries)
        if (!const {
              'set-cookie',
              'set-cookie2',
              'www-authenticate',
              'proxy-authenticate',
            }.contains(e.key) &&
            !(compressed &&
                (e.key == 'content-encoding' || e.key == 'content-length')))
          e.key: e.value.join(', '),
    },
    'body': body,
    if (binary || desktopBytes) '_rawBase64': base64Encode(bytes),
    if (binary) '_binary': true,
    if (desktopBytes) '_desktop': true,
  };
}

final _charset = RegExp(
  r'''(?:^|;)\s*charset\s*=\s*["']?([a-z0-9_-]+)''',
  caseSensitive: false,
);

// LX mobile calls FileReader.readAsText before trying JSON. A byte order
// mark takes precedence. Unknown encodings retain the UTF-8 fallback.
String _mobileText(Uint8List bytes, String? type) {
  final name = _charset.firstMatch(type ?? '')?[1]?.toLowerCase();
  final bom = bytes.length < 2
      ? null
      : ByteData.sublistView(bytes).getUint16(0);
  if (bom == 0xefbb && bytes.length >= 3 && bytes[2] == 0xbf) {
    return utf8.decode(bytes, allowMalformed: true);
  }
  final order = switch (bom) {
    0xfffe => Endian.little,
    0xfeff => Endian.big,
    _ => switch (name) {
      'utf-16le' || 'utf16le' || 'utf-16' || 'utf16' => Endian.little,
      'utf-16be' || 'utf16be' => Endian.big,
      _ => null,
    },
  };
  if (order == null) {
    if (const {'iso-8859-1', 'iso8859-1', 'latin1', 'latin-1'}.contains(name)) {
      return latin1.decode(bytes);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }
  final data = ByteData.sublistView(bytes);
  var start = bom == 0xfffe || bom == 0xfeff ? 2 : 0;
  final units = Uint16List((bytes.length - start + 1) ~/ 2);
  for (var i = 0; i < units.length; i++, start += 2) {
    units[i] = start + 1 < bytes.length ? data.getUint16(start, order) : 0xfffd;
  }
  return String.fromCharCodes(units);
}

/// Do not use gzip.decode(): that allocates all output, and the Dart zlib
/// decoder can return a prefix on truncated input. Check a complete member.
Uint8List _gunzip(Uint8List wire, int limit, int status) {
  final invalid = LxApiReplyException(
    LxApiReplyIssue.invalidGzip,
    status: status,
  );
  if (wire.length < 18 ||
      wire[0] != 0x1f ||
      wire[1] != 0x8b ||
      wire[2] != 8 ||
      (wire[3] & 0xe0) != 0) {
    throw invalid;
  }
  final sink = _LimitedSink(limit, status);
  try {
    gzip.decoder.startChunkedConversion(sink)
      ..add(wire)
      ..close();
  } on FormatException {
    throw invalid;
  }
  final bytes = sink.buffer.takeBytes();
  final trailer = ByteData.sublistView(wire, wire.length - 8);
  if (trailer.getUint32(4, Endian.little) != bytes.length) throw invalid;
  var crc = 0xffffffff;
  for (final b in bytes) {
    crc = _crcTable[(crc ^ b) & 255] ^ (crc >>> 8);
  }
  if (trailer.getUint32(0, Endian.little) != (crc ^ 0xffffffff)) throw invalid;
  return bytes;
}

final _crcTable = Uint32List.fromList(
  List.generate(256, (i) {
    var v = i;
    for (var n = 0; n < 8; n++) {
      v = (v >>> 1) ^ ((v & 1) == 0 ? 0 : 0xedb88320);
    }
    return v;
  }),
);

final class _LimitedSink extends ByteConversionSink {
  _LimitedSink(this.limit, this.status);
  final int limit, status;
  final buffer = BytesBuilder(copy: false);
  @override
  void add(List<int> chunk) {
    if (chunk.length > limit - buffer.length) {
      throw LxApiReplyException(LxApiReplyIssue.bodyLimit, status: status);
    }
    buffer.add(chunk);
  }

  @override
  void close() {}
}

/// Bounded HTTP framing shared with the anonymous platform catalogs. Their
/// errors keep their existing category; only script API replies are recoverable.
Future<Uint8List> readLxResponseBody(
  LxWireResponse reply,
  String method, {
  required int maximum,
  OnlineException Function(LxApiReplyIssue)? onInvalid,
}) async {
  if (_noBody(method, reply.status)) return Uint8List(0);
  Never reject(LxApiReplyIssue issue) =>
      throw onInvalid?.call(issue) ??
          const OnlineException(OnlineErrorKind.malformedResponse);
  final body = reply.body,
      transferred = reply.headers['transfer-encoding'],
      lengths = reply.headers['content-length'];
  final buffer = BytesBuilder(copy: false);
  Future<void> readCount(int size) async {
    if (size > maximum - buffer.length) reject(LxApiReplyIssue.bodyLimit);
    while (size > 0) {
      final part = await body.read(size.clamp(1, 8192));
      if (part.isEmpty) reject(LxApiReplyIssue.truncatedBody);
      buffer.add(part);
      size -= part.length;
    }
  }

  if (transferred != null) {
    if (lengths != null ||
        transferred.length != 1 ||
        transferred.single.toLowerCase() != 'chunked') {
      reject(LxApiReplyIssue.bodyFraming);
    }
    while (true) {
      final digits = (await body.readLine(256)).split(';').first;
      if (!RegExp(r'^[0-9a-fA-F]{1,8}$').hasMatch(digits)) {
        reject(LxApiReplyIssue.bodyFraming);
      }
      final size = int.parse(digits, radix: 16);
      if (size == 0) {
        // Consume (but do not forward) a bounded trailer section up to the final CRLF.
        var left = 2048;
        while (true) {
          if (left < 2) reject(LxApiReplyIssue.bodyFraming);
          final line = await body.readLine(left);
          if (line.isEmpty) break;
          left -= line.length + 2;
        }
        break;
      }
      await readCount(size);
      if ((await body.readLine(2)).isNotEmpty) {
        reject(LxApiReplyIssue.bodyFraming);
      }
    }
  } else if (lengths != null) {
    if (lengths.length != 1 ||
        !RegExp(r'^\d{1,18}$').hasMatch(lengths.single)) {
      reject(LxApiReplyIssue.bodyFraming);
    }
    await readCount(int.parse(lengths.single));
  } else {
    while (true) {
      final part = await body.read(
        (maximum - buffer.length + 1).clamp(1, 8192),
      );
      if (part.isEmpty) break;
      if (part.length > maximum - buffer.length) {
        reject(LxApiReplyIssue.bodyLimit);
      }
      buffer.add(part);
    }
  }
  return buffer.takeBytes();
}
