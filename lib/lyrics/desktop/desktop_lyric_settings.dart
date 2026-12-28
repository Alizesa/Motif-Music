import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

@immutable
final class DesktopLyricSettings {
  const DesktopLyricSettings({
    this.enabled = false,
    this.locked = false,
    this.vertical = false,
    this.fontSize = 26,
    this.opacity = 100,
  });
  static const minFont = 16, maxFont = 48, minOpacity = 20;
  final bool enabled, locked, vertical;
  final int fontSize, opacity;

  DesktopLyricSettings copyWith({
    bool? enabled,
    bool? locked,
    bool? vertical,
    int? fontSize,
    int? opacity,
  }) => DesktopLyricSettings(
    enabled: enabled ?? this.enabled,
    locked: locked ?? this.locked,
    vertical: vertical ?? this.vertical,
    fontSize: (fontSize ?? this.fontSize).clamp(minFont, maxFont),
    opacity: (opacity ?? this.opacity).clamp(minOpacity, 100),
  );

  Map<String, Object> toJson() => {
    'version': 1,
    'enabled': enabled,
    'locked': locked,
    'vertical': vertical,
    'fontSize': fontSize,
    'opacity': opacity,
  };
  factory DesktopLyricSettings.fromJson(Object? json) {
    if (json is! Map ||
        json['version'] != 1 ||
        json['enabled'] is! bool ||
        (json.containsKey('locked') && json['locked'] is! bool) ||
        json['vertical'] is! bool ||
        json['fontSize'] is! int ||
        json['opacity'] is! int) {
      throw const FormatException('Invalid desktop lyric preferences');
    }
    return const DesktopLyricSettings().copyWith(
      enabled: json['enabled'] as bool,
      locked: json['locked'] as bool?,
      vertical: json['vertical'] as bool,
      fontSize: json['fontSize'] as int,
      opacity: json['opacity'] as int,
    );
  }
}

abstract interface class DesktopLyricStore {
  Future<DesktopLyricSettings> load();
  Future<void> save(DesktopLyricSettings value);
}

final class FileDesktopLyricStore implements DesktopLyricStore {
  FileDesktopLyricStore(this.directory);
  final Future<Directory> Function() directory;
  Future<File> _file() async =>
      File.fromUri((await directory()).uri.resolve('desktop-lyrics.json'));
  @override
  Future<DesktopLyricSettings> load() async {
    final file = await _file();
    if (!await file.exists()) return const DesktopLyricSettings();
    if (await file.length() > 4096) {
      throw const FormatException('Oversized preferences');
    }
    return DesktopLyricSettings.fromJson(jsonDecode(await file.readAsString()));
  }

  @override
  Future<void> save(DesktopLyricSettings value) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final temp = File(
      '${file.path}.${Random.secure().nextInt(0x7fffffff)}.tmp',
    );
    try {
      await temp.writeAsString(jsonEncode(value.toJson()), flush: true);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }
}
