import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/lx/lx_http_connection.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/diagnostics/diagnostic_failure.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/network/source_tls_context.dart';

Future<String> _openssl() async {
  final configured = Platform.environment['MOTIF_TEST_OPENSSL'];
  if (configured != null) return configured;
  if (Platform.isWindows) {
    // Git for Windows includes OpenSSL, including in portable installations.
    final git = await Process.run('git', ['--exec-path']);
    if (git.exitCode == 0) {
      final root = Directory((git.stdout as String).trim())
          .parent
          .parent
          .parent;
      final exe = File.fromUri(root.uri.resolve('usr/bin/openssl.exe'));
      if (await exe.exists()) return exe.path;
    }
  }
  return 'openssl';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const host = 'audio.motif.test';
  const channel = MethodChannel('motif/source_trust');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory dir;
  late Uint8List ca, unrelated;
  File file(String name) => File.fromUri(dir.uri.resolve(name));

  setUpAll(() async {
    // Ephemeral credentials; never install a test root in the machine store.
    dir = await Directory.systemTemp.createTemp('motif-source-tls-');
    addTearDown(() => dir.delete(recursive: true));
    final openssl = await _openssl();
    Future<void> run(List<String> args) async {
      final result = await Process.run(
        openssl,
        args,
        workingDirectory: dir.path,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    await file('index').writeAsString('');
    await file('serial').writeAsString('10\n');
    await file('ca.cnf').writeAsString('''
[req]
distinguished_name=dn
[dn]
[ca]
default_ca=fixture
[fixture]
certificate=ca.pem
private_key=ca.key
database=index
serial=serial
new_certs_dir=.
unique_subject=no
default_md=sha256
default_days=1
policy=policy
x509_extensions=server
[policy]
commonName=supplied
[server]
basicConstraints=critical,CA:FALSE
extendedKeyUsage=serverAuth
subjectAltName=DNS:$host
''');
    const key = [
      '-newkey',
      'ec',
      '-pkeyopt',
      'ec_paramgen_curve:P-256',
      '-nodes',
    ];
    for (final id in ['ca', 'unrelated']) {
      await run([
        'req',
        '-config',
        'ca.cnf',
        '-x509',
        ...key,
        '-days',
        '1',
        '-subj',
        '/CN=Fixture $id',
        '-addext',
        'basicConstraints=critical,CA:TRUE',
        '-addext',
        'keyUsage=critical,keyCertSign',
        '-keyout',
        '$id.key',
        '-out',
        '$id.pem',
      ]);
      await run([
        'x509',
        '-in',
        '$id.pem',
        '-outform',
        'DER',
        '-out',
        '$id.der',
      ]);
    }
    ca = await file('ca.der').readAsBytes();
    unrelated = await file('unrelated.der').readAsBytes();
    await run([
      'req',
      '-config',
      'ca.cnf',
      '-new',
      ...key,
      '-subj',
      '/CN=$host',
      '-keyout',
      'leaf.key',
      '-out',
      'leaf.csr',
    ]);
    for (final expired in [false, true]) {
      await run([
        'ca',
        '-config',
        'ca.cnf',
        '-batch',
        '-notext',
        '-in',
        'leaf.csr',
        if (expired) ...[
          '-startdate',
          '200101000000Z',
          '-enddate',
          '200102000000Z',
        ],
        '-out',
        expired ? 'expired.pem' : 'leaf.pem',
      ]);
    }
  });

  Future<void> exchange(
    SecurityContext? context, {
    String name = host,
    bool expired = false,
  }) async {
    final identity = SecurityContext()
      ..useCertificateChainBytes(
        await file(expired ? 'expired.pem' : 'leaf.pem').readAsBytes(),
      )
      ..usePrivateKeyBytes(await file('leaf.key').readAsBytes());
    final server = await SecureServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      identity,
    );
    final sub = server.listen((peer) => peer.destroy(), onError: (Object _) {});
    try {
      final raw = await RawSocket.connect(server.address, server.port);
      try {
        await (await secureLxSocket(raw, name, context)).close();
      } finally {
        await raw.close();
      }
    } finally {
      await sub.cancel();
      await server.close();
    }
  }

  final rejected = throwsA(
    isA<LxRequestException>().having(
      (e) => e.reason,
      'reason',
      LxRequestFailure.certificate,
    ),
  );
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('installed root works on the managed connection only; removal takes effect on the next handshake', () async {
    var installed = <Uint8List>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'userRoots');
      expect(call.arguments, isNull);
      return installed;
    });
    await expectLater(exchange(await androidSourceTlsContext()), rejected);
    installed = [unrelated, ca];
    final first = await androidSourceTlsContext();
    expect(await androidSourceTlsContext(), same(first));
    await exchange(first);
    await expectLater(
      exchange(null),
      rejected,
    ); // default context was not mutated
    installed = [unrelated];
    await expectLater(exchange(await androidSourceTlsContext()), rejected);
  });

  test('installed CA cannot validate the wrong host or an expired server certificate', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => [ca]);
    final context = await androidSourceTlsContext();
    await expectLater(exchange(context, name: 'wrong.motif.test'), rejected);
    await expectLater(
      exchange(context, expired: true),
      throwsA(
        isA<LxRequestException>().having(
          (e) => e.certificateHint,
          'certificate evidence',
          LxCertificateHint.expired,
        ),
      ),
    );
    expect(
      canTryNextSource(const LxRequestException(LxRequestFailure.certificate)),
      isFalse,
    );
  });

  test('unavailable Android store still uses strict default trust', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw PlatformException(code: 'store_unavailable'),
    );
    expect(await androidSourceTlsContext(), isNull);
    await expectLater(exchange(await androidSourceTlsContext()), rejected);
  });

  test('only explicit native verification reasons or directly observed certificate dates may become fixed hints', () {
    final now = DateTime.utc(2026, 12, 9), one = const Duration(days: 1);
    final valid = _ValidityOnly(now.subtract(one), now.add(one));
    final recorder = DiagnosticRecorder()..setEnabled(true);
    addTearDown(recorder.dispose);
    LxCertificateHint hint(String message, X509Certificate cert) =>
        rejectedLxCertificateHint(
          HandshakeException('TLS in client', OSError(message)),
          cert,
          now,
        );
    for (final (native, expected) in [
      ('Hostname mismatch', LxCertificateHint.hostnameMismatch),
      (
        'unable to get local issuer certificate',
        LxCertificateHint.untrustedIssuer,
      ),
      ('certificate has expired', LxCertificateHint.expired),
      ('application verification failure', LxCertificateHint.unknown),
      ('unlisted private-leaf', LxCertificateHint.unknown),
    ]) {
      final h = hint(
        'CERTIFICATE_VERIFY_FAILED: $native (private-host/secret-path:5)',
        valid,
      );
      expect(h, expected);
      recorder.record(
        DiagnosticEvent.lxApiFailure,
        diagnosticFailure(LxRequestException.certificate(h)),
      );
    }
    expect(
      hint('Unrelated path containing hostname mismatch', valid),
      LxCertificateHint.unknown,
    );
    expect(
      hint('no native reason', _ValidityOnly(now.add(one), now.add(one * 2))),
      LxCertificateHint.notYetValid,
    );
    expect(
      hint(
        'no native reason',
        _ValidityOnly(now.subtract(one * 2), now.subtract(one)),
      ),
      LxCertificateHint.expired,
    );
    final report = utf8.decode(recorder.export({}).bytes);
    final events = jsonDecode(report)['events'] as List;
    expect(events.first['certificateHint'], 'hostnameMismatch');
    expect(events.every((e) => e['reason'] == 'certificate'), isTrue);
    for (final secret in [
      'private-leaf',
      'private-host',
      'secret-path',
      'CERTIFICATE_VERIFY_FAILED',
    ]) {
      expect(report, isNot(contains(secret)));
    }
  });
  test('a non-TLS peer does not get labelled a bad certificate', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sub = server.listen((peer) {
      peer.write('HTTP/1.0 400 Bad Request\r\n\r\n');
      peer.close();
    });
    try {
      final raw = await RawSocket.connect(server.address, server.port);
      try {
        await expectLater(
          secureLxSocket(raw, host, null),
          throwsA(
            isA<LxRequestException>().having(
              (e) => e.reason,
              'reason',
              LxRequestFailure.tls,
            ),
          ),
        );
      } finally {
        await raw.close();
      }
    } finally {
      await sub.cancel();
      await server.close();
    }
  });
}

class _ValidityOnly extends Fake implements X509Certificate {
  _ValidityOnly(this.startValidity, this.endValidity);
  @override
  final DateTime startValidity;
  @override
  final DateTime endValidity;
}
