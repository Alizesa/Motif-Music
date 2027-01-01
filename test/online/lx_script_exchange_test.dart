import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/lx/fixture/lx_fixture_runtime.dart';
import 'package:motif/online/lx/lx_native_worker.dart' show LxNativeWorker;
import 'package:motif/online/lx/lx_script_exchange.dart';

Uint8List _q(Object? id) => Uint8List.fromList([
  81,
  ...encodeLxMessage({
    'id': id,
    'url': 'https://api.fixture.invalid',
    'options': {},
  }),
]);
Future<Map<String, Object?>> _reply(LxScriptExchange e, Object cmd) async =>
    decodeLxMessage(
      await e.reply(cmd is String ? utf8.encode(cmd) : cmd as Uint8List),
    );
const _ack = {'pending': true};
final _invalid = throwsA(isA<FormatException>());
Future<void> _jobs() => Future<void>.delayed(Duration.zero);

void main() {
  test('cancelled native waiters leave immediately while the active worker cleans up', () async {
    final active = PcmCancellation(), queued = PcmCancellation();
    final cleanup = Completer<void>();
    final calls = <String>[];
    final first = LxFixtureRuntime.exclusive(() async {
      calls.add('started');
      await cleanup.future;
      calls.add('reaped');
      active.check();
    }, cancellation: active);
    final cancelled = throwsA(isA<PcmCancelled>());
    final stopped = expectLater(first, cancelled);
    final worker = LxNativeWorker(onDispatch: () => calls.add('cancelled'));
    final pending = expectLater(
      worker.run(
        Uint8List(1),
        info: {},
        event: {},
        onRequest: (_, _) async => {},
        cancellation: queued,
      ),
      cancelled,
    );
    final next = LxFixtureRuntime.exclusive(() async {
      calls.add('next');
      return 2;
    }, cancellation: PcmCancellation());
    active.cancel();
    queued.cancel();
    try {
      await pending.timeout(const Duration(seconds: 1));
      expect(calls, ['started']);
    } finally {
      cleanup.complete();
    }
    await stopped;
    expect(await next, 2);
    expect(calls, ['started', 'reaped', 'next']);
  });

  test('queue order survives an error, skipped waiter and cancellation as the turn opens', () async {
    final calls = <int>[];
    final gate = Completer<void>();
    final first = LxFixtureRuntime.exclusive(() async {
      await gate.future;
      throw const FormatException();
    }, cancellation: PcmCancellation());
    final owners = List.generate(4, (_) => PcmCancellation());
    final waiters = [
      for (var n = 0; n < 4; n++)
        LxFixtureRuntime.exclusive(() async {
          calls.add(n);
          return n;
        }, cancellation: owners[n]),
    ];
    final cancelled = throwsA(isA<PcmCancelled>());
    final checked = Future.wait([
      expectLater(first, throwsFormatException),
      expectLater(waiters[0], cancelled),
      expectLater(waiters[1], completion(1)),
      expectLater(waiters[2], cancelled),
      expectLater(waiters[3], completion(3)),
    ]);
    owners[2].cancel();
    gate.complete();
    scheduleMicrotask(owners.first.cancel);
    await checked;
    expect(calls, [1, 3]);
    await expectLater(
      LxFixtureRuntime.exclusive(
        () async => calls.add(4),
        cancellation: owners.first,
      ),
      cancelled,
    );
    expect(calls, [1, 3]);
  });

  test(
    'concurrent slots, completion order, one-use IDs, no ID in HTTP options',
    () async {
      final gates = <Completer<Map<String, Object?>>>[];
      final e = LxScriptExchange(PcmCancellation(), (m, c) {
        expect(m.keys, unorderedEquals(['url', 'options']));
        final wait = Completer<Map<String, Object?>>();
        gates.add(wait);
        return c.until(wait.future);
      });
      addTearDown(e.close);
      expect(await _reply(e, _q(1)), _ack);
      expect(await _reply(e, _q(2)), _ack);
      expect(await _reply(e, _q(3)), _ack);
      expect(await _reply(e, 'P'), _ack);
      gates[1].complete({
        'response': {'body': 'second'},
      });
      await _jobs();
      gates[0].complete({
        'response': {'body': 'first'},
      });
      await _jobs();
      expect(await _reply(e, 'P'), {
        'id': 2,
        'response': {'body': 'second'},
      });
      expect(await _reply(e, 'P'), {
        'id': 1,
        'response': {'body': 'first'},
      });
      expect(await _reply(e, 'X3'), _ack);
      await expectLater(_reply(e, _q(2)), _invalid);
    },
  );

  test(
    'cancelling one slot waits for cleanup and discards its late response',
    () async {
      final pending = <Completer<Map<String, Object?>>>[];
      final scopes = <PcmCancellation>[];
      final e = LxScriptExchange(PcmCancellation(), (_, c) {
        scopes.add(c);
        final wait = Completer<Map<String, Object?>>();
        pending.add(wait);
        return wait.future;
      });
      await _reply(e, _q(1));
      await _reply(e, _q(2));
      var retired = false;
      final cancelling = _reply(e, 'X1').then((v) {
        retired = true;
        return v;
      });
      await _jobs();
      expect(scopes[0].cancelled, isTrue);
      expect(scopes[1].cancelled, isFalse);
      expect(retired, isFalse);
      await expectLater(_reply(e, 'X1'), _invalid);
      pending[0].complete({
        'response': {'body': 'stale'},
      });
      expect(await cancelling, _ack);
      await _reply(e, _q(3));
      pending[1].complete({
        'response': {'body': 'second'},
      });
      await _jobs();
      expect((await _reply(e, 'P'))['id'], 2);
      expect(await _reply(e, 'P'), _ack);
      var closed = false;
      final closing = e.close().then((_) {
        closed = true;
      });
      await _jobs();
      expect(scopes.last.cancelled, isTrue);
      expect(closed, isFalse);
      pending[2].completeError(StateError('late'));
      await closing;
      expect(closed, isTrue);
      await expectLater(_reply(e, _q(4)), _invalid);
    },
  );

  test('IPC window bounds live frames, not lifetime IDs', () async {
    final e = LxScriptExchange(
      PcmCancellation(),
      (_, c) => c.until(Completer<Map<String, Object?>>().future),
    );
    addTearDown(e.close);
    for (var id = 1; id <= 64; id++) {
      expect(await _reply(e, _q(id)), _ack);
    }
    await expectLater(_reply(e, _q(65)), _invalid);
    expect(await _reply(e, 'X42'), _ack);
    expect(await _reply(e, _q(65)), _ack);
    await expectLater(_reply(e, _q(66)), _invalid);
  });

  test('owner cancellation aborts both pending handlers', () async {
    final owner = PcmCancellation();
    final scopes = <PcmCancellation>[];
    int cleaned = 0;
    final e = LxScriptExchange(owner, (_, c) async {
      scopes.add(c);
      try {
        return await c.until(Completer<Map<String, Object?>>().future);
      } finally {
        cleaned++;
      }
    });
    await _reply(e, _q(1));
    await _reply(e, _q(2));
    owner.cancel();
    await e.close();
    expect(scopes.every((c) => c.cancelled), isTrue);
    expect(cleaned, 2);
    await expectLater(_reply(e, 'P'), throwsA(isA<PcmCancelled>()));
  });

  test(
    'aborting a ready but undelivered result does not misroute the next poll',
    () async {
      final e = LxScriptExchange(
        PcmCancellation(),
        (_, _) async => {
          'response': {'body': 'ok'},
        },
      );
      addTearDown(e.close);
      await _reply(e, _q(1));
      await _reply(e, _q(2));
      await _jobs();
      await _reply(e, 'X1');
      expect((await _reply(e, 'P'))['id'], 2);
      await expectLater(_reply(e, 'P'), _invalid);
    },
  );

  test(
    'host enforces IDs, response size, large cancel IDs and poll ceiling',
    () async {
      final e = LxScriptExchange(
        PcmCancellation(),
        (_, _) async => {
          'response': {'body': 'x' * lxMessageLimit},
        },
      );
      addTearDown(e.close);
      for (final id in [null, 0, 1.0, '1', 2, 9999]) {
        await expectLater(_reply(e, _q(id)), _invalid);
      }
      await _reply(e, _q(1));
      await expectLater(_reply(e, _q(1)), _invalid);
      for (final cmd in ['X', 'X2', 'X01', 'X+1', 'P1', 'Q{}']) {
        await expectLater(_reply(e, cmd), _invalid);
      }
      await _jobs();
      expect(await _reply(e, 'P'), {'id': 1, 'error': 'denied'});
      for (var n = 2; n <= 101; n++) {
        await _reply(e, _q(n));
        await _reply(e, 'X$n');
      }
      await expectLater(_reply(e, 'X101'), _invalid);
      await expectLater(_reply(e, 'X0102'), _invalid);
      final polls = LxScriptExchange(
        PcmCancellation(),
        (_, c) => c.until(Completer<Map<String, Object?>>().future),
      );
      addTearDown(polls.close);
      await _reply(polls, _q(1));
      for (var i = 1; i < lxScriptExchangeLimit; i++) {
        await _reply(polls, 'P');
      }
      await expectLater(_reply(polls, 'P'), _invalid);
    },
  );
}
