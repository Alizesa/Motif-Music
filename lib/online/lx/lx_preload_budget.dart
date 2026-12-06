/// One speculative budget for the entire selected-source prefix. Foreground
/// resolution has its own unchanged deadlines and request policy.
final class LxPreloadBudget {
  static const maxCandidates = 3;
  static const maxScriptRequests = 4;
  static const maxMediaBytes = 160 * 1024;
  int _scriptRequests = maxScriptRequests;
  int _mediaBytes = maxMediaBytes;

  int get mediaBytesLeft => _mediaBytes;
  bool get canProbe => _scriptRequests > 0 && _mediaBytes >= 4;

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
