import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/application/preload_disk_cache.dart';
import 'package:motif/online/domain/playback_source.dart';

void main() {
  late Directory root;
  late PreloadDiskCache cache;
  final random = Random(19);
  final data = Uint8List.fromList(
    List.generate(95 * 1024, (_) => random.nextInt(256)),
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('motif-preload-test-');
    cache = PreloadDiskCache(() async => root);
  });
  tearDown(() async {
    await cache.close();
    await for (final entry in root.list(followLinks: false)) {
      await entry.delete();
    }
    await root.delete();
  });

  test(
    'complete file seeks locally and clearing preserves a playing entry',
    () async {
      final source = _Source(data);
      final warm = _stream(source);
      final handoff = cache
          .wrap(warm, 2 * data.length)
          .forPreference(OnlineQuality.high);
      expect(handoff.media, same(warm.media));
      final input = handoff.input as CachedPreloadInput;
      await _until(() => input.complete);
      expect(cache.bytes, data.length);
      expect(input.seekable, isTrue);
      input.claim();
      await cache.clearUnused();
      final reader = await input.openAt(44251, PcmCancellation());
      expect(await reader.read(4096), data.sublist(44251, 48347));
      expect(source.opens, 1);
      reader.close();
      input.close();
      await input.released;
      expect(cache.bytes, 0);
      expect(await _scratchFiles(root), isEmpty);
    },
  );

  test('handoff reads the stored prefix without waiting for an in-flight read, then uses the same cursor', () async {
    final source = _Source(data)..second = Completer<void>();
    final input =
        cache.wrap(_stream(source), 2 * data.length).input
            as CachedPreloadInput;
    await source.inSecond.future;
    expect(cache.bytes, 32 * 1024);
    input.claim();
    final reader = await input.openAt(0, PcmCancellation());
    final prefix = await reader
        .read(32 * 1024)
        .timeout(const Duration(seconds: 1));
    expect(prefix, data.sublist(0, 32 * 1024));
    expect(input.complete, isFalse);
    source.second!.complete();
    final rest = await _drain(reader);
    expect(rest, data.sublist(32 * 1024));
    expect(source.opens, 1);
    reader.close();
    input.close();
    await input.released;
    expect(await _scratchFiles(root), isEmpty);
  });

  test(
    'handoff during directory setup takes the untouched cursor immediately',
    () async {
      final opened = Completer<Directory>();
      final slow = PreloadDiskCache(() => opened.future);
      final source = _Source(data);
      final input =
          slow.wrap(_stream(source), data.length * 2).input
              as CachedPreloadInput;
      try {
        final reader = await input.openAt(0, PcmCancellation());
        expect(await _drain(reader).timeout(const Duration(seconds: 1)), data);
        expect(source.opens, 1);
        expect(slow.bytes, 0);
        reader.close();
      } finally {
        opened.complete(root);
        input.close();
        await slow.close();
      }
      expect(source.opens, 1);
      expect(await _scratchFiles(root), isEmpty);
    },
  );

  for (final finishWrite in [false, true]) {
    test(
      'handoff reads an in-flight write exactly once (finish during spill: $finishWrite)',
      () async {
        final paused = Completer<void>(), release = Completer<void>();
        var writes = 0;
        final slow = PreloadDiskCache(
          () async => root,
          writeChunk: (file, part) async {
            if (++writes == 2) {
              paused.complete();
              await release.future;
            }
            await file.writeFrom(part);
          },
        );
        final source = _Source(data);
        final input =
            slow.wrap(_stream(source), data.length * 2).input
                as CachedPreloadInput;
        try {
          await paused.future;
          final reader = await input.openAt(0, PcmCancellation());
          const first = 32 * 1024;
          expect(await reader.read(first), data.sublist(0, first));
          expect(
            await reader.read(123).timeout(const Duration(seconds: 1)),
            data.sublist(first, first + 123),
          );
          if (finishWrite) {
            release.complete();
            await _until(() => slow.bytes == 2 * first);
          }
          expect(
            await _drain(reader).timeout(const Duration(seconds: 1)),
            data.sublist(first + 123),
          );
          expect(source.opens, 1);
          expect(writes, 2);
          reader.close();
        } finally {
          if (!release.isCompleted) release.complete();
          input.close();
          await slow.close();
        }
        expect(await _scratchFiles(root), isEmpty);
      },
    );
  }

  test('disk budgets are aggregate; reserve at most half or 64 MiB per next track', () async {
    const mib = 1024 * 1024;
    expect(PreloadDiskCache.trackBudget(1024 * mib), 64 * mib);
    expect(PreloadDiskCache.trackBudget(16 * mib), 8 * mib);
    expect(PreloadDiskCache.trackBudget(0), 0);
    final first = _Source(data);
    expect(cache.wrap(_stream(first), 0).input, same(first));
    final filling =
        cache.wrap(_stream(first), 2 * data.length).input as CachedPreloadInput;
    filling.claim();
    final second = _Source(data);
    // A lowered setting still accounts for the reservation of the playing file.
    expect(cache.wrap(_stream(second), data.length).input, same(second));
    expect(second.opens, 0);
    filling.close();
    await filling.released;
    final newEntry = cache.wrap(_stream(second), data.length);
    expect(newEntry.input, isA<CachedPreloadInput>());
    newEntry.input.close();
  });

  test('a track larger than its disk budget stops exactly at the prefix and hands off the same cursor', () async {
    const prefix = 37 * 1024 + 13; // Deliberately not a chunk boundary.
    final source = _Source(data);
    final input =
        cache.wrap(_stream(source), 2 * prefix + 1).input as CachedPreloadInput;
    await _until(() => cache.bytes == prefix);
    expect(input.size, data.length);
    expect(input.complete, isFalse);
    expect(input.seekable, isFalse);
    final reader = await input.openAt(0, PcmCancellation());
    expect(await _drain(reader), data);
    expect(source.opens, 1);
    expect(cache.bytes, prefix);
    reader.close();
    input.close();
    await input.released;
    expect(await _scratchFiles(root), isEmpty);
  });

  test('clear aborts an unused in-flight entry and does not delete unrelated files', () async {
    final source = _Source(data)..second = Completer<void>();
    final outside = File.fromUri(root.uri.resolve('music.mp3'))
      ..writeAsStringSync('keep');
    final input =
        cache.wrap(_stream(source), 2 * data.length).input
            as CachedPreloadInput;
    await source.inSecond.future;
    await cache.clearUnused();
    expect(await outside.exists(), isTrue);
    expect(source.closed, isTrue);
    expect(await _scratchFiles(root), isEmpty);
    source.second!.complete();
    await expectLater(
      input.openAt(0, PcmCancellation()),
      throwsA(isA<PcmCancelled>()),
    );
  });

  test(
    'truncated fill invalidates the unused lease and never claims local seek',
    () async {
      final source = _Source(data)..truncateAfter = 32 * 1024;
      final ready = _stream(source);
      final input =
          cache.wrap(ready, 2 * data.length).input as CachedPreloadInput;
      await _until(() => ready.owner.cancelled);
      expect(input.complete, isFalse);
      expect(input.seekable, isFalse);
      input.close();
      await input.released;
      expect(await _scratchFiles(root), isEmpty);
    },
  );

  test(
    'a short disk write replays the held chunk once before the same cursor',
    () async {
      var writes = 0;
      final fault = Completer<void>();
      final failing = PreloadDiskCache(
        () async => root,
        writeChunk: (file, part) async {
          if (++writes == 2) {
            await file.writeFrom(part, 0, 13);
            fault.complete();
            throw const FileSystemException('fixture disk full');
          }
          await file.writeFrom(part);
        },
      );
      try {
        final source = _Source(data);
        final input =
            failing.wrap(_stream(source), 2 * data.length).input
                as CachedPreloadInput;
        await fault.future;
        final reader = await input.openAt(0, PcmCancellation());
        expect(await _drain(reader), data);
        expect(source.opens, 1);
        expect(input.complete, isFalse);
        reader.close();
        input.close();
        await input.released;
        expect(await _scratchFiles(root), isEmpty);
      } finally {
        await failing.close();
      }
    },
  );

  test(
    'a failed scratch provider falls back to the untouched streaming response',
    () async {
      final unavailable = PreloadDiskCache(
        () async => throw const FileSystemException('fixture'),
      );
      try {
        final source = _Source(data);
        final input =
            unavailable.wrap(_stream(source), 2 * data.length).input
                as CachedPreloadInput;
        final reader = await input.openAt(0, PcmCancellation());
        expect(await _drain(reader), data);
        expect(source.opens, 1);
        reader.close();
        input.close();
        await input.released;
      } finally {
        await unavailable.close();
      }
    },
  );

  test(
    'clearing can reap a stale scratch file without using it as playable audio',
    () async {
      final orphan = File.fromUri(
        root.uri.resolve('next-0123456789abcdef0123456789abcdef.part'),
      );
      await orphan.writeAsString('old process');
      await cache.clearUnused();
      expect(await orphan.exists(), isFalse);
      expect(cache.bytes, 0);
    },
  );
}

ControlledOnlineStream _stream(_Source input) => ControlledOnlineStream(
  uri: Uri.parse('motif-controlled://fixture/audio'),
  media: PlaybackMedia(Uri.https('media.fixture.invalid', '/track')),
  sourceId: 'fixture',
  requestedQuality: OnlineQuality.standard,
  input: input,
  owner: PcmCancellation(),
);

Future<List<File>> _scratchFiles(Directory root) =>
    root.list().where((e) => e.path.endsWith('.part')).cast<File>().toList();
Future<void> _until(bool Function() check) async {
  final deadline = Stopwatch()..start();
  while (!check()) {
    if (deadline.elapsed > const Duration(seconds: 4)) {
      fail('Cache did not reach the expected state');
    }
    await Future<void>.delayed(const Duration(milliseconds: 3));
  }
}

Future<Uint8List> _drain(ControlledPcmRead reader) async {
  final out = BytesBuilder(copy: false);
  while (true) {
    final part = await reader.read(8192);
    if (part.isEmpty) return out.takeBytes();
    out.add(part);
  }
}

final class _Source implements ControlledEncodedInput {
  _Source(this.bytes);
  final Uint8List bytes;
  final inSecond = Completer<void>();
  Completer<void>? second;
  int? truncateAfter;
  int opens = 0;
  bool closed = false;
  @override
  ControlledAudioFormat get format => ControlledAudioFormat.mp3;
  @override
  int get size => bytes.length;
  @override
  bool get seekable => false;
  @override
  Future<ControlledPcmRead> openAt(
    int offset,
    PcmCancellation cancellation,
  ) async {
    cancellation.check();
    if (closed || offset != 0 || opens++ != 0) {
      throw StateError('Single first connection');
    }
    return _SourceReader(this);
  }

  @override
  void close() => closed = true;
}

final class _SourceReader implements ControlledPcmRead {
  _SourceReader(this.source);
  final _Source source;
  int offset = 0;
  bool closed = false;
  @override
  Future<Uint8List> read(int maximum) async {
    if (source.second != null &&
        offset >= 32 * 1024 &&
        !source.inSecond.isCompleted) {
      source.inSecond.complete();
      await source.second!.future;
    }
    if (closed || source.closed) throw const PcmCancelled();
    final end = min(offset + maximum, source.truncateAfter ?? source.size);
    final bytes = Uint8List.sublistView(source.bytes, offset, end);
    offset = end;
    return bytes;
  }

  @override
  void close() => closed = true;
}
