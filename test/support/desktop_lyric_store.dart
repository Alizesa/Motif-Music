import 'package:motif/lyrics/desktop/desktop_lyric_settings.dart';

class MemoryDesktopLyricStore implements DesktopLyricStore {
  DesktopLyricSettings saved = const DesktopLyricSettings();
  bool fail = false;
  @override
  Future<DesktopLyricSettings> load() async => saved;
  @override
  Future<void> save(DesktopLyricSettings value) async {
    if (fail) throw StateError('fixture');
    saved = value;
  }
}
