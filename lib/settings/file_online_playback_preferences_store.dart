import 'dart:io';

import 'json_settings_file.dart';
import 'online_playback_preferences.dart';

/// Non-secret playback preferences; account credentials do not enter this file.
class FileOnlinePlaybackPreferencesStore
    implements OnlinePlaybackPreferencesStore {
  FileOnlinePlaybackPreferencesStore({required this.file});

  final Future<File> Function() file;
  Future<void> _pending = Future.value();

  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  @override
  Future<OnlinePlaybackPreferences> load() => _serial(() async {
    final json = await readSettingsJson(await file(), 16 * 1024);
    if (json == null) return const OnlinePlaybackPreferences();
    return OnlinePlaybackPreferences.fromJson(json);
  });

  @override
  Future<void> save(OnlinePlaybackPreferences preferences) => _serial(() async {
    await writeSettingsJson(await file(), preferences.toJson());
  });
}
