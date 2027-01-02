import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_download.dart';

import '../support/lx_encoded_fixture.dart';

void main() {
  Future<String> download(
    Uint8List bytes,
    int expectedMs, {
    OnlineQuality quality = OnlineQuality.standard,
    bool reject = false,
  }) => downloadLxAudio(
    EncodedFixtureTransport(bytes),
    PcmCancellation(),
    (_) async {
      if (reject) fail('Unexpected write');
    },
    (_) {
      if (reject) fail('Unexpected size');
    },
    check: LxAudioCheck(expectedMs, downloadQuality: quality),
  );

  test('rejects a second audio track before committing a download', () async {
    await expectLater(
      download(m4aFixture(secondAudio: true), 12000, reject: true),
      throwsA(isA<FixtureMediaException>()),
    );
  });

  test('dfLa reads STREAMINFO after the metadata block header', () async {
    for (final depth in [16, 24]) {
      final flac = flacFixture(metadata: false, depth: depth);
      final bytes = m4aFixture(
        flacConfig: [0, 0, 0, 0, ...flac.sublist(4, 42)],
      );
      final tier = depth == 16 ? OnlineQuality.lossless : OnlineQuality.hiRes;
      expect(await download(bytes, 12000, quality: tier), 'm4a');
    }
  });

  test('dfLa rejects invalid STREAMINFO type, length or truncation', () async {
    final info = flacFixture().sublist(8, 42);
    for (final block in [
      [1, 0, 0, 34, ...info],
      [0, 0, 0, 33, ...info],
      [0, 0, 0, 34, ...info.take(33)],
    ]) {
      final bytes = m4aFixture(flacConfig: [0, 0, 0, 0, ...block]);
      await expectLater(
        download(bytes, 12000, quality: OnlineQuality.lossless, reject: true),
        throwsA(isA<LxAudioCheckFailure>()),
      );
    }
  });

  test('stco chunks must fit entirely in an mdat payload', () async {
    for (final delta in [-1, 1, 1000000]) {
      final bytes = m4aFixture(lastOffsetDelta: delta);
      await expectLater(
        download(bytes, 12000, reject: true),
        throwsA(isA<FixtureMediaException>()),
      );
    }
  });

  test('co64 checks every stsc run against individual stsz sizes', () async {
    Uint8List fixture(int delta) => m4aFixture(
      frames: 3,
      sampleSize: 8,
      sampleSizes: [4, 8, 12],
      chunkSamples: [1, 2],
      wideOffsets: true,
      lastOffsetDelta: delta,
    );
    expect(await download(fixture(0), 70), 'm4a');
    for (final delta in [-1, 1, 1 << 32]) {
      await expectLater(
        download(fixture(delta), 70, reject: true),
        throwsA(isA<FixtureMediaException>()),
      );
    }
  });

  test('stsc must account for exactly the declared sample count', () async {
    for (final count in [0, 517, 519]) {
      await expectLater(
        download(m4aFixture(chunkSamples: [count]), 12000, reject: true),
        throwsA(isA<FixtureMediaException>()),
      );
    }
  });

  for (final wide in [false, true]) {
    test(
      'a 12-second M4A repeated by edits cannot satisfy a 60-second playback request (wide $wide)',
      () async {
        final bytes = m4aFixture(
          wideEdits: wide,
          edits: List.filled(5, (12000, 0)),
        );
        final wire = EncodedFixtureTransport(bytes);
        await expectLater(
          openLxAudio(
            wire,
            PcmCancellation(),
            check: const LxAudioCheck(
              60000,
              playbackQuality: OnlineQuality.standard,
            ),
          ),
          throwsA(
            isA<LxAudioCheckFailure>().having(
              (e) => e.issue,
              'issue',
              LxAudioCheckIssue.wrongDuration,
            ),
          ),
        );
        expect(wire.readers.every((reader) => reader.closed), isTrue);
      },
    );
    test('empty edits cannot pad a preview (wide $wide)', () async {
      final bytes = m4aFixture(
        wideEdits: wide,
        edits: const [(5000, 0), (55000, -1)],
      );
      for (final expected in [5000, 60000]) {
        await expectLater(
          download(bytes, expected, reject: true),
          throwsA(
            isA<LxAudioCheckFailure>().having(
              (e) => e.issue,
              'issue',
              LxAudioCheckIssue.wrongDuration,
            ),
          ),
        );
      }
    });

    test('M4A edit list v${wide ? 1 : 0} measures presentation time', () async {
      final bytes = m4aFixture(
        frames: 2584,
        sampleSize: 200,
        wideEdits: wide,
        edits: const [(1000, -1), (4000, 44100)],
      );
      await expectLater(
        download(bytes, 60000, reject: true),
        throwsA(
          isA<LxAudioCheckFailure>().having(
            (e) => e.issue,
            'issue',
            LxAudioCheckIssue.wrongDuration,
          ),
        ),
      );
      expect(await download(bytes, 5000), 'm4a');
      final input = await openLxAudio(
        EncodedFixtureTransport(bytes),
        PcmCancellation(),
        check: const LxAudioCheck(
          5000,
          playbackQuality: OnlineQuality.standard,
        ),
      );
      input.close();
    });
  }

  test('an edit cannot present samples beyond the media timeline', () async {
    final bytes = m4aFixture(edits: const [(5000, 441000)]);
    await expectLater(
      download(bytes, 5000, reject: true),
      throwsA(isA<FixtureMediaException>()),
    );
  });
}
