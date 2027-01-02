import '../domain/online_error.dart';

enum QqRpcLevel {
  root('顶层'),
  module('模块'),
  payload('数据'),
  item('条目');

  const QqRpcLevel(this.label);
  final String label;
}

final class QqRpcException extends OnlineException
    implements OnlineResponseCodes {
  const QqRpcException(
    super.kind, {
    this.httpStatus = 200,
    this.level,
    this.apiCode,
    super.retryAt,
  });

  @override
  final int httpStatus;
  final QqRpcLevel? level;
  @override
  final int? apiCode;

  @override
  bool get canRetryPlaybackFailure =>
      kind == OnlineErrorKind.operationRejected && apiCode == 104003 ||
      super.canRetryPlaybackFailure;

  @override
  OnlineException withRetryAt(DateTime value) => QqRpcException(
    kind,
    httpStatus: httpStatus,
    level: level,
    apiCode: apiCode,
    retryAt: value,
  );

  @override
  String toString() {
    final code = apiCode;
    final details = code == null
        ? 'HTTP $httpStatus'
        : 'HTTP $httpStatus，${level!.label}业务码 $code';
    return '${super.toString()}（$details）';
  }
}
