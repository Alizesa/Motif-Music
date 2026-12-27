import 'dart:typed_data';

import 'controlled_encoded.dart';
import 'controlled_pcm.dart';

ControlledAudioInput? bindControlledAudioLease(
  ControlledAudioInput input,
  void Function() release,
) => switch (input) {
  ControlledPcmInput() => _OwnedPcmInput(input, release),
  ControlledEncodedInput() => _OwnedEncodedInput(input, release),
  _ => null,
};

/// Unregister the source lease when a consumer finishes or discards the input.
final class _OwnedPcmInput implements ControlledPcmInput {
  _OwnedPcmInput(this.input, this.release);
  final ControlledPcmInput input;
  final void Function() release;
  @override
  int get channels => input.channels;
  @override
  int get sampleRate => input.sampleRate;
  @override
  int get frames => input.frames;
  @override
  bool get seekable => input.seekable;
  @override
  Future<ControlledPcmRead> openAt(int frame, PcmCancellation cancellation) =>
      input.openAt(frame, cancellation);
  @override
  void close() {
    release();
    input.close();
  }
}

final class _OwnedEncodedInput
    implements
        ControlledEncodedInput,
        CompletionCheckedAudio,
        VerifiedAudioDuration {
  _OwnedEncodedInput(this.input, this.release);
  final ControlledEncodedInput input;
  final void Function() release;
  @override
  Duration? get verifiedDuration => VerifiedAudioDuration.of(input);
  @override
  ControlledAudioFormat get format => input.format;
  @override
  Sink<Uint8List>? checkCompleteBytes() => CompletionCheckedAudio.start(input);
  @override
  int get size => input.size;
  @override
  bool get seekable => input.seekable;
  @override
  Future<ControlledPcmRead> openAt(int offset, PcmCancellation cancellation) =>
      input.openAt(offset, cancellation);
  @override
  void close() {
    release();
    input.close();
  }
}
