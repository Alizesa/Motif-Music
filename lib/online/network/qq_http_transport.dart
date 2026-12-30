import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../audio/controlled_pcm.dart';
import '../domain/online_error.dart';
import 'source_tls_context.dart';
import 'source_tls_failure.dart';

class QqHttpRequest {
  QqHttpRequest({
    required this.uri,
    this.jsonBody,
    this.formBody,
    this.userAgent,
    this.origin,
    this.referer = 'https://y.qq.com/',
    this.cancellation,
  }) : assert(jsonBody == null || formBody == null);
  final Uri uri;
  final PcmCancellation? cancellation;
  final String? userAgent;
  final String? origin;
  final String referer;
  final Map<String, Object?>? jsonBody;
  final Map<String, String>? formBody;
}

class QqHttpResponse {
  QqHttpResponse({
    required this.statusCode,
    required this.body,
    this.retryAfter,
  });
  final int statusCode;
  final String body;
  final String? retryAfter;
}

abstract interface class QqHttpTransport {
  Future<QqHttpResponse> send(QqHttpRequest request);
  void close();
}

/// Public, anonymous QQ API traffic only; cookies never enter this transport.
class IoQqHttpTransport implements QqHttpTransport {
  IoQqHttpTransport({
    HttpClient? client,
    Future<SecurityContext?> Function()? loadTrust,
    this.timeout = const Duration(seconds: 12),
    this.maxResponseBytes = 2 * 1024 * 1024,
  }) : _client = client ?? HttpClient(),
       _loadTrust =
           loadTrust ??
           (client == null && Platform.isAndroid
               ? androidSourceTlsContext
               : null) {
    if (timeout <= Duration.zero || maxResponseBytes < 1) {
      throw ArgumentError('Invalid HTTP limits');
    }
    _configureClient();
  }

  void _configureClient() {
    _client.connectionTimeout = timeout;
    _client.maxConnectionsPerHost = 1;
    _client.userAgent = 'Motif/0.1';
  }

  HttpClient _client;
  final Future<SecurityContext?> Function()? _loadTrust;
  SecurityContext? _context;
  final Duration timeout;
  final int maxResponseBytes;
  bool _closed = false;

  @override
  Future<QqHttpResponse> send(QqHttpRequest request) async {
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    final uri = request.uri;
    if (uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        uri.port != 443 ||
        uri.hasFragment ||
        !{'c.y.qq.com', 'u.y.qq.com'}.contains(uri.host)) {
      throw const OnlineException(OnlineErrorKind.unsupported);
    }
    HttpClientRequest? active;
    var cancelled = false;
    request.cancellation?.check();
    StreamIterator<List<int>>? body;
    void abandon() {
      cancelled = true;
      active?.abort();
      if (body case final reader?) {
        unawaited(reader.cancel().catchError((Object _) {}));
      }
    }

    final unlink = request.cancellation?.listen(abandon);
    try {
      return await (() async {
        if (_loadTrust case final load?) {
          final context = await load();
          if (cancelled || _closed) {
            throw const OnlineException(OnlineErrorKind.transport);
          }
          if (!identical(context, _context)) {
            // Don't reuse a connection authenticated with a removed CA. This
            // pool is anonymous, and the coordinator serializes its requests.
            final next = HttpClient(context: context);
            _client.close(force: true);
            _client = next;
            _context = context;
            _configureClient();
          }
        }
        final outgoing = active = await _client.openUrl(
          request.jsonBody == null && request.formBody == null ? 'GET' : 'POST',
          uri,
        );
        if (cancelled || _closed) {
          outgoing.abort();
          throw const OnlineException(OnlineErrorKind.transport);
        }
        outgoing.followRedirects = false;
        outgoing.headers.set(
          HttpHeaders.acceptHeader,
          'application/json, text/plain, */*',
        );
        if (request.userAgent != null) {
          outgoing.headers.set(HttpHeaders.userAgentHeader, request.userAgent!);
        }
        outgoing.headers.set(HttpHeaders.refererHeader, request.referer);
        if (request.origin != null) {
          outgoing.headers.set('origin', request.origin!);
        }
        if (request.jsonBody != null) {
          outgoing.headers.contentType = ContentType.json;
          outgoing.write(jsonEncode(request.jsonBody));
        } else if (request.formBody case final form?) {
          outgoing.headers.contentType = ContentType(
            'application',
            'x-www-form-urlencoded',
            charset: 'utf-8',
          );
          outgoing.write(Uri(queryParameters: form).query);
        }
        final response = await outgoing.close();
        final retryAfter = response.headers.value(HttpHeaders.retryAfterHeader);
        if (response.statusCode != HttpStatus.ok) {
          // Do not download an HTML error/challenge or follow its redirects.
          outgoing.abort();
          return QqHttpResponse(
            statusCode: response.statusCode,
            body: '',
            retryAfter: retryAfter,
          );
        }
        if (response.contentLength > maxResponseBytes) {
          throw const OnlineException(OnlineErrorKind.malformedResponse);
        }
        final bytes = <int>[];
        final iterator = body = StreamIterator(response);
        try {
          request.cancellation?.check();
          while (await iterator.moveNext()) {
            request.cancellation?.check();
            final chunk = iterator.current;
            if (bytes.length + chunk.length > maxResponseBytes) {
              throw const OnlineException(OnlineErrorKind.malformedResponse);
            }
            bytes.addAll(chunk);
          }
          request.cancellation?.check();
        } finally {
          body = null;
          await iterator.cancel();
        }
        return QqHttpResponse(
          statusCode: response.statusCode,
          body: utf8.decode(bytes),
          retryAfter: retryAfter,
        );
      })().timeout(timeout);
    } on PcmCancelled {
      abandon();
      rethrow;
    } on OnlineException {
      abandon();
      request.cancellation?.check();
      rethrow;
    } on HandshakeException catch (error) {
      abandon();
      request.cancellation?.check();
      if (_closed) throw const OnlineException(OnlineErrorKind.closed);
      throw SourceTlsFailure.fromHandshake(error);
    } catch (_) {
      abandon();
      request.cancellation?.check();
      throw const OnlineException(OnlineErrorKind.transport);
    } finally {
      unlink?.call();
    }
  }

  @override
  void close() {
    _closed = true;
    _client.close(force: true);
  }
}
