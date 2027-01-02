import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_download.dart';
import 'package:motif/online/lx/lx_network.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';

import '../support/lx_encoded_fixture.dart';
import '../support/lx_fixture_range.dart';

const _check = LxAudioCheck(12000);

Future<ControlledEncodedInput> _play(
  FixtureRangeTransport transport, {
  PcmCancellation? cancellation,
}) async => await openLxAudio(
  transport,
  cancellation ?? PcmCancellation(),
  check: _check,
) as ControlledEncodedInput;

Uint8List _staleStreamInfo({bool large = false}) {
  // All available frames, including the last, have a valid CRC and only
  // describe 11 seconds; HTTP length agrees. STREAMINFO still claims 12.
  final bytes = flacFixture(
    samples: 44100 * 11,
    withVerbatimFrames: large,
    frameSizes: large,
  );
  ByteData.sublistView(bytes)
      .setUint64(18, (44100 << 44) | (1 << 41) | (15 << 36) | (44100 * 12));
  return bytes;
}

void main() {
  test('FLAC playback rules out a mismatch before a large picture and keeps the warm budget', () async {
    final original = flacFixture();
    final data =
        (BytesBuilder(copy: false)
              ..add(original.sublist(0, 42))
              ..add([0x86, 0x10, 0, 0])
              ..add(Uint8List(1 << 20))
              ..add(original.sublist(58)))
            .takeBytes();
    for (final warm in [false, true]) {
      final wire = EncodedFixtureTransport(data);
      final budget = warm ? LxPreloadBudget() : null;
      await expectLater(
        openLxAudio(
          wire,
          PcmCancellation(),
          preload: budget,
          check: const LxAudioCheck(
            180000,
            playbackQuality: OnlineQuality.lossless,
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
      expect(wire.readers.single.offset, 42);
      expect(wire.readers.single.closed, isTrue);
      if (budget != null) {
        expect(budget.mediaBytesLeft, LxPreloadBudget.maxMediaBytes - 42);
      }
    }
    // A matching STREAMINFO does not skip frame validation or probe limits.
    await expectLater(
      openLxAudio(
        EncodedFixtureTransport(data),
        PcmCancellation(),
        check: _check,
        preload: LxPreloadBudget(),
      ),
      throwsA(isA<LxPreloadLimit>()),
    );
    (await _play(EncodedFixtureTransport(data))).close();
    final download = EncodedFixtureTransport(data);
    await expectLater(
      openLxAudio(
        download,
        PcmCancellation(),
        sequential: true,
        check: const LxAudioCheck(
          180000,
          downloadQuality: OnlineQuality.lossless,
        ),
      ),
      throwsA(isA<LxAudioCheckFailure>()),
    );
    expect(download.readers.single.offset, 46 + (1 << 20));
  });

  test('stale FLAC STREAMINFO is rejected even when length and preceding CRCs agree', () async {
    for (final large in [false, true]) {
      final wire = _TailTransport(_staleStreamInfo(large: large));
      await expectLater(_play(wire), throwsA(isA<LxAudioCheckFailure>()));
      expect(wire.inner.opens.length, large ? 2 : 1);
      expect(wire.inner.readers.every((body) => body.closed), isTrue);
    }
  });
  for (final warm in [false, true]) {
    test(
      'a complete small FLAC without a validator still plays (warm=$warm)',
      () async {
        final bytes = flacFixture(withVerbatimFrames: true);
        final wire = EncodedFixtureTransport(bytes)
          ..tag = null
          ..ranges = false;
        final input = await openLxAudio(
          wire,
          PcmCancellation(),
          check: const LxAudioCheck(
            12000,
            playbackQuality: OnlineQuality.lossless,
          ),
          preload: warm ? LxPreloadBudget() : null,
        );
        expect(wire.opens, [(0, null)]);
        expect(wire.readers.single.offset, bytes.length);
        input.close();
      },
    );
    test(
      'a small sequential FLAC still checks the last frame against STREAMINFO (warm=$warm)',
      () async {
        final wire = EncodedFixtureTransport(_staleStreamInfo(large: true))
          ..tag = null
          ..ranges = false;
        await expectLater(
          openLxAudio(
            wire,
            PcmCancellation(),
            check: const LxAudioCheck(
              12000,
              playbackQuality: OnlineQuality.lossless,
            ),
            preload: warm ? LxPreloadBudget() : null,
          ),
          throwsA(
            isA<LxAudioCheckFailure>().having(
              (e) => e.issue,
              'issue',
              LxAudioCheckIssue.incompleteFlac,
            ),
          ),
        );
        expect(wire.opens, [(0, null)]);
        expect(wire.readers.single.closed, isTrue);
      },
    );
  }
  test(
    'failed If-Range still checks a small FLAC using only the original body',
    () async {
      final wire = _TailTransport(_staleStreamInfo(large: true), fault: 'etag');
      await expectLater(
        _play(wire),
        throwsA(
          isA<LxAudioCheckFailure>().having(
            (e) => e.issue,
            'issue',
            LxAudioCheckIssue.incompleteFlac,
          ),
        ),
      );
      expect(wire.inner.opens, hasLength(2));
      expect(wire.inner.readers.every((reader) => reader.closed), isTrue);
    },
  );

  test(
    'a FLAC with a damaged header CRC or a damaged last frame cannot start',
    () async {
      for (final location in [58 + 5, flacFixture().length - 1]) {
        final bytes = flacFixture();
        bytes[location] ^= 1;
        final wire = EncodedFixtureTransport(bytes)
          ..tag = null
          ..ranges = false;
        await expectLater(_play(wire), throwsA(isA<LxAudioCheckFailure>()));
        expect(wire.readers.single.closed, isTrue);
      }
    },
  );

  test(
    'a tiny valid variable-block FLAC with an ID3v1 trailer needs one response',
    () async {
      final trailer = Uint8List(128)..setAll(0, 'TAG'.codeUnits);
      final file = Uint8List.fromList([
        ...flacFixture(variable: true),
        ...trailer,
      ]);
      final wire = EncodedFixtureTransport(file)
        ..tag = null
        ..ranges = false;
      final input = await _play(wire);
      final body = await input.openAt(0, PcmCancellation());
      final bytes = BytesBuilder();
      try {
        while (true) {
          final next = await body.read(512);
          if (next.isEmpty) break;
          bytes.add(next);
        }
        final header = file.sublist(0, 42)..[4] = 128;
        expect(bytes.takeBytes(), [...header, ...file.sublist(58)]);
        expect(wire.opens, [(0, null)]);
        expect(input.seekable, isFalse);
      } finally {
        input.close();
      }
    },
  );

  test('large FLAC checks only a bounded tail with If-Range and reuses the open body', () async {
    for (final variable in [false, true]) {
      final bytes = flacFixture(withVerbatimFrames: true, variable: variable);
      final wire = _TailTransport(bytes);
      final input = await _play(wire);
      final maxFrame = bytes[15] << 16 | bytes[16] << 8 | bytes[17];
      final tailOffset = bytes.length - maxFrame - 128;
      try {
        expect(wire.inner.opens, [(0, null), (tailOffset, '"same-file"')]);
        expect(wire.inner.readers.last.closed, isTrue);
        expect(wire.inner.readers.first.offset, 58 + 16);
        expect(input.seekable, isTrue);
        final body = await input.openAt(0, PcmCancellation());
        expect(await body.read(4), 'fLaC'.codeUnits);
        // The next read drains the prefetched bytes; the third reads the
        // original socket instead of opening a new or substituting a tail.
        await body.read(256);
        await body.read(4);
        expect(wire.inner.readers.first.offset, greaterThan(58 + 16));
        expect(wire.inner.opens.length, 2);
      } finally {
        input.close();
      }
      expect(wire.inner.readers.every((body) => body.closed), isTrue);
    }
  });

  test('end probing uses the validated CDN, not a second trip through a redirector', () async {
    final file = flacFixture(withVerbatimFrames: true);
    final wire = EncodedFixtureTransport(file);
    final relay = Uri.https('relay.fixture.invalid', '/audio');
    final cdn = Uri.https('cdn.fixture.invalid', '/file');
    final body = EncodedFixtureRead(Uint8List(0), 0);
    final calls = <(Uri, String?)>[];
    final owner = PcmCancellation();
    final transport = LxMediaTransport(
      relay,
      owner,
      open: (uri, headers, scope) async {
        calls.add((uri, headers['if-range']));
        if (uri == relay) {
          return FixtureRangeResponse(
            status: 302,
            headers: {
              'location': [cdn.toString()],
            },
            body: body,
          );
        }
        expect(uri, cdn);
        final range = RegExp(r'^bytes=(\d+)-$').firstMatch(headers['range']!);
        return wire.open(int.parse(range![1]!), headers['if-range'], scope);
      },
    );
    final input = await _play(transport);
    input.close();
    expect(calls, [(relay, null), (cdn, null), (cdn, '"same-file"')]);
    expect(body.closed, isTrue);
    expect(wire.readers.every((reader) => reader.closed), isTrue);
  });

  test('unknown maximum frame size uses a bounded tail; weak identity stays sequential', () async {
    for (final missingFrameSize in [true, false]) {
      final wire = EncodedFixtureTransport(
        flacFixture(withVerbatimFrames: true, frameSizes: !missingFrameSize),
      );
      if (!missingFrameSize) wire.tag = 'W/"weak"';
      final input = await _play(wire);
      expect(input.seekable, missingFrameSize);
      expect(wire.opens, [
        (0, null),
        if (missingFrameSize) (58, '"same-file"'),
      ]);
      input.close();
    }
  });

  test(
    'an unproven tail is closed, never substituted, and disables seeking',
    () async {
      for (final fault in ['200', '416', 'etag', 'offset']) {
        final wire = _TailTransport(
          flacFixture(withVerbatimFrames: true),
          fault: fault,
        );
        final input = await _play(wire);
        try {
          expect(input.seekable, isFalse);
          expect(wire.inner.readers.last.closed, isTrue);
          await expectLater(
            input.openAt(300, PcmCancellation()),
            throwsA(isA<FixtureMediaException>()),
          );
        } finally {
          input.close();
        }
        expect(wire.inner.opens.length, 2);
      }
    },
  );

  for (final (code, kind) in [
    ('403', OnlineErrorKind.operationRejected),
    ('429', OnlineErrorKind.rateLimited),
  ]) {
    test('optional end probe honors terminal HTTP $code', () async {
      final wire = _TailTransport(
        flacFixture(withVerbatimFrames: true),
        fault: code,
      );
      await expectLater(
        _play(wire),
        throwsA(isA<OnlineException>().having((e) => e.kind, 'kind', kind)),
      );
      expect(wire.inner.readers.length, 2);
      expect(wire.inner.readers.every((body) => body.closed), isTrue);
    });
  }

  testWidgets('the optional tail times out and its late body is discarded', (
    tester,
  ) async {
    final wire = _TailTransport(flacFixture(withVerbatimFrames: true))
      ..tail = Completer<void>();
    final pending = _play(wire);
    await tester.pump();
    expect(wire.requested.isCompleted, isTrue);
    await tester.pump(const Duration(seconds: 3));
    final input = await pending;
    expect(input.seekable, isFalse);
    expect(wire.tailScope!.cancelled, isTrue);
    wire.tail!.complete();
    await tester.pump();
    expect(wire.inner.readers.last.closed, isTrue);
    expect(wire.inner.readers.first.closed, isFalse);
    input.close();
  });

  test(
    'cancel during a FLAC end probe closes the head and any late tail',
    () async {
      final wire = _TailTransport(flacFixture(withVerbatimFrames: true))
        ..tail = Completer<void>();
      final owner = PcmCancellation();
      final rejected = expectLater(
        _play(wire, cancellation: owner),
        throwsA(isA<PcmCancelled>()),
      );
      await wire.requested.future;
      owner.cancel();
      await rejected;
      expect(wire.tailScope!.cancelled, isTrue);
      wire.tail!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(wire.inner.readers.length, 2);
      expect(wire.inner.readers.every((body) => body.closed), isTrue);
    },
  );

  test('ordered FLAC download checks without Range and preserves every original byte', () async {
    final bytes = flacFixture(withVerbatimFrames: true);
    final wire = EncodedFixtureTransport(bytes)..ranges = false;
    final saved = BytesBuilder();
    final sizes = <int>[];
    expect(
      await downloadLxAudio(
        wire,
        PcmCancellation(),
        (part) async => saved.add(part),
        sizes.add,
        check: const LxAudioCheck(
          12000,
          downloadQuality: OnlineQuality.lossless,
        ),
      ),
      'flac',
    );
    expect(wire.opens, [(0, null)]);
    expect(sizes, [bytes.length]);
    expect(saved.takeBytes(), bytes);
  });

  test(
    'checked HTTP 200 WAV without Range or ETag plays sequentially',
    () async {
      final bytes = WaveFixtureTransport().bytes;
      final wire = EncodedFixtureTransport(bytes)
        ..ranges = false
        ..tag = null;
      final input = await openLxAudio(
        wire,
        PcmCancellation(),
        check: LxAudioCheck((bytes.length - 44) * 1000 ~/ 32000),
      ) as ControlledPcmInput;
      expect(input.seekable, isFalse);
      final reader = await input.openAt(0, PcmCancellation());
      expect(await reader.read(8), bytes.sublist(44, 52));
      input.close();
      expect(wire.opens, [(0, null)]);
    },
  );
}

final class _TailTransport implements FixtureRangeTransport {
  _TailTransport(Uint8List bytes, {this.fault})
    : inner = EncodedFixtureTransport(bytes);
  final EncodedFixtureTransport inner;
  final String? fault;
  final requested = Completer<void>();
  Completer<void>? tail;
  PcmCancellation? tailScope;

  @override
  Future<FixtureRangeResponse> open(
    int offset,
    String? validator,
    PcmCancellation scope,
  ) async {
    if (offset > 0) {
      tailScope = scope;
      requested.complete();
      final gate = tail;
      if (gate != null) await gate.future;
      inner.fault = fault;
    }
    return inner.open(offset, validator, scope);
  }
}
