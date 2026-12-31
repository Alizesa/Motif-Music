import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../../audio/controlled_pcm.dart';
import 'lx_script_file.dart';

typedef LxSourceFetch = Future<Uint8List> Function(
  Uri uri, {
  required PcmCancellation cancellation,
  required int maximum,
  String? accept,
});

final class LxSourceRemoteError implements Exception {
  const LxSourceRemoteError(this.message);
  final String message;
}

Uri parseLxSourceUri(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      !const {'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    throw const LxSourceRemoteError('请输入有效的 HTTP 或 HTTPS 下载地址。');
  }
  return uri;
}

/// Import traffic is separate from script requests and never carries cookies.
final class LxSourceHttpClient {
  const LxSourceHttpClient({this.timeout = const Duration(seconds: 30)});
  final Duration timeout;

  Future<Uint8List> fetch(
    Uri uri, {
    required PcmCancellation cancellation,
    required int maximum,
    String? accept,
  }) async {
    parseLxSourceUri(uri.toString());
    cancellation.check();
    final client = HttpClient()..connectionTimeout = timeout;
    final detach = cancellation.listen(() => client.close(force: true));
    try {
      return await cancellation.until(
        _fetch(client, uri, maximum, accept).timeout(timeout),
      );
    } on TimeoutException {
      throw const LxSourceRemoteError('下载超时，请稍后重试。');
    } on SocketException {
      throw const LxSourceRemoteError('无法连接下载地址，请检查网络。');
    } on HttpException {
      throw const LxSourceRemoteError('下载中断，请重试。');
    } on HandshakeException {
      throw const LxSourceRemoteError('无法建立安全连接，请检查下载地址。');
    } finally {
      detach();
      client.close(force: true);
    }
  }

  Future<Uint8List> _fetch(
    HttpClient client,
    Uri uri,
    int maximum,
    String? accept,
  ) async {
    for (var hop = 0; hop <= 5; hop++) {
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'Motif-Music');
      request.headers.set(HttpHeaders.acceptHeader, accept ?? '*/*');
      if (uri.host == 'api.github.com') {
        request.headers.set('X-GitHub-Api-Version', '2022-11-28');
      }
      final response = await request.close();
      if (const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (hop == 5 || location == null) {
          throw const LxSourceRemoteError('下载地址跳转过多或无效。');
        }
        final next = parseLxSourceUri(uri.resolve(location).toString());
        if (uri.scheme == 'https' && next.scheme != 'https') {
          throw const LxSourceRemoteError('下载地址跳转到不安全的连接。');
        }
        // Do not buffer redirect bodies or reuse their connections.
        await response.listen((_) {}).cancel();
        uri = next;
        continue;
      }
      if (response.statusCode != HttpStatus.ok) {
        throw LxSourceRemoteError('下载失败（HTTP ${response.statusCode}）。');
      }
      if (response.contentLength > maximum) {
        throw const LxSourceRemoteError('下载内容过大。');
      }
      final bytes = BytesBuilder();
      await for (final part in response) {
        if (part.length > maximum - bytes.length) {
          throw const LxSourceRemoteError('下载内容过大。');
        }
        bytes.add(part);
      }
      if (bytes.isEmpty) throw LxScriptFileError.empty;
      return bytes.takeBytes();
    }
    throw const LxSourceRemoteError('下载地址无效。');
  }
}
