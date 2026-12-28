import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'desktop_lyric_layout.dart';

abstract interface class DesktopLyricHost {
  void watch({
    void Function()? onDisplayChanged,
    void Function()? onLockRequested,
  });
  Future<bool> permission({bool request = false});
  Future<LyricDisplay> display();
  Future<void> present(
    int id,
    int width,
    int height,
    Uint8List pixels,
    Int32List rects,
    int opacity, {
    required bool vertical,
    required bool locked,
  });
  Future<void> highlight(int id, Int32List rects);
  Future<void> hide();
}

final class SystemDesktopLyricHost implements DesktopLyricHost {
  static const _channel = MethodChannel('motif/desktop_lyrics');
  @override
  void watch({
    void Function()? onDisplayChanged,
    void Function()? onLockRequested,
  }) => _channel.setMethodCallHandler(
    onDisplayChanged == null && onLockRequested == null
        ? null
        : (call) async {
            if (call.method == 'displayChanged') onDisplayChanged?.call();
            if (call.method == 'lockRequested') onLockRequested?.call();
          },
  );
  @override
  Future<bool> permission({bool request = false}) async =>
      await _channel.invokeMethod<bool>(
        request ? 'requestPermission' : 'permission',
      ) ??
      false;
  @override
  Future<LyricDisplay> display() async {
    final m = await _channel.invokeMapMethod<String, num>('display');
    if (m == null ||
        (m['width'] ?? 0) < 16 ||
        (m['height'] ?? 0) < 16 ||
        !(m['scale'] ?? 0).isFinite ||
        (m['scale'] ?? 0) <= 0) {
      throw const FormatException('Invalid overlay display');
    }
    return (
      width: m['width']!.toInt(),
      height: m['height']!.toInt(),
      scale: m['scale']!.toDouble(),
    );
  }

  @override
  Future<void> present(
    int id,
    int width,
    int height,
    Uint8List pixels,
    Int32List rects,
    int opacity, {
    required bool vertical,
    required bool locked,
  }) => _channel.invokeMethod<void>('present', {
    'id': id,
    'width': width,
    'height': height,
    'pixels': pixels,
    'rects': rects,
    'opacity': opacity,
    'vertical': vertical,
    'locked': locked,
  });
  @override
  Future<void> highlight(int id, Int32List rects) =>
      _channel.invokeMethod<void>('highlight', {'id': id, 'rects': rects});
  @override
  Future<void> hide() => _channel.invokeMethod<void>('hide');
}
