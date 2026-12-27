import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_audio_lease.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_audio_media.dart';
import 'package:motif/online/lx/lx_preload_budget.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';

import '../support/lx_encoded_fixture.dart';
import '../support/lx_fixture_range.dart';

void main() {
  test('media HTTP failures retain their own cause rather than claiming an unsupported codec', () async {
    for (final item in [
      (429, OnlineErrorKind.rateLimited),
      (403, OnlineErrorKind.operationRejected),
    ]) {
      final transport = EncodedFixtureTransport(mp3Fixture())
        ..fault = '${item.$1}';
      await expectLater(
        openLxAudio(transport, PcmCancellation()),
        throwsA(
          isA<OnlineException>().having((error) => error.kind, 'kind', item.$2),
        ),
      );
      expect(transport.readers.single.closed, isTrue);
    }
  });
  test('detects MP3 frames, strips ID3, streams and maps byte seeks to the same resource', () async {
    final transport = EncodedFixtureTransport(mp3Fixture());
    final input = await openLxAudio(
      transport,
      PcmCancellation(),
    ) as ControlledEncodedInput;
    expect(input.format, ControlledAudioFormat.mp3);
    expect(input.seekable, isTrue);
    expect(input.size, transport.bytes.length - 74);
    final first = await input.openAt(0, PcmCancellation());
    expect((await first.read(4)).take(2), [255, 251]);
    first.close();
    final next = await input.openAt(4170, PcmCancellation());
    expect(transport.opens.last, (4244, '"same-file"'));
    expect(await next.read(4), transport.bytes.sublist(4244, 4248));
    input.close();
    expect(transport.readers.every((reader) => reader.closed), isTrue);
  });

  test('FLAC preserves STREAMINFO and frames while removing optional reference metadata', () async {
    final original = flacFixture();
    final transport = EncodedFixtureTransport(original);
    final input = await openLxAudio(
      transport,
      PcmCancellation(),
    ) as ControlledEncodedInput;
    expect(input.format, ControlledAudioFormat.flac);
    expect(input.size, original.length - 16);
    final first = await input.openAt(0, PcmCancellation());
    final prefix = await first.read(42);
    expect(ascii.decode(prefix.take(4).toList()), 'fLaC');
    expect(prefix[4], 128);
    first.close();
    final next = await input.openAt(42, PcmCancellation());
    expect(transport.opens.last, (58, '"same-file"'));
    expect(await next.read(2), [255, 248]);
    input.close();
  });

  test(
    'detects M4A and ADTS AAC and maps byte seeks to the same resource',
    () async {
      for (final (bytes, format, codec) in [
        (m4aFixture(), ControlledAudioFormat.m4a, 'aac'),
        (aacFixture(), ControlledAudioFormat.aac, 'aac'),
      ]) {
        final transport = EncodedFixtureTransport(bytes);
        final input = await openLxAudio(
          transport,
          PcmCancellation(),
          check: LxAudioCheck(12000, expectedCodec: codec),
        ) as ControlledEncodedInput;
        expect(input.format, format);
        expect(input.seekable, isTrue);
        expect(input.size, bytes.length);
        final first = await input.openAt(0, PcmCancellation());
        expect(await first.read(4), bytes.sublist(0, 4));
        first.close();
        final next = await input.openAt(1000, PcmCancellation());
        expect(transport.opens.last, (1000, '"same-file"'));
        expect(await next.read(8), bytes.sublist(1000, 1008));
        next.close();
        input.close();
        expect(transport.readers.every((reader) => reader.closed), isTrue);
      }
    },
  );

  test('rejects header-only ADTS frames with and without CRC', () async {
    for (final length in [7, 9]) {
      final frame = [
        255,
        length == 7 ? 241 : 240,
        80,
        64,
        length >> 3,
        ((length & 7) << 5) | 31,
        252,
        if (length == 9) ...[0, 0],
      ];
      final bytes = Uint8List.fromList([...frame, ...frame, ...frame]);
      await expectLater(
        openLxAudio(EncodedFixtureTransport(bytes), PcmCancellation()),
        throwsA(isA<FixtureMediaException>()),
      );
    }
  });

  test('uniform ADTS probe windows cannot hide shorter VBR frames', () async {
    // All sampled windows contain 320-byte frames. The file occupies 2500
    // such frames but actually contains 3000 frames (69.66 s, not 58.05 s).
    final bytes = (BytesBuilder()
          ..add(aacFixture(frames: 500, payloadBytes: 313))
          ..add(aacFixture(frames: 1000, payloadBytes: 153))
          ..add(aacFixture(frames: 1500, payloadBytes: 313)))
        .takeBytes();
    const estimate = LxAudioCheck(58050);
    final transport = EncodedFixtureTransport(bytes);
    await expectLater(
      openLxAudio(transport, PcmCancellation(), check: estimate),
      throwsA(
        isA<LxAudioCheckFailure>().having(
          (e) => e.issue,
          'issue',
          LxAudioCheckIssue.wrongDuration,
        ),
      ),
    );
    expect(transport.readers.single.offset, bytes.length);
    final input = await openLxAudio(
      EncodedFixtureTransport(bytes),
      PcmCancellation(),
      check: const LxAudioCheck(69660),
    );
    expect(
      VerifiedAudioDuration.of(input),
      Duration(microseconds: (3000 * 1024 * 1000000 / 44100).round()),
    );
    input.close();
    await expectLater(
      openLxAudio(
        EncodedFixtureTransport(bytes),
        PcmCancellation(),
        check: estimate,
        preload: LxPreloadBudget(),
      ),
      throwsA(isA<LxPreloadLimit>()),
    );
  });

  test('variable ADTS frames over 512 KiB are counted only in foreground', () async {
    final pair = (BytesBuilder()
          ..add(aacFixture(frames: 1, payloadBytes: 364))
          ..add(aacFixture(frames: 1, payloadBytes: 365)))
        .takeBytes();
    final bytes = Uint8List(800 * pair.length);
    for (var i = 0; i < bytes.length; i += pair.length) {
      bytes.setAll(i, pair);
    }
    const check = LxAudioCheck(37152, playbackQuality: OnlineQuality.standard);
    final warm = EncodedFixtureTransport(bytes);
    await expectLater(
      openLxAudio(warm, PcmCancellation(), preload: LxPreloadBudget(), check: check),
      throwsA(isA<LxPreloadLimit>()),
    );
    expect(warm.readers.single.offset, lessThan(LxPreloadBudget.maxMediaBytes));
    expect(warm.readers.single.closed, isTrue);

    final transport = EncodedFixtureTransport(bytes);
    final input = await openLxAudio(transport, PcmCancellation(), check: check)
        as ControlledEncodedInput;
    expect(transport.readers.single.offset, bytes.length);
    final reader = await input.openAt(0, PcmCancellation());
    final leased = bindControlledAudioLease(input, () {});
    expect(
      VerifiedAudioDuration.of(leased),
      Duration(microseconds: (1600 * 1024 * 1000000 / 44100).round()),
    );
    expect(await reader.read(pair.length), pair);
    reader.close();
    input.close();
    expect(transport.opens, [(0, null)]);
    await expectLater(
      openLxAudio(
        EncodedFixtureTransport(Uint8List.sublistView(bytes, 0, bytes.length - 1)),
        PcmCancellation(),
        check: check,
      ),
      throwsA(isA<FixtureMediaException>()),
    );
  });

  test(
    'M4A with trailing moov uses validated ranges without buffering mdat',
    () async {
      final bytes = m4aFixture(frames: 44, sampleSize: 512, moovAtEnd: true);
      final transport = EncodedFixtureTransport(bytes);
      final input = await openLxAudio(
        transport,
        PcmCancellation(),
        check: const LxAudioCheck(1022, downloadQuality: OnlineQuality.high),
      ) as ControlledEncodedInput;
      expect(input.format, ControlledAudioFormat.m4a);
      expect(input.size, bytes.length);
      expect(transport.opens.length, greaterThan(1));
      expect(
        transport.opens.skip(1).every((entry) => entry.$2 == '"same-file"'),
        isTrue,
      );
      final first = await input.openAt(0, PcmCancellation());
      expect(await first.read(4), [0, 0, 0, 24]);
      first.close();
      final seek = await input.openAt(bytes.length - 16, PcmCancellation());
      expect(await seek.read(16), bytes.sublist(bytes.length - 16));
      seek.close();
      input.close();
      expect(transport.readers.every((reader) => reader.closed), isTrue);
    },
  );

  test('trailing moov reserves the range before opening it', () async {
    final transport = EncodedFixtureTransport(
      m4aFixture(frames: 44, sampleSize: 512, moovAtEnd: true),
    );
    final budget = LxPreloadBudget()
      ..reserveMedia(LxPreloadBudget.maxMediaBytes - 128);
    await expectLater(
      openLxAudio(transport, PcmCancellation(), preload: budget),
      throwsA(isA<LxPreloadLimit>()),
    );
    expect(transport.opens, [(0, null)]);
    expect(transport.readers.single.closed, isTrue);
  });

  test('faststart M4A plays sequentially without a validator', () async {
    final bytes = m4aFixture();
    final transport = EncodedFixtureTransport(bytes)
      ..tag = null
      ..ranges = false;
    final input = await openLxAudio(
      transport,
      PcmCancellation(),
      check: const LxAudioCheck(12000),
    ) as ControlledEncodedInput;
    expect(input.format, ControlledAudioFormat.m4a);
    expect(input.seekable, isFalse);
    final reader = await input.openAt(0, PcmCancellation());
    final saved = BytesBuilder();
    while (true) {
      final part = await reader.read(4096);
      if (part.isEmpty) break;
      saved.add(part);
    }
    expect(saved.takeBytes(), bytes);
    reader.close();
    input.close();
  });

  test('M4A with trailing moov cannot be proven without a validator', () async {
    final transport = EncodedFixtureTransport(m4aFixture(moovAtEnd: true))
      ..tag = null
      ..ranges = false;
    await expectLater(
      openLxAudio(
        transport,
        PcmCancellation(),
        check: const LxAudioCheck(12000),
      ),
      throwsA(isA<FixtureMediaException>()),
    );
    expect(transport.readers.every((reader) => reader.closed), isTrue);
  });

  test(
    'PCM WAV still uses the checked PCM path without a second initial request',
    () async {
      final transport = WaveFixtureTransport();
      final input = await openLxAudio(transport, PcmCancellation());
      expect(input, isA<ControlledPcmInput>());
      expect(transport.opens, [(0, null)]);
      input.close();
    },
  );

  test('rejects HTML, playlists, fake suffixes, malformed frames and excessive metadata', () async {
    final excessive = Uint8List.fromList([
      73,
      68,
      51,
      4,
      0,
      0,
      127,
      127,
      127,
      127,
      ...List.filled(50, 0),
    ]);
    for (final bytes in [
      utf8.encode('#EXTM3U\nhttps://unexpected.example/song.mp3'),
      utf8.encode('<html>not an mp3 or flac</html>'),
      excessive,
      Uint8List.fromList([255, 251, 240, 0, ...List.filled(500, 0)]),
      Uint8List.fromList([
        102,
        76,
        97,
        67,
        128,
        0,
        0,
        34,
        ...List.filled(500, 0),
      ]),
      Uint8List.fromList([
        0,
        0,
        0,
        24,
        102,
        116,
        121,
        112,
        ...List.filled(16, 0),
      ]),
      Uint8List.fromList([255, 241, 80, 64, 12, 159, 252, 0, 0, 32, 7]),
    ]) {
      final transport = EncodedFixtureTransport(Uint8List.fromList(bytes));
      await expectLater(
        openLxAudio(transport, PcmCancellation()),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(transport.readers.single.closed, isTrue);
    }
  });

  test('a changed validator, wrong Range or full response cannot replace a checked stream', () async {
    for (final fault in ['etag', 'offset', '200']) {
      final transport = EncodedFixtureTransport(mp3Fixture());
      final input = await openLxAudio(
        transport,
        PcmCancellation(),
      ) as ControlledEncodedInput;
      transport.fault = fault;
      await expectLater(
        input.openAt(10000, PcmCancellation()),
        throwsA(isA<FixtureMediaException>()),
      );
      expect(transport.readers.last.closed, isTrue);
      input.close();
    }
  });

  test('media with no validator can play sequentially without claiming seek support', () async {
    final transport = EncodedFixtureTransport(mp3Fixture())
      ..tag = null
      ..ranges = false;
    final input = await openLxAudio(
      transport,
      PcmCancellation(),
    ) as ControlledEncodedInput;
    expect(input.seekable, isFalse);
    final reader = await input.openAt(0, PcmCancellation());
    expect(await reader.read(2), [255, 251]);
    await expectLater(
      input.openAt(2000, PcmCancellation()),
      throwsA(isA<FixtureMediaException>()),
    );
    input.close();
  });

  test('a late seek response is closed after source cancellation', () async {
    final transport = EncodedFixtureTransport(mp3Fixture());
    final input = await openLxAudio(
      transport,
      PcmCancellation(),
    ) as ControlledEncodedInput;
    final gate = transport.pending = Completer<void>();
    final pending = input.openAt(2000, PcmCancellation());
    final expectation = expectLater(pending, throwsA(isA<PcmCancelled>()));
    input.close();
    await expectation;
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(transport.readers.every((reader) => reader.closed), isTrue);
  });

  test('decoder endpoint only serves its private single-file path and bounded ranges', () async {
    final transport = EncodedFixtureTransport(mp3Fixture());
    final input = await openLxAudio(
      transport,
      PcmCancellation(),
    ) as ControlledEncodedInput;
    final server = await ControlledAudioServer.open(input, PcmCancellation());
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final blocked = await (await client.getUrl(
        server.uri.replace(path: '/other'),
      )).close();
      expect(blocked.statusCode, 403);
      await blocked.drain<void>();
      expect(transport.opens, hasLength(1));
      final range = await client.getUrl(server.uri);
      range.headers.set('range', 'bytes=4170-4173');
      final reply = await range.close();
      expect(reply.statusCode, 206);
      expect(
        await reply.fold<List<int>>([], (all, bytes) => all..addAll(bytes)),
        [255, 251, 144, 0],
      );
      final invalid = await client.getUrl(server.uri);
      invalid.headers.set('range', 'bytes=0-1,4-5');
      final refused = await invalid.close();
      expect(refused.statusCode, 416);
      await refused.drain<void>();
    } finally {
      client.close(force: true);
      server.close();
    }
    expect(transport.readers.every((reader) => reader.closed), isTrue);
  });
}
