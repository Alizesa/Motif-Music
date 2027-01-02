import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_url_cache.dart';

void main() {
  final url = Uri.parse('https://media.example.test/audio?token=one');
  final key = 'a' * 64;
  const failure = OnlineException(OnlineErrorKind.unavailable);
  const quality = OnlineQuality.standard;
  String? data;
  var now = Duration.zero;
  LxUrlCache restart() => LxUrlCache(
    read: () async => data,
    write: (value) async {
      data = value;
    },
    elapsed: () => now,
  );
  setUp(() {
    data = null;
    now = Duration.zero;
  });

  test('only matching context and actual quality survive restart', () async {
    final cache = restart();
    expect(await cache.lookup(key, quality), isNull);
    await cache.accept(key, url, quality);
    final loaded = restart();
    expect(await loaded.lookup(key, quality), url);
    expect(await loaded.lookup('b' * 64, quality), isNull);
    expect(await loaded.lookup(key, OnlineQuality.high), isNull);
    await loaded.discard(url);
    expect(await restart().lookup(key, quality), isNull);
  });

  test('burst invalidation uses one trailing snapshot and flush persists only the winner', () async {
    final blocked = Completer<void>(), started = Completer<void>();
    var writes = 0;
    final cache = LxUrlCache(
      read: () async => null,
      write: (snapshot) async {
        if (++writes == 1) {
          started.complete();
          await blocked.future;
        }
        data = snapshot;
      },
    );
    await cache.lookup(key, quality);
    final first = cache.accept(key, url, quality);
    await started.future;
    final latest = url.replace(query: 'v=9');
    try {
      for (var i = 0; i < 10; i++) {
        unawaited(
          cache.discardBinding(key, (await cache.lookup(key, quality))!),
        );
        unawaited(cache.accept(key, url.replace(query: 'v=$i'), quality));
      }
      expect(await cache.lookup(key, quality), latest);
      expect(writes, 1);
    } finally {
      blocked.complete();
    }
    await first;
    await cache.flush();
    expect(writes, 2);
    expect(await restart().lookup(key, quality), latest);
  });

  test('damaged and private addresses are cache misses', () async {
    data = '{';
    expect(await restart().lookup(key, quality), isNull);
    data = jsonEncode([
      {
        'context': key,
        'actualQuality': quality.name,
        'url': 'http://127.0.0.1/',
      },
    ]);
    expect(await restart().lookup(key, quality), isNull);
  });

  test('late failures cannot cool a newer successful binding', () async {
    final cache = restart();
    final newer = url.replace(query: 'token=two');
    const scope = ('qq:0:song', 1, 'one', 12000);
    await cache.lookup(key, quality);
    cache.candidate(key, url, quality);
    await cache.accept(key, newer, quality);
    cache.fail(key, failure, url);
    await cache.rejectDuration(key, url, scope, failure);
    cache.fail(key, failure);
    expect(await cache.lookup(key, quality), newer);
    expect(await restart().lookup(key, quality), newer);
    cache.candidate('peer', url, quality, durationScope: scope);
    cache.fail('peer', failure, url);
    expect(await cache.lookup(key, quality), newer);
  });

  test('a tier mismatch only links candidates at that tier', () async {
    final cache = restart();
    const high = OnlineQuality.high;
    const mismatch = OnlineException(OnlineErrorKind.unsupportedQuality);
    await cache.lookup(key, quality);
    cache.candidate(key, url, quality);
    await cache.accept(key, url, quality);
    cache.candidate('first', url, high);
    cache.fail('first', mismatch, url, high);
    await cache.discard(url, high);
    expect(await cache.lookup(key, quality), url);
    expect(await restart().lookup(key, quality), url);
    cache.candidate('second', url, quality);
    expect(() => cache.candidate('third', url, high), throwsA(same(mismatch)));
    await expectLater(cache.lookup('first', high), throwsA(same(mismatch)));
  });

  test('discarding a stale binding only releases its own lookup', () async {
    final cache = restart();
    const scope = ('qq:0:song', 1, 'one', 12000);
    await cache.lookup(key, quality);
    await cache.accept(key, url, quality);
    await cache.rejectDuration('peer', url, scope, failure);
    expect(
      () => cache.candidate(key, url, quality, durationScope: scope),
      throwsA(same(failure)),
    );
    await cache.discardBinding(key, url, releaseSourceFailure: true);
    expect(await cache.lookup(key, quality), isNull);
    await expectLater(cache.lookup('peer', quality), throwsA(same(failure)));
    expect(
      () => cache.candidate(null, url, quality, durationScope: scope),
      throwsA(same(failure)),
    );
    final newer = url.replace(query: 'token=new');
    await cache.accept(key, newer, quality);
    await cache.discardBinding(key, url, releaseSourceFailure: true);
    expect(await cache.lookup(key, quality), newer);
    expect(await restart().lookup(key, quality), newer);
  });

  test(
    'duration cooldown follows the song across scripts sharing a URL',
    () async {
      final cache = restart();
      const scope = ('qq:0:song', 1, 'one', 12000);
      await cache.rejectDuration('first', url, scope, failure);
      expect(
        () => cache.candidate('second', url, quality, durationScope: scope),
        throwsA(same(failure)),
      );
      cache.candidate(
        'third',
        url,
        quality,
        durationScope: ('qq:0:other', 2, 'two', 12000),
      );
      now = const Duration(seconds: 30);
      cache.candidate('second', url, quality, durationScope: scope);
    },
  );

  test(
    'success clears only matching URL, tier and duration failures',
    () async {
      final cache = restart();
      const scope = ('qq:0:song', 1, 'one', 12000);
      const other = ('qq:0:other', 2, 'two', 12000);
      await cache.lookup(key, quality);
      await cache.accept(key, url, quality, durationScope: scope);
      cache.fail('global', failure, url);
      cache.fail('standard', failure, url, quality);
      cache.fail('high', failure, url, OnlineQuality.high);
      await cache.rejectDuration('song', url, scope, failure);
      await cache.rejectDuration('other', url, other, failure);
      expect(
        () => cache.candidate('alias', url, quality),
        throwsA(same(failure)),
      );
      await cache.accept(key, url, quality, durationScope: scope);
      for (final source in [key, 'global', 'standard', 'song', 'alias']) {
        await cache.lookup(source, quality);
        cache.candidate(source, url, quality, durationScope: scope);
      }
      await expectLater(
        cache.lookup('high', OnlineQuality.high),
        throwsA(same(failure)),
      );
      await expectLater(cache.lookup('other', quality), throwsA(same(failure)));
      expect(
        () => cache.candidate('new', url, OnlineQuality.high),
        throwsA(same(failure)),
      );
      expect(
        () => cache.candidate('new', url, quality, durationScope: other),
        throwsA(same(failure)),
      );
    },
  );

  test('linked failures expire together after 30 seconds', () async {
    final cache = restart();
    cache.candidate('first', url, quality);
    cache.candidate('second', url, quality);
    cache.fail('first', failure, url);
    now = const Duration(seconds: 29);
    expect(
      () => cache.candidate('third', url, quality),
      throwsA(isA<OnlineException>()),
    );
    for (final id in ['first', 'second', 'third']) {
      await expectLater(
        cache.lookup(id, quality),
        throwsA(isA<OnlineException>()),
      );
    }
    now = const Duration(seconds: 30);
    for (final id in ['first', 'second', 'third']) {
      expect(await cache.lookup(id, quality), isNull);
      cache.candidate(id, url, quality);
    }
  });

  test(
    'cooldowns are bounded and a concurrent success clears its key',
    () async {
      final cache = restart();
      for (var i = 0; i <= 128; i++) {
        cache.fail('$i', failure);
      }
      expect(await cache.lookup('0', quality), isNull);
      await expectLater(
        cache.lookup('1', quality),
        throwsA(isA<OnlineException>()),
      );
      await cache.accept('1', url, quality);
      expect(await cache.lookup('1', quality), url);
    },
  );
}
