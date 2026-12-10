import '../../network/source_tls_failure.dart';

enum QqAuthErrorKind {
  transport,
  tls,
  certificate,
  timeout,
  malformed,
  rejected,
  expired,
  invalidCode,
  rateLimited,
  unbound,
  disabled,
  cancelled,
  storage,
}

enum QqAuthStage {
  qrCode('获取二维码'),
  scan('扫码确认'),
  signature('授权票据'),
  oauthSession('授权会话'),
  authorization('账号授权'),
  exchange('音乐登录');

  const QqAuthStage(this.label);
  final String label;
}

enum QqAuthReason {
  redirectMissing('授权响应未返回跳转'),
  redirectInvalid('授权跳转地址异常'),
  stateMismatch('授权状态不一致'),
  codeMissing('授权回跳未返回凭据'),
  redirectLoop('授权跳转循环'),
  redirectLimit('授权跳转次数过多');

  const QqAuthReason(this.label);
  final String label;
}

class QqAuthException implements Exception {
  const QqAuthException(
    this.kind, {
    this.apiCode,
    this.httpStatus,
    this.stage,
    this.certificateHint,
    this.reason,
  });
  QqAuthException.secure(SourceTlsFailure failure)
    : this(
        failure.hint == null
            ? QqAuthErrorKind.tls
            : QqAuthErrorKind.certificate,
        certificateHint: failure.hint,
      );
  final SourceCertificateHint? certificateHint;
  SourceTlsFailure? get secureFailure => switch (kind) {
    QqAuthErrorKind.tls => const SourceTlsFailure(null),
    QqAuthErrorKind.certificate => SourceTlsFailure(
      certificateHint ?? SourceCertificateHint.unknown,
    ),
    _ => null,
  };
  final QqAuthErrorKind kind;
  final int? apiCode;
  final int? httpStatus;
  final QqAuthStage? stage;
  final QqAuthReason? reason;

  QqAuthException atStage(QqAuthStage value) => QqAuthException(
    kind,
    apiCode: apiCode,
    httpStatus: httpStatus,
    stage: stage ?? value,
    certificateHint: certificateHint,
    reason: reason,
  );

  @override
  String toString() {
    final message = switch (kind) {
      QqAuthErrorKind.transport || QqAuthErrorKind.timeout => '登录服务暂时无法连接，请重试。',
      QqAuthErrorKind.tls || QqAuthErrorKind.certificate =>
        secureFailure?.toString() ?? '登录服务的 HTTPS 验证失败。',
      QqAuthErrorKind.malformed => '登录服务返回的信息不完整，请重试。',
      QqAuthErrorKind.rejected => 'QQ 音乐拒绝了登录请求，请重试。',
      QqAuthErrorKind.expired => '登录信息已过期，请重新登录。',
      QqAuthErrorKind.invalidCode => '验证码不正确，请重新输入。',
      QqAuthErrorKind.rateLimited => '请求过于频繁，请稍后再试。',
      QqAuthErrorKind.unbound => '该账号尚未绑定 QQ 音乐。',
      QqAuthErrorKind.disabled => '该账号当前无法登录。',
      QqAuthErrorKind.cancelled => '登录操作已取消。',
      QqAuthErrorKind.storage => '无法访问安全登录存储，请重试。',
    };
    final details = [
      if (stage != null) stage!.label,
      if (httpStatus != null) 'HTTP $httpStatus',
      if (apiCode != null) '错误码 $apiCode',
      if (reason != null) reason!.label,
    ];
    return details.isEmpty ? message : '$message（${details.join('，')}）';
  }
}

QqAuthException qqLoginFailure(int code) => QqAuthException(switch (code) {
  1000 || 104400 || 104401 || 301 => QqAuthErrorKind.expired,
  20271 => QqAuthErrorKind.invalidCode,
  100001 || 104604 => QqAuthErrorKind.rateLimited,
  20274 => QqAuthErrorKind.unbound,
  20272 || 20277 || 20278 || 20450 || 20279 => QqAuthErrorKind.disabled,
  _ => QqAuthErrorKind.rejected,
}, apiCode: code);
