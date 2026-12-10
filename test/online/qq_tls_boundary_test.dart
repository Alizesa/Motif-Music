import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/diagnostics/diagnostic_failure.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/network/qq_account_transport.dart';
import 'package:motif/online/network/qq_http_transport.dart';
import 'package:motif/online/network/source_tls_failure.dart';
import 'package:motif/online/qq/auth/qq_auth_error.dart';
import 'package:motif/online/qq/qq_account_api.dart';
import 'package:motif/online/qq/qq_music_client.dart';

import '../support/lx_catalog_fixture.dart';
import 'online_fakes.dart';
import 'qq_auth_fakes.dart';
import 'qq_http_transport_test.dart' show FakeClient;
import 'playback_fakes.dart';

void main() {
  const bad = HandshakeException(
    'handshake',
    OSError(
      'CERTIFICATE_VERIFY_FAILED: unable to get local issuer certificate (private-host/secret-path:5)',
      1,
    ),
  );
  for (final where in ['public', 'account', 'membership']) {
    test(
      'TLS failure during $where stops before media, compatible tickets and selected backup',
      () async {
        final clock = TestClock();
        final blocked = FakeClient(() async => throw bad);
        final sessions = where == 'public'
            ? null
            : await signedSession(MemoryQqVault());
        final account = sessions == null
            ? null
            : QqAccountApi(
                sessions: sessions,
                transport: IoQqAccountTransport(client: blocked),
                coordinator: clock.coordinator(),
                monitorMembership: where == 'membership',
              );
        final public = FakeQqTransport();
        final client = QqMusicClient(
          accountApi: account,
          transport: where == 'public'
              ? IoQqHttpTransport(client: blocked)
              : public,
          coordinator: clock.coordinator(),
          mediaOpen: (_, _, _) => fail('Unexpected media request'),
        );
        final backup = FakePlaybackSource('backup');
        final registry = MusicSourceRegistry(
          qq: client,
          thirdPartySources: [
            MusicSourceRegistration(name: 'Backup', resolver: backup),
          ],
        );
        addTearDown(() async {
          registry.close();
          client.close();
          account?.close();
          await sessions?.close();
        });
        final rec = DiagnosticRecorder()..setEnabled(true);
        addTearDown(rec.dispose);
        await expectLater(
          registry.resolve(
            catalogTrack(duration: 12000),
            OnlineQuality.high,
            fallbackOrder: ['backup'],
            trace: rec.begin(DiagnosticOperation.playback),
          ),
          throwsA(
            isA<SourceTlsFailure>()
                .having(
                  (e) => e.hint,
                  'hint',
                  SourceCertificateHint.untrustedIssuer,
                )
                .having(canTryNextSource, 'can rotate', false),
          ),
        );
        expect(blocked.opens, 1);
        expect(backup.calls, isEmpty);
        expect(public.requests, isEmpty);
        if (sessions != null) expect(sessions.account, isNotNull);
        final report = utf8.decode(rec.export({}).bytes);
        expect(report, contains('untrustedIssuer'));
        expect(report, isNot(contains('private-host')));
        expect(report, isNot(contains('secret-path')));
        expect(report, isNot(contains('fixture-key')));
      },
    );
  }
  test('unverified membership response does not become a completed lookup or sign the user out', () async {
    final session = await signedSession(MemoryQqVault());
    final clock = TestClock();
    var recovered = false;
    final signed = FakeQqAccountTransport()
      ..reply = (request) async {
        expect(request.jsonBody, contains('membership'));
        if (!recovered) {
          throw QqAuthException.secure(
            const SourceTlsFailure(SourceCertificateHint.untrustedIssuer),
          );
        }
        return accountModuleResponse(request, {
          'identity': {'vip': 1},
        });
      };
    final api = QqAccountApi(
      sessions: session,
      transport: signed,
      now: clock.now,
      coordinator: clock.coordinator(),
    );
    addTearDown(() async {
      api.close();
      await session.close();
    });
    await expectLater(
      api.refreshMembership(),
      throwsA(isA<SourceTlsFailure>()),
    );
    expect(api.membership, isNull);
    recovered = true;
    await api.refreshMembership();
    expect(api.membership, true);
    expect(signed.requests, hasLength(2));
    expect(session.account, isNotNull);
  });
  test(
    'login retains sanitized certificate evidence and stage, not native text',
    () async {
      final c = IoQqAccountTransport(client: FakeClient(() async => throw bad));
      addTearDown(c.close);
      try {
        await c.send(
          QqAccountRequest(uri: Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg')),
        );
        fail('Expected refusal');
      } on QqAuthException catch (e) {
        final staged = e.atStage(QqAuthStage.exchange);
        expect(staged.kind, QqAuthErrorKind.certificate);
        expect(
          staged.secureFailure?.hint,
          SourceCertificateHint.untrustedIssuer,
        );
        expect(staged.toString(), contains('音乐登录'));
        expect(staged.toString(), contains('证书链'));
        expect(staged.toString(), isNot(contains('secret-path')));
      }
    },
  );
  test('unclassified handshake is terminal TLS, not an invented certificate diagnosis', () async {
    final c = IoQqHttpTransport(
      client: FakeClient(
        () async => throw const HandshakeException(
          'Connection terminated during handshake',
        ),
      ),
    );
    addTearDown(c.close);
    try {
      await c.send(
        QqHttpRequest(uri: Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg')),
      );
      fail('Expected handshake failure');
    } on SourceTlsFailure catch (e) {
      expect(e.kind, OnlineErrorKind.tls);
      expect(canTryNextSource(e), false);
      expect(
        diagnosticFailure(e),
        isNot(contains(DiagnosticField.certificateHint)),
      );
    }
  });
  test('explicit issuer, hostname or date evidence yields different guidance without echoing peer data', () {
    expect(
      const LxRequestException.certificate(LxCertificateHint.untrustedIssuer)
          .toString(),
      contains('中间证书'),
    );
    expect(
      const LxRequestException.certificate(LxCertificateHint.hostnameMismatch)
          .toString(),
      contains('域名'),
    );
    expect(
      const LxRequestException.certificate(LxCertificateHint.expired)
          .toString(),
      contains('已过期'),
    );
    expect(
      const LxRequestException.certificate(LxCertificateHint.untrustedIssuer)
          .toString(),
      isNot(contains('设备时间')),
    );
  });
}
