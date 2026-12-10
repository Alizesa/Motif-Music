import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../domain/online_error.dart';

const _channel = MethodChannel('motif/source_trust');
const _unavailable = OnlineException(OnlineErrorKind.trustStoreUnavailable);
typedef _Snapshot = ({String revision, SecurityContext context});
_Snapshot? _current;
int _started = 0, _settled = 0;

/// For anonymous/managed source connections only. Use AndroidCAStore as the
/// authority instead of assuming Dart's raw APEX/system directory is identical
/// to the active profile. Never add the peer, or reuse a removed anchor.
Future<SecurityContext> androidSourceTlsContext() async {
  final previous = _current, sequence = ++_started;
  try {
    final reply = await _channel.invokeMethod<Object?>(
      'sourceAnchors',
      previous?.revision,
    );
    if (sequence < _settled) return _current?.context ?? (throw _unavailable);
    if (reply is! Map) throw _unavailable;
    final revision = reply['revision'];
    if (revision is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(revision)) {
      throw _unavailable;
    }
    if (!reply.containsKey('roots')) {
      if (previous == null || previous.revision != revision) throw _unavailable;
      _current = previous;
    } else {
      final roots = reply['roots'];
      if (roots is! List) throw _unavailable;
      final pem = StringBuffer();
      for (final der in roots) {
        if (der is! Uint8List || der.isEmpty) throw _unavailable;
        pem.writeln('-----BEGIN CERTIFICATE-----');
        final text = base64Encode(der);
        for (var at = 0; at < text.length; at += 64) {
          pem.writeln(text.substring(at, (at + 64).clamp(0, text.length)));
        }
        pem.writeln('-----END CERTIFICATE-----');
      }
      // This is a complete snapshot. Adding default roots back here could
      // silently restore a CA the Android user explicitly disabled.
      final context = SecurityContext(withTrustedRoots: false);
      if (roots.isNotEmpty) {
        context.setTrustedCertificatesBytes(ascii.encode(pem.toString()));
      }
      _current = (revision: revision, context: context);
    }
    _settled = sequence;
    return _current!.context;
  } on Exception {
    if (sequence < _settled) return _current?.context ?? (throw _unavailable);
    _settled = sequence;
    _current = null;
    // A failed store read is not an invalid server certificate. Don't use a
    // previous snapshot or switch to a broader store when the OS can't answer.
    throw _unavailable;
  }
}
