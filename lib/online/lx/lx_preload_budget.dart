import '../domain/online_error.dart';
import 'lx_backend_selection.dart';

/// One speculative budget shared by the selected-source order. Request and
/// media-candidate allowances reset for each source/platform attempt so one
/// slow script cannot starve later sources; prefetched media bytes remain a
/// single global safety limit across the whole preload.
final class LxPreloadBudget {
  final backends = LxBackendSelection();
  static const maxCandidates = 3;
  static const maxScriptRequests = 16;
  static const maxMediaBytes = 160 * 1024;
  int _scriptRequests = maxScriptRequests;
  int _mediaBytes = maxMediaBytes;
  int _mediaCandidates = maxCandidates;

  bool beginCandidate() {
    if (_mediaBytes < 4) return false;
    _scriptRequests = maxScriptRequests;
    _mediaCandidates = maxCandidates;
    return true;
  }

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
/// foreground budget. Stop this preload without demoting the user's choice.
final class LxPreloadLimit extends OnlineException {
  const LxPreloadLimit() : super(OnlineErrorKind.operationRejected);
}
