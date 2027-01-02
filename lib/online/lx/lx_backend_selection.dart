import '../domain/online_error.dart';
import 'lx_platform_catalog.dart';
import 'lx_request_error.dart';

/// Per selection, never a global ban or a retry list. A script can choose
/// another backend, or make a new verified HTTPS connection. It cannot turn
/// a TLS refusal into a cleartext request to that peer in the same operation.
final class LxBackendSelection {
  LxBackendSelection({this.manualRetry = false, this.isRejected});

  /// Only the explicit retry action may revisit failed script lookups and
  /// catalog misses. Known bad media and protective limits still apply.
  final bool manualRetry;
  final bool Function(Uri)? isRejected;
  final catalog = LxCatalogSelection();

  bool _refreshAvailable = true;

  // Shared across platforms so a foreground selection refreshes at most once.
  bool takeCachedRefresh() {
    if (!_refreshAvailable) return false;
    _refreshAvailable = false;
    return true;
  }

  final _refused = <String, LxRequestException>{};
  final _failedProbes = <Uri, OnlineException>{};

  // A stalled probe cannot disqualify a URL for a later play, but another
  // script returning the very same resource needn't spend this budget twice.
  void failedProbe(Uri uri, OnlineException cause) =>
      _failedProbes[uri] = cause;

  void checkProbe(Uri uri) {
    if (isRejected?.call(uri) == true) {
      throw const PlaybackOpenFailure();
    }
    if (_failedProbes[uri] case final error?) throw error;
  }

  void rejectTls(Uri hop, LxRequestException error) {
    if (hop.scheme == 'https') _refused[hop.host] = error;
  }

  LxRequestException? refusal(Uri uri) =>
      uri.scheme == 'http' ? _refused[uri.host] : null;

  void check(Uri uri) {
    if (refusal(uri) case final failure?) throw failure;
  }
}
