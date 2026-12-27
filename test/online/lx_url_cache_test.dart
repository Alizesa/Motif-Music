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

  test('linked failures expire together after 30 seconds', () async {
    final cache = restart();
    cache.candidate('first', url);
    cache.candidate('second', url);
    cache.fail('first', failure, url);
    now = const Duration(seconds: 29);
    expect(
      () => cache.candidate('third', url),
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
      cache.candidate(id, url);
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
