import '../domain/online_error.dart';
import 'lx_backend_selection.dart';

/// One speculative budget for the entire selected-source prefix. Foreground
/// resolution has its own unchanged deadlines and request policy.
final class LxPreloadBudget {
  final backends = LxBackendSelection();
  static const maxCandidates = 3;
  static const maxScriptRequests = 4;
  static const maxMediaBytes = 160 * 1024;
  int _scriptRequests = maxScriptRequests;
  int _mediaBytes = maxMediaBytes;
  int _mediaCandidates = maxCandidates;
  bool reserveMediaCandidate() {
    if (_mediaCandidates == 0) return false;
    _mediaCandidates--;
    return true;
  }

  int get mediaBytesLeft => _mediaBytes;
  bool get canProbe =>
      _scriptRequests > 0 && _mediaCandidates > 0 && _mediaBytes >= 4;

  bool reserveScriptRequest() {
    if (_scriptRequests == 0) return false;
    _scriptRequests--;
    return true;
  }

  bool reserveMedia(int bytes) {
    if (bytes < 0 || bytes > _mediaBytes) return false;
    _mediaBytes -= bytes;
    return true;
  }
}

/// Speculation cannot establish whether this candidate would work with the
/// foreground budget. Stop this prefix without demoting the user's choice.
final class LxPreloadLimit extends OnlineException {
  const LxPreloadLimit() : super(OnlineErrorKind.operationRejected);
}
