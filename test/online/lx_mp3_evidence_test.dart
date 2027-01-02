import 'package:motif/audio/controlled_encoded.dart';

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_download.dart';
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
      Uint8List(144000 * k ~/ 44100 + pad)..setAll(0, [
        255,
        251,
        const {32: 16, 80: 96, 128: 144, 320: 224}[k]! + 2 * pad,
        0,
      ]),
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

// A leading ID3v2 tag, one timing carrier, 461 silent audio frames and
// ID3v1. The Info size predates the trailer. Xing counts both tags.
const _leading = 337;
Uint8List _timedMp3({bool vbr = false, int frames = 461, int delta = 0}) {
  final mpeg = _frames(462, (i) => vbr && i.isOdd ? 128 : 320);
  final end = _leading + mpeg.length;
  final bytes = Uint8List(end + 128)
    ..setAll(0, [73, 68, 51, 3, 0, 0, 0, 0, 2, 71])
    ..setAll(_leading, mpeg)
    ..setAll(_leading + 36, (vbr ? 'Xing' : 'Info').codeUnits)
    ..setAll(end, 'TAG'.codeUnits);
  ByteData.sublistView(bytes)
    ..setUint32(_leading + 40, 3)
    ..setUint32(_leading + 44, frames)
    ..setUint32(_leading + 48, (vbr ? bytes.length : end) + delta);
  return bytes;
}

void main() {
  const high = LxAudioCheck(
    12000,
    expectedCodec: 'mp3',
    playbackQuality: OnlineQuality.high,
  );
  test(
    'a 365-byte Info overstatement needs neither a tail GET nor a full read',
    () async {
      // Retain the original clipped response and also check a complete stream
      // whose Info byte count alone is stale. Both use clock-based padding.
      const id3 = 101, carrier = 1044, frames = 12090, clipped = 12633495;
      final audio = _frames(frames, (_) => 320);
      final full = Uint8List(id3 + carrier + audio.length)
        ..setAll(0, [73, 68, 51, 4, 0, 0, 0, 0, 0, id3 - 10])
        ..setAll(id3, [255, 251, 224, 0])
        ..setAll(id3 + 36, 'Info'.codeUnits)
        ..setAll(id3 + carrier, audio);
      ByteData.sublistView(full)
        ..setUint32(id3 + 40, 3)
        ..setUint32(id3 + 44, frames);
      expect(carrier + audio.length, clipped + 365);
      for (final (length, tag) in [
        for (final length in [clipped, full.length])
          for (final tag in ['"same-file"', null]) (length, tag),
      ]) {
        final bytes = Uint8List.sublistView(full, 0, length);
        ByteData.sublistView(bytes).setUint32(id3 + 48, length + 365);
        final wire = EncodedFixtureTransport(bytes)..tag = tag;
        final info = LxMediaInspection();
        final input = await openLxAudio(
          wire,
          PcmCancellation(),
          keepCountedMp3: true,
          check: LxAudioCheck(
            315000,
            expectedCodec: 'mp3',
            playbackQuality: OnlineQuality.high,
            inspection: info,
          ),
        ) as ControlledEncodedInput;
        expect(info.declaredBytes, length + 365);
        expect(info.contentLength, bytes.length);
        expect(info.strongEtag, tag != null);
        expect(info.prefixFrames, 4);
        expect(info.audioBitrate, 320000);
        expect(info.timingMethod, Mp3TimingMethod.header);
        expect(info.measuredMs, 315820);
        expect(info.audioOffset, id3);
        expect(info.probeBytes, id3 + carrier + 1044 + 1045 + 4);
        expect(input.size, bytes.length - id3);
        expect(input.seekable, tag != null);
        expect(wire.opens, [(0, null)]);
        expect(wire.readers.single.offset, info.probeBytes);
        input.close();
        expect(wire.readers.single.closed, isTrue);
      }
    },
  );
  test(
    'Info allows a split final frame but ID3 cannot replace missing audio',
    () async {
      final bytes = mp3Fixture(kbps: 320, timing: true);
      const frame = 1044;
      for (final missing in [frame - 1, frame + 1]) {
        final wire = EncodedFixtureTransport(
          Uint8List.sublistView(bytes, 0, bytes.length - missing),
        );
        final info = LxMediaInspection();
        final result = openLxAudio(
          wire,
          PcmCancellation(),
          check: LxAudioCheck(
            12000,
            expectedCodec: 'mp3',
            playbackQuality: OnlineQuality.high,
            inspection: info,
          ),
        );
        if (missing < frame) {
          (await result).close();
        } else {
          await expectLater(result, throwsA(isA<FixtureMediaException>()));
          expect(info.timingIssue, Mp3TimingIssue.countSizeMismatch);
        }
        expect(wire.readers.single.offset, 74 + 3 * frame + 4);
        expect(wire.readers.single.closed, isTrue);
      }
    },
  );
  for (final marker in ['Info', 'Xing', 'VBRI']) {
    test(
      'script playback accepts a retagged $marker but still checks all four headers',
      () async {
        final bytes = mp3Fixture(id3: false, timing: true)
          ..setAll(36, marker.codeUnits);
        final data = ByteData.sublistView(bytes);
        if (marker == 'VBRI') data.setUint32(50, 460);
        data.setUint32(marker == 'VBRI' ? 46 : 48, bytes.length + 365);
        const playback = LxAudioCheck(
          12000,
          playbackQuality: OnlineQuality.standard,
        );
        final wire = EncodedFixtureTransport(bytes);
        (await openLxAudio(wire, PcmCancellation(), check: playback)).close();
        expect(wire.opens, [
          (0, null),
          if (marker != 'Info') (bytes.length - 128, wire.tag),
        ]);
        expect(wire.readers.first.offset, 3 * 417 + 4);
        await expectLater(
          downloadLxAudio(
            EncodedFixtureTransport(bytes),
            PcmCancellation(),
            (_) async => fail('unexpected write'),
            (_) => fail('unexpected size'),
            check: const LxAudioCheck(
              12000,
              downloadQuality: OnlineQuality.standard,
            ),
          ),
          throwsA(isA<FixtureMediaException>()),
        );
        bytes[3 * 417] = 0;
        await expectLater(
          openLxAudio(
            EncodedFixtureTransport(bytes),
            PcmCancellation(),
            check: playback,
          ),
          throwsA(isA<FixtureMediaException>()),
        );
      },
    );
  }
  for (final marker in ['Xing', 'VBRI']) {
    test(
      '$marker bitrate excludes APEv2 artwork and ID3v1 from a complete VBR track',
      () async {
        final audio = _frames(921, (i) => i > 0 && (i - 1) % 92 < 45 ? 80 : 32)
          ..setAll(36, marker.codeUnits);
        ByteData.sublistView(audio)
          ..setUint32(40, 3)
          ..setUint32(marker == 'VBRI' ? 50 : 44, 920)
          ..setUint32(marker == 'VBRI' ? 46 : 48, audio.length);
        final tagged =
            (BytesBuilder(copy: false)
                  ..add(audio)
                  ..add(_ape(432432))
                  ..add(Uint8List(128)..setAll(0, 'TAG'.codeUnits)))
                .takeBytes();
        const ms = 920 * 1152 * 1000 / 44100;
        expect(audio.length * 8000 / ms, closeTo(55500, 100));
        expect(tagged.length * 8000 / ms, closeTo(199500, 100));
        for (final (bytes, warm) in [
          (audio, false),
          (tagged, false),
          (tagged, true),
        ]) {
          final wire = EncodedFixtureTransport(bytes);
          final info = LxMediaInspection();
          final input = await openLxAudio(
            wire,
            PcmCancellation(),
            preload: warm ? LxPreloadBudget() : null,
            check: LxAudioCheck(
              24000,
              playbackQuality: OnlineQuality.standard,
              inspection: info,
            ),
          ) as ControlledEncodedInput;
          expect(info.audioBitrate, closeTo(55500, 100));
          expect(info.measuredMs, ms.round());
          expect(info.timingMethod, Mp3TimingMethod.header);
          expect(info.probeBytes, lessThan(warm ? 70 * 1024 : 4096));
          expect(wire.opens.length, lessThanOrEqualTo(5));
          expect(
            wire.opens.skip(1).every((range) => range.$2 == wire.tag),
            isTrue,
          );
          expect(input.size, bytes.length);
          input.close();
          expect(wire.readers.every((reader) => reader.closed), isTrue);
        }
        await expectLater(
          openLxAudio(
            EncodedFixtureTransport(tagged),
            PcmCancellation(),
            check: const LxAudioCheck(
              24000,
              playbackQuality: OnlineQuality.high,
            ),
          ),
          throwsA(
            isA<LxAudioCheckFailure>().having(
              (error) => error.issue,
              'issue',
              LxAudioCheckIssue.wrongQuality,
            ),
          ),
        );
        final unvalidated = EncodedFixtureTransport(tagged)
          ..tag = null
          ..ranges = false;
        await expectLater(
          openLxAudio(
            unvalidated,
            PcmCancellation(),
            check: const LxAudioCheck(
              24000,
              playbackQuality: OnlineQuality.standard,
            ),
            preload: LxPreloadBudget(),
          ),
          throwsA(isA<LxPreloadLimit>()),
        );
        final counted = LxMediaInspection();
        (await openLxAudio(
          unvalidated,
          PcmCancellation(),
          check: LxAudioCheck(
            24000,
            playbackQuality: OnlineQuality.standard,
            inspection: counted,
          ),
        )).close();
        expect(counted.timingMethod, Mp3TimingMethod.countedFrames);
        expect(counted.audioBitrate, closeTo(55500, 100));
        expect(unvalidated.opens, [(0, null), (0, null)]);
        expect(unvalidated.readers.every((reader) => reader.closed), isTrue);

        final changed = EncodedFixtureTransport(tagged);
        await expectLater(
          openLxAudio(
            _Changed(changed),
            PcmCancellation(),
            check: const LxAudioCheck(
              24000,
              playbackQuality: OnlineQuality.standard,
            ),
          ),
          throwsA(
            isA<LxAudioCheckFailure>().having(
              (error) => error.issue,
              'issue',
              LxAudioCheckIssue.unknownVbrDuration,
            ),
          ),
        );
        expect(changed.readers.every((reader) => reader.closed), isTrue);
      },
    );

    test(
      'a fast $marker intro and a small size drift do not force a full VBR read',
      () async {
        final bytes = _frames(921, (i) => i.isOdd ? 320 : 128)
          ..setAll(36, marker.codeUnits);
        ByteData.sublistView(bytes)
          ..setUint32(40, 3)
          ..setUint32(marker == 'VBRI' ? 50 : 44, 920)
          ..setUint32(marker == 'VBRI' ? 46 : 48, bytes.length + 365);
        for (final expectedCodec in ['mp3', null]) {
          final wire = EncodedFixtureTransport(bytes);
          final info = LxMediaInspection();
          final input = await openLxAudio(
            wire,
            PcmCancellation(),
            check: LxAudioCheck(
              24000,
              expectedCodec: expectedCodec,
              playbackQuality: OnlineQuality.high,
              inspection: info,
            ),
          );
          input.close();
          expect(info.timingMethod, Mp3TimingMethod.header);
          expect(info.probeBytes, lessThan(4096));
          expect(wire.opens, [(0, null), (bytes.length - 128, wire.tag)]);
        }
      },
    );

    test(
      'a low-rate $marker intro cannot conceal a missing high-rate ending',
      () async {
        // The first frames are 128k. The clipped response could hold 60 s
        // at that rate, but the actual 320k frames last only 26 s.
        int rate(int i) => i < 7 ? 128 : 320;
        final clip = _frames(1001, rate)..setAll(36, marker.codeUnits);
        ByteData.sublistView(clip)
          ..setUint32(40, 3)
          ..setUint32(marker == 'VBRI' ? 50 : 44, 2297)
          ..setUint32(marker == 'VBRI' ? 46 : 48, _frames(2298, rate).length);
        final info = LxMediaInspection();
        await expectLater(
          openLxAudio(
            EncodedFixtureTransport(clip),
            PcmCancellation(),
            check: LxAudioCheck(
              60000,
              playbackQuality: OnlineQuality.standard,
              inspection: info,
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
        expect(info.timingMethod, Mp3TimingMethod.countedFrames);
        expect(info.measuredMs, 26122);
      },
    );

    test(
      'a $marker clip retaining a full-file count and size is never timed as the original',
      () async {
        final bytes = mp3Fixture(id3: false, frames: 2297, timing: true)
          ..setAll(36, marker.codeUnits);
        if (marker == 'VBRI') {
          ByteData.sublistView(bytes)
            ..setUint32(46, bytes.length)
            ..setUint32(50, 2297);
        }
        for (final expectedCodec in ['mp3', null]) {
          final clip = Uint8List.sublistView(bytes, 0, 1148 * 417);
          final wire = EncodedFixtureTransport(clip);
          final info = LxMediaInspection();
          await expectLater(
            openLxAudio(
              wire,
              PcmCancellation(),
              check: LxAudioCheck(
                60000,
                expectedCodec: expectedCodec,
                playbackQuality: OnlineQuality.standard,
                inspection: info,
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
          expect(info.timingMethod, Mp3TimingMethod.countedFrames);
          expect(info.measuredMs, closeTo(30000, 50));
          expect(wire.readers.single.closed, isTrue);
        }
      },
    );
  }
  test(
    'an absent VBRI count can be recovered after a constant prefix',
    () async {
      final bytes = _frames(921, (i) => i < 12 || i.isEven ? 320 : 128)
        ..setAll(36, 'VBRI'.codeUnits);
      ByteData.sublistView(bytes).setUint32(46, bytes.length);
      final wire = EncodedFixtureTransport(bytes);
      final info = LxMediaInspection();
      final input = await openLxAudio(
        wire,
        PcmCancellation(),
        check: LxAudioCheck(
          24000,
          playbackQuality: OnlineQuality.high,
          inspection: info,
        ),
      );
      input.close();
      expect(info.timingMethod, Mp3TimingMethod.countedFrames);
      expect(info.measuredMs, 24033);
      expect(wire.opens, [(0, null)]);
    },
  );
  test(
    'an ETag does not preclude counting mixed-rate audio without a frame clock',
    () async {
      final bytes = xingVbrFixture();
      // Discard the optional size flag. The prefix still contains mixed rates.
      ByteData.sublistView(bytes).setUint32(74 + 40, 0);
      final wire = EncodedFixtureTransport(bytes);
      final info = LxMediaInspection();
      final input = await openLxAudio(
        wire,
        PcmCancellation(),
        check: LxAudioCheck(
          24000,
          playbackQuality: OnlineQuality.high,
          inspection: info,
        ),
      );
      input.close();
      expect(info.timingMethod, Mp3TimingMethod.countedFrames);
      expect(info.measuredMs, 24033);
      expect(wire.opens, [(0, null)]);
      expect(wire.readers.single.closed, isTrue);
    },
  );
  test(
    'Info uses the 128k audio frames despite a 320k carrier and APEv2 cover',
    () async {
      const frames = 2297;
      final carrier = mp3Fixture(
        id3: false,
        frames: 1,
        kbps: 320,
        timing: true,
      );
      final audio = _frames(frames, (_) => 128);
      ByteData.sublistView(carrier)
        ..setUint32(44, frames)
        ..setUint32(48, carrier.length + audio.length);
      final bytes =
          (BytesBuilder(copy: false)
                ..add(carrier)
                ..add(audio)
                ..add(_ape(294207)))
              .takeBytes();
      expect((bytes.length * 8 * 44100 / (frames * 1152)).round(), 167378);
      for (final quality in [OnlineQuality.standard, OnlineQuality.high]) {
        final wire = EncodedFixtureTransport(bytes);
        final info = LxMediaInspection();
        final result = openLxAudio(
          wire,
          PcmCancellation(),
          check: LxAudioCheck(
            60000,
            expectedCodec: 'mp3',
            playbackQuality: quality,
            inspection: info,
          ),
        );
        if (quality == OnlineQuality.standard) {
          final input = await result as ControlledEncodedInput;
          expect(input.size, bytes.length);
          input.close();
        } else {
          await expectLater(
            result,
            throwsA(
              isA<LxAudioCheckFailure>().having(
                (e) => e.issue,
                'issue',
                LxAudioCheckIssue.wrongQuality,
              ),
            ),
          );
        }
        expect(info.audioBitrate, 128000);
        expect(wire.readers.single.offset, lessThan(4096));
        expect(wire.readers.single.closed, isTrue);
      }
    },
  );
  test(
    'without a frame count a stale size still requires independent timing',
    () async {
      final bytes = _timedMp3(frames: 0, delta: 129);
      final wire = EncodedFixtureTransport(bytes);
      (await openLxAudio(wire, PcmCancellation(), check: high)).close();
      expect(wire.readers.single.offset, bytes.length);
      bytes[_leading + 20 * 144000 * 320 ~/ 44100] = 0;
      final info = LxMediaInspection();
      await expectLater(
        openLxAudio(
          EncodedFixtureTransport(bytes),
          PcmCancellation(),
          check: LxAudioCheck(
            12000,
            expectedCodec: 'mp3',
            playbackQuality: OnlineQuality.high,
            inspection: info,
          ),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(info.timingStep, Mp3TimingStep.countFrames);
    },
  );
  for (final zeroFrames in [false, true]) {
    test(
      'Xing including ID3 gets a full count even with an ETag (zeroFrames=$zeroFrames)',
      () async {
        final bytes = xingVbrFixture(zeroFrames: zeroFrames);
        final wire = EncodedFixtureTransport(bytes);
        final info = LxMediaInspection();
        final input = await openLxAudio(
          wire,
          PcmCancellation(),
          keepCountedMp3: true,
          frameCountTimeout: const Duration(seconds: 3),
          check: LxAudioCheck(
            24000,
            expectedCodec: 'mp3',
            playbackQuality: OnlineQuality.high,
            inspection: info,
          ),
        ) as ControlledEncodedInput;
        expect(info.strongEtag, isTrue);
        expect(info.declaredFrames, zeroFrames ? 0 : null);
        expect(info.declaredBytes, bytes.length);
        expect(info.timingMethod, Mp3TimingMethod.countedFrames);
        expect(info.measuredMs, 24033);
        expect(info.audioBitrate, 223716);
        expect(info.probeBytes, bytes.length);
        expect(wire.readers.single.closed, isTrue);
        const offset = 1044 + 400 * (417 + 1044);
        final read = await input.openAt(offset, PcmCancellation());
        final pos = info.audioOffset! + offset;
        expect(await read.read(32), bytes.sublist(pos, pos + 32));
        read.close();
        input.close();
        expect(wire.opens, [(0, null)]);
      },
    );
  }
  test(
    'a counted Xing stream must match the track through its last frame',
    () async {
      final bytes = xingVbrFixture();
      await expectLater(
        openLxAudio(
          EncodedFixtureTransport(bytes),
          PcmCancellation(),
          check: high,
        ),
        throwsA(
          isA<LxAudioCheckFailure>().having(
            (e) => e.issue,
            'issue',
            LxAudioCheckIssue.wrongDuration,
          ),
        ),
      );
      bytes[bytes.length - 128 - 1044] = 0;
      final wire = EncodedFixtureTransport(bytes);
      await expectLater(
        openLxAudio(wire, PcmCancellation(), check: high),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(wire.readers.single.offset, bytes.length);
      expect(wire.readers.single.closed, isTrue);
    },
  );
  test('the Xing count budget includes the leading ID3 bytes', () async {
    final bytes = Uint8List(lxMaximumAudioMetadata + 1)
      ..setAll(0, xingVbrFixture());
    ByteData.sublistView(bytes).setUint32(74 + 44, bytes.length);
    final wire = EncodedFixtureTransport(bytes);
    await expectLater(
      openLxAudio(wire, PcmCancellation(), check: high),
      throwsA(
        isA<LxAudioCheckFailure>().having(
          (e) => e.issue,
          'issue',
          LxAudioCheckIssue.unknownVbrDuration,
        ),
      ),
    );
    expect(wire.readers.single.offset, lessThan(8192));
    expect(wire.readers.single.closed, isTrue);
  });
  for (final vbr in [false, true]) {
    test(
      'foreground replays the measured prefix without counting trailers (VBR=$vbr)',
      () async {
        final bytes = _timedMp3(vbr: vbr);
        final wire = EncodedFixtureTransport(bytes);
        final info = LxMediaInspection();
        final input = await openLxAudio(
          wire,
          PcmCancellation(),
          keepCountedMp3: true,
          check: LxAudioCheck(
            12000,
            expectedCodec: 'mp3',
            playbackQuality: OnlineQuality.high,
            inspection: info,
          ),
        ) as ControlledEncodedInput;
        expect(info.timingMethod, Mp3TimingMethod.header);
        expect(info.measuredMs, (461 * 1152 * 1000 / 44100).round());
        expect(info.probeBytes, lessThan(4096));
        final reader = await input.openAt(0, PcmCancellation());
        final prefixEnd = wire.readers.first.offset;
        final prefix = await reader.read(4096);
        expect(prefix, bytes.sublist(_leading, prefixEnd));
        expect(await reader.read(32), bytes.sublist(prefixEnd, prefixEnd + 32));
        reader.close();
        input.close();
        expect(wire.opens, [
          (0, null),
          if (vbr) ...[
            (bytes.length - 128, wire.tag),
            (bytes.length - 256, wire.tag),
          ],
        ]);
        expect(wire.readers.every((reader) => reader.closed), isTrue);
      },
    );
  }
  test('foreground still checks duration and the actual tier with an oversized Info tag', () async {
    for (final (ms, quality, issue) in [
      (30000, OnlineQuality.high, LxAudioCheckIssue.wrongDuration),
      (12000, OnlineQuality.standard, LxAudioCheckIssue.wrongQuality),
    ]) {
      await expectLater(
        openLxAudio(
          EncodedFixtureTransport(_timedMp3(delta: 129)),
          PcmCancellation(),
          check: LxAudioCheck(
            ms,
            expectedCodec: 'mp3',
            playbackQuality: quality,
          ),
        ),
        throwsA(
          isA<LxAudioCheckFailure>().having((e) => e.issue, 'issue', issue),
        ),
      );
    }
  });
  test(
    'no recount for preload or download, with no retry or destination write',
    () async {
      for (final (bytes, ms, limit) in [
        (_timedMp3(), 12000, 2048),
        (xingVbrFixture(), 24000, 8192),
      ]) {
        final wire = EncodedFixtureTransport(bytes);
        await expectLater(
          openLxAudio(
            wire,
            PcmCancellation(),
            check: LxAudioCheck(
              ms,
              expectedCodec: 'mp3',
              playbackQuality: OnlineQuality.high,
            ),
            preload: LxPreloadBudget(),
          ),
          throwsA(isA<FixtureMediaException>()),
        );
        expect(wire.readers.single.offset, lessThan(limit));
        expect(wire.readers.single.closed, isTrue);
        final download = EncodedFixtureTransport(wire.bytes);
        await expectLater(
          downloadLxAudio(
            download,
            PcmCancellation(),
            (_) async => fail('unexpected write'),
            (_) => fail('unexpected total'),
            check: LxAudioCheck(ms, downloadQuality: OnlineQuality.high),
          ),
          throwsA(isA<FixtureMediaException>()),
        );
        expect(download.readers.single.offset, lessThan(limit));
        expect(download.readers.single.closed, isTrue);
      }
    },
  );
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
  for (final id3 in [false, true]) {
    test(
      'one MP3 suffix serves both the delimiter and the terminal chain (ID3v1: $id3)',
      () async {
        final audio = _frames(2000, (_) => 320);
        final data = Uint8List(audio.length + (id3 ? 128 : 0))
          ..setAll(0, audio);
        if (id3) data.setAll(audio.length, 'TAG'.codeUnits);
        for (final warm in [false, true]) {
          final wire = EncodedFixtureTransport(data);
          final budget = warm ? LxPreloadBudget() : null;
          final info = LxMediaInspection();
          final player = await openLxAudio(
            wire,
            PcmCancellation(),
            check: LxAudioCheck(52245, inspection: info),
            preload: budget,
          );
          player.close();
          expect(info.timingMethod, Mp3TimingMethod.sampledCbr);
          expect(wire.opens, [
            (0, null),
            (data.length - 8320, wire.tag),
            ((audio.length - 8192) ~/ 2, wire.tag),
          ]);
          expect(wire.readers.every((r) => r.closed), isTrue);
          expect(info.probeBytes, wire.readers.first.offset + 8320 + 8192);
          if (budget != null) {
            expect(
              LxPreloadBudget.maxMediaBytes - budget.mediaBytesLeft,
              info.probeBytes,
            );
          }
        }
        // A terminal frame must still end exactly at the audio boundary.
        data[audio.length - 1045] = 0;
        data[audio.length - 1044] = 0;
        await expectLater(
          openLxAudio(
            EncodedFixtureTransport(data),
            PcmCancellation(),
            check: const LxAudioCheck(52245),
          ),
          throwsA(isA<LxAudioCheckFailure>()),
        );
      },
    );
  }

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
  test('stale Info size does not force a tail probe, but seeks still need the same validator', () async {
    final audio = _frames(2000, (_) => 320);
    final bytes = Uint8List(audio.length + 128)
      ..setAll(0, audio)
      ..setAll(36, 'Info'.codeUnits)
      ..setAll(audio.length, 'TAG'.codeUnits);
    ByteData.sublistView(bytes)
      ..setUint32(40, 3)
      ..setUint32(44, 2000)
      ..setUint32(48, bytes.length + 10);
    const check = LxAudioCheck(
      52245,
      expectedCodec: 'mp3',
      playbackQuality: OnlineQuality.high,
    );
    final changed = EncodedFixtureTransport(bytes);
    final input = await openLxAudio(
      _Changed(changed),
      PcmCancellation(),
      check: check,
    ) as ControlledEncodedInput;
    expect(changed.opens, [(0, null)]);
    await expectLater(
      input.openAt(input.size - 8192, PcmCancellation()),
      throwsA(isA<FixtureMediaException>()),
    );
    input.close();
    expect(changed.opens, hasLength(2));
    expect(changed.readers.every((reader) => reader.closed), isTrue);
  });
  test('changed range validator cannot authenticate an MP3 tail', () async {
    final bytes = _frames(2000, (_) => 320);
    final base = EncodedFixtureTransport(bytes);
    final transport = _Changed(base);
    final info = LxMediaInspection();
    await expectLater(
      openLxAudio(
        transport,
        PcmCancellation(),
        check: LxAudioCheck(52245, inspection: info),
      ),
      throwsA(isA<LxAudioCheckFailure>()),
    );
    expect(info.timingStep, Mp3TimingStep.trailingTags);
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
