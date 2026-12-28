import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_media_inspection.dart';
import 'package:motif/online/lx/lx_download.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';

import '../support/lx_encoded_fixture.dart';

// Self-generated silent MPEG-1 Layer III frames. Reproduce the observed size
// and early probe boundary without using the user's song or any signed URL.
const _id3 = 91, _bytes = 9042459, _count = 8654;
Uint8List _taggedCbr({
  String marker = 'Info',
  int id3 = _id3,
  int bytes = _bytes,
  int count = _count,
  int? declaredBytes,
  int? frames,
}) {
  final data = Uint8List(bytes), view = ByteData.sublistView(data);
  data.setAll(0, [73, 68, 51, 4, 0, 0, 0, 0, 0, id3 - 10]);
  var pos = id3;
  final padded = bytes - id3 - count * 1044;
  for (var i = 0; i < count; i++) {
    final pad = i >= count - padded ? 1 : 0;
    data.setAll(pos, [255, 251, 224 + 2 * pad, 0]);
    pos += 1044 + pad;
  }
  expect(pos, bytes);
  data.setAll(id3 + 36, marker.codeUnits);
  if (marker == 'VBRI') {
    view.setUint32(id3 + 46, declaredBytes ?? bytes);
    view.setUint32(id3 + 50, frames ?? count);
  } else {
    view.setUint32(id3 + 40, 3);
    view.setUint32(id3 + 44, frames ?? count);
    view.setUint32(id3 + 48, declaredBytes ?? bytes);
  }
  return data;
}

void main() {
  test(
    'foreground checks the last frames before accepting a 365-byte Info excess',
    () async {
      final bytes = _taggedCbr(
        id3: 101,
        bytes: 12633495,
        count: 12090,
        declaredBytes: 12633860,
      );
      final wire = EncodedFixtureTransport(bytes);
      final info = LxMediaInspection();
      final input = await openLxAudio(
        wire,
        PcmCancellation(),
        check: LxAudioCheck(
          315000,
          expectedCodec: 'mp3',
          playbackQuality: OnlineQuality.high,
          inspection: info,
        ),
      ) as ControlledEncodedInput;
      expect(info.timingMethod, Mp3TimingMethod.header);
      expect(info.timingIssue, isNull);
      expect(info.measuredMs, 315820);
      expect(info.audioOffset, 101);
      expect(info.probeBytes, lessThan(8192));
      expect(input.size, bytes.length - 101);
      expect(wire.opens, [(0, null), (bytes.length - 8192, wire.tag)]);
      expect(wire.readers.first.offset, info.probeBytes);
      expect(wire.readers.last.closed, isTrue);
      input.close();
      expect(wire.readers.first.closed, isTrue);

      for (final (ms, quality, issue) in [
        (360000, OnlineQuality.high, LxAudioCheckIssue.wrongDuration),
        (315000, OnlineQuality.standard, LxAudioCheckIssue.wrongQuality),
      ]) {
        await expectLater(
          openLxAudio(
            EncodedFixtureTransport(bytes),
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
    },
  );
  test(
    'a 500-byte cut still fits the CBR count but splits the last frame',
    () async {
      final bytes = _taggedCbr();
      final cut = Uint8List.sublistView(bytes, 0, bytes.length - 500);
      final wire = EncodedFixtureTransport(cut);
      final info = LxMediaInspection();
      await expectLater(
        openLxAudio(
          wire,
          PcmCancellation(),
          check: LxAudioCheck(
            226000,
            expectedCodec: 'mp3',
            playbackQuality: OnlineQuality.high,
            inspection: info,
          ),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(info.timingIssue, Mp3TimingIssue.payloadBounds);
      expect(wire.opens, [(0, null), (cut.length - 8192, wire.tag)]);
      expect(wire.readers.every((reader) => reader.closed), isTrue);
    },
  );
  test(
    'an Info excess without a validator requires a full frame scan',
    () async {
      const check = LxAudioCheck(
        226000,
        expectedCodec: 'mp3',
        playbackQuality: OnlineQuality.high,
      );
      final bytes = _taggedCbr(declaredBytes: _bytes + 200);
      final wire = EncodedFixtureTransport(bytes)..tag = null;
      (await openLxAudio(wire, PcmCancellation(), check: check)).close();
      expect(wire.readers.single.offset, bytes.length);
      final cut = EncodedFixtureTransport(
        Uint8List.sublistView(bytes, 0, _bytes - 500),
      )..tag = null;
      await expectLater(
        openLxAudio(cut, PcmCancellation(), check: check),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(cut.readers.single.closed, isTrue);
    },
  );
  test(
    'Info excess requires a consistent CBR count and foreground playback',
    () async {
      const check = LxAudioCheck(
        226000,
        expectedCodec: 'mp3',
        playbackQuality: OnlineQuality.high,
      );
      final bytes = _taggedCbr(declaredBytes: _bytes + 200);
      (await openLxAudio(
        EncodedFixtureTransport(bytes),
        PcmCancellation(),
        check: check,
      )).close();
      final warm = EncodedFixtureTransport(bytes);
      await expectLater(
        openLxAudio(
          warm,
          PcmCancellation(),
          check: check,
          preload: LxPreloadBudget(),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(warm.readers.single.offset, 1139);
      final download = EncodedFixtureTransport(bytes);
      await expectLater(
        downloadLxAudio(
          download,
          PcmCancellation(),
          (_) async => fail('unexpected write'),
          (_) => fail('unexpected total'),
          check: const LxAudioCheck(
            226000,
            expectedCodec: 'mp3',
            downloadQuality: OnlineQuality.high,
          ),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(download.readers.single.offset, 1139);
      for (final bad in [
        _taggedCbr(declaredBytes: _bytes - _id3 + 1044),
        _taggedCbr(declaredBytes: _bytes + 200, frames: 0),
        _taggedCbr(declaredBytes: _bytes + 200, frames: _count + 20),
        _taggedCbr(declaredBytes: _bytes + 200, marker: 'Xing'),
        _taggedCbr(declaredBytes: _bytes + 200)..[_id3 + 7 * 1044 + 2] = 144,
      ]) {
        await expectLater(
          openLxAudio(
            EncodedFixtureTransport(bad),
            PcmCancellation(),
            check: check,
          ),
          throwsA(isA<FixtureMediaException>()),
        );
      }
    },
  );
  test('a contradictory byte claim reports the exact timing branch and probe offset without reading more data', () async {
    final info = LxMediaInspection();
    final wire = EncodedFixtureTransport(_taggedCbr(declaredBytes: _bytes + 1));
    await expectLater(
      openLxAudio(
        wire,
        PcmCancellation(),
        check: LxAudioCheck(226000, inspection: info),
      ),
      throwsA(isA<FixtureMediaException>()),
    );
    expect(info.stage, LxMediaProbeStage.mp3Timing);
    expect(info.timingIssue, Mp3TimingIssue.byteCount);
    expect(info.timingHeader, Mp3TimingHeader.info);
    expect(info.audioOffset, 91);
    expect(info.probeBytes, 1139);
    expect(info.declaredFrames, _count);
    expect(info.declaredBytes, _bytes + 1);
    expect(info.measuredMs, isNull);
    expect(wire.opens, hasLength(1));
  });
  test('a metadata-only Info carrier may differ from the CBR audio, and short VBR audio can be counted exactly', () async {
    final carrier = Uint8List(1044)
      ..setAll(0, [255, 251, 224, 0])
      ..setAll(36, 'Info'.codeUnits);
    final audio = mp3Fixture(id3: false),
        mixed = Uint8List.fromList([
          ...carrier,
          ...audio.sublist(0, 417),
          ...carrier,
          ...audio,
        ]);
    (await openLxAudio(
      EncodedFixtureTransport(Uint8List.fromList([...carrier, ...audio])),
      PcmCancellation(),
      check: const LxAudioCheck(12000, downloadQuality: OnlineQuality.standard),
    )).close();
    (await openLxAudio(
      EncodedFixtureTransport(mixed),
      PcmCancellation(),
      check: const LxAudioCheck(12000),
    )).close();
    await expectLater(
      openLxAudio(
        EncodedFixtureTransport(mixed),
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
  for (final marker in ['Info', 'Xing', 'VBRI']) {
    test(
      '$marker counts that include a verified leading ID3 can describe a full 320k track',
      () async {
        final wire = EncodedFixtureTransport(_taggedCbr(marker: marker));
        final input = await openLxAudio(
          wire,
          PcmCancellation(),
          check: const LxAudioCheck(226000, expectedCodec: 'mp3'),
        ) as ControlledEncodedInput;
        expect(input.format, ControlledAudioFormat.mp3);
        expect(input.size, _bytes - _id3);
        expect(wire.opens, hasLength(1));
        input.close();
      },
    );
  }
  test('unset optional size is not truncation; absent frame count requires independent CBR evidence', () async {
    for (final frames in [0, _count]) {
      final input = await openLxAudio(
        EncodedFixtureTransport(_taggedCbr(declaredBytes: 0, frames: frames)),
        PcmCancellation(),
        check: const LxAudioCheck(226000),
      );
      input.close();
    }
  });
  test('an unexplained oversize, inconsistent count, bad frames and a short preview remain rejected', () async {
    for (final bytes in [
      _taggedCbr(declaredBytes: _bytes + 1),
      _taggedCbr(frames: _count + 200),
      _taggedCbr()..[_id3 + 3 * 1044] = 0,
      _taggedCbr().sublist(0, _bytes - 80000),
    ]) {
      await expectLater(
        openLxAudio(
          EncodedFixtureTransport(bytes),
          PcmCancellation(),
          check: const LxAudioCheck(226000),
        ),
        throwsA(isA<FixtureMediaException>()),
      );
    }
    await expectLater(
      openLxAudio(
        EncodedFixtureTransport(_taggedCbr()),
        PcmCancellation(),
        check: const LxAudioCheck(300000),
      ),
      throwsA(isA<LxAudioCheckFailure>()),
    );
  });
  test('preload uses the same proof and checked download preserves original bytes and tier', () async {
    final bytes = _taggedCbr(), wire = EncodedFixtureTransport(bytes);
    final input = await openLxAudio(
      wire,
      PcmCancellation(),
      preload: LxPreloadBudget(),
      check: const LxAudioCheck(226000, expectedCodec: 'mp3'),
    );
    input.close();
    expect(wire.opens, hasLength(1));
    var pos = 0;
    final ext = await downloadLxAudio(
      EncodedFixtureTransport(bytes),
      PcmCancellation(),
      (chunk) async {
        for (var i = 0; i < chunk.length; i++) {
          if (chunk[i] != bytes[pos + i]) {
            fail('Changed download at ${pos + i}');
          }
        }
        pos += chunk.length;
      },
      (size) => expect(size, _bytes),
      check: const LxAudioCheck(226000, downloadQuality: OnlineQuality.high),
    );
    expect(ext, 'mp3');
    expect(pos, _bytes);
  });
}
