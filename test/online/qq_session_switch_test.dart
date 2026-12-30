import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/qq/auth/qq_auth_error.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';

import 'qq_auth_fakes.dart';

void main() {
  late MemoryQqVault vault;
  late QqSessionManager sessions;

  setUp(() async {
    vault = MemoryQqVault();
    sessions = await signedSession(vault);
  });
  tearDown(() => sessions.close());

  Future<void> expectRestored(String id) async {
    final reopened = QqSessionManager(vault: vault);
    try {
      await reopened.initialize();
      expect(reopened.status, QqSessionStatus.signedIn);
      expect(reopened.account?.id, id);
    } finally {
      await reopened.close();
    }
  }

  test(
    'opening and cancelling a switch keeps the live and stored account',
    () async {
      final snapshot = sessions.snapshot;
      final saved = vault.value;
      final writes = vault.writes.length;
      final attempt = await sessions.beginLogin();
      expect(sessions.account?.id, '42');
      expect(sessions.status, QqSessionStatus.signedIn);
      expect(sessions.isCurrent(snapshot), isTrue);
      expect(vault.value, saved);
      expect(vault.writes, hasLength(writes));
      expect(sessions.ownsAttempt(attempt), isTrue);
      await sessions.cancelLogin(attempt);
      expect(sessions.isCurrent(snapshot), isTrue);
      expect(sessions.status, QqSessionStatus.signedIn);
      expect(vault.writes, hasLength(writes));
      expect(
        await sessions.completeLogin(attempt, testCredential(id: '84')),
        isFalse,
      );
      await expectRestored('42');
    },
  );

  test(
    'closing an unfinished login does not erase the saved account',
    () async {
      await sessions.beginLogin();
      await sessions.close();
      await expectRestored('42');
    },
  );

  test('the replacement becomes current only after its secure save', () async {
    final old = sessions.snapshot;
    final attempt = await sessions.beginLogin();
    final gate = Completer<void>();
    vault.nextWriteWait = gate.future;
    final login = sessions.completeLogin(attempt, testCredential(id: '84'));
    await Future<void>.delayed(Duration.zero);
    expect(sessions.isCurrent(old), isTrue);
    expect(sessions.account?.id, '42');
    await expectRestored('42');
    gate.complete();
    expect(await login, isTrue);
    expect(sessions.account?.id, '84');
    expect(sessions.status, QqSessionStatus.signedIn);
    expect(sessions.isCurrent(old), isFalse);
    expect(sessions.ownsAttempt(attempt), isFalse);
    await sessions.reject(old);
    await expectRestored('84');
  });

  test(
    'a failed replacement save leaves the original usable and recoverable',
    () async {
      final old = sessions.snapshot;
      final saved = vault.value;
      final attempt = await sessions.beginLogin();
      vault.error = StateError('write failed');
      await expectLater(
        sessions.completeLogin(attempt, testCredential(id: '84')),
        throwsA(isA<QqAuthException>()),
      );
      expect(sessions.isCurrent(old), isTrue);
      expect(sessions.status, QqSessionStatus.signedIn);
      expect(vault.value, saved);
      await sessions.cancelLogin(attempt);
      vault.error = null;
      await expectRestored('42');
    },
  );

  test('cancel during a pending save restores the original on disk', () async {
    final old = sessions.snapshot;
    final attempt = await sessions.beginLogin();
    final gate = Completer<void>();
    vault.nextWriteWait = gate.future;
    final login = sessions.completeLogin(attempt, testCredential(id: '84'));
    await Future<void>.delayed(Duration.zero);
    final cancelled = sessions.cancelLogin(attempt);
    expect(sessions.isCurrent(old), isTrue);
    gate.complete();
    expect(await login, isFalse);
    await cancelled;
    expect(sessions.status, QqSessionStatus.signedIn);
    await expectRestored('42');
  });

  test(
    'a newer attempt supersedes a pending save without losing the original',
    () async {
      final first = await sessions.beginLogin();
      final gate = Completer<void>();
      vault.nextWriteWait = gate.future;
      final stale = sessions.completeLogin(first, testCredential(id: '84'));
      await Future<void>.delayed(Duration.zero);
      final second = await sessions.beginLogin();
      await sessions.cancelLogin(first);
      expect(sessions.ownsAttempt(second), isTrue);
      gate.complete();
      expect(await stale, isFalse);
      await expectRestored('42');
      expect(
        await sessions.completeLogin(second, testCredential(id: '126')),
        isTrue,
      );
      await expectRestored('126');
    },
  );

  for (final cancel in [true, false]) {
    test(
      'renewing the original during a switch allows ${cancel ? 'cancellation' : 'completion'}',
      () async {
        final old = sessions.snapshot;
        final attempt = await sessions.beginLogin();
        expect(
          await sessions.renew(old, testCredential(key: 'renewed-key')),
          isTrue,
        );
        expect(sessions.ownsAttempt(attempt), isTrue);
        if (cancel) {
          await sessions.cancelLogin(attempt);
          expect(sessions.snapshot.credential?.cookie, contains('renewed-key'));
          await expectRestored('42');
        } else {
          expect(
            await sessions.completeLogin(attempt, testCredential(id: '84')),
            isTrue,
          );
          await expectRestored('84');
        }
      },
    );
  }

  test(
    'actual expiry of the original allows the new login to finish',
    () async {
      final old = sessions.snapshot;
      final attempt = await sessions.beginLogin();
      final gate = Completer<void>();
      vault.nextWriteWait = gate.future;
      final login = sessions.completeLogin(attempt, testCredential(id: '84'));
      await Future<void>.delayed(Duration.zero);
      final rejected = sessions.reject(old);
      await Future<void>.delayed(Duration.zero);
      expect(sessions.ownsAttempt(attempt), isTrue);
      gate.complete();
      expect(await login, isTrue);
      await rejected;
      expect(sessions.account?.id, '84');
      await expectRestored('84');
    },
  );

  test('cancelling after a real expiry keeps the expiry reason', () async {
    final old = sessions.snapshot;
    final attempt = await sessions.beginLogin();
    await sessions.reject(old);
    await sessions.cancelLogin(attempt);
    expect(sessions.account, isNull);
    expect(sessions.status, QqSessionStatus.expired);
    expect(sessions.error, contains('登录已失效'));
    expect(
      await sessions.completeLogin(attempt, testCredential(id: '84')),
      isFalse,
    );
    final reopened = QqSessionManager(vault: vault);
    try {
      await reopened.initialize();
      expect(reopened.account, isNull);
    } finally {
      await reopened.close();
    }
  });

  test(
    'closing during a pending login cannot persist the replacement',
    () async {
      final attempt = await sessions.beginLogin();
      final gate = Completer<void>();
      vault.nextWriteWait = gate.future;
      final login = sessions.completeLogin(attempt, testCredential(id: '84'));
      await Future<void>.delayed(Duration.zero);
      final closed = sessions.close();
      gate.complete();
      expect(await login, isFalse);
      await closed;
      await expectRestored('42');
    },
  );
}
