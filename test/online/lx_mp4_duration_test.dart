import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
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

  for (final wide in [false, true]) {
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
