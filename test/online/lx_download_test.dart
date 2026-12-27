import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_download.dart';

import '../support/lx_encoded_fixture.dart';
import '../support/lx_fixture_range.dart';

void main() {
  for (final entry in [
    ('mp3', mp3Fixture()),
    ('flac', flacFixture()),
    ('m4a', m4aFixture()),
    ('aac', aacFixture()),
    ('wav', WaveFixtureTransport().bytes),
  ]) {
    test(
      'downloads ${entry.$1} byte for byte, preserving tags, with one response',
      () async {
        final transport = EncodedFixtureTransport(entry.$2);
        final saved = BytesBuilder();
        int? total;
        final extension = await downloadLxAudio(transport, PcmCancellation(), (
          chunk,
        ) async {
          expect(chunk.length, lessThanOrEqualTo(32768));
          saved.add(chunk);
        }, (value) => total = value);
        expect(extension, entry.$1);
        expect(saved.takeBytes(), entry.$2);
        expect(total, entry.$2.length);
        expect(transport.opens, [(0, null)]);
        expect(transport.readers.every((reader) => reader.closed), isTrue);
      },
    );
  }

  test('large ADTS with a broken tail never commits to the destination', () async {
    final bytes = aacFixture(frames: 1600, payloadBytes: 365);
    bytes[bytes.length - 372] = 0;
    final transport = EncodedFixtureTransport(bytes);
    var staging = false;
    await expectLater(
      downloadLxAudio(
        transport,
        PcmCancellation(),
        (_) async => fail('Unexpected write'),
        (_) => fail('Unexpected size'),
        onStaging: () => staging = true,
        check: const LxAudioCheck(37152, downloadQuality: OnlineQuality.standard),
      ),
      throwsA(isA<FixtureMediaException>()),
    );
    expect(staging, isTrue);
    expect(transport.readers.single.closed, isTrue);
  });

  test('Hi-Res rejects ADTS before reporting a size or writing', () async {
    await expectLater(
      downloadLxAudio(
        EncodedFixtureTransport(aacFixture()),
        PcmCancellation(),
        (_) async => fail('Unexpected write'),
        (_) => fail('Unexpected size'),
        check: const LxAudioCheck(12000, downloadQuality: OnlineQuality.hiRes),
      ),
      throwsA(
        isA<LxAudioCheckFailure>().having(
          (e) => e.issue,
          'issue',
          LxAudioCheckIssue.wrongQuality,
        ),
      ),
    );
  });

  test('checked AAC download preserves ID3 across chunks and excludes it from bitrate', () async {
    final bytes = (BytesBuilder()
          ..add([73, 68, 51, 4, 0, 0, 0, 2, 0, 0])
          ..add(Uint8List(32768))
          ..add(aacFixture(frames: 44, payloadBytes: 365)))
        .takeBytes();
    final transport = EncodedFixtureTransport(bytes);
    final saved = BytesBuilder();
    final extension = await downloadLxAudio(
      transport,
      PcmCancellation(),
      (chunk) async => saved.add(chunk),
      (total) => expect(total, bytes.length),
      check: const LxAudioCheck(1022, downloadQuality: OnlineQuality.standard),
    );
    expect(extension, 'aac');
    expect(saved.takeBytes(), bytes);
    expect(transport.opens, [(0, null)]);
  });

  test(
    'downloads trailing-moov M4A after validating through the same ranges',
    () async {
      final bytes = m4aFixture(frames: 44, sampleSize: 512, moovAtEnd: true);
      final transport = EncodedFixtureTransport(bytes);
      final saved = BytesBuilder();
      final extension = await downloadLxAudio(
        transport,
        PcmCancellation(),
        (chunk) async => saved.add(chunk),
        (length) => expect(length, bytes.length),
        check: const LxAudioCheck(1022, downloadQuality: OnlineQuality.high),
      );
      expect(extension, 'm4a');
      expect(saved.takeBytes(), bytes);
      expect(transport.opens.length, greaterThan(1));
      expect(transport.readers.every((reader) => reader.closed), isTrue);
    },
  );

  test('accepts a sequential media response without Range or ETag', () async {
    final transport = EncodedFixtureTransport(mp3Fixture())
      ..ranges = false
      ..tag = null;
    final saved = BytesBuilder();
    await downloadLxAudio(
      transport,
      PcmCancellation(),
      (bytes) async => saved.add(bytes),
      (_) {},
    );
    expect(saved.takeBytes(), transport.bytes);
    expect(transport.opens.length, 1);
  });

  test('accepts a complete WAV without range headers or an ETag', () async {
    final bytes = WaveFixtureTransport().bytes;
    final transport = _Transport(bytes, bytes.length, type: 'audio/wav');
    final saved = BytesBuilder();
    expect(
      await downloadLxAudio(
        transport,
        PcmCancellation(),
        (chunk) async => saved.add(chunk),
        (length) => expect(length, bytes.length),
      ),
      'wav',
    );
    expect(saved.takeBytes(), bytes);
    expect(transport.reader.closed, isTrue);
  });

  test('reports media HTTP status without writing an error response', () async {
    for (final status in [403, 404, 429, 503]) {
      final transport = EncodedFixtureTransport(mp3Fixture())
        ..fault = '$status';
      await expectLater(
        downloadLxAudio(transport, PcmCancellation(), (_) async {
          fail('An HTTP error body must not be written');
        }, (_) => fail('No audio length on an error response')),
        throwsA(
          isA<OnlineException>().having(
            (error) => error.toString(),
            'safe HTTP status',
            contains('HTTP $status'),
          ),
        ),
      );
      expect(transport.readers.single.closed, isTrue);
    }
  });

  test(
    'rejects truncated and oversized bodies instead of claiming completion',
    () async {
      final bytes = mp3Fixture();
      for (final difference in [-5, 5]) {
        final transport = _Transport(bytes, bytes.length + difference);
        await expectLater(
          downloadLxAudio(transport, PcmCancellation(), (_) async {}, (_) {}),
          throwsA(isA<FixtureMediaException>()),
        );
        expect(transport.reader.closed, isTrue);
      }
    },
  );

  test('cancellation closes a body stalled after format validation', () async {
    final transport = _Transport(
      mp3Fixture(),
      mp3Fixture().length,
      block: true,
    );
    final cancellation = PcmCancellation();
    final validated = Completer<void>();
    final transfer = downloadLxAudio(
      transport,
      cancellation,
      (_) async {},
      (_) => validated.complete(),
    );
    final result = expectLater(transfer, throwsA(isA<PcmCancelled>()));
    await validated.future;
    cancellation.cancel();
    await result;
    expect(transport.reader.closed, isTrue);
  });

  test(
    'cancellation during the probe waits for an in-flight write to settle',
    () async {
      final transport = EncodedFixtureTransport(mp3Fixture());
      final work = PcmCancellation();
      final entered = Completer<void>();
      final writing = Completer<void>();
      var finished = false;
      final download = downloadLxAudio(transport, work, (_) {
        entered.complete();
        return writing.future;
      }, (_) {}).whenComplete(() => finished = true);
      final result = expectLater(download, throwsA(isA<PcmCancelled>()));
      await entered.future;
      work.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(transport.readers.single.closed, isTrue);
      expect(finished, isFalse, reason: 'cleanup must wait for the write');
      writing.complete();
      await result;
      expect(finished, isTrue);
    },
  );

  test('a disk write failure stops reads and releases the body', () async {
    final transport = EncodedFixtureTransport(mp3Fixture());
    await expectLater(
      downloadLxAudio(transport, PcmCancellation(), (_) async {
        throw StateError('disk full');
      }, (_) {}),
      throwsStateError,
    );
    expect(transport.readers.single.closed, isTrue);
  });

  test('rejects non-audio content before reporting a saved format', () async {
    final transport = EncodedFixtureTransport(
      Uint8List.fromList(List.filled(1000, 60)),
    );
    await expectLater(
      downloadLxAudio(transport, PcmCancellation(), (_) async {}, (_) {}),
      throwsA(isA<FixtureMediaException>()),
    );
    expect(transport.readers.single.closed, isTrue);
  });
}

class _Transport implements FixtureRangeTransport {
  _Transport(
    Uint8List bytes,
    this.length, {
    bool block = false,
    this.type = 'audio/mpeg',
  }) : reader = _Body(bytes, block);
  final int length;
  final String type;
  final _Body reader;
  @override
  Future<FixtureRangeResponse> open(
    int offset,
    String? validator,
    PcmCancellation cancellation,
  ) async => FixtureRangeResponse(
    status: 200,
    headers: {
      'content-length': ['$length'],
      'content-type': [type],
    },
    body: reader,
  );
}

class _Body implements ControlledPcmRead {
  _Body(this.bytes, this.block);
  final Uint8List bytes;
  final bool block;
  int offset = 0;
  bool closed = false;
  final waiting = Completer<Uint8List>();
  @override
  Future<Uint8List> read(int maximum) async {
    if (block && offset > 500) return waiting.future;
    final count = maximum.clamp(0, bytes.length - offset);
    final result = bytes.sublist(offset, offset + count);
    offset += count;
    return result;
  }

  @override
  void close() {
    closed = true;
    if (!waiting.isCompleted) waiting.complete(Uint8List(0));
  }
}
