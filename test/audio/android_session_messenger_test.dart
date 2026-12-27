import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/android_session_messenger.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('mpv_audio_kit/media_session');
  final platform = binding.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  late AndroidSessionMessenger messenger;
  late MethodChannel plugin;
  late Duration position;

  setUp(() {
    calls.clear();
    platform.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    position = const Duration(seconds: 7);
    messenger = AndroidSessionMessenger(platform)..position = () => position;
    plugin = MethodChannel(channel.name, channel.codec, messenger);
  });

  tearDown(() => platform.setMockMethodCallHandler(channel, null));

  test('all session snapshots use the track clock across PCM seeks', () async {
    await plugin.invokeMethod<void>('enable', {
      'playback': {'positionMs': 0},
    });
    expect(calls.single.arguments['playback']['positionMs'], 7000);
    position += const Duration(milliseconds: 230);
    await plugin.invokeMethod<void>('updatePlayback', {
      'positionMs': 230,
      'playing': false,
      'seek': true,
      'appPauses': 3,
    });
    expect(calls.last.arguments['positionMs'], 7230);
    position = const Duration(seconds: 2);
    messenger.refreshPosition();
    expect(calls.last.arguments, {
      'positionMs': 2000,
      'playing': false,
      'seek': false,
      'appPauses': 3,
    });
  });

  test(
    'delayed artwork refreshes the position before each republish',
    () async {
      await plugin.invokeMethod<void>('updatePlayback', {
        'positionMs': 7000,
        'actualPlaying': true,
      });
      position = const Duration(seconds: 11);
      await plugin.invokeMethod<void>('updateConfig', <String, Object>{});
      position = const Duration(seconds: 14);
      await plugin.invokeMethod<void>('updateMetadata', {
        'artworkBytes': Uint8List.fromList([1, 2]),
      });
      expect(calls.map((call) => call.method), [
        'updatePlayback',
        'updatePlayback',
        'updateConfig',
        'updatePlayback',
        'updateMetadata',
      ]);
      expect(calls[1].arguments['positionMs'], 11000);
      expect(calls[3].arguments['positionMs'], 14000);
      expect(calls[3].arguments['actualPlaying'], isTrue);
      expect(calls.last.arguments['artworkBytes'], [1, 2]);
      await plugin.invokeMethod<void>('disable');
      messenger.refreshPosition();
      expect(calls.last.method, 'disable');
    },
  );
}
