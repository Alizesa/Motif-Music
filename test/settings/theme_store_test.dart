import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/settings/theme_store.dart';

void main() {
  test('first launch is dark and each choice survives reopening', () async {
    final directory = await Directory.systemTemp.createTemp('motif-theme-');
    addTearDown(() => directory.delete(recursive: true));
    FileThemeStore open() => FileThemeStore(() async => directory);

    expect(await open().load(), ThemeMode.dark);
    await open().save(ThemeMode.light);
    expect(await open().load(), ThemeMode.light);
    await open().save(ThemeMode.dark);
    expect(await open().load(), ThemeMode.dark);
  });
}
