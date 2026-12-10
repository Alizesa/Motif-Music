import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/lx/lx_http_connection.dart';
import 'package:motif/online/domain/online_error.dart';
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
[issuing_ca]
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
[server]
basicConstraints=critical,CA:FALSE
extendedKeyUsage=serverAuth
subjectAltName=DNS:$host,IP:127.0.0.1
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
    await run([
      'req',
      '-config',
      'ca.cnf',
      '-new',
      ...key,
      '-subj',
      '/CN=Fixture issuing CA',
      '-keyout',
      'issuing.key',
      '-out',
      'issuing.csr',
    ]);
    await run([
      'x509',
      '-req',
      '-in',
      'issuing.csr',
      '-CA',
      'ca.pem',
      '-CAkey',
      'ca.key',
      '-set_serial',
      '101',
      '-days',
      '1',
      '-extfile',
      'ca.cnf',
      '-extensions',
      'issuing_ca',
      '-out',
      'issuing.pem',
    ]);
    await run([
      'x509',
      '-req',
      '-in',
      'leaf.csr',
      '-CA',
      'issuing.pem',
      '-CAkey',
      'issuing.key',
      '-set_serial',
      '102',
      '-days',
      '1',
      '-extfile',
      'ca.cnf',
      '-extensions',
      'server',
      '-out',
      'without-intermediate.pem',
    ]);
    await file('full-chain.pem').writeAsString(
      [
        for (final name in [
          'without-intermediate.pem',
          'issuing.pem',
          'ca.pem',
        ])
          await file(name).readAsString(),
      ].join('\n'),
    );
    if (Platform.environment['MOTIF_TEST_SOURCE_JDK'] == 'true') {
      await run([
        'ca',
        '-config',
        'ca.cnf',
        '-batch',
        '-notext',
        '-in',
        'issuing.csr',
        '-extensions',
        'issuing_ca',
        '-startdate',
        '200101000000Z',
        '-enddate',
        '200102000000Z',
        '-out',
        'expired-ca.pem',
      ]);
      await run([
        'req',
        '-config',
        'ca.cnf',
        '-x509',
        ...key,
        '-days',
        '1',
        '-subj',
        '/CN=Non signing fixture',
        '-addext',
        'basicConstraints=critical,CA:TRUE',
        '-addext',
        'keyUsage=critical,digitalSignature',
        '-keyout',
        'wrong-usage.key',
        '-out',
        'wrong-usage.pem',
      ]);
    }
  });

  Future<void> exchange(
    SecurityContext? context, {
    String name = host,
    bool expired = false,
    String chain = 'leaf.pem',
  }) async {
    final identity = SecurityContext()
      ..useCertificateChainBytes(
        await file(expired ? 'expired.pem' : chain).readAsBytes(),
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

  test('active system CA from the native snapshot verifies a full chain; OS removal takes effect on a new connection', () async {
    // Java/JKS exercises the production filter and revision protocol. The
    // Flutter channel is mocked; this does not substitute for AndroidCAStore on a device.
    final compiled = await Process.run('javac', [
      '--release',
      '17',
      '-encoding',
      'UTF-8',
      '-d',
      dir.path,
      'android/app/src/main/java/com/alizesa/motif/network/SourceTrustStore.java',
      'test/support/java/SourceTrustStoreContract.java',
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    final result = await Process.run('java', [
      '-cp',
      dir.path,
      'com.alizesa.motif.network.SourceTrustStoreContract',
      for (final name in [
        'ca.pem',
        'unrelated.pem',
        'leaf.pem',
        'expired-ca.pem',
        'wrong-usage.pem',
      ])
        file(name).path,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final lines = const LineSplitter().convert(result.stdout as String);
    expect(lines, hasLength(3));
    var installed = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final revision = installed ? lines[0] : lines[2];
      return {
        'revision': revision,
        if (call.arguments != revision)
          'roots': [if (installed) base64Decode(lines[1])],
      };
    });
    final active = await androidSourceTlsContext();
    await exchange(active, chain: 'full-chain.pem');
    expect(await androidSourceTlsContext(), same(active));
    installed = false;
    await expectLater(
      exchange(await androidSourceTlsContext(), chain: 'full-chain.pem'),
      rejected,
    );
  }, skip: Platform.environment['MOTIF_TEST_SOURCE_JDK'] != 'true');

  test('installed root works on the managed connection only; removal takes effect on the next handshake', () async {
    var installed = <Uint8List>[], rev = '0' * 64, transfers = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'sourceAnchors');
      if (call.arguments == rev) return {'revision': rev};
      transfers++;
      return {'revision': rev, 'roots': installed};
    });
    await expectLater(exchange(await androidSourceTlsContext()), rejected);
    rev = '1' * 64;
    installed = [unrelated, ca];
    final first = await androidSourceTlsContext();
    expect(await androidSourceTlsContext(), same(first));
    expect(transfers, 2);
    await exchange(first);
    await expectLater(
      exchange(null),
      rejected,
    ); // default context was not mutated
    rev = '2' * 64;
    installed = [unrelated];
    await expectLater(exchange(await androidSourceTlsContext()), rejected);
  });

  test('installed CA cannot validate the wrong host or an expired server certificate', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'revision': '3' * 64,
        'roots': [ca],
      },
    );
    final context = await androidSourceTlsContext();
    // Test TLS identity on an already connected loopback socket, not the public URL policy.
    await exchange(context, name: '127.0.0.1');
    await expectLater(exchange(context, name: '127.0.0.2'), rejected);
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

  final unavailable = throwsA(
    isA<OnlineException>().having(
      (e) => e.kind,
      'kind',
      OnlineErrorKind.trustStoreUnavailable,
    ),
  );
  test('missing intermediate and untrusted root are distinguishable from a client-side trust-store read failure', () async {
    var roots = [ca];
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'revision': (roots.isEmpty ? '5' : '4') * 64,
        'roots': roots,
      },
    );
    final context = await androidSourceTlsContext();
    await exchange(context, chain: 'full-chain.pem');
    final untrusted = throwsA(
      isA<LxRequestException>().having(
        (e) => e.certificateHint,
        'issuer',
        LxCertificateHint.untrustedIssuer,
      ),
    );
    await expectLater(
      exchange(context, chain: 'without-intermediate.pem'),
      untrusted,
    );
    roots = [];
    await expectLater(
      exchange(await androidSourceTlsContext(), chain: 'full-chain.pem'),
      untrusted,
    );
    await expectLater(exchange(null, chain: 'full-chain.pem'), untrusted);
  });
  test('unreadable or inconsistent Android snapshot cannot resurrect stale or default anchors', () async {
    const key = 'a';
    final rev = key * 64;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'revision': rev,
        'roots': [ca],
      },
    );
    await exchange(await androidSourceTlsContext());
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw PlatformException(code: 'store_unavailable'),
    );
    await expectLater(androidSourceTlsContext(), unavailable);
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.arguments, isNull);
      return {'revision': rev};
    });
    await expectLater(androidSourceTlsContext(), unavailable);
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'revision': 'e' * 64,
        'roots': [
          Uint8List.fromList([1, 2, 3]),
        ],
      },
    );
    await expectLater(androidSourceTlsContext(), unavailable);
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'revision': 'b' * 64,
        'roots': [unrelated],
      },
    );
    await expectLater(exchange(await androidSourceTlsContext()), rejected);
    expect(
      canTryNextSource(
        const OnlineException(OnlineErrorKind.trustStoreUnavailable),
      ),
      false,
    );
  });
  test(
    'a delayed store snapshot cannot restore an anchor removed by a later read',
    () async {
      final entered = Completer<void>(), late = Completer<void>();
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (_) async {
        if (++calls == 1) {
          entered.complete();
          await late.future;
          return {
            'revision': 'c' * 64,
            'roots': [ca],
          };
        }
        return {
          'revision': 'd' * 64,
          'roots': [unrelated],
        };
      });
      final old = androidSourceTlsContext();
      await entered.future;
      final current = await androidSourceTlsContext();
      late.complete();
      expect(await old, same(current));
      await expectLater(exchange(current), rejected);
    },
  );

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
