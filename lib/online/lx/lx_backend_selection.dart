import 'lx_request_error.dart';

/// Per selection, never a global ban or a retry list. A script can choose
/// another backend, or make a new verified HTTPS connection. It cannot turn
/// a TLS refusal into a cleartext request to that peer in the same operation.
final class LxBackendSelection {
  LxBackendSelection({bool allowCachedRefresh = true})
    : _refreshAvailable = allowCachedRefresh;

  bool _refreshAvailable;

  // Shared across platforms so a foreground selection refreshes at most once.
  bool takeCachedRefresh() {
    if (!_refreshAvailable) return false;
    _refreshAvailable = false;
    return true;
  }

  final _refused = <String, LxRequestException>{};

  void rejectTls(Uri hop, LxRequestException error) {
    if (hop.scheme == 'https') _refused[hop.host] = error;
  }

  LxRequestException? refusal(Uri uri) =>
      uri.scheme == 'http' ? _refused[uri.host] : null;

  void check(Uri uri) {
    if (refusal(uri) case final failure?) throw failure;
  }
}
