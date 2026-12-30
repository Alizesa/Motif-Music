import 'package:flutter/foundation.dart';

/// The existing lyric translation choice, shared by the reader and overlay.
/// This remains an in-memory choice, as it was in the lyric reader.
final class LyricDisplayController extends ChangeNotifier {
  bool _translation = true;
  bool get translation => _translation;

  void toggleTranslation() {
    _translation = !_translation;
    notifyListeners();
  }
}
