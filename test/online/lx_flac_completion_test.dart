import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_audio_lease.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/application/preload_disk_cache.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_download.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';

import '../support/lx_encoded_fixture.dart';

const _check = LxAudioCheck(12000, downloadQuality: OnlineQuality.lossless);
const _tag = [
  73,
  68,
  51,
  4,
  0,
  0,
  0,
  0,
  0,
  12,
  84,
  73,
  84,
  50,
  0,
  0,
  0,
  2,
  0,
  0,
  3,
  65,
];
EncodedFixtureTransport _sequential(Uint8List data) =>
    EncodedFixtureTransport(data)
      ..ranges = false
      ..tag = null;
final _corrupt = throwsA(
  isA<LxAudioCheckFailure>().having(
    (e) => e.issue,
    'issue',
    LxAudioCheckIssue.incompleteFlac,
  ),
);
void main() {
  test(
    'detects FLAC after bounded ID3 records, strips them only for the decoder',
    () async {
      final raw = flacFixture(withVerbatimFrames: true);
      final data = Uint8List.fromList([..._tag, ..._tag, ...raw]);
      final wire = _sequential(data);
      final input = await openLxAudio(
        wire,
        PcmCancellation(),
        check: _check,
        preload: LxPreloadBudget(),
      ) as ControlledEncodedInput;
      try {
        expect(input.format, ControlledAudioFormat.flac);
        final read = await input.openAt(0, PcmCancellation());
        expect(await read.read(4), 'fLaC'.codeUnits);
        read.close();
      } finally {
        input.close();
      }
      final out = BytesBuilder();
      final download = _sequential(data);
      expect(
        await downloadLxAudio(
          download,
          PcmCancellation(),
          (b) async => out.add(b),
          (_) {},
          check: _check,
        ),
        'flac',
      );
      expect(out.takeBytes(), data);
      expect(download.opens, hasLength(1));
      final excessive = _sequential(
        Uint8List.fromList([for (var i = 0; i < 9; i++) ..._tag, ...raw]),
      );
      await expectLater(
        openLxAudio(excessive, PcmCancellation(), check: _check),
        throwsA(isA<FixtureMediaException>()),
      );
    },
  );
  test('sequential transfer rejects a damaged last frame despite exact length and EOF', () async {
    final data = flacFixture(withVerbatimFrames: true);
    data[data.length - 1] ^= 1;
    final wire = _sequential(data);
    await expectLater(
      downloadLxAudio(
        wire,
        PcmCancellation(),
        (_) async {},
        (_) {},
        check: _check,
      ),
      _corrupt,
    );
    expect(wire.opens, [(0, null)]);
    expect(wire.readers.single.closed, isTrue);
  });
  for (final damaged in [true, false]) {
    test(
      'only promote the same complete FLAC after checking its bytes (damaged=$damaged)',
      () async {
        final data = flacFixture(withVerbatimFrames: true, verbatimFrames: 24);
        expect(data.length, greaterThan(256 * 1024));
        if (damaged) data[data.length - 1] ^= 1;
        final wire = _sequential(data);
        final owner = PcmCancellation();
        final input = await openLxAudio(
          wire,
          owner,
          check: _check,
          preload: LxPreloadBudget(),
        );
        final stream = ControlledOnlineStream(
          uri: Uri.parse('motif-controlled:test/flac'),
          sourceId: 'qq',
          requestedQuality: OnlineQuality.lossless,
          owner: owner,
          input: bindControlledAudioLease(input, () {})!,
          requireSeekable: true,
        );
        final dir = await Directory.systemTemp.createTemp('motif-flac-proof-');
        final cache = PreloadDiskCache(() async => dir);
        final entry =
            cache.wrap(stream, 16 * 1024 * 1024).input as CachedPreloadInput;
        try {
          await Future.doWhile(() async {
            await Future<void>.delayed(const Duration(milliseconds: 3));
            return !entry.complete && !owner.cancelled;
          }).timeout(const Duration(seconds: 3));
          expect(owner.cancelled, damaged);
          expect(entry.complete, !damaged);
          expect(entry.seekable, !damaged);
          expect(wire.opens, [(0, null)]);
        } finally {
          entry.close();
          await entry.released;
          await cache.close();
          await for (final f in dir.list()) {
            await f.delete();
          }
          await dir.delete();
        }
      },
    );
  }
  test(
    'unknown FLAC total uses a proven endpoint, never just the track duration',
    () async {
      for (final variable in [false, true]) {
        final data = flacFixture(variable: variable);
        ByteData.sublistView(data)
            .setUint64(18, (44100 << 44) | (1 << 41) | (15 << 36));
        (await openLxAudio(
          _sequential(data),
          PcmCancellation(),
          check: _check,
        )).close();
        await expectLater(
          openLxAudio(
            _sequential(data),
            PcmCancellation(),
            check: const LxAudioCheck(180000),
          ),
          throwsA(
            isA<LxAudioCheckFailure>().having(
              (e) => e.issue,
              'issue',
              LxAudioCheckIssue.wrongDuration,
            ),
          ),
        );
        await expectLater(
          openLxAudio(
            _sequential(Uint8List.sublistView(data, 0, data.length - 1)),
            PcmCancellation(),
            check: _check,
          ),
          throwsA(isA<LxAudioCheckFailure>()),
        );
      }
    },
  );
  test(
    'recognized APEv2 and mirrored ID3v2.4 trailers do not hide a bad CRC',
    () async {
      final footer = Uint8List(32)..setAll(0, 'APETAGEX'.codeUnits);
      ByteData.sublistView(footer)
        ..setUint32(8, 2000, Endian.little)
        ..setUint32(12, 32, Endian.little);
      final tagged = List.of(_tag)..[5] = 16;
      for (final trailer in [
        footer,
        [...tagged, ...'3DI'.codeUnits, ...tagged.sublist(3, 10), ...footer],
      ]) {
        final bytes = flacFixture();
        final good = Uint8List.fromList([...bytes, ...trailer]);
        (await openLxAudio(
          _sequential(good),
          PcmCancellation(),
          check: _check,
        )).close();
        good[bytes.length - 1] ^= 1;
        await expectLater(
          openLxAudio(_sequential(good), PcmCancellation(), check: _check),
          _corrupt,
        );
      }
    },
  );
  test('a bounded sequential file with unknown sample total is verified before its first write', () async {
    final bytes = flacFixture(withVerbatimFrames: true);
    ByteData.sublistView(bytes)
        .setUint64(18, (44100 << 44) | (1 << 41) | (15 << 36));
    final wire = _sequential(bytes);
    final sizes = <int>[];
    expect(
      await downloadLxAudio(
        wire,
        PcmCancellation(),
        (_) async {},
        sizes.add,
        check: _check,
      ),
      'flac',
    );
    expect(wire.opens, [(0, null)]);
    expect(sizes, [bytes.length]);
    bytes[bytes.length - 1] ^= 1;
    sizes.clear();
    await expectLater(
      downloadLxAudio(
        _sequential(bytes),
        PcmCancellation(),
        (_) async => fail('wrote unchecked file'),
        sizes.add,
        check: _check,
      ),
      throwsA(isA<LxAudioCheckFailure>()),
    );
    expect(sizes, isEmpty);
  });
  test(
    'a CRC alone is not evidence of a structurally complete final subframe',
    () async {
      final data = flacFixture(metadata: false, samples: 4096);
      data[42 + 6] = 4; // reserved subframe type
      var crc = 0;
      for (final b in data.getRange(42, data.length - 2)) {
        crc ^= b << 8;
        for (var n = 0; n < 8; n++) {
          crc = ((crc << 1) ^ ((crc & 0x8000) == 0 ? 0 : 0x8005)) & 65535;
        }
      }
      ByteData.sublistView(data).setUint16(data.length - 2, crc);
      await expectLater(
        openLxAudio(
          _sequential(data),
          PcmCancellation(),
          check: const LxAudioCheck(93),
        ),
        _corrupt,
      );
    },
  );
}
