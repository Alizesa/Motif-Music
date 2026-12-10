import '../domain/online_error.dart';
import '../network/source_tls_failure.dart';

enum LxRequestFailure {
  apiAddress,
  mediaAddress,
  privateAddress,
  headers,
  method,
  body,
  dns,
  connect,
  tls,
  certificate,
  upgradedBackendUnavailable,
  response,
  timeout,
  scriptTimeout,
  scriptCancelled,
}

/// Evidence from an already rejected handshake, not an alternative validator.
typedef LxCertificateHint = SourceCertificateHint;

/// Fixed reasons only: never include request URLs, header values or bodies.
final class LxRequestException extends OnlineException {
  const LxRequestException(this.reason)
    : certificateHint = null,
      super(
        reason == LxRequestFailure.upgradedBackendUnavailable
            ? OnlineErrorKind.unavailable
            : reason == LxRequestFailure.dns ||
                  reason == LxRequestFailure.connect ||
                  reason == LxRequestFailure.tls ||
                  reason == LxRequestFailure.certificate ||
                  reason == LxRequestFailure.response ||
                  reason == LxRequestFailure.timeout ||
                  reason == LxRequestFailure.scriptTimeout
            ? OnlineErrorKind.transport
            : reason == LxRequestFailure.headers ||
                  reason == LxRequestFailure.method ||
                  reason == LxRequestFailure.body
            ? OnlineErrorKind.unsupportedRequest
            : reason == LxRequestFailure.scriptCancelled
            ? OnlineErrorKind.operationRejected
            : OnlineErrorKind.rejected,
      );

  const LxRequestException.certificate(LxCertificateHint hint)
    : certificateHint = hint,
      reason = LxRequestFailure.certificate,
      super(OnlineErrorKind.transport);

  final LxCertificateHint? certificateHint;
  final LxRequestFailure reason;
  bool get isTlsFailure =>
      reason == LxRequestFailure.tls || reason == LxRequestFailure.certificate;

  @override
  String toString() => switch (reason) {
    LxRequestFailure.apiAddress => '音源取址请求的地址不受支持，已拦截该请求。',
    LxRequestFailure.mediaAddress => '音源返回的音频地址不受支持，已停止请求。',
    LxRequestFailure.privateAddress => '音源请求指向非公网地址，已停止继续请求。',
    LxRequestFailure.headers => '音源使用了当前不支持的请求头，请换一个音源。',
    LxRequestFailure.method => '音源使用了当前不支持的请求方法，请换一个音源。',
    LxRequestFailure.body => '音源使用了当前不支持的请求内容，请换一个音源。',
    LxRequestFailure.dns => '音源域名解析失败，请检查网络后重试。',
    LxRequestFailure.connect => '无法连接音源服务器，请稍后重试。',
    LxRequestFailure.tls => '未能与音源建立 HTTPS 连接，请检查网络后重试。',
    LxRequestFailure.upgradedBackendUnavailable =>
      '音源的 HTTP 后端升级 HTTPS 后证书链不受信任，未能取得合格的独立 HTTPS 地址。',
    LxRequestFailure.certificate =>
      '音源：${certificateFailureMessage(certificateHint ?? SourceCertificateHint.unknown)}',
    LxRequestFailure.response => '音源连接在返回数据时中断，请稍后重试。',
    LxRequestFailure.timeout => '音源服务器响应超时，请稍后重试。',
    LxRequestFailure.scriptCancelled => '音源已取消本次取址。',
    LxRequestFailure.scriptTimeout => '音源取址等待超时，请稍后重试。',
  };
}

/// Only a candidate failure permits advancing to another selected source.
/// Authorization, network policy, cooldowns and cancellation are terminal.
bool canTryNextSource(OnlineException error) {
  if (error is LxRequestException &&
      (error.isTlsFailure ||
          const {
            LxRequestFailure.apiAddress,
            LxRequestFailure.mediaAddress,
            LxRequestFailure.privateAddress,
            LxRequestFailure.headers,
          }.contains(error.reason))) {
    return false;
  }
  return const {
    OnlineErrorKind.unavailable,
    OnlineErrorKind.unsupported,
    OnlineErrorKind.unsupportedQuality,
    OnlineErrorKind.unsupportedFormat,
    OnlineErrorKind.unsupportedRequest,
    OnlineErrorKind.scriptFailed,
    OnlineErrorKind.transport,
  }.contains(error.kind);
}
