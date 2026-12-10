import 'package:motif/audio/controlled_encoded.dart';

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_media_inspection.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';

import '../support/lx_encoded_fixture.dart';

// MPEG-1 Layer III, 1152 samples/frame. Padding follows the sample clock.
Uint8List _frames(int count, int Function(int) bitrate) {
  final out = BytesBuilder(copy: false);
  var rem = 0;
  for (var i = 0; i < count; i++) {
    final k = bitrate(i);
    rem += 144000 * k % 44100;
    final pad = rem ~/ 44100;
    rem %= 44100;
    out.add(
      Uint8List(144000 * k ~/ 44100 + pad)
        ..setAll(0, [255, 251, (k == 320 ? 224 : 144) + 2 * pad, 0]),
    );
  }
  return out.takeBytes();
}

Uint8List _ape(int imageSize) {
  final key = 'Cover Art (Front)'.codeUnits,
      value = Uint8List(10 + imageSize)..setAll(0, 'cover.bmp'.codeUnits);
  final item = Uint8List(8 + key.length + 1 + value.length)
    ..setAll(8, key)
    ..setAll(9 + key.length, value);
  ByteData.sublistView(item)
    ..setUint32(0, value.length, Endian.little)
    ..setUint32(4, 2, Endian.little);
  Uint8List marker(int flags) {
    final h = Uint8List(32)..setAll(0, 'APETAGEX'.codeUnits);
    ByteData.sublistView(h)
      ..setUint32(8, 2000, Endian.little)
      ..setUint32(12, 32 + item.length, Endian.little)
      ..setUint32(16, 1, Endian.little)
      ..setUint32(20, flags, Endian.little);
    return h;
  }

  return (BytesBuilder(copy: false)
        ..add(marker(0xa0000000))
        ..add(item)
        ..add(marker(0x80000000)))
      .takeBytes();
}

void main() {
  test('short VBR after the initial CBR prefix is counted and never accepted as a 30-second song', () async {
    final bytes = _frames(460, (i) => i < 12 ? 128 : 320);
    final info = LxMediaInspection();
    (await openLxAudio(
      EncodedFixtureTransport(bytes),
      PcmCancellation(),
      check: LxAudioCheck(12000, inspection: info),
    )).close();
    expect(info.measuredMs, 12016);
    expect(info.timingMethod, Mp3TimingMethod.countedFrames);
    await expectLater(
      openLxAudio(
        EncodedFixtureTransport(bytes),
        PcmCancellation(),
        check: const LxAudioCheck(30000),
      ),
      throwsA(
        isA<LxAudioCheckFailure>().having(
          (e) => e.issue,
          'reason',
          LxAudioCheckIssue.wrongDuration,
        ),
      ),
    );
  });
  for (final warm in [true, false]) {
    test(
      '226-second 320k stream excludes its APEv2 cover; same-representation checks stay bounded (warm=$warm)',
      () async {
        final bytes =
            (BytesBuilder(copy: false)
                  ..add(_frames(8652, (_) => 320))
                  ..add(_ape(384 * 256 * 3 + 54)))
                .takeBytes();
        expect(bytes.length, 9335523);
        final t = EncodedFixtureTransport(bytes);
        final info = LxMediaInspection();
        final budget = warm ? LxPreloadBudget() : null;
        (await openLxAudio(
          t,
          PcmCancellation(),
          check: LxAudioCheck(
            226000,
            playbackQuality: OnlineQuality.high,
            inspection: info,
          ),
          preload: budget,
        )).close();
        expect(info.measuredMs, 226011);
        expect(info.timingMethod, Mp3TimingMethod.sampledCbr);
        expect(t.opens.length, lessThanOrEqualTo(6));
        expect(t.opens.skip(1).every((range) => range.$2 == t.tag), true);
        if (budget != null) {
          expect(budget.mediaBytesLeft, greaterThan(70 * 1024));
        }
        expect(t.readers.every((r) => r.closed), true);
      },
    );
  }
  test('no-count MP3 over the warm budget without a range validator defers; cold counts the same file', () async {
    final wire = EncodedFixtureTransport(mp3Fixture())
      ..tag = null
      ..ranges = false;
    await expectLater(
      openLxAudio(
        wire,
        PcmCancellation(),
        check: const LxAudioCheck(12000),
        preload: LxPreloadBudget(),
      ),
      throwsA(isA<LxPreloadLimit>()),
    );
    (await openLxAudio(
      wire,
      PcmCancellation(),
      check: const LxAudioCheck(12000),
    )).close();
    expect(wire.opens.map((o) => o.$1), [0, 0]);
  });
  test('a complete no-validator 320k MP3 uses the verified bytes for seek, without a second GET', () async {
    final bytes =
        (BytesBuilder(copy: false)
              ..add(_frames(8652, (_) => 320))
              ..add(_ape(384 * 256 * 3 + 54)))
            .takeBytes();
    final wire = EncodedFixtureTransport(bytes)
      ..tag = null
      ..ranges = false;
    final info = LxMediaInspection();
    final input = await openLxAudio(
      wire,
      PcmCancellation(),
      keepCountedMp3: true,
      check: LxAudioCheck(226000, inspection: info),
    ) as ControlledEncodedInput;
    expect(input.seekable, true);
    expect(info.timingMethod, Mp3TimingMethod.countedFrames);
    expect(info.measuredMs, 226011);
    expect(wire.readers.single.closed, true);
    final r = await input.openAt(7000000, PcmCancellation());
    expect(await r.read(1024), bytes.sublist(7000000, 7001024));
    expect(wire.opens, hasLength(1));
    input.close();
    await expectLater(r.read(32), throwsA(isA<PcmCancelled>()));
  });
  test('changed range validator cannot authenticate an MP3 tail', () async {
    final bytes = _frames(2000, (_) => 320);
    final base = EncodedFixtureTransport(bytes);
    final transport = _Changed(base);
    await expectLater(
      openLxAudio(
        transport,
        PcmCancellation(),
        check: const LxAudioCheck(52245),
      ),
      throwsA(isA<LxAudioCheckFailure>()),
    );
    expect(base.readers.every((r) => r.closed), true);
  });
}

class _Changed implements FixtureRangeTransport {
  _Changed(this.wire);
  final EncodedFixtureTransport wire;
  @override
  Future<FixtureRangeResponse> open(
    int offset,
    String? validator,
    PcmCancellation scope,
  ) {
    if (offset > 0) wire.tag = '"changed"';
    return wire.open(offset, validator, scope);
  }
}
