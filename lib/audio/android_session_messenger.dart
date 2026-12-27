import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class AndroidPlaybackBinding extends WidgetsFlutterBinding {
  @override
  BinaryMessenger createBinaryMessenger() =>
      AndroidSessionMessenger(super.createBinaryMessenger());
}

/// mpv_audio_kit 0.7.2 has no position override in MediaSession. Adapt only
/// its outbound Android session snapshots, leaving commands and audio alone.
class AndroidSessionMessenger extends BinaryMessenger {
  AndroidSessionMessenger(this._delegate);

  static const _channel = 'mpv_audio_kit/media_session';
  static const _codec = StandardMethodCodec();
  final BinaryMessenger _delegate;
  Duration Function()? position;
  Map<Object?, Object?>? _playback;

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    final current = position;
    if (channel != _channel || message == null || current == null) {
      return _delegate.send(channel, message);
    }
    final call = _codec.decodeMethodCall(message);
    switch (call.method) {
      case 'enable':
      case 'updatePlayback':
        final args = call.arguments as Map<Object?, Object?>;
        final playback = call.method == 'enable'
            ? args['playback'] as Map<Object?, Object?>
            : args;
        playback['positionMs'] = current().inMilliseconds;
        _playback = playback;
        message = _codec.encodeMethodCall(call);
      case 'updateConfig':
      case 'updateMetadata':
        // Both rebuild Media3's extrapolating position supplier. Refresh its
        // anchor first, in channel order, even if artwork arrived while buffering.
        refreshPosition();
      case 'disable':
        _playback = null;
    }
    return _delegate.send(channel, message);
  }

  void refreshPosition() {
    final previous = _playback;
    final current = position;
    if (previous == null || current == null) return;
    final update = MethodCall('updatePlayback', {
      ...previous,
      'positionMs': current().inMilliseconds,
      'seek': false,
    });
    _delegate.send(_channel, _codec.encodeMethodCall(update));
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) =>
      _delegate.setMessageHandler(channel, handler);

  @override
  Future<void> handlePlatformMessage(
    String channel,
    ByteData? data,
    ui.PlatformMessageResponseCallback? callback,
  ) async {
    ui.channelBuffers.push(channel, data, (reply) => callback?.call(reply));
  }
}
