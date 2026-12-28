import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_download.dart';

import '../support/lx_encoded_fixture.dart';

void main() {
  final wrongTier = throwsA(
    isA<LxAudioCheckFailure>().having(
      (e) => e.issue,
      'issue',
      LxAudioCheckIssue.wrongQuality,
    ),
  );

  Future<void> playback(
    Uint8List bytes,
    int blocks,
    OnlineQuality? tier,
  ) async {
    for (final quality in [OnlineQuality.standard, OnlineQuality.high]) {
      final wire = EncodedFixtureTransport(bytes);
      final result = openLxAudio(
        wire,
        PcmCancellation(),
        check: LxAudioCheck(
          (blocks * 1024 * 1000 / 44100).round(),
          expectedCodec: 'mp3',
          allowAacPlayback: true,
          playbackQuality: quality,
        ),
      );
      if (quality == tier) {
        (await result).close();
      } else {
        await expectLater(result, wrongTier);
      }
      expect(wire.readers.single.closed, isTrue);
    }
  }

  test('159.78 kbps of AAC stays standard in ADTS and M4A', () async {
    // Four 1024-sample blocks at 44.1 kHz. Including the seven-byte ADTS
    // headers would measure 162.19 kbps and cross the 160 kbps boundary.
    const sizes = [464, 464, 464, 463];
    final adts = BytesBuilder();
    for (final size in sizes) {
      adts.add(aacFixture(frames: 1, payloadBytes: size));
    }
    await playback(adts.takeBytes(), 4, OnlineQuality.standard);
    await playback(
      m4aFixture(frames: 4, sampleSize: 464, sampleSizes: sizes),
      4,
      OnlineQuality.standard,
    );
  });

  for (final (size, tier) in [
    (464, OnlineQuality.standard),
    (465, OnlineQuality.high),
    (1114, OnlineQuality.high),
    (1115, null),
  ]) {
    test(
      'AAC tier boundaries with $size bytes per block and optional CRC',
      () async {
        final short = aacFixture(frames: 3, payloadBytes: size, crc: true);
        await playback(short, 3, tier);
        final mixed = BytesBuilder()
          ..add(aacFixture(frames: 3, payloadBytes: size))
          ..add(short);
        await playback(mixed.takeBytes(), 6, tier);
        await playback(m4aFixture(frames: 6, sampleSize: size), 6, tier);
      },
    );
  }

  test(
    'two protected blocks exclude positions and all three CRC words',
    () async {
      // One 943-byte frame with two 464-byte payloads. The second block
      // starts 466 bytes after the first, including the first block's CRC.
      final frame = Uint8List(943)
        ..setAll(0, [255, 240, 80, 64, 117, 255, 253, 1, 210, 0, 0])
        ..setAll(11, [0, 0, 32, 7])
        ..setAll(477, [0, 0, 32, 7]);
      await playback(
        Uint8List.fromList([...frame, ...frame]),
        4,
        OnlineQuality.standard,
      );
    },
  );

  test(
    'staged ADTS checks payload across chunks before publishing any bytes',
    () async {
      final bytes =
          (BytesBuilder()
                ..add([73, 68, 51, 4, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0])
                ..add(aacFixture(frames: 600, payloadBytes: 464))
                ..add(aacFixture(frames: 600, payloadBytes: 464, crc: true)))
              .takeBytes();
      for (final quality in [OnlineQuality.standard, OnlineQuality.high]) {
        final saved = BytesBuilder();
        final totals = <int>[];
        var staged = false;
        final result = downloadLxAudio(
          EncodedFixtureTransport(bytes),
          PcmCancellation(),
          (chunk) async => saved.add(chunk),
          totals.add,
          onStaging: () => staged = true,
          check: LxAudioCheck(27864, downloadQuality: quality),
        );
        if (quality == OnlineQuality.standard) {
          expect(await result, 'aac');
          expect(totals, [bytes.length]);
          expect(saved.takeBytes(), bytes);
        } else {
          await expectLater(result, wrongTier);
          expect(totals, isEmpty);
          expect(saved.length, 0);
        }
        expect(staged, isTrue);
      }
    },
  );
}
