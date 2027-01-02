import '../domain/online_error.dart';
import '../network/source_tls_failure.dart';
import 'lx_music_platform.dart';

/// A failed custom playback candidate, after the selecting owner stayed active.
/// The cause remains available to diagnostics; downloads and account requests
/// never acquire this permission to advance to an independent selected source.
final class LxPlaybackCandidateFailure extends OnlineException {
  LxPlaybackCandidateFailure(this.cause, {this.stopScript = false})
    : super(
        stopScript ? OnlineErrorKind.scriptFailed : cause.kind,
        retryAt: cause.retryAt,
      );

  final OnlineException cause;

  /// A transport policy refusal cancels the script's peers and retires that
  /// script for this selection. Its cause remains the diagnostic/UI evidence.
  final bool stopScript;

  @override
  String toString() => cause.toString();
}

/// Refusing one catalog endpoint must not disable other playback platforms.
/// Its own rate limit still applies to every script and explicit retry.
final class LxPlatformCatalogFailure extends OnlineException {
  LxPlatformCatalogFailure(this.platform, this.cause)
    : super(cause.kind, retryAt: cause.retryAt);

  final LxPlatform platform;
  final OnlineException cause;

  @override
  String toString() => cause.toString();
}

/// Call only at a custom playback boundary after checking owner cancellation.
/// A rejected URL/request stays rejected; only an independent candidate may run.
OnlineException lxPlaybackCandidateFailure(OnlineException error) {
  if (error is LxPlaybackCandidateFailure ||
      error is LxPlatformCatalogFailure) {
    return error;
  }
  if (error is LxRequestException &&
      error.reason == LxRequestFailure.privateAddress) {
    return LxPlaybackCandidateFailure(error, stopScript: true);
  }
  // Subclasses can represent an exhausted preload budget rather than bad
  // media. Only the plain script/media rejection carries this local meaning.
  if (error.runtimeType == OnlineException &&
          error.kind == OnlineErrorKind.operationRejected ||
      error is LxRequestException &&
          const {
            LxRequestFailure.apiAddress,
            LxRequestFailure.mediaAddress,
            LxRequestFailure.headers,
            LxRequestFailure.method,
            LxRequestFailure.body,
            LxRequestFailure.scriptCancelled,
          }.contains(error.reason)) {
    return LxPlaybackCandidateFailure(error);
  }
  return error;
}

final class LxExpiredMediaAddress extends OnlineException {
  const LxExpiredMediaAddress() : super(OnlineErrorKind.unavailable);
}

/// A media server returned 5xx. The address may still work on a later play.
final class LxMediaServerFailure extends OnlineException {
  const LxMediaServerFailure() : super(OnlineErrorKind.transport);
}

/// A range response was insufficient to authenticate this representation.
final class LxInconclusiveRange extends OnlineException {
  const LxInconclusiveRange() : super(OnlineErrorKind.unsupportedFormat);
  const LxInconclusiveRange.qq() : super(OnlineErrorKind.malformedResponse);
}

/// Problems with one server reply, never a permission to follow a refused hop.
/// These are callback failures; don't cancel the other requests of the script.
enum LxApiReplyIssue {
  redirectAmbiguous,
  redirectLength,
  redirectSyntax,
  redirectHost,
  redirectPort,
  redirectCredentials,
  redirectLimit,
  contentEncoding,
  invalidGzip,
  bodyFraming,
  truncatedBody,
  bodyLimit,
  frameLimit,
  invalidReply,
}

final class LxApiReplyException extends OnlineException {
  const LxApiReplyException(this.issue, {this.status})
    : super(OnlineErrorKind.unavailable);
  final LxApiReplyIssue issue;
  final int? status;

  @override
  String toString() => switch (issue) {
    LxApiReplyIssue.redirectLimit => '音源取址接口的跳转次数过多。',
    LxApiReplyIssue.redirectAmbiguous ||
    LxApiReplyIssue.redirectLength ||
    LxApiReplyIssue.redirectSyntax ||
    LxApiReplyIssue.redirectHost ||
    LxApiReplyIssue.redirectPort ||
    LxApiReplyIssue.redirectCredentials => '音源取址接口返回了不能跟随的跳转地址。',
    LxApiReplyIssue.contentEncoding ||
    LxApiReplyIssue.invalidGzip => '音源取址接口的响应无法解码。',
    LxApiReplyIssue.bodyLimit || LxApiReplyIssue.frameLimit => '音源取址接口返回的内容过大。',
    _ => '音源取址接口未返回完整的响应。',
  };
}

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
    : isScriptTls = false,
      certificateHint = null,
      super(
        reason == LxRequestFailure.dns ||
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
    : isScriptTls = false,
      certificateHint = hint,
      reason = LxRequestFailure.certificate,
      super(OnlineErrorKind.transport);

  /// A custom-source candidate failed TLS, not the official QQ connection.
  /// Preserve the cause while letting a still-uncommitted selection advance.
  LxRequestException.scriptTls(LxRequestException cause)
    : assert(cause.isTlsFailure),
      isScriptTls = true,
      certificateHint = cause.certificateHint,
      reason = cause.reason,
      super(OnlineErrorKind.transport);

  final bool isScriptTls;
  bool get terminalTls => isTlsFailure && !isScriptTls;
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
    LxRequestFailure.certificate =>
      '音源：${certificateFailureMessage(certificateHint ?? SourceCertificateHint.unknown)}',
    LxRequestFailure.response => '音源连接在返回数据时中断，请稍后重试。',
    LxRequestFailure.timeout => '音源服务器响应超时，请稍后重试。',
    LxRequestFailure.scriptCancelled => '音源已取消本次取址。',
    LxRequestFailure.scriptTimeout => '音源取址等待超时，请稍后重试。',
  };
}

/// Only a candidate failure permits advancing to another selected source.
/// Account authorization, unscoped policy failures and cancellation are terminal.
bool canTryNextSource(OnlineException error) {
  if (error is LxPlaybackCandidateFailure ||
      error is LxPlatformCatalogFailure) {
    return true;
  }
  // A malformed CDN range is local to the media candidate. Keep a malformed
  // ticket, catalog or account response on its existing failure path.
  if (error is LxInconclusiveRange) return true;
  if (error is LxRequestException &&
      (error.terminalTls ||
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
