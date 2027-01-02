import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/network/request_coordinator.dart';

import 'online_fakes.dart';

Matcher kind(OnlineErrorKind value) =>
    isA<OnlineException>().having((error) => error.kind, 'kind', value);

void main() {
  for (final reason in [
    OnlineErrorKind.transport,
    OnlineErrorKind.unavailable,
    OnlineErrorKind.malformedResponse,
    OnlineErrorKind.rateLimited,
    OnlineErrorKind.rejected,
    OnlineErrorKind.operationRejected,
    OnlineErrorKind.sessionExpired,
    OnlineErrorKind.authenticationRequired,
    OnlineErrorKind.certificate,
    OnlineErrorKind.sessionChanged,
  ]) {
    test('explicit playback retry scopes cached $reason correctly', () async {
      final gate = TestClock().coordinator();
      addTearDown(gate.close);
      var calls = 0;
      Future<int> run({bool manual = false}) => gate.run(
        'ticket',
        ttl: const Duration(seconds: 30),
        refresh: manual,
        retrySoftFailure: manual,
        request: () async {
          calls++;
          if (calls == 1) throw OnlineException(reason);
          return calls;
        },
      );
      await expectLater(run(), throwsA(kind(reason)));
      await expectLater(run(), throwsA(kind(reason)));
      final soft = const {
        OnlineErrorKind.transport,
        OnlineErrorKind.unavailable,
        OnlineErrorKind.malformedResponse,
      }.contains(reason);
      if (soft) {
        expect(await run(manual: true), 2);
      } else {
        await expectLater(run(manual: true), throwsA(kind(reason)));
        expect(calls, 1);
      }
    });
  }

  test('manual ticket retry observes an explicit retry deadline', () async {
    final clock = TestClock();
    final gate = clock.coordinator();
    addTearDown(gate.close);
    var calls = 0;
    Future<int> read() => gate.run(
      'ticket',
      ttl: const Duration(seconds: 30),
      refresh: true,
      retrySoftFailure: true,
      request: () async {
        if (++calls == 1) {
          throw OnlineException(
            OnlineErrorKind.transport,
            retryAt: clock.now().add(const Duration(seconds: 5)),
          );
        }
        return calls;
      },
    );
    await expectLater(read(), throwsA(kind(OnlineErrorKind.transport)));
    await expectLater(read(), throwsA(kind(OnlineErrorKind.transport)));
    expect(calls, 1);
    clock.advance(const Duration(seconds: 5));
    expect(await read(), 2);
  });

  test('a blocked ticket refresh preserves the previous cache entry', () async {
    final gate = TestClock().coordinator();
    addTearDown(gate.close);
    var calls = 0;
    Future<int> read({bool manual = false}) => gate.run(
      'ticket',
      ttl: const Duration(seconds: 30),
      refresh: manual,
      retrySoftFailure: manual,
      request: () async => ++calls,
    );
    expect(await read(), 1);
    await expectLater(
      gate.run<int>(
        'limited',
        ttl: Duration.zero,
        request: () async =>
            throw const OnlineException(OnlineErrorKind.rateLimited),
      ),
      throwsA(kind(OnlineErrorKind.rateLimited)),
    );
    await expectLater(
      read(manual: true),
      throwsA(kind(OnlineErrorKind.rateLimited)),
    );
    expect(await read(), 1);
    expect(calls, 1);
  });

  test('manual refresh replaces a positive cache entry, joins a pending refresh and respects cached failures', () async {
    final clock = TestClock();
    final gate = clock.coordinator();
    addTearDown(gate.close);
    var calls = 0;
    Future<int> run({bool refresh = false, bool reject = false}) => gate.run(
      'feed',
      ttl: const Duration(minutes: 5),
      refresh: refresh,
      request: () async {
        calls++;
        if (reject) throw const OnlineException(OnlineErrorKind.rateLimited);
        return calls;
      },
    );
    expect(await run(), 1);
    expect(await run(), 1);
    expect(await Future.wait([run(refresh: true), run(refresh: true)]), [2, 2]);
    expect(await run(), 2);
    await expectLater(
      run(refresh: true, reject: true),
      throwsA(kind(OnlineErrorKind.rateLimited)),
    );
    await expectLater(
      run(refresh: true),
      throwsA(kind(OnlineErrorKind.rateLimited)),
    );
    expect(calls, 3);
  });

  test(
    'speculative errors do not negative-cache ordinary transport misses',
    () async {
      final gate = TestClock().coordinator();
      addTearDown(gate.close);
      await expectLater(
        gate.run<int>(
          'one',
          ttl: Duration.zero,
          speculative: PcmCancellation(),
          request: () async =>
              throw const OnlineException(OnlineErrorKind.transport),
        ),
        throwsA(kind(OnlineErrorKind.transport)),
      );
      expect(
        await gate.run('one', ttl: Duration.zero, request: () async => 1),
        1,
      );
    },
  );

  test(
    'a real rate limit from speculative work still blocks foreground work',
    () async {
      final gate = TestClock().coordinator();
      addTearDown(gate.close);
      await expectLater(
        gate.run<int>(
          'warm',
          ttl: Duration.zero,
          speculative: PcmCancellation(),
          request: () async =>
              throw const OnlineException(OnlineErrorKind.rateLimited),
        ),
        throwsA(kind(OnlineErrorKind.rateLimited)),
      );
      await expectLater(
        gate.run<int>(
          'play',
          ttl: Duration.zero,
          request: () async => fail('must not send while limited'),
        ),
        throwsA(kind(OnlineErrorKind.rateLimited)),
      );
    },
  );

  test('prefetch does not queue a network job behind an active foreground operation', () async {
    final gate = TestClock().coordinator();
    addTearDown(gate.close);
    final body = Completer<int>();
    final ordinary = gate.run(
      'other',
      ttl: Duration.zero,
      request: () => body.future,
    );
    await expectLater(
      gate.run<int>(
        'warm',
        ttl: Duration.zero,
        speculative: PcmCancellation(),
        request: () async => fail('must not queue speculative work'),
      ),
      throwsA(kind(OnlineErrorKind.queueFull)),
    );
    body.complete(3);
    expect(await ordinary, 3);
  });

  test(
    'coalesces repeated work and then serves cache without network',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator();
      addTearDown(gate.close);
      var calls = 0;
      Future<int> send() async => ++calls;
      final values = await Future.wait(
        List.generate(
          20,
          (_) =>
              gate.run('same', ttl: const Duration(minutes: 10), request: send),
        ),
      );
      expect(values, everyElement(1));
      expect(await gate.run('same', ttl: Duration.zero, request: send), 1);
      expect(calls, 1);
      expect(clock.waits, isEmpty);
    },
  );

  test(
    'only one collection page may run alongside playback and prefetch',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator(maxPendingRequests: 1);
      addTearDown(gate.close);
      final page = Completer<int>();
      final read = gate.runCollectionPage(
        cancellation: PcmCancellation(),
        request: () => page.future,
      );
      await expectLater(
        gate.runCollectionPage<int>(
          cancellation: PcmCancellation(),
          request: () async => fail('concurrent page'),
        ),
        throwsA(kind(OnlineErrorKind.queueFull)),
      );
      expect(
        await gate.run('play', ttl: Duration.zero, request: () async => 1),
        1,
      );
      expect(
        await gate.run(
          'next',
          ttl: Duration.zero,
          speculative: PcmCancellation(),
          request: () async => 2,
        ),
        2,
      );
      expect(clock.waits, [gate.minimumInterval]);
      page.complete(3);
      expect(await read, 3);
    },
  );

  for (final collectionFirst in [true, false]) {
    test(
      'collection and playback share cooldowns, collectionFirst=$collectionFirst',
      () async {
        final gate = TestClock().coordinator();
        addTearDown(gate.close);
        var calls = 0;
        Future<int> send() async {
          calls++;
          throw const OnlineException(OnlineErrorKind.rateLimited);
        }

        Future<int> read(bool collection) => collection
            ? gate.runCollectionPage(
                cancellation: PcmCancellation(),
                request: send,
              )
            : gate.run('play', ttl: Duration.zero, request: send);
        final limited = throwsA(kind(OnlineErrorKind.rateLimited));
        await expectLater(read(collectionFirst), limited);
        await expectLater(read(!collectionFirst), limited);
        expect(calls, 1);
      },
    );
  }

  test('different keys are serial and respect minimum spacing', () async {
    final clock = TestClock();
    final gate = clock.coordinator();
    addTearDown(gate.close);
    var active = 0;
    var peak = 0;
    final starts = <DateTime>[];
    Future<int> send() async {
      active++;
      if (active > peak) peak = active;
      starts.add(clock.now());
      await Future<void>.delayed(Duration.zero);
      active--;
      return starts.length;
    }

    await Future.wait(
      List.generate(
        3,
        (i) => gate.run('$i', ttl: Duration.zero, request: send),
      ),
    );
    expect(peak, 1);
    expect(starts[1].difference(starts[0]), const Duration(milliseconds: 1500));
    expect(starts[2].difference(starts[1]), const Duration(milliseconds: 1500));
  });

  test(
    'cache expiry and bounded LRU eviction require new explicit work',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator(maxCacheEntries: 2);
      addTearDown(gate.close);
      var calls = 0;
      Future<int> load(String key) => gate.run(
        key,
        ttl: const Duration(minutes: 10),
        request: () async => ++calls,
      );
      expect(await load('a'), 1);
      expect(await load('b'), 2);
      expect(await load('a'), 1);
      expect(await load('c'), 3);
      expect(await load('b'), 4);
      clock.advance(const Duration(minutes: 11));
      expect(await load('b'), 5);
    },
  );

  test(
    'transient failures are negative cached and never automatically retried',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator();
      addTearDown(gate.close);
      var calls = 0;
      Future<int> load() => gate.run(
        'fail',
        ttl: Duration.zero,
        request: () async {
          calls++;
          throw const OnlineException(OnlineErrorKind.transport);
        },
      );
      await expectLater(load(), throwsA(kind(OnlineErrorKind.transport)));
      await expectLater(load(), throwsA(kind(OnlineErrorKind.transport)));
      expect(calls, 1);
      clock.advance(const Duration(seconds: 31));
      await expectLater(load(), throwsA(kind(OnlineErrorKind.transport)));
      expect(calls, 2);
    },
  );

  test(
    'rate limit stops queued work and honors retry-after across keys',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator();
      addTearDown(gate.close);
      var calls = 0;
      final until = clock.now().add(const Duration(minutes: 5));
      Future<int> fail() async {
        calls++;
        throw OnlineException(OnlineErrorKind.rateLimited, retryAt: until);
      }

      final results = [
        gate.run('one', ttl: Duration.zero, request: fail),
        gate.run('two', ttl: Duration.zero, request: fail),
      ];
      await expectLater(
        Future.wait(results),
        throwsA(kind(OnlineErrorKind.rateLimited)),
      );
      expect(calls, 1);
      clock.advance(const Duration(minutes: 4));
      await expectLater(
        gate.run('three', ttl: Duration.zero, request: fail),
        throwsA(
          isA<OnlineException>().having((e) => e.retryAt, 'deadline', until),
        ),
      );
      expect(calls, 1);
    },
  );

  test(
    'cached success stays readable while all new requests are paused',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator();
      addTearDown(gate.close);
      var calls = 0;
      Future<int> load() => gate.run(
        'ok',
        ttl: const Duration(hours: 1),
        request: () async => ++calls,
      );
      await load();
      await expectLater(
        gate.run<int>(
          'blocked',
          ttl: Duration.zero,
          request: () async =>
              throw const OnlineException(OnlineErrorKind.rejected),
        ),
        throwsA(kind(OnlineErrorKind.rejected)),
      );
      expect(await load(), 1);
      expect(calls, 1);
    },
  );

  test(
    'consecutive remote rejections increase cooldown without a retry loop',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator();
      addTearDown(gate.close);
      Future<int> send() async =>
          throw const OnlineException(OnlineErrorKind.rejected);
      final firstAt = clock.now();
      await expectLater(
        gate.run('one', ttl: Duration.zero, request: send),
        throwsA(
          isA<OnlineException>().having(
            (e) => e.retryAt,
            'first pause',
            firstAt.add(const Duration(seconds: 60)),
          ),
        ),
      );
      clock.advance(const Duration(seconds: 61));
      final secondAt = clock.now();
      await expectLater(
        gate.run('two', ttl: Duration.zero, request: send),
        throwsA(
          isA<OnlineException>().having(
            (e) => e.retryAt,
            'second pause',
            secondAt.add(const Duration(seconds: 120)),
          ),
        ),
      );
    },
  );

  test(
    'pending bound rejects extra work without disturbing joined callers',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator(maxPendingRequests: 1);
      addTearDown(gate.close);
      final pending = Completer<int>();
      final first = gate.run(
        'a',
        ttl: Duration.zero,
        request: () => pending.future,
      );
      final joined = gate.run('a', ttl: Duration.zero, request: () async => 99);
      await expectLater(
        gate.run('b', ttl: Duration.zero, request: () async => 2),
        throwsA(kind(OnlineErrorKind.queueFull)),
      );
      pending.complete(7);
      expect(await Future.wait([first, joined]), [7, 7]);
    },
  );

  test(
    'close before drain prevents any request and closes future callers',
    () async {
      final gate = TestClock().coordinator();
      var calls = 0;
      final result = gate.run(
        'pending',
        ttl: Duration.zero,
        request: () async => ++calls,
      );
      final check = expectLater(result, throwsA(kind(OnlineErrorKind.closed)));
      gate.close();
      await check;
      await expectLater(
        gate.run('later', ttl: Duration.zero, request: () async => ++calls),
        throwsA(kind(OnlineErrorKind.closed)),
      );
      expect(calls, 0);
    },
  );

  test(
    'close discards late active results and never starts queued work',
    () async {
      final gate = TestClock().coordinator();
      final started = Completer<void>();
      final reply = Completer<int>();
      var calls = 0;
      final first = gate.run(
        'one',
        ttl: Duration.zero,
        request: () {
          calls++;
          started.complete();
          return reply.future;
        },
      );
      final second = gate.run(
        'two',
        ttl: Duration.zero,
        request: () async => ++calls,
      );
      final check = expectLater(
        Future.wait([first, second]),
        throwsA(kind(OnlineErrorKind.closed)),
      );
      await started.future;
      gate.close();
      reply.complete(42);
      await check;
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
    },
  );

  test(
    'hung optional work preserves foreground capacity and shared pacing',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator(maxPendingRequests: 1);
      addTearDown(gate.close);
      final owner = PcmCancellation();
      final started = Completer<void>();
      final reply = Completer<int>();
      final starts = <DateTime>[];
      final optional = expectLater(
        gate.runOptional(
          cancellation: owner,
          request: () {
            starts.add(clock.now());
            started.complete();
            return reply.future;
          },
        ),
        throwsA(isA<PcmCancelled>()),
      );
      await started.future;
      await expectLater(
        gate.runOptional(
          cancellation: PcmCancellation(),
          request: () async => fail('optional work must remain bounded'),
        ),
        throwsA(kind(OnlineErrorKind.queueFull)),
      );
      expect(
        await gate.runTransient(
          cancellation: PcmCancellation(),
          request: () async {
            starts.add(clock.now());
            return 7;
          },
        ),
        7,
      );
      expect(starts[1].difference(starts[0]), gate.minimumInterval);
      expect(reply.isCompleted, isFalse);
      owner.cancel();
      await optional;
      reply.complete(9);
    },
  );

  test('foreground work takes precedence over queued optional reads', () async {
    final clock = TestClock();
    final gate = clock.coordinator();
    addTearDown(gate.close);
    final starts = <String>[];
    Future<int> send(String name) async {
      starts.add(name);
      return 1;
    }

    await Future.wait([
      gate.runOptional(
        cancellation: PcmCancellation(),
        request: () => send('first prose'),
      ),
      gate.runOptional(
        cancellation: PcmCancellation(),
        request: () => send('second prose'),
      ),
      gate.run('album', ttl: Duration.zero, request: () => send('album')),
    ]);
    expect(starts, ['album', 'first prose', 'second prose']);
    expect(clock.waits, [gate.minimumInterval, gate.minimumInterval]);
  });

  test(
    'an optional rate limit stops foreground work waiting for its paced start',
    () async {
      final clock = TestClock();
      final waiting = Completer<void>();
      final release = Completer<void>();
      final gate = RequestCoordinator(
        now: clock.now,
        wait: (delay) async {
          waiting.complete();
          await release.future;
          clock.advance(delay);
        },
      );
      addTearDown(gate.close);
      final started = Completer<void>();
      final response = Completer<int>();
      final optional = expectLater(
        gate.runOptional(
          cancellation: PcmCancellation(),
          request: () {
            started.complete();
            return response.future;
          },
        ),
        throwsA(kind(OnlineErrorKind.rateLimited)),
      );
      await started.future;
      final foreground = expectLater(
        gate.runTransient(
          cancellation: PcmCancellation(),
          request: () async =>
              fail('a paced start must recheck the global limit'),
        ),
        throwsA(kind(OnlineErrorKind.rateLimited)),
      );
      await waiting.future;
      response.completeError(
        const OnlineException(OnlineErrorKind.rateLimited),
      );
      await optional;
      release.complete();
      await foreground;
    },
  );

  test(
    'a foreground rate limit blocks optional work without sending',
    () async {
      final gate = TestClock().coordinator();
      addTearDown(gate.close);
      await expectLater(
        gate.run<int>(
          'limited',
          ttl: Duration.zero,
          request: () async =>
              throw const OnlineException(OnlineErrorKind.rateLimited),
        ),
        throwsA(kind(OnlineErrorKind.rateLimited)),
      );
      await expectLater(
        gate.runOptional(
          cancellation: PcmCancellation(),
          request: () async =>
              fail('optional work must share the global limit'),
        ),
        throwsA(kind(OnlineErrorKind.rateLimited)),
      );
    },
  );

  test(
    'a concurrent optional limit honors a longer Retry-After deadline',
    () async {
      final clock = TestClock();
      final gate = clock.coordinator();
      addTearDown(gate.close);
      final started = Completer<void>();
      final reply = Completer<int>();
      final result = gate.runOptional(
        cancellation: PcmCancellation(),
        request: () {
          started.complete();
          return reply.future;
        },
      );
      final until = clock.now().add(const Duration(minutes: 5));
      final limited = isA<OnlineException>()
          .having((e) => e.kind, 'kind', OnlineErrorKind.rateLimited)
          .having((e) => e.retryAt, 'Retry-After deadline', until);
      final optional = expectLater(result, throwsA(limited));
      await started.future;
      await expectLater(
        gate.run<int>(
          'album',
          ttl: Duration.zero,
          request: () async =>
              throw const OnlineException(OnlineErrorKind.rejected),
        ),
        throwsA(kind(OnlineErrorKind.rejected)),
      );
      reply.completeError(
        OnlineException(OnlineErrorKind.rateLimited, retryAt: until),
      );
      await optional;
      await expectLater(
        gate.runTransient(
          cancellation: PcmCancellation(),
          request: () async => fail('must honor the longer server deadline'),
        ),
        throwsA(limited),
      );
    },
  );

  for (final succeeds in [true, false]) {
    test(
      'late optional response preserves active cooldown and backoff, success=$succeeds',
      () async {
        final clock = TestClock();
        final gate = clock.coordinator();
        addTearDown(gate.close);
        final started = Completer<void>();
        final reply = Completer<int>();
        final result = gate.runOptional(
          cancellation: PcmCancellation(),
          request: () {
            started.complete();
            return reply.future;
          },
        );
        final optional = expectLater(
          result,
          succeeds ? completion(7) : throwsA(kind(OnlineErrorKind.rejected)),
        );
        await started.future;
        Future<int> limit() => gate.run<int>(
          'album',
          ttl: Duration.zero,
          request: () async =>
              throw const OnlineException(OnlineErrorKind.rateLimited),
        );
        await expectLater(limit(), throwsA(kind(OnlineErrorKind.rateLimited)));
        if (succeeds) {
          reply.complete(7);
        } else {
          reply.completeError(const OnlineException(OnlineErrorKind.rejected));
        }
        await optional;
        await expectLater(
          gate.runTransient(
            cancellation: PcmCancellation(),
            request: () async => fail('a late response must not clear a limit'),
          ),
          throwsA(kind(OnlineErrorKind.rateLimited)),
        );
        clock.advance(const Duration(seconds: 61));
        final secondAt = clock.now();
        await expectLater(
          limit(),
          throwsA(
            isA<OnlineException>().having(
              (e) => e.retryAt,
              'second cooldown',
              secondAt.add(const Duration(seconds: 120)),
            ),
          ),
        );
      },
    );
  }

  for (final action in ['cancel', 'close', 'invalidate']) {
    test(
      '$action ends detached optional work and ignores late responses',
      () async {
        final gate = TestClock().coordinator();
        addTearDown(gate.close);
        final owner = PcmCancellation();
        final started = Completer<void>();
        final reply = Completer<int>();
        final optional = expectLater(
          gate.runOptional(
            cancellation: owner,
            request: () {
              started.complete();
              return reply.future;
            },
          ),
          throwsA(
            action == 'cancel'
                ? isA<PcmCancelled>()
                : kind(
                    action == 'close'
                        ? OnlineErrorKind.closed
                        : OnlineErrorKind.sessionChanged,
                  ),
          ),
        );
        await started.future;
        switch (action) {
          case 'cancel':
            owner.cancel();
          case 'close':
            gate.close();
          case 'invalidate':
            gate.invalidate();
        }
        await optional;
        expect(owner.cancelled, isTrue);
        reply.completeError(const OnlineException(OnlineErrorKind.rateLimited));
        await Future<void>.delayed(Duration.zero);
        if (action != 'close') {
          expect(
            await gate.run('album', ttl: Duration.zero, request: () async => 1),
            1,
          );
        }
      },
    );
  }
}
