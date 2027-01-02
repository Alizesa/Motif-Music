enum OnlineErrorKind {
  transport,
  tls,
  certificate,
  trustStoreUnavailable,
  rateLimited,
  rejected,
  operationRejected,
  scriptFailed,
  malformedResponse,
  unavailable,
  unsupported,
  unsupportedFormat,
  unsupportedQuality,
  unsupportedRequest,
  queueFull,
  closed,
  sessionChanged,
  authenticationRequired,
  sessionExpired,
}

/// Numeric response evidence safe to export without serializing the server message.
abstract interface class OnlineResponseCodes {
  int get httpStatus;
  int? get apiCode;
}

/// The decoder rejected a checked input. No native messages or URLs leave the
/// engine boundary. Another independently checked candidate remains eligible.
final class PlaybackOpenFailure extends OnlineException {
  const PlaybackOpenFailure() : super(OnlineErrorKind.unsupportedFormat);

  @override
  String toString() => '播放器无法打开音频，请重试或更换音源。';
}

/// Deliberately excludes raw server bodies, URLs and credentials from errors.
class OnlineException implements Exception {
  const OnlineException(this.kind, {this.retryAt});

  final OnlineErrorKind kind;
  final DateTime? retryAt;

  /// Soft per-ticket misses may change immediately; protective cooldowns are separate.
  bool get cacheFailure => kind != OnlineErrorKind.trustStoreUnavailable;

  /// Only an explicit playback retry may revisit a cached transient miss.
  /// Authorization, account state and rate-limit failures keep their scope.
  bool get canRetryPlaybackFailure => const {
    OnlineErrorKind.transport,
    OnlineErrorKind.unavailable,
    OnlineErrorKind.malformedResponse,
  }.contains(kind);

  OnlineException withRetryAt(DateTime value) =>
      OnlineException(kind, retryAt: value);

  @override
  String toString() => switch (kind) {
    OnlineErrorKind.tls => 'HTTPS 握手失败，未建立连接。',
    OnlineErrorKind.certificate => '服务器证书未通过验证，已停止本次连接。',
    OnlineErrorKind.trustStoreUnavailable => '无法读取设备的受信任证书，未建立音源连接。',
    OnlineErrorKind.transport => '网络请求失败，请稍后重试。',
    OnlineErrorKind.rateLimited => '请求过于频繁，已暂停联网请求。',
    OnlineErrorKind.rejected => '来源拒绝了请求，已暂停继续请求。',
    OnlineErrorKind.scriptFailed => '音源脚本未能完成初始化或取址，请检查脚本版本。',
    OnlineErrorKind.operationRejected => '来源未能完成此请求，请稍后重试。',
    OnlineErrorKind.malformedResponse => '来源返回的数据不完整。',
    OnlineErrorKind.unavailable => '当前歌曲或所选音质不可用。',
    OnlineErrorKind.unsupported => '当前来源不支持此操作或音质。',
    OnlineErrorKind.unsupportedFormat => '当前音频格式暂不支持，请换一个音源或音质。',
    OnlineErrorKind.unsupportedQuality => '当前音源未提供所选音质，请切换音质。',
    OnlineErrorKind.unsupportedRequest => '当前音源使用的请求接口暂未支持，请换一个音源。',
    OnlineErrorKind.queueFull => '待处理请求较多，请稍后重试。',
    OnlineErrorKind.closed => '在线来源已关闭。',
    OnlineErrorKind.sessionChanged => '账号已变化，请重试。',
    OnlineErrorKind.authenticationRequired => '登录后查看为你推荐的音乐。',
    OnlineErrorKind.sessionExpired => '登录已失效，请重新登录。',
  };
}
