import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

const _channel = MethodChannel('motif/source_trust');
String? _installedPem;
SecurityContext? _sourceContext;

/// Android's raw Dart TLS reads the system CA directory, not AndroidCAStore's
/// user anchors. Take a fresh snapshot per checked hop, including Range and
/// redirects: removal affects new connections, never a global SecurityContext.
Future<SecurityContext?> androidSourceTlsContext() async {
  List<Uint8List>? roots;
  try {
    roots = await _channel.invokeListMethod<Uint8List>('userRoots');
  } on MissingPluginException {
    // Fall back to the default trust store, not the previous snapshot.
  } on PlatformException {
    // As above if the OS store is temporarily unavailable.
  }
  if (roots == null || roots.isEmpty) {
    _sourceContext = null;
    _installedPem = null;
    return null;
  }
  final pem = StringBuffer();
  for (final der in roots) {
    pem.writeln('-----BEGIN CERTIFICATE-----');
    pem.writeln(base64Encode(der));
    pem.writeln('-----END CERTIFICATE-----');
  }
  // Reuse the TLS context (and anonymous HTTP pool) only for the exact same
  // anchors. Re-query the OS above even if the previous request was recent.
  final snapshot = pem.toString();
  if (snapshot != _installedPem) {
    _sourceContext = SecurityContext(withTrustedRoots: true)
      ..setTrustedCertificatesBytes(ascii.encode(snapshot));
    _installedPem = snapshot;
  }
  return _sourceContext;
}
