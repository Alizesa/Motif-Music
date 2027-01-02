import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_download.dart';
import 'package:motif/online/lx/lx_network.dart';

import '../support/lx_encoded_fixture.dart';
import '../support/lx_fixture_range.dart';

void main() {
  test('completeness tolerance: two seconds or two percent, including the boundary', () {
    for (final (expectMs, actual, pass) in [
      (30000, 32000, true),
      (30000, 32001, false),
      (200000, 196000, true),
      (200000, 195999, false),
      (265000, 259700, true),
      (265000, 259699, false),
      (265000, 270300, true),
      (265000, 270301, false),
      (265000, 24607, false),
      (25000, 24607, true),
      (12000, 12000, true),
      (279000, 306000, false),
      (0, 30000, false),
    ]) {
      void check() => LxAudioCheck(expectMs).verify('mp3', actual.toDouble());
      expect(
        check,
        pass ? returnsNormally : throwsA(isA<LxAudioCheckFailure>()),
      );
    }
  });
  test('fractional measurements are compared before display rounding', () {
    const check = LxAudioCheck(265000);
    for (final value in [259699.99, 270300.01, double.infinity, double.nan]) {
      expect(check.durationMatches(value), isFalse);
    }
    expect(
      () => check.verify('mp3', 24607.35),
      throwsA(
        isA<LxAudioCheckFailure>()
            .having((e) => e.issue, 'issue', LxAudioCheckIssue.wrongDuration)
            .having((e) => e.toString(), 'measurement', contains('24.607'))
            .having((e) => e.toString(), 'original', contains('265')),
      ),
    );
    expect(
      () => check.verify('mp3', 310000),
      throwsA(predicate((e) => !e.toString().contains('试听'))),
    );
  });
  test(
    'FLAC depth and rate distinguish ordinary lossless from Hi-Res, both ways',
    () async {
      for (final depth in [16, 24]) {
        for (final quality in [OnlineQuality.lossless, OnlineQuality.hiRes]) {
          final data = flacFixture(depth: depth);
          final t = EncodedFixtureTransport(data);
          final result = openLxAudio(
            t,
            PcmCancellation(),
            check: LxAudioCheck(12000, downloadQuality: quality),
          );
          if ((depth == 16) == (quality == OnlineQuality.lossless)) {
            (await result).close();
          } else {
            await expectLater(result, throwsA(isA<LxAudioCheckFailure>()));
          }
          expect(t.readers.single.closed, isTrue);
        }
      }
    },
  );
  test('WAV frame duration is valid for playback, not a substitute for an MP3 download tier', () async {
    final bytes = WaveFixtureTransport().bytes;
    final expected = (bytes.length - 44) * 1000 ~/ 32000;
    (await openLxAudio(
      EncodedFixtureTransport(bytes),
      PcmCancellation(),
      sequential: true,
      check: LxAudioCheck(expected, playbackQuality: OnlineQuality.standard),
    )).close();
    await expectLater(
      openLxAudio(
        EncodedFixtureTransport(bytes),
        PcmCancellation(),
        sequential: true,
        check: LxAudioCheck(expected, downloadQuality: OnlineQuality.standard),
      ),
      throwsA(isA<LxAudioCheckFailure>()),
    );
  });
  test('WAV and ALAC playback still checks duration and explicit codecs', () {
    Matcher failsWith(LxAudioCheckIssue issue) => throwsA(
      isA<LxAudioCheckFailure>().having((e) => e.issue, 'issue', issue),
    );
    for (final codec in ['wav', 'alac']) {
      for (final quality in OnlineQuality.values) {
        final playback = LxAudioCheck(12000, playbackQuality: quality);
        playback.verify(codec, 12000);
        expect(
          () => playback.verify(codec, 5000),
          failsWith(LxAudioCheckIssue.wrongDuration),
        );
        final download = LxAudioCheck(12000, downloadQuality: quality);
        expect(
          () => download.verify(codec, 12000),
          failsWith(LxAudioCheckIssue.wrongQuality),
        );
      }
      const ticket = LxAudioCheck(12000, expectedCodec: 'flac');
      expect(
        () => ticket.verify(codec, 12000),
        failsWith(LxAudioCheckIssue.wrongCodec),
      );
    }
  });

  test('AAC and M4A accept matching lossy tiers and reject lossless', () async {
    for (final (bytes, standard, high) in [
      (aacFixture(frames: 44, payloadBytes: 200), true, false),
      (aacFixture(frames: 44, payloadBytes: 500), false, true),
      (m4aFixture(frames: 44, sampleSize: 256), true, false),
      (m4aFixture(frames: 44, sampleSize: 512), false, true),
    ]) {
      for (final (quality, pass) in [
        (OnlineQuality.standard, standard),
        (OnlineQuality.high, high),
        (OnlineQuality.lossless, false),
      ]) {
        final result = openLxAudio(
          EncodedFixtureTransport(bytes),
          PcmCancellation(),
          check: LxAudioCheck(1022, downloadQuality: quality),
        );
        if (pass) {
          (await result).close();
        } else {
          await expectLater(result, throwsA(isA<LxAudioCheckFailure>()));
        }
      }
    }
  });
  test('QQ aliases apply to checked playback and seeks only', () async {
    final uri = Uri.https('audio.fixture.invalid', '/audio');
    for (final (type, bytes, codec, quality) in [
      (
        'Audio/X-MPEG-3; charset=binary',
        mp3Fixture(timing: true),
        'mp3',
        OnlineQuality.standard,
      ),
      ('application/x-flac', flacFixture(), 'flac', OnlineQuality.lossless),
      ('application/mp4', m4aFixture(), 'aac', OnlineQuality.standard),
    ]) {
      final source = EncodedFixtureTransport(bytes);
      final wire = _WithType(source, type);
      final work = PcmCancellation();
      Future<FixtureRangeResponse> open(
        Uri uri,
        Map<String, String> headers,
        PcmCancellation scope,
      ) {
        final range = headers['range'];
        final start = range == null
            ? 0
            : int.parse(range.substring(6, range.length - 1));
        return wire.open(start, headers['if-range'], scope);
      }

      final input = await openLxAudio(
        LxMediaTransport.qq(uri, work, open: open),
        work,
        check: LxAudioCheck(
          12000,
          expectedCodec: codec,
          playbackQuality: quality,
        ),
      ) as ControlledEncodedInput;
      final seek = await input.openAt(100, work);
      expect(await seek.read(8), hasLength(8));
      expect(source.opens.last.$2, source.tag);
      seek.close();
      input.close();
      source.ranges = false;
      await expectLater(
        downloadLxAudio(
          LxMediaTransport.download(uri, work, open: open),
          work,
          (_) async => fail('unexpected write'),
          (_) => fail('unexpected total'),
          check: LxAudioCheck(12000, downloadQuality: quality),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(source.readers.every((r) => r.closed), isTrue);
    }
  });
  test(
    'supported MIME aliases still require actual compatible audio bytes',
    () async {
      for (final (type, bytes, codec, ms) in [
        ('audio/x-mpeg', mp3Fixture(), 'mp3', 12000),
        ('audio/x-mp3', mp3Fixture(), 'mp3', 12000),
        ('audio/x-flac', flacFixture(), 'flac', 12000),
        ('audio/x-m4a', m4aFixture(), 'aac', 12000),
        ('audio/mp4a-latm', aacFixture(), 'aac', 12000),
        (
          'audio/vnd.wave',
          WaveFixtureTransport().bytes,
          'wav',
          (WaveFixtureTransport().bytes.length - 44) * 1000 ~/ 32000,
        ),
      ]) {
        final wire = _WithType(EncodedFixtureTransport(bytes), type);
        (await openLxAudio(
          wire,
          PcmCancellation(),
          check: LxAudioCheck(ms, expectedCodec: codec),
        )).close();
      }
      await expectLater(
        openLxAudio(
          _WithType(EncodedFixtureTransport(Uint8List(512)), 'audio/x-mpeg'),
          PcmCancellation(),
          check: const LxAudioCheck(12000),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
      await expectLater(
        openLxAudio(
          _WithType(EncodedFixtureTransport(mp3Fixture()), 'text/html'),
          PcmCancellation(),
          check: const LxAudioCheck(12000),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
    },
  );
  for (final marker in ['Xing', 'Info', 'VBRI']) {
    test(
      '$marker frame count controls duration and impossible byte claims are rejected',
      () async {
        final data = mp3Fixture(id3: false);
        final fields = ByteData.sublistView(data);
        data.setAll(36, marker.codeUnits);
        if (marker == 'VBRI') {
          fields.setUint32(50, 460);
        } else {
          fields.setUint32(40, 3);
          fields.setUint32(44, 460);
        }
        final bytesAt = marker == 'VBRI' ? 46 : 48;
        fields.setUint32(bytesAt, data.length);
        (await openLxAudio(
          EncodedFixtureTransport(data),
          PcmCancellation(),
          check: const LxAudioCheck(12000),
        )).close();
        fields.setUint32(bytesAt, data.length + 100);
        await expectLater(
          openLxAudio(
            EncodedFixtureTransport(data),
            PcmCancellation(),
            check: const LxAudioCheck(12000),
          ),
          throwsA(isA<FixtureMediaException>()),
        );
      },
    );
  }
  test(
    'Xing may declare bytes without a frame count on a CBR stream',
    () async {
      final data = mp3Fixture(id3: false);
      final fields = ByteData.sublistView(data);
      data.setAll(36, 'Info'.codeUnits);
      fields.setUint32(40, 2);
      fields.setUint32(44, data.length);
      (await openLxAudio(
        EncodedFixtureTransport(data),
        PcmCancellation(),
        check: const LxAudioCheck(12000),
      )).close();
      fields.setUint32(44, data.length + 1);
      await expectLater(
        openLxAudio(
          EncodedFixtureTransport(data),
          PcmCancellation(),
          check: const LxAudioCheck(12000),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
    },
  );
  test(
    'a fully counted mixed-bitrate track does not need a CBR estimate',
    () async {
      final data = mp3Fixture(id3: false);
      final second = Uint8List(1044)..setAll(0, [255, 251, 224, 0]);
      final bytes = Uint8List.fromList([
        ...data.sublist(0, 417),
        ...second,
        ...data,
      ]);
      final transport = EncodedFixtureTransport(bytes);
      (await openLxAudio(
        transport,
        PcmCancellation(),
        check: const LxAudioCheck(12000),
      )).close();
      await expectLater(
        openLxAudio(
          EncodedFixtureTransport(bytes),
          PcmCancellation(),
          check: const LxAudioCheck(30000),
        ),
        throwsA(isA<LxAudioCheckFailure>()),
      );
      expect(transport.readers.single.closed, isTrue);
    },
  );
}

class _WithType implements FixtureRangeTransport {
  _WithType(this.transport, this.type);
  final EncodedFixtureTransport transport;
  final String type;
  @override
  Future<FixtureRangeResponse> open(
    int offset,
    String? validator,
    PcmCancellation cancellation,
  ) async {
    final r = await transport.open(offset, validator, cancellation);
    return FixtureRangeResponse(
      status: r.status,
      headers: {
        ...r.headers,
        'content-type': [type],
      },
      body: r.body,
    );
  }
}
