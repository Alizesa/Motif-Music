import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_download.dart';

import '../support/lx_encoded_fixture.dart';

class _Wire implements FixtureRangeTransport {
  _Wire({Uint8List? download})
    : bytes = download ?? mp3Fixture(id3: false, timing: true),
      downloading = download != null;
  final Uint8List bytes;
  final bool downloading;
  final opens = <(int, String?)>[];
  final reads = <EncodedFixtureRead>[];
  String? change;
  @override
  Future<FixtureRangeResponse> open(
    int start,
    String? tag,
    PcmCancellation work,
  ) async {
    opens.add((start, tag));
    if (downloading && tag == null) {
      final body = EncodedFixtureRead(bytes, 0);
      reads.add(body);
      return FixtureRangeResponse(
        status: 200,
        headers: {
          'content-length': ['${bytes.length}'],
          'etag': ['"file"'],
          'content-type': ['audio/mp4'],
        },
        body: body,
      );
    }
    final end = (start + (downloading ? 16384 : 65536)).clamp(0, bytes.length);
    final later = start > 0;
    final body = EncodedFixtureRead(
      Uint8List.sublistView(bytes, start, end),
      0,
    );
    reads.add(body);
    return FixtureRangeResponse(
      status: later && change == 'full' ? 200 : 206,
      headers: {
        'content-length': ['${end - start}'],
        'content-range': [
          'bytes ${later && change == 'gap' ? start + 1 : start}-${end - 1}/${later && change == 'size' ? bytes.length + 1 : bytes.length}',
        ],
        'etag': [later && change == 'etag' ? '"new"' : '"file"'],
        'content-type': [
          downloading ? 'audio/mp4' : later && change == 'type' ? 'audio/flac' : 'audio/mpeg',
        ],
      },
      body: body,
    );
  }
}

void main() {
  test('trailing moov download accepts capped auxiliary ranges only', () async {
    final bytes = m4aFixture(frames: 64, sampleSize: 510, moovAtEnd: true);
    final wire = _Wire(download: bytes);
    final saved = BytesBuilder();
    final format = await downloadLxAudio(
      wire,
      PcmCancellation(),
      (chunk) async => saved.add(chunk),
      (size) => expect(size, bytes.length),
      check: const LxAudioCheck(1486),
    );
    expect(format, 'm4a');
    expect(saved.takeBytes(), bytes);
    expect(wire.opens, [(0, null), (16384, '"file"'), (32768, '"file"')]);
    expect(wire.reads.every((reader) => reader.closed), isTrue);
  });

  test('capped 206 continues at adjacent ranges on the same validator, including seek', () async {
    final wire = _Wire();
    final input = await openLxAudio(
      wire,
      PcmCancellation(),
      check: const LxAudioCheck(12000),
    ) as ControlledEncodedInput;
    try {
      expect(input.seekable, true);
      expect(input.size, wire.bytes.length);
      final reader = await input.openAt(0, PcmCancellation());
      final out = BytesBuilder();
      while (out.length < input.size) {
        out.add(await reader.read(32768));
      }
      expect(out.takeBytes(), orderedEquals(wire.bytes));
      expect(wire.opens, [(0, null), (65536, '"file"'), (131072, '"file"')]);
      reader.close();
      final seek = await input.openAt(98304, PcmCancellation());
      expect(await seek.read(128), wire.bytes.sublist(98304, 98432));
      seek.close();
    } finally {
      input.close();
    }
    expect(wire.reads.every((r) => r.closed), true);
  });
  for (final change in ['etag', 'gap', 'size', 'full', 'type']) {
    test('never splices a partial 206 after a $change change', () async {
      final wire = _Wire()..change = change;
      final input = await openLxAudio(
        wire,
        PcmCancellation(),
        check: const LxAudioCheck(12000),
      ) as ControlledEncodedInput;
      final r = await input.openAt(0, PcmCancellation());
      var seen = 0;
      while (seen < 65536) {
        seen += (await r.read(32768)).length;
      }
      await expectLater(r.read(4096), throwsA(isA<FixtureMediaException>()));
      expect(seen, 65536);
      expect(wire.opens, hasLength(2));
      r.close();
      input.close();
      expect(wire.reads.every((r) => r.closed), true);
    });
  }
}
