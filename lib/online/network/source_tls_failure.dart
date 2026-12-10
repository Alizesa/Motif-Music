import 'dart:io';

import '../domain/online_error.dart';

/// A classification of a failed handshake, never a certificate validator.
enum SourceCertificateHint {
  expired,
  notYetValid,
  hostnameMismatch,
  untrustedIssuer,
  unknown,
}

String certificateFailureMessage(SourceCertificateHint hint) => switch (hint) {
  SourceCertificateHint.expired => '证书链中有证书已过期。请核对设备日期；日期正确时需由服务方更新证书。',
  SourceCertificateHint.notYetValid => '证书尚未生效。请核对设备日期及服务端证书。',
  SourceCertificateHint.hostnameMismatch => '证书与请求的域名不匹配，已停止连接。',
  SourceCertificateHint.untrustedIssuer => '无法建立受信任的证书链，请服务方核对中间证书及签发机构。',
  SourceCertificateHint.unknown => '服务器证书未通过验证，已停止连接。',
};

final class SourceTlsFailure extends OnlineException {
  const SourceTlsFailure(this.hint)
    : super(hint == null ? OnlineErrorKind.tls : OnlineErrorKind.certificate);
  factory SourceTlsFailure.fromHandshake(
    HandshakeException error, {
    X509Certificate? rejected,
    DateTime? now,
  }) => SourceTlsFailure(_hint(error, rejected, now ?? DateTime.now()));
  final SourceCertificateHint? hint;
  // A manual retry rechecks the peer after the service or the device trust
  // store changes. A failure is still terminal for the current operation.
  @override
  bool get cacheFailure => false;
  @override
  String toString() =>
      hint == null ? super.toString() : certificateFailureMessage(hint!);
}

final _nativeVerifyFailure = RegExp(
  r'\bCERTIFICATE_VERIFY_FAILED\b',
  caseSensitive: false,
);

// Match only the TLS library's explicit verification reason. Native text may
// contain paths or host names: never save it or parse a subject/CN as a SAN.
final _verificationReason = RegExp(
  r'\bCERTIFICATE_VERIFY_FAILED:[ \t]*([a-z -]+)(?=[(\r\n]|$)',
  caseSensitive: false,
);
SourceCertificateHint? _hint(
  HandshakeException error,
  X509Certificate? cert,
  DateTime now,
) {
  var failedVerification = cert != null;
  for (final message in [error.osError?.message, error.message]) {
    if (message == null || message.length > 4096) continue;
    if (_nativeVerifyFailure.hasMatch(message)) failedVerification = true;
    final reason = _verificationReason
        .firstMatch(message)?[1]
        ?.trim()
        .toLowerCase();
    switch (reason) {
      case 'certificate has expired':
        return SourceCertificateHint.expired;
      case 'certificate is not yet valid':
        return SourceCertificateHint.notYetValid;
      case 'hostname mismatch' || 'ip address mismatch':
        return SourceCertificateHint.hostnameMismatch;
      case 'unable to get local issuer certificate' ||
          'unable to get issuer certificate' ||
          'unable to verify the first certificate' ||
          'self signed certificate' ||
          'self-signed certificate' ||
          'self signed certificate in certificate chain' ||
          'self-signed certificate in certificate chain' ||
          'certificate not trusted':
        return SourceCertificateHint.untrustedIssuer;
    }
  }
  // Some backends report only a generic rejection. The presented cert's
  // dates can establish a time-window problem, but not a trust/hostname cause.
  if (!failedVerification) return null;
  if (cert == null) return SourceCertificateHint.unknown;
  try {
    if (now.isBefore(cert.startValidity)) {
      return SourceCertificateHint.notYetValid;
    }
    if (now.isAfter(cert.endValidity)) return SourceCertificateHint.expired;
  } catch (_) {
    // Introspection must never replace the original certificate denial.
  }
  return SourceCertificateHint.unknown;
}
