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

// Self-generated silent MPEG-1 Layer III frames.
const _id3 = 91, _bytes = 9042459, _count = 8654;
Uint8List _taggedCbr({
  String marker = 'Info',
  int? declaredBytes,
  int? frames,
}) {
  final data = Uint8List(_bytes), view = ByteData.sublistView(data);
  data.setAll(0, [73, 68, 51, 4, 0, 0, 0, 0, 0, _id3 - 10]);
  var pos = _id3;
  const padded = _bytes - _id3 - _count * 1044;
  for (var i = 0; i < _count; i++) {
    final pad = i >= _count - padded ? 1 : 0;
    data.setAll(pos, [255, 251, 224 + 2 * pad, 0]);
    pos += 1044 + pad;
  }
  expect(pos, _bytes);
  data.setAll(_id3 + 36, marker.codeUnits);
  if (marker == 'VBRI') {
    view.setUint32(_id3 + 46, declaredBytes ?? _bytes);
    view.setUint32(_id3 + 50, frames ?? _count);
  } else {
    view.setUint32(_id3 + 40, 3);
    view.setUint32(_id3 + 44, frames ?? _count);
    view.setUint32(_id3 + 48, declaredBytes ?? _bytes);
  }
  return data;
}

void main() {
  const high = LxAudioCheck(
    226000,
    expectedCodec: 'mp3',
    playbackQuality: OnlineQuality.high,
  );
  for (final marker in ['Info', 'Xing', 'VBRI']) {
    test(
      'foreground uses $marker frames even with stale byte counts',
      () async {
        final bytes = _taggedCbr(marker: marker);
        for (final count in [1, 0, _bytes + 200, _bytes + 5000]) {
          ByteData.sublistView(bytes)
              .setUint32(_id3 + (marker == 'VBRI' ? 46 : 48), count);
          final wire = EncodedFixtureTransport(bytes);
          final info = LxMediaInspection();
          final input = await openLxAudio(
            wire,
            PcmCancellation(),
            check: LxAudioCheck(
              226000,
              expectedCodec: 'mp3',
              playbackQuality: OnlineQuality.high,
              inspection: info,
            ),
          ) as ControlledEncodedInput;
          expect(info.declaredBytes, count);
          expect(info.timingMethod, Mp3TimingMethod.header);
          expect(info.timingIssue, isNull);
          expect(input.size, _bytes - _id3);
          expect(wire.opens, [
            (0, null),
            if (marker != 'Info') (_bytes - 128, wire.tag),
          ]);
          expect(wire.readers.first.offset, _id3 + 3 * 1044 + 4);
          input.close();
          expect(wire.readers.every((reader) => reader.closed), isTrue);
        }
      },
    );
  }
  test('a split final frame can play but remains ineligible for download and preload', () async {
    final bytes = _taggedCbr();
    final cut = Uint8List.sublistView(bytes, 0, bytes.length - 500);
    final wire = EncodedFixtureTransport(cut);
    final input = await openLxAudio(
      wire,
      PcmCancellation(),
      check: high,
    ) as ControlledEncodedInput;
    expect(input.size, cut.length - _id3);
    expect(wire.opens, [(0, null)]);
    input.close();
    final warm = EncodedFixtureTransport(cut);
    await expectLater(
      openLxAudio(
        warm,
        PcmCancellation(),
        check: high,
        preload: LxPreloadBudget(),
      ),
      throwsA(isA<FixtureMediaException>()),
    );
    expect(warm.readers.single.offset, 1139);
    expect(warm.readers.single.closed, isTrue);
    final download = EncodedFixtureTransport(cut);
    await expectLater(
      downloadLxAudio(
        download,
        PcmCancellation(),
        (_) async => fail('unexpected write'),
        (_) => fail('unexpected total'),
        check: const LxAudioCheck(226000, downloadQuality: OnlineQuality.high),
      ),
      throwsA(isA<FixtureMediaException>()),
    );
    expect(download.readers.single.offset, 1139);
    expect(download.readers.single.closed, isTrue);
  });
  test(
    'a stale byte count cannot replace a valid MPEG prefix or duration',
    () async {
      for (final bad in [
        _taggedCbr(declaredBytes: _bytes + 200, frames: 3),
        _taggedCbr(declaredBytes: _bytes + 200)..[_id3 + 3 * 1044] = 0,
        _taggedCbr(declaredBytes: _bytes + 200)..[_id3 + 2 * 1044 + 2] = 228,
        _taggedCbr(declaredBytes: _bytes + 200).sublist(0, _id3 + 4 * 1044),
      ]) {
        await expectLater(
          openLxAudio(
            EncodedFixtureTransport(bad),
            PcmCancellation(),
            check: high,
          ),
          throwsA(isA<FixtureMediaException>()),
        );
      }
      final preview = _taggedCbr(declaredBytes: _bytes + 200, frames: 1000);
      await expectLater(
        openLxAudio(
          EncodedFixtureTransport(preview),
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
