import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../audio/controlled_pcm.dart';
import 'fixture/lx_fixture_wave.dart';
import 'lx_request_error.dart';
import '../domain/online_error.dart';
import '../network/source_tls_failure.dart';

const lxScriptUrlLimit = 2048;
const lxApiRedirectUrlLimit = 8192;
const lxWireTimeout = Duration(seconds: 6);
const lxScriptConnectTimeout = Duration(seconds: 3);
const _addressDelay = Duration(milliseconds: 250);
typedef LxWireResponse = ({
  int status,
  String reason,
  Map<String, List<String>> headers,
  LxWireBody body,
});

abstract interface class LxWireBody implements ControlledPcmRead {
  Future<String> readLine(int limit);
}

typedef LxWireOpen = Future<LxWireResponse> Function(
  Uri uri,
  String method,
  Map<String, String> headers,
  Uint8List? payload,
  PcmCancellation cancellation,
);

enum LxWireUse { managedHttps, scriptApi, scriptMedia, scriptDownload }

String? lxHost(String value, {bool allowPublicIp = false}) {
  final host = value.trim().toLowerCase();
  if (host.length > 253) return null;
  final ip = InternetAddress.tryParse(host);
  if (ip != null) {
    if (!allowPublicIp || !isPublicLxAddress(ip)) return null;
    // Use a single textual identity for pinning and the TLS-to-HTTP guard.
    final canonical = InternetAddress.fromRawAddress(ip.rawAddress).address
        .toLowerCase();
    return canonical == host ? host : null;
  }
  final labels = host.split('.');
  final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  if (labels.length < 2 ||
      !RegExp(r'^[a-z]').hasMatch(labels.last) ||
      !labels.every(label.hasMatch)) {
    return null;
  }
  return host;
}

/// Public script endpoints keep their declared scheme and valid TCP port. The
/// dialer separately checks DNS answers and pins the actual TCP peer per hop.
Uri? checkedLxUrl(
  Object? raw, {
  int limit = lxScriptUrlLimit,
  bool allowPublicIp = false,
}) {
  if (raw is! String ||
      raw.length > limit ||
      RegExp(r'[\x00-\x20\x7f\\]').hasMatch(raw)) {
    return null;
  }
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      !const {'http', 'https'}.contains(uri.scheme) ||
      uri.port < 1 ||
      uri.port > 65535 ||
      uri.authority.contains('@') ||
      uri.hasFragment ||
      lxHost(uri.host, allowPublicIp: allowPublicIp) != uri.host) {
    return null;
  }
  return uri;
}

/// Opens one checked hop. Keep the raw TCP socket until TLS setup finishes so
/// cancellation can also abandon a handshake that never responds.
Future<LxWireResponse> openLxWeb(
  Uri uri,
  String method,
  Map<String, String> headers,
  Uint8List? payload,
  PcmCancellation cancellation, {
  LxWireUse use = LxWireUse.managedHttps,
  Duration timeout = lxWireTimeout,
  Future<SecurityContext?> Function()? trustContext,
}) async {
  final scriptApi = use == LxWireUse.scriptApi;
  final isScript = use != LxWireUse.managedHttps;
  final urlLimit = scriptApi ? lxApiRedirectUrlLimit : lxScriptUrlLimit;
  if (checkedLxUrl(uri.toString(), limit: urlLimit, allowPublicIp: isScript) ==
          null ||
      (!isScript && uri.scheme != 'https')) {
    throw const LxRequestException(LxRequestFailure.apiAddress);
  }
  final stopping = PcmCancellation();
  final unlisten = cancellation.listen(stopping.cancel);
  var timedOut = false;
  var phase = LxRequestFailure.dns;
  final budget = Timer(timeout, () {
    timedOut = true;
    stopping.cancel();
  });
  LxSocketBody? body;
  try {
    stopping.check();
    final ip = InternetAddress.tryParse(uri.host);
    final addresses = ip == null
        ? await stopping.until(InternetAddress.lookup(uri.host))
        : [ip];
    phase = LxRequestFailure.connect;
    final raw = await connectLxPeer(addresses, uri.port, stopping, use: use);
    final closeRaw = stopping.listen(() => unawaited(raw.close()));
    try {
      stopping.check();
      final host = uri.host;
      RawSocket socket = raw;
      if (uri.scheme == 'https') {
        phase = LxRequestFailure.tls;
        final context = trustContext == null
            ? null
            : await stopping.until(trustContext());
        stopping.check();
        socket = await stopping.until(
          secureLxSocket(raw, host, context),
          discard: (late) => unawaited(late.close()),
        );
        if (stopping.cancelled) {
          unawaited(socket.close());
          stopping.check();
        }
      }
      body = LxSocketBody(socket, stopping, unlisten, timeout);
      phase = LxRequestFailure.response;
      final path = uri.path.isEmpty ? '/' : uri.path;
      final target = uri.hasQuery ? '$path?${uri.query}' : path;
      final encoding = scriptApi && !headers.containsKey('range')
          ? 'gzip'
          : 'identity';
      final request = StringBuffer('$method $target HTTP/1.1\r\n')
        ..write('Host: ${uri.authority}\r\n')
        ..write('Accept-Encoding: $encoding\r\n')
        ..write('Connection: close\r\n');
      for (final entry in headers.entries) {
        request.write('${entry.key}: ${entry.value}\r\n');
      }
      if (method != 'GET' && method != 'HEAD') {
        request.write('Content-Length: ${payload?.length ?? 0}\r\n');
      }
      request.write('\r\n');
      await body.send(ascii.encode(request.toString()));
      if (payload != null) await body.send(payload);
      final metadata = await body.readHeaders(use);
      stopping.check();
      return (
        status: metadata.status,
        reason: metadata.reason,
        headers: metadata.headers,
        body: body,
      );
    } catch (_) {
      unawaited(raw.close());
      rethrow;
    } finally {
      closeRaw();
    }
  } catch (error) {
    body?.close();
    unlisten();
    cancellation.check();
    if (error is OnlineException) rethrow;
    if (error is FixtureMediaException &&
        error.kind == FixtureMediaFailure.denied) {
      rethrow;
    }
    if (timedOut) throw const LxRequestException(LxRequestFailure.timeout);
    throw LxRequestException(phase);
  } finally {
    budget.cancel();
  }
}

/// Keep the original host for both SNI and chain/hostname verification even
/// though the underlying TCP peer is a pre-approved numeric address.
Future<RawSecureSocket> secureLxSocket(
  RawSocket raw,
  String host,
  SecurityContext? context,
) async {
  X509Certificate? rejected;
  try {
    return await RawSecureSocket.secure(
      raw,
      host: host,
      context: context,
      onBadCertificate: (cert) {
        rejected = cert;
        return false;
      },
    );
  } on HandshakeException catch (error) {
    final hint = SourceTlsFailure.fromHandshake(error, rejected: rejected).hint;
    if (hint == null) throw const LxRequestException(LxRequestFailure.tls);
    throw LxRequestException.certificate(hint);
  }
}

/// Backwards-compatible diagnostic vocabulary for an already rejected LX peer.
LxCertificateHint rejectedLxCertificateHint(
  HandshakeException error,
  X509Certificate cert,
  DateTime now,
) => SourceTlsFailure.fromHandshake(error, rejected: cert, now: now).hint!;

Future<RawSocket> _dial(
  InternetAddress address,
  int port,
  PcmCancellation scope,
) async {
  scope.check();
  final task = await scope.until(
    RawSocket.startConnect(address, port),
    discard: (late) {
      unawaited(
        late.socket.then<void>(
          (socket) => unawaited(socket.close()),
          onError: (Object _) {},
        ),
      );
      late.cancel();
    },
  );
  final detach = scope.listen(task.cancel);
  try {
    return await scope.until(
      task.socket,
      discard: (late) => unawaited(late.close()),
    );
  } finally {
    detach();
  }
}

/// Race TCP handshakes only. One checked peer receives TLS and the HTTP
/// request, even for a POST. Each redirect is checked independently. Never
/// retry a TLS failure. The request deadline still covers DNS and reads.
Future<RawSocket> connectLxPeer(
  List<InternetAddress> addresses,
  int port,
  PcmCancellation owner, {
  required LxWireUse use,
  Future<RawSocket> Function(InternetAddress, int, PcmCancellation) dial =
      _dial,
}) async {
  owner.check();
  final first = selectLxPublicAddress(addresses);
  final bounded = use == LxWireUse.scriptApi || use == LxWireUse.scriptMedia;
  final rest = addresses.where(
    (ip) => isPublicLxAddress(ip) && !_sameAddress(ip, first),
  );
  final alternate = bounded
      ? rest.where((ip) => ip.type != first.type).firstOrNull ??
            rest.firstOrNull
      : null;
  final work = PcmCancellation();
  final detach = owner.listen(work.cancel);
  final deadline = bounded ? Timer(lxScriptConnectTimeout, work.cancel) : null;
  final winner = Completer<RawSocket>();
  Timer? delayed;
  var pending = alternate == null ? 1 : 2;

  Future<void> start(InternetAddress target) async {
    if (work.cancelled || winner.isCompleted) return;
    RawSocket? socket;
    try {
      socket = await dial(target, port, work);
      if (work.cancelled || winner.isCompleted) return;
      if (!_sameAddress(socket.remoteAddress, target) ||
          socket.remotePort != port) {
        throw const LxRequestException(LxRequestFailure.privateAddress);
      }
      winner.complete(socket);
      socket = null;
    } on SocketException {
      if (work.cancelled || winner.isCompleted) return;
      if (--pending == 0) {
        winner.completeError(
          const LxRequestException(LxRequestFailure.connect),
        );
      } else if (delayed?.isActive == true) {
        delayed!.cancel();
        unawaited(start(alternate!));
      }
    } catch (error, stack) {
      if (!work.cancelled && !winner.isCompleted) {
        winner.completeError(error, stack);
      }
    } finally {
      if (socket != null) unawaited(socket.close());
    }
  }

  try {
    if (alternate != null) {
      delayed = Timer(_addressDelay, () => unawaited(start(alternate)));
    }
    unawaited(start(first));
    return await work.until(
      winner.future,
      discard: (late) => unawaited(late.close()),
    );
  } on PcmCancelled {
    owner.check();
    throw const LxRequestException(LxRequestFailure.connect);
  } finally {
    delayed?.cancel();
    deadline?.cancel();
    detach();
    work.cancel();
  }
}

InternetAddress selectLxPublicAddress(List<InternetAddress> addresses) {
  if (addresses.isEmpty || addresses.length > 32) {
    throw const LxRequestException(LxRequestFailure.privateAddress);
  }
  final public = addresses.where(isPublicLxAddress).toList(growable: false);
  if (public.isEmpty) {
    throw const LxRequestException(LxRequestFailure.privateAddress);
  }
  // Prefer a checked IPv4 address. An unusable alternative must never be
  // dialled, but must not hide an otherwise usable public DNS answer either.
  return public.firstWhere(
    (ip) => ip.type == InternetAddressType.IPv4,
    orElse: () => public.first,
  );
}

bool isPublicLxAddress(InternetAddress address) {
  final bytes = address.rawAddress;
  if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
    return false;
  }
  if (bytes.length == 4 && address.type == InternetAddressType.IPv4) {
    final [a, b, c, _] = bytes;
    return !(a == 0 ||
        a == 10 ||
        a == 127 ||
        a >= 224 ||
        (a == 100 && b >= 64 && b <= 127) ||
        (a == 169 && b == 254) ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 &&
            (b == 168 ||
                (b == 0 && (c == 0 || c == 2)) ||
                (b == 88 && c == 99))) ||
        (a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) ||
        (a == 203 && b == 0 && c == 113));
  }
  if (bytes.length != 16 || address.type != InternetAddressType.IPv6) {
    return false;
  }
  return (bytes[0] & 0xe0) == 0x20 &&
      !(bytes[0] == 0x20 &&
          bytes[1] == 0x01 &&
          (bytes[2] < 2 || (bytes[2] == 0x0d && bytes[3] == 0xb8))) &&
      !(bytes[0] == 0x20 && bytes[1] == 0x02) &&
      !(bytes[0] == 0x3f && bytes[1] == 0xff && bytes[2] < 0x10) &&
      !address.address.contains('%');
}

bool _sameAddress(InternetAddress a, InternetAddress b) {
  final x = a.rawAddress;
  final y = b.rawAddress;
  if (x.length != y.length) return false;
  for (var i = 0; i < x.length; i++) {
    if (x[i] != y[i]) return false;
  }
  return true;
}

typedef LxResponseHeaders = ({
  int status,
  String reason,
  Map<String, List<String>> headers,
});

// Read HTTP/1.1 headers and raw body bytes with backpressure.
final class LxSocketBody implements LxWireBody {
  LxSocketBody(this._socket, this._scope, this._unlisten, this._readTimeout)
    : _events = StreamIterator(_socket) {
    _removeCancel = _scope.listen(close);
  }

  final Duration _readTimeout;
  final RawSocket _socket;
  final PcmCancellation _scope;
  final void Function() _unlisten;
  final StreamIterator<RawSocketEvent> _events;
  late final void Function() _removeCancel;
  Uint8List _remaining = Uint8List(0);
  bool _closed = false;
  bool _ended = false;

  Future<void> send(List<int> bytes) async {
    _socket.readEventsEnabled = false;
    var offset = 0;
    while (offset < bytes.length) {
      _scope.check();
      offset += _socket.write(bytes, offset);
      if (offset < bytes.length) {
        _socket.writeEventsEnabled = true;
        if (!await _next()) {
          throw const FixtureMediaException(FixtureMediaFailure.transport);
        }
      }
    }
    _socket.writeEventsEnabled = false;
    _socket.readEventsEnabled = true;
  }

  Future<LxResponseHeaders> readHeaders(LxWireUse use) async {
    final script = use == LxWireUse.scriptApi || use == LxWireUse.scriptMedia;
    final locationLimit = use == LxWireUse.scriptApi
        ? lxApiRedirectUrlLimit
        : lxScriptUrlLimit;
    var remaining = 16 * 1024, interim = 0, fields = 64;
    final bytes = <int>[];
    for (;;) {
      final part = await _receive(1024);
      if (part.isEmpty) {
        throw const FixtureMediaException(FixtureMediaFailure.transport);
      }
      for (var i = 0; i < part.length; i++) {
        if (remaining-- <= 0) {
          throw const FixtureMediaException(FixtureMediaFailure.transport);
        }
        bytes.add(part[i]);
        final end = bytes.length;
        if (end >= 4 &&
            bytes[end - 4] == 13 &&
            bytes[end - 3] == 10 &&
            bytes[end - 2] == 13 &&
            bytes[end - 1] == 10) {
          final block = _parseHeaders(
            bytes.sublist(0, end - 4),
            locationLimit,
            script,
          );
          for (final field in block.headers.values) {
            fields -= field.length;
          }
          if (fields < 0) {
            throw const FixtureMediaException(FixtureMediaFailure.transport);
          }
          if (script && block.status < 200) {
            // Some CDNs send Early Hints in the same read as the response.
            // Share the byte, field and time limits across all blocks.
            if (++interim > 4 ||
                !const {100, 102, 103}.contains(block.status) ||
                block.headers.containsKey('content-length') ||
                block.headers.containsKey('transfer-encoding')) {
              throw const FixtureMediaException(FixtureMediaFailure.transport);
            }
            bytes.clear();
            continue;
          }
          _remaining = Uint8List.sublistView(part, i + 1);
          return block;
        }
      }
    }
  }

  @override
  Future<Uint8List> read(int maximum) async {
    _scope.check();
    if (_closed || maximum < 1 || maximum > 32 * 1024) {
      throw const FixtureMediaException(FixtureMediaFailure.transport);
    }
    if (_remaining.isNotEmpty) {
      final amount = maximum < _remaining.length ? maximum : _remaining.length;
      final bytes = Uint8List.sublistView(_remaining, 0, amount);
      _remaining = Uint8List.sublistView(_remaining, amount);
      return bytes;
    }
    final timer = Timer(_readTimeout, _scope.cancel);
    try {
      return await _receive(maximum);
    } on PcmCancelled {
      throw const LxRequestException(LxRequestFailure.timeout);
    } on SocketException {
      throw const LxRequestException(LxRequestFailure.response);
    } finally {
      timer.cancel();
    }
  }

  Future<Uint8List> _receive(int count) async {
    for (;;) {
      _scope.check();
      final bytes = _socket.read(count);
      if (bytes != null && bytes.isNotEmpty) return bytes;
      if (!await _next()) return Uint8List(0);
    }
  }

  @override
  Future<String> readLine(int limit) async {
    final line = <int>[];
    while (line.length < limit) {
      final next = await read(1);
      if (next.isEmpty) throw const FormatException('Truncated HTTP line');
      final code = next.single;
      if (code == 13) {
        final end = await read(1);
        if (end.length != 1 || end.single != 10) {
          throw const FormatException('Invalid HTTP line');
        }
        return ascii.decode(line);
      }
      if (code < 32 || code > 126) {
        throw const FormatException('Invalid HTTP line');
      }
      line.add(code);
    }
    throw const FormatException('Oversized HTTP line');
  }

  Future<bool> _next() async {
    if (_ended || _closed || !await _scope.until(_events.moveNext())) {
      return false;
    }
    _scope.check();
    final event = _events.current;
    _ended =
        event == RawSocketEvent.closed || event == RawSocketEvent.readClosed;
    return !_ended;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _removeCancel();
    _unlisten();
    _scope.cancel();
    unawaited(_events.cancel());
    unawaited(_socket.close());
    _remaining = Uint8List(0);
  }
}

final _statusLine = RegExp(r'^HTTP/1\.([01]) ([1-5]\d\d)(?: ([\x20-\x7e]*))?$');
final _fieldName = RegExp(r"^[!#$%&'*+.^_`|~0-9a-zA-Z-]+$");
final _managedFieldName = RegExp(r'^[a-zA-Z0-9-]+$');

LxResponseHeaders _parseHeaders(
  List<int> bytes,
  int locationLimit,
  bool script,
) {
  if (bytes.any(
    (byte) =>
        byte > 126 || (byte < 32 && byte != 13 && byte != 10 && byte != 9),
  )) {
    throw const FixtureMediaException(FixtureMediaFailure.transport);
  }
  final lines = ascii.decode(bytes).split('\r\n');
  final status = _statusLine.firstMatch(lines.first);
  if (status == null || (!script && status[1] != '1') || lines.length > 65) {
    throw const FixtureMediaException(FixtureMediaFailure.transport);
  }
  final headers = <String, List<String>>{};
  for (final line in lines.skip(1)) {
    final colon = line.indexOf(':');
    if (colon < 1 ||
        !(script ? _fieldName : _managedFieldName).hasMatch(
          line.substring(0, colon),
        )) {
      throw const FixtureMediaException(FixtureMediaFailure.transport);
    }
    final value = line.substring(colon + 1).trim();
    final name = line.substring(0, colon).toLowerCase();
    if (value.length > (name == 'location' ? locationLimit : 2048) ||
        (status[1] == '0' && name == 'transfer-encoding') ||
        RegExp(r'[\r\n]').hasMatch(line)) {
      throw const FixtureMediaException(FixtureMediaFailure.transport);
    }
    (headers[name] ??= []).add(value);
  }
  return (
    status: int.parse(status[2]!),
    reason: status[3] ?? '',
    headers: headers,
  );
}
