import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../domain/online_error.dart';
import 'fixture/lx_fixture_wave.dart';
import 'lx_http_connection.dart';
import 'lx_api_response.dart';
import 'lx_backend_selection.dart';
import 'lx_request_error.dart';
import '../network/source_tls_context.dart';

export 'lx_api_response.dart' show readLxResponseBody;
export 'lx_http_connection.dart' show checkedLxUrl, isPublicLxAddress, lxHost;

// LX Mobile userApi/request.js (not the generic music SDK fetch).
const _apiDefaultTimeout = Duration(seconds: 13);
const _apiMaxTimeout = Duration(seconds: 60);
const _apiRequestLimit = 64 * 1024;
const _apiResponseLimit = 512 * 1024;
const _apiMethods = {
  'GET',
  'HEAD',
  'POST',
  'PUT',
  'PATCH',
  'DELETE',
  'OPTIONS',
};

Uri? _mediaRedirectTarget(
  Uri base,
  String location, {
  required bool allowPublicIp,
}) {
  if (location.isEmpty ||
      location.length > 2048 ||
      RegExp(r'[\x00-\x20\x7f\\]').hasMatch(location)) {
    return null;
  }
  final relative = Uri.tryParse(location);
  return relative == null
      ? null
      : checkedLxUrl(
          base.resolveUri(relative).toString(),
          allowPublicIp: allowPublicIp,
        );
}

/// OkHttp returns the 3xx itself if there is no resolvable web Location. A
/// resolvable but policy-forbidden target, in contrast, isn't exposed as a
/// usable location or opened. The next independent callback is still eligible.
Uri? _apiRedirect(Uri base, List<String>? values, int status) {
  if (values == null || values.isEmpty) return null;
  Never reject(LxApiReplyIssue issue) =>
      throw LxApiReplyException(issue, status: status);
  if (values.length != 1) reject(LxApiReplyIssue.redirectAmbiguous);
  final value = values.single;
  if (value.length > lxApiRedirectUrlLimit) {
    reject(LxApiReplyIssue.redirectLength);
  }
  if (RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(value)) {
    reject(LxApiReplyIssue.redirectSyntax);
  }
  final location = Uri.tryParse(value.trim());
  if (location == null) return null;
  final next = base.resolveUri(location).removeFragment();
  if (next.scheme != 'http' && next.scheme != 'https') return null;
  if (next.authority.contains('@')) reject(LxApiReplyIssue.redirectCredentials);
  if (lxHost(next.host, allowPublicIp: true) != next.host) {
    reject(LxApiReplyIssue.redirectHost);
  }
  if (next.port < 1 || next.port > 65535) {
    reject(LxApiReplyIssue.redirectPort);
  }
  if (next.toString().length > lxApiRedirectUrlLimit) {
    reject(LxApiReplyIssue.redirectLength);
  }
  return next;
}

String _checkedWebHeader(String value, {required bool origin}) {
  if (origin && value == 'null') return value;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !const {'http', 'https'}.contains(uri.scheme) ||
      uri.userInfo.isNotEmpty ||
      lxHost(uri.host, allowPublicIp: true) != uri.host ||
      uri.port < 1 ||
      uri.port > 65535 ||
      (origin &&
          ((uri.path.isNotEmpty && uri.path != '/') ||
              uri.hasQuery ||
              uri.hasFragment))) {
    throw const LxRequestException(LxRequestFailure.headers);
  }
  if (origin) return uri.origin;
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
    query: uri.hasQuery ? uri.query : null,
  ).toString();
}

final class LxRequestBodyLimit extends FormatException {
  const LxRequestBodyLimit() : super('LX body size');
}

final class LxApiRequest {
  const LxApiRequest._(
    this.uri,
    this.method,
    this.headers,
    this.body,
    this.timeout,
    this.binary,
    this.responseBytes,
    this.followRedirects,
    this.onRedirect,
    this.beforeHop,
  );
  final Uri uri;
  final String method;
  final Map<String, String> headers;
  final Uint8List? body;
  final Duration timeout;
  final bool binary;
  final bool responseBytes;
  final bool followRedirects;
  final void Function()? onRedirect;
  final void Function(Uri)? beforeHop;

  static LxApiRequest parse(
    Map<String, Object?> message, {
    void Function()? onRedirect,
    void Function(Uri)? beforeHop,
  }) {
    final uri = checkedLxUrl(message['url'], allowPublicIp: true);
    if (uri == null) {
      throw const LxRequestException(LxRequestFailure.apiAddress);
    }
    final options = message['options'];
    if (options is! Map) throw const FormatException('LX options');
    final verb = options['method'] ?? 'GET';
    if (verb is! String) {
      throw const LxRequestException(LxRequestFailure.method);
    }
    final method = verb.toUpperCase();
    if (!_apiMethods.contains(method)) {
      throw const LxRequestException(LxRequestFailure.method);
    }
    final headers = <String, String>{
      'accept': 'application/json',
      'user-agent': 'Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36',
    };
    final supplied = options['headers'];
    if (supplied != null && supplied is! Map) {
      throw const LxRequestException(LxRequestFailure.headers);
    }
    for (final entry in (supplied as Map? ?? const {}).entries) {
      final name = entry.key;
      final value = entry.value;
      if (name is! String ||
          name.length > 64 ||
          (value is! String && value is! num) ||
          headers.length >= 16 ||
          !RegExp(r"^[!#$%&'*+.^_`|~0-9a-zA-Z-]+$").hasMatch(name) ||
          const {
            'host',
            'connection',
            'content-length',
            'transfer-encoding',
            'trailer',
            'upgrade',
            'te',
            'set-cookie',
            'proxy-authorization',
            'accept-encoding',
            'forwarded',
            'x-forwarded-for',
            'x-forwarded-host',
            'x-real-ip',
          }.contains(name.toLowerCase()) ||
          name.toLowerCase().startsWith('proxy-') ||
          !RegExp(r'^[\x20-\x7e]{0,2048}$').hasMatch(value.toString())) {
        throw const LxRequestException(LxRequestFailure.headers);
      }
      final key = name.toLowerCase();
      headers[key] = const {'origin', 'referer'}.contains(key)
          ? _checkedWebHeader(value.toString(), origin: key == 'origin')
          : value.toString();
    }
    if (headers.entries.fold<int>(
          0,
          (sum, entry) => sum + entry.key.length + entry.value.length,
        ) >
        8192) {
      throw const LxRequestException(LxRequestFailure.headers);
    }
    Uint8List? body;
    final value = options['body'];
    final mobile = options['_responseBytes'] != true;
    final form = options['form'];
    final multipart = options['formData'];
    final allowsBody = method != 'GET' && method != 'HEAD';
    if (mobile &&
        method == 'POST' &&
        form == null &&
        multipart == null &&
        !(value is Map && value['type'] == 'Buffer')) {
      headers.putIfAbsent('content-type', () => 'application/json');
    }
    if (value != null || form != null || multipart != null) {
      if (!allowsBody ||
          (!mobile &&
              [value, form, multipart].where((part) => part != null).length >
                  1)) {
        throw const LxRequestException(LxRequestFailure.body);
      }
      if (form is Map) {
        final fields = <String>[];
        for (final entry in form.entries) {
          if (entry.key is! String ||
              (entry.value != null &&
                  entry.value is! String &&
                  entry.value is! num &&
                  entry.value is! bool)) {
            throw const LxRequestException(LxRequestFailure.body);
          }
          fields.add(
            '${Uri.encodeComponent(entry.key as String)}='
            '${Uri.encodeComponent(entry.value?.toString() ?? 'null')}',
          );
        }
        headers.putIfAbsent(
          'content-type',
          () => 'application/x-www-form-urlencoded',
        );
        final encoded = fields.join('&');
        body = utf8.encode(
          mobile &&
                  headers['content-type'] == 'application/json' &&
                  encoded.isNotEmpty
              ? jsonEncode(encoded)
              : encoded,
        );
      } else if (form != null) {
        throw const LxRequestException(LxRequestFailure.body);
      } else if (multipart is Map && multipart.length <= 64) {
        final random = Random.secure();
        final boundary =
            'motif-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
        final content = StringBuffer();
        for (final entry in multipart.entries) {
          final key = entry.key;
          final field = entry.value;
          if (key is! String ||
              key.length > 128 ||
              RegExp(r'[\x00-\x1f\x7f"\\]').hasMatch(key) ||
              (field != null &&
                  field is! String &&
                  field is! num &&
                  field is! bool)) {
            throw const LxRequestException(LxRequestFailure.body);
          }
          content.write(
            '--$boundary\r\nContent-Disposition: form-data; name="$key"\r\n\r\n${field?.toString() ?? 'null'}\r\n',
          );
          if (content.length > _apiRequestLimit) {
            throw const LxRequestBodyLimit();
          }
        }
        content.write('--$boundary--\r\n');
        headers['content-type'] = 'multipart/form-data; boundary=$boundary';
        body = utf8.encode(content.toString());
      } else if (multipart != null) {
        throw const LxRequestException(LxRequestFailure.body);
      } else if (value is Map &&
          value['type'] == 'Buffer' &&
          value['data'] is List) {
        final bytes = value['data'] as List;
        if (bytes.length > _apiRequestLimit ||
            bytes.any((byte) => byte is! int || byte < 0 || byte > 255)) {
          throw const LxRequestException(LxRequestFailure.body);
        }
        body = Uint8List.fromList(bytes.cast<int>());
      } else if (value is String) {
        body = utf8.encode(
          mobile &&
                  value.isNotEmpty &&
                  headers['content-type'] == 'application/json'
              ? jsonEncode(value)
              : value,
        );
      } else {
        body = utf8.encode(jsonEncode(value));
        headers.putIfAbsent('content-type', () => 'application/json');
      }
      if (body.length > _apiRequestLimit) {
        throw const LxRequestBodyLimit();
      }
    }
    final wait = options['timeout'];
    final timeout = wait is num && wait.isFinite && wait > 0
        ? Duration(
            milliseconds: wait.clamp(1, _apiMaxTimeout.inMilliseconds).round(),
          )
        : _apiDefaultTimeout;
    return LxApiRequest._(
      uri,
      method,
      headers,
      body,
      timeout,
      options['binary'] == true,
      options['_responseBytes'] == true,
      options['_followRedirects'] != false,
      onRedirect,
      beforeHop,
    );
  }
}

/// Only anonymous catalog, script API and managed media use the active Android source anchors.
/// Windows Dart already loads the current-user and machine root stores.
/// QQ account/login clients and the native direct player retain their own policy.
Future<LxWireResponse> openManagedWeb(
  Uri uri,
  String method,
  Map<String, String> headers,
  Uint8List? payload,
  PcmCancellation cancellation, {
  Duration timeout = lxWireTimeout,
  LxWireUse use = LxWireUse.managedHttps,
}) => openLxWeb(
  uri,
  method,
  headers,
  payload,
  cancellation,
  timeout: timeout,
  use: use,
  trustContext: Platform.isAndroid ? androidSourceTlsContext : null,
);

/// Runs one script-supplied HTTP(S) exchange with a total deadline.
final class LxScriptHttpTransport {
  const LxScriptHttpTransport({this._open});
  final LxWireOpen? _open;

  Future<Map<String, Object?>> api(
    LxApiRequest request,
    PcmCancellation cancellation,
  ) async {
    final scope = PcmCancellation();
    final unlink = cancellation.listen(scope.cancel);
    final deadline = Timer(request.timeout, scope.cancel);
    LxWireResponse? reply;
    try {
      var uri = request.uri;
      var method = request.method;
      var headers = request.headers;
      var body = request.body;
      for (var redirects = 0; ; redirects++) {
        scope.check();
        request.beforeHop?.call(uri);
        if (redirects != 0) request.onRedirect?.call();
        final open = _open;
        reply = open == null
            ? await openManagedWeb(
                uri,
                method,
                headers,
                body,
                scope,
                timeout: request.timeout,
                use: LxWireUse.scriptApi,
              )
            : await open(uri, method, headers, body, scope);
        if (!request.followRedirects ||
            !const {301, 302, 303, 307, 308}.contains(reply.status)) {
          break;
        }
        final status = reply.status;
        final next = _apiRedirect(uri, reply.headers['location'], status);
        if (next == null) break;
        if (redirects >= 3) {
          throw LxApiReplyException(
            LxApiReplyIssue.redirectLimit,
            status: status,
          );
        }
        reply.body.close();
        reply = null;
        if ((status == 303 ||
                ((status == 301 || status == 302) && method == 'POST')) &&
            method != 'HEAD') {
          method = 'GET';
          body = null;
          headers = Map.of(headers)..remove('content-type');
        }
        if (uri.origin != next.origin && body != null) {
          throw const LxRequestException(LxRequestFailure.apiAddress);
        }
        if (uri.origin != next.origin) {
          // Script keys are scoped to the explicitly requested origin.
          headers = {
            for (final entry in headers.entries)
              if (const {
                'accept',
                'accept-language',
                'user-agent',
                'content-type',
              }.contains(entry.key))
                entry.key: entry.value,
          };
        }
        uri = next;
      }
      if (reply.status == 429) {
        throw const OnlineException(OnlineErrorKind.rateLimited);
      }
      try {
        return await decodeLxApiReply(
          reply,
          method,
          maximum: _apiResponseLimit,
          binary: request.binary,
          desktopBytes: request.responseBytes,
        );
      } catch (_) {
        // A refused request is still refused even if its error page is too big,
        // truncated or uses an unsupported encoding. Never rotate around it.
        cancellation.check();
        if (const {401, 403, 407}.contains(reply.status)) {
          throw const OnlineException(OnlineErrorKind.rejected);
        }
        rethrow;
      }
    } on PcmCancelled {
      cancellation.check();
      throw const LxRequestException(LxRequestFailure.timeout);
    } on FixtureMediaException catch (error) {
      cancellation.check();
      if (error.kind == FixtureMediaFailure.denied) {
        throw const LxRequestException(LxRequestFailure.privateAddress);
      }
      throw const LxRequestException(LxRequestFailure.response);
    } finally {
      reply?.body.close();
      deadline.cancel();
      unlink();
    }
  }
}

typedef LxMediaOpen = Future<FixtureRangeResponse> Function(
  Uri uri,
  Map<String, String> headers,
  PcmCancellation cancellation,
);

Future<FixtureRangeResponse> _openMediaRange(
  Uri uri,
  Map<String, String> headers,
  PcmCancellation cancellation, {
  LxWireUse use = LxWireUse.managedHttps,
}) async {
  final reply = await openManagedWeb(
    uri,
    'GET',
    headers,
    null,
    cancellation,
    use: use,
  );
  return FixtureRangeResponse(
    status: reply.status,
    headers: reply.headers,
    body: reply.body,
  );
}

Future<FixtureRangeResponse> _openScriptMediaRange(
  Uri uri,
  Map<String, String> headers,
  PcmCancellation cancellation,
) => _openMediaRange(uri, headers, cancellation, use: LxWireUse.scriptMedia);

Future<FixtureRangeResponse> _openDownloadRange(
  Uri uri,
  Map<String, String> headers,
  PcmCancellation cancellation,
) => _openMediaRange(uri, headers, cancellation, use: LxWireUse.scriptDownload);

final class LxMediaTransport implements FixtureRangeTransport {
  LxMediaTransport(
    this.uri,
    this.owner, {
    LxMediaOpen? open,
    this.trace,
    this.onRedirect,
    this.backends,
  }) : source = DiagnosticSource.lx,
       _wholeFile = false,
       _open = open ?? _openScriptMediaRange;

  /// The official QQ ticket/CDN path stays HTTPS-only, including redirects.
  LxMediaTransport.qq(
    this.uri,
    this.owner, {
    LxMediaOpen? open,
    this.trace,
    this.onRedirect,
  }) : source = DiagnosticSource.qq,
       _wholeFile = false,
       backends = null,
       _open = open ?? _openMediaRange;

  /// Fresh downloads use a complete GET, not a playback seek/probe request.
  LxMediaTransport.download(
    this.uri,
    this.owner, {
    LxMediaOpen? open,
    this.trace,
    this.backends,
  }) : source = DiagnosticSource.lx,
       onRedirect = null,
       _wholeFile = true,
       _open = open ?? _openDownloadRange;

  final Uri uri;
  final PcmCancellation owner;
  final DiagnosticTrace? trace;
  final DiagnosticSource source;
  final LxBackendSelection? backends;
  final void Function(Uri)? onRedirect;
  final bool _wholeFile;
  final LxMediaOpen _open;
  static const _mediaUserAgent =
      'Mozilla/5.0 (Linux; Android 10; Pixel 3) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/79.0.3945.79 Mobile Safari/537.36';
  Uri? _representation;
  Uri? get resolvedMediaUri => _representation;

  // Only canonicalize single, explicit aliases on playback responses.
  // Apply the same rule to probe and seek ranges. Leave ambiguous headers to
  // the envelope checks and never change the download transport's headers.
  Map<String, List<String>> _mediaHeaders(Map<String, List<String>> headers) {
    final types = headers['content-type'];
    if (_wholeFile || types == null || types.length != 1) {
      return headers;
    }
    final type = types.single.split(';').first.trim().toLowerCase();
    final canonical = switch (type) {
      'audio/mpeg3' || 'audio/x-mpeg3' || 'audio/x-mpeg-3' => 'audio/mpeg',
      'application/flac' || 'application/x-flac' => 'audio/flac',
      'audio/x-mp4' || 'application/mp4' => 'audio/mp4',
      _ => null,
    };
    if (canonical == null) return headers;
    return {
      ...headers,
      'content-type': [canonical],
    };
  }

  @override
  Future<FixtureRangeResponse> open(
    int offset,
    String? validator,
    PcmCancellation cancellation,
  ) async {
    cancellation.check();
    final whole = _wholeFile && validator == null;
    if (whole && offset != 0) {
      throw const FixtureMediaException(FixtureMediaFailure.range);
    }
    final scope = PcmCancellation();
    final unlistenOwner = owner.listen(scope.cancel);
    final unlisten = cancellation.listen(scope.cancel);
    var next = _representation ?? uri;
    final watch = trace?.active == true ? (Stopwatch()..start()) : null;
    try {
      for (var hop = 0; hop <= 3; hop++) {
        scope.check();
        next =
            checkedLxUrl(
              next.toString(),
              allowPublicIp: source == DiagnosticSource.lx,
            ) ??
            (throw const LxRequestException(LxRequestFailure.mediaAddress));
        if (source == DiagnosticSource.qq && next.scheme == 'http') {
          next = next.replace(scheme: 'https', port: 443);
        }
        backends?.check(next);
        if (hop > 0 && _representation == null) onRedirect?.call(next);
        final reply = await _open(next, {
          'accept':
              'audio/mpeg, audio/mp4, audio/aac, audio/flac, audio/wav, '
              'application/octet-stream',
          // Same fixed identity across playback, redirects and seek ranges.
          // A relay may choose different representations by User-Agent.
          if (source == DiagnosticSource.lx) 'user-agent': _mediaUserAgent,
          if (!whole) ...{'range': 'bytes=$offset-', 'if-range': ?validator},
        }, scope);
        if (watch != null) {
          final length = int.tryParse(
            reply.headers['content-length']?.firstOrNull ?? '',
          );
          trace?.record(DiagnosticEvent.lxMediaResponse, {
            DiagnosticField.source: source,
            DiagnosticField.status: reply.status,
            DiagnosticField.elapsedMs: watch.elapsedMilliseconds,
            DiagnosticField.redirects: hop,
            DiagnosticField.ranged: !whole,
            DiagnosticField.https: next.scheme == 'https',
            DiagnosticField.offset: offset,
            if (length != null && length >= 0 && length <= 512 * 1024 * 1024)
              DiagnosticField.totalBytes: length,
          });
        }
        if (!const {301, 302, 303, 307, 308}.contains(reply.status)) {
          if (offset == 0 && const {200, 206}.contains(reply.status)) {
            _representation = next;
          }
          return FixtureRangeResponse(
            status: reply.status,
            headers: _mediaHeaders(reply.headers),
            body: _RangeBody(reply.body, () {
              unlisten();
              unlistenOwner();
            }),
          );
        }
        reply.body.close();
        if (validator != null) break;
        final locations = reply.headers['location'];
        if (locations?.length != 1) break;
        next =
            _mediaRedirectTarget(
              next,
              locations!.single,
              allowPublicIp: source == DiagnosticSource.lx,
            ) ??
            (throw const LxRequestException(LxRequestFailure.mediaAddress));
      }
      throw const OnlineException(OnlineErrorKind.rejected);
    } catch (error) {
      if (trace?.active == true && !scope.cancelled) {
        trace!.record(DiagnosticEvent.lxMediaFailure, {
          DiagnosticField.source: source,
          DiagnosticField.https: next.scheme == 'https',
          DiagnosticField.elapsedMs: watch?.elapsedMilliseconds,
          ...diagnosticFailure(error),
        });
      }
      unlisten();
      unlistenOwner();
      scope.cancel();
      // Only the selecting caller can try another candidate. No retries or
      // partial-file/Range splicing here. Official QQ never gets this policy.
      if (backends != null &&
          error is LxRequestException &&
          error.isTlsFailure &&
          !error.isScriptTls) {
        final failure = LxRequestException.scriptTls(error);
        backends!.rejectTls(next, failure);
        throw failure;
      }
      rethrow;
    }
  }
}

final class _RangeBody implements ControlledPcmRead {
  _RangeBody(this._body, this._release);
  final ControlledPcmRead _body;
  final void Function() _release;

  @override
  Future<Uint8List> read(int maximum) => _body.read(maximum);

  @override
  void close() {
    _release();
    _body.close();
  }
}
