import 'dart:io';

import 'package:material_ui/material_ui.dart' show ThemeMode;

abstract interface class ThemeStore {
  Future<ThemeMode> load();
  Future<void> save(ThemeMode mode);
}

class FileThemeStore implements ThemeStore {
  const FileThemeStore(this.directory);

  final Future<Directory> Function() directory;

  Future<File> _file() async =>
      File.fromUri((await directory()).uri.resolve('theme.txt'));

  @override
  Future<ThemeMode> load() async {
    try {
      final file = await _file();
      if (await file.exists() && await file.readAsString() == 'light') {
        return ThemeMode.light;
      }
    } catch (_) {
      // An unreadable preference must not block the first frame.
    }
    return ThemeMode.dark;
  }

  @override
  Future<void> save(ThemeMode mode) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(mode.name, flush: true);
    await temp.rename(file.path);
  }
}
