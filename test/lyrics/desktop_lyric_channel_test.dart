import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/lyrics/desktop/desktop_lyric_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'platform channel transmits one typed mask, then only matching-frame clips',
    () async {
      const channel = MethodChannel('motif/desktop_lyrics');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'permission' || 'requestPermission' => true,
          'display' => {'width': 1200, 'height': 800, 'scale': 1.5},
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final host = SystemDesktopLyricHost();
      var requests = 0;
      host.watch(onLockRequested: () => requests++);
      addTearDown(() => host.watch());
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('lockRequested')),
        null,
      );
      expect(requests, 1);
      expect(await host.permission(), true);
      expect(await host.permission(request: true), true);
      expect(await host.display(), (width: 1200, height: 800, scale: 1.5));
      await host.present(
        7,
        2,
        2,
        Uint8List(16),
        Int32List(0),
        85,
        vertical: true,
        locked: true,
      );
      await host.highlight(7, Int32List.fromList([0, 0, 1, 2]));
      await host.hide();
      expect(calls.map((c) => c.method), [
        'permission',
        'requestPermission',
        'display',
        'present',
        'highlight',
        'hide',
      ]);
      final frame = calls[3].arguments as Map;
      expect(frame['pixels'], isA<Uint8List>());
      expect(frame['opacity'], 85);
      expect(frame['vertical'], true);
      expect(frame['locked'], true);
      final delta = calls[4].arguments as Map;
      expect(delta.keys, unorderedEquals(['id', 'rects']));
      expect(delta['id'], 7);
      expect(delta['rects'], isA<Int32List>());
    },
  );
}
