import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_http_connection.dart';
import 'package:motif/online/lx/lx_native_worker.dart';
import 'package:motif/online/lx/lx_network.dart';
import 'package:motif/online/lx/lx_ordered_source.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_store.dart';

import '../support/lx_catalog_fixture.dart';
import '../support/lx_encoded_fixture.dart';
import 'playback_fakes.dart';

const old = 'old.fixture.invalid',
    next = 'next.fixture.invalid',
    cdn = 'audio.fixture.invalid';
const first = 'http://$old:80/find?id=1&level=128',
    second = 'https://$next/find?mid=1&quality=128';
const fixtureKey = 'fixture-only',
    issuer = LxRequestException.certificate(LxCertificateHint.untrustedIssuer);
typedef _Script = Future<Map<String, Object?>> Function(
  LxRequestHandler,
  PcmCancellation,
);
Future<Map<String, Object?>> ask(
  LxRequestHandler send,
  PcmCancellation work,
  String url, [
  Map<String, Object?> options = const {},
]) => send({'url': url, 'options': options}, work);
Future<void> firstMiss(LxRequestHandler send, PcmCancellation work) async {
  expect(
    await ask(send, work, first, {
      'headers': {'x-api-key': fixtureKey},
    }),
    {'error': 'denied'},
  );
}

LxWireResponse response([int status = 200, String? redirect]) {
  final body = utf8.encode('{}');
  return (
    status: status,
    reason: 'fixture',
    headers: {
      'content-type': ['application/json'],
      'content-length': ['${body.length}'],
      if (redirect != null) 'location': [redirect],
    },
    body: CatalogBody(body),
  );
}

void main() {
  final track = catalogTrack(duration: 12000),
      bytes = mp3Fixture(id3: false, timing: true);
  const quality = OnlineQuality.standard;
  late Directory root;
  late MusicSourceRegistry registry;
  late LxSourceManager manager;
  late DiagnosticRecorder recorder;
  late PcmCancellation owner;
  late FakePlaybackSource qq;
  late Map<String, String> ids;
  late List<Uri> api, media;
  late List<Map<String, String>> apiHeaders;
  late List<String> scripts;
  late LxWireOpen wire;
  late LxMediaOpen mediaWire;
  late _Script a, b;
  List<Map> events() =>
      (jsonDecode(utf8.decode(recorder.export({}).bytes))['events'] as List)
          .cast<Map>();
  setUp(() async {
    root = await Directory.systemTemp.createTemp('motif-upgrade-');
    owner = PcmCancellation();
    qq = FakePlaybackSource('qq');
    registry = MusicSourceRegistry(qq: qq);
    recorder = DiagnosticRecorder()..setEnabled(true);
    ids = {};
    api = [];
    apiHeaders = [];
    media = [];
    scripts = [];
    wire = (uri, method, h, body, scope) async {
      if (uri.host == old) throw issuer;
      return response();
    };
    mediaWire = (uri, h, scope) =>
        EncodedFixtureTransport(bytes).open(0, null, scope);
    a = (send, w) async {
      await firstMiss(send, w);
      final r = await ask(send, w, second);
      return r.containsKey('response')
          ? {'url': 'https://$cdn/A.mp3'}
          : {'error': 'unavailable'};
    };
    b = (_, _) async => {'url': 'https://$cdn/B.mp3'};
    manager = LxSourceManager(
      store: LxSourceStore(() async => root),
      registry: registry,
      run:
          (
            _, {
            required info,
            event,
            required onRequest,
            required cancellation,
          }) async {
            if (event == null) {
              return {
                'capabilities': {
                  'sources': {
                    'tx': {
                      'type': 'music',
                      'actions': ['musicUrl'],
                      'qualitys': ['128k'],
                    },
                  },
                },
              };
            }
            final name = info['name']!;
            scripts.add(name);
            return (name == 'A' ? a : b)(onRequest, cancellation);
          },
      fetch: LxHttpsTransport(
        open: (uri, method, h, body, scope) {
          expect(uri.scheme, 'https');
          expect(uri.port, 443);
          api.add(uri);
          apiHeaders.add(Map.of(h));
          return wire(uri, method, h, body, scope);
        },
      ).api,
      mediaOpen: (uri, h, scope) {
        expect(uri.scheme, 'https');
        expect(h, isNot(contains('x-api-key')));
        media.add(uri);
        return mediaWire(uri, h, scope);
      },
    );
    for (final name in ['A', 'B']) {
      expect(
        await manager.import(utf8.encode('/*\n * @name $name\n */')),
        true,
      );
      ids[name] = manager.sources.last.id;
    }
  });
  tearDown(() async {
    owner.cancel();
    manager.dispose();
    registry.close();
    recorder.dispose();
    final originalRoot = await root.resolveSymbolicLinks();
    expect(
      Directory(originalRoot).parent.path,
      await Directory.systemTemp.resolveSymbolicLinks(),
    );
    await for (final entry in root.list(followLinks: false)) {
      await entry.delete();
    }
    await root.delete();
  });
  Future<String> play({
    bool backup = true,
    bool legacy = false,
    bool warm = false,
  }) async {
    final trace = recorder.begin(
      warm ? DiagnosticOperation.preload : DiagnosticOperation.playback,
    );
    final backups = backup ? [ids['B']!] : <String>[];
    final stream = warm
        ? (await registry.preload(
            track,
            quality,
            preferredSourceId: ids['A']!,
            fallbackOrder: backups,
            scriptOrder: const [],
            cancellation: owner,
            mayUseOnline: () async => true,
            trace: trace,
          ))!
        : await registry.resolve(
            track,
            quality,
            preferredSourceId: ids['A']!,
            fallbackOrder: legacy ? null : backups,
            fallbackSourceId: legacy && backup ? ids['B'] : null,
            cancellation: owner,
            trace: trace,
          ) as ControlledOnlineStream;
    try {
      expect(stream.effectiveQuality, quality);
      return stream.sourceId;
    } finally {
      stream.input.close();
      stream.owner.cancel();
    }
  }

  for (final warm in [false, true]) {
    test(
      'direct rejected upgrade allows a fresh explicit HTTPS lookup (warm: $warm)',
      () async {
        expect(await play(warm: warm), ids['A']);
        expect(api.map((u) => u.host), [old, next]);
        expect(apiHeaders.first['x-api-key'], fixtureKey);
        expect(apiHeaders.last, isNot(contains('x-api-key')));
        expect(media.single.path, '/A.mp3');
        expect(scripts, ['A']);
        expect(qq.calls, isEmpty);
        final e = events().singleWhere((e) => e['event'] == 'lxApiFailure');
        expect(e['reason'], 'certificate');
        expect(e['certificateHint'], 'untrustedIssuer');
        expect(e['upgradedBackendAbandoned'], true);
        expect(e['state'], isNull);
        final text = jsonEncode(events());
        for (final secret in [old, next, fixtureKey, '?mid=']) {
          expect(text, isNot(contains(secret)));
        }
      },
    );
  }
  for (final (name, url, opts, hint)
      in <(String, String, Map<String, Object?>, LxCertificateHint)>[
        (
          'explicit HTTPS',
          'https://$old/find',
          {},
          LxCertificateHint.untrustedIssuer,
        ),
        ('hostname', first, {}, LxCertificateHint.hostnameMismatch),
        ('expired', first, {}, LxCertificateHint.expired),
        ('not yet valid', first, {}, LxCertificateHint.notYetValid),
        ('unknown certificate', first, {}, LxCertificateHint.unknown),
        (
          'POST',
          first,
          {'method': 'POST', 'body': 'fixture'},
          LxCertificateHint.untrustedIssuer,
        ),
        (
          'non-catalog query',
          'http://$old/find?token=fixture',
          {},
          LxCertificateHint.untrustedIssuer,
        ),
      ]) {
    test(
      '$name refusal remains terminal even if the script returns an address',
      () async {
        wire = (_, _, _, _, _) async =>
            throw LxRequestException.certificate(hint);
        a = (s, w) async {
          await ask(s, w, url, opts);
          await ask(s, w, second);
          return {'url': 'https://$cdn/unused'};
        };
        await expectLater(
          play(),
          throwsA(
            isA<LxRequestException>().having(
              (e) => e.certificateHint,
              'hint',
              hint,
            ),
          ),
        );
        expect(api, hasLength(1));
        expect(media, isEmpty);
        expect(scripts, ['A']);
        expect(
          events().any((e) => e['upgradedBackendAbandoned'] == true),
          false,
        );
      },
    );
  }
  test('a certificate failure after a redirect is not the guessed first TLS connection', () async {
    wire = (u, _, _, _, _) async {
      if (u.host == old) return response(302, 'https://$next/relay');
      throw issuer;
    };
    await expectLater(play(), throwsA(same(issuer)));
    expect(api.map((u) => u.host), [old, next]);
    expect(media, isEmpty);
    expect(scripts, ['A']);
  });
  test('host repeats, HTTP upgrades and non-anonymous retries are skipped before a valid HTTPS candidate', () async {
    a = (s, w) async {
      await firstMiss(s, w);
      for (final (url, options) in <(String, Map<String, Object?>)>[
        ('https://OLD.fixture.invalid/again', {}),
        ('http://other.fixture.invalid/find', {}),
        ('https://$next/find?token=fixture', {}),
        (
          second,
          {
            'headers': {'x-api-key': fixtureKey},
          },
        ),
        (second, {'method': 'POST', 'body': 'fixture'}),
      ]) {
        expect(await ask(s, w, url, options), {'error': 'denied'});
      }
      expect((await ask(s, w, second)).containsKey('response'), true);
      return {'url': 'https://$cdn/A.mp3'};
    };
    expect(await play(warm: true), ids['A']);
    expect(api.map((u) => u.host), [old, next]);
    expect(
      events().where(
        (e) => e['event'] == 'lxApiFailure' && e['state'] == 'skipped',
      ),
      hasLength(5),
    );
  });
  for (final location in [
    'https://$old/again',
    'http://other.fixture.invalid/relay',
    'https://$next/relay?token=fixture',
  ]) {
    test('recovery checks API redirect before opening $location', () async {
      wire = (u, _, _, _, _) async {
        if (u.host == old) throw issuer;
        if (u.path == '/find') return response(302, location);
        return response();
      };
      expect(await play(), ids['B']);
      expect(api.map((u) => u.host), [old, next]);
      expect(media.single.path, '/B.mp3');
    });
  }
  test(
    'certificate refusal on the independent HTTPS backend stops all attempts',
    () async {
      wire = (_, _, _, _, _) async => throw issuer;
      await expectLater(play(), throwsA(same(issuer)));
      expect(api.map((u) => u.host), [old, next]);
      expect(media, isEmpty);
      expect(scripts, ['A']);
    },
  );
  for (final status in [401, 403, 407, 429]) {
    test(
      'HTTP $status from independent backend cannot rotate the source',
      () async {
        wire = (u, _, _, _, _) async {
          if (u.host == old) throw issuer;
          return response(status);
        };
        await expectLater(
          play(),
          throwsA(
            isA<OnlineException>().having(
              (e) => e.kind,
              'kind',
              status == 429
                  ? OnlineErrorKind.rateLimited
                  : OnlineErrorKind.rejected,
            ),
          ),
        );
        expect(api, hasLength(2));
        expect(media, isEmpty);
        expect(scripts, ['A']);
      },
    );
  }
  test('a returned URL needs a successful independent reply', () async {
    wire = (u, _, _, _, _) async {
      if (u.host == old) throw issuer;
      return response(503);
    };
    a = (s, w) async {
      await firstMiss(s, w);
      await ask(s, w, second);
      return {'url': 'https://$cdn/not-verified'};
    };
    await expectLater(
      play(backup: false),
      throwsA(
        isA<LxRequestException>().having(
          (e) => e.reason,
          'reason',
          LxRequestFailure.upgradedBackendUnavailable,
        ),
      ),
    );
    expect(media, isEmpty);
    expect(scripts, ['A']);
  });
  test(
    'download does not follow a media redirect to the abandoned host',
    () async {
      mediaWire = (uri, headers, scope) async {
        if (uri.path == '/A.mp3') {
          return FixtureRangeResponse(
            status: 302,
            headers: {
              'location': ['https://old.fixture.invalid/file.mp3'],
            },
            body: EncodedFixtureRead(Uint8List(0), 0),
          );
        }
        return (EncodedFixtureTransport(
          bytes,
        )..ranges = false).open(0, null, scope);
      };
      final sink = BytesBuilder();
      final lengths = <int>[];
      final ext = await registry.download(
        lxOrderedSourceId,
        track,
        quality,
        cancellation: owner,
        scriptOrder: [ids['A']!, ids['B']!],
        write: (part) async {
          sink.add(part);
        },
        onTotal: lengths.add,
      );
      expect(ext, 'mp3');
      expect(sink.takeBytes(), orderedEquals(bytes));
      expect(lengths, [bytes.length]);
      expect(media.map((u) => u.path), ['/A.mp3', '/B.mp3']);
    },
  );
  for (final mode in ['ordered', 'legacy', 'preload']) {
    test(
      'a selected backup shares the host exclusion only for this $mode operation',
      () async {
        a = (send, scope) async {
          await firstMiss(send, scope);
          return {'error': 'unavailable'};
        };
        b = (send, scope) async {
          expect(await ask(send, scope, 'https://old.fixture.invalid/again'), {
            'error': 'denied',
          });
          final reply = await ask(send, scope, second, {
            'headers': {'x-backup-option': 'own'},
          });
          expect(reply.containsKey('response'), true);
          return {'url': 'https://audio.fixture.invalid/B.mp3'};
        };
        expect(
          await play(warm: mode == 'preload', legacy: mode == 'legacy'),
          ids['B'],
        );
        expect(api.map((uri) => uri.host), [old, next]);
        expect(apiHeaders.last['x-backup-option'], 'own');
        expect(apiHeaders.last.containsKey('x-api-key'), false);
        wire = (_, _, _, _, _) async => response();
        a = (send, scope) async {
          final reply = await ask(send, scope, first);
          expect(reply.containsKey('response'), true);
          return {'url': 'https://audio.fixture.invalid/A.mp3'};
        };
        expect(await play(), ids['A']);
        expect(api.last.host, old);
      },
    );
  }
  for (final sameHost in [true, false]) {
    test(
      'an already running peer is retained only for a different explicit HTTPS host: $sameHost',
      () async {
        final started = Completer<void>();
        final finish = Completer<void>();
        late PcmCancellation peerScope;
        wire = (uri, method, headers, body, scope) async {
          if (uri.path == '/peer') {
            peerScope = scope;
            started.complete();
            await finish.future;
            return response();
          }
          if (uri.host == old) throw issuer;
          return response();
        };
        a = (send, scope) async {
          final peer = ask(
            send,
            scope,
            Uri.https(sameHost ? old : next, '/peer').toString(),
          );
          await started.future;
          await firstMiss(send, scope);
          expect(peerScope.cancelled, sameHost);
          finish.complete();
          final result = await peer;
          if (sameHost) {
            expect(result, {'error': 'denied'});
            await ask(send, scope, second);
          } else {
            expect(result.containsKey('response'), true);
          }
          return {'url': 'https://audio.fixture.invalid/A.mp3'};
        };
        expect(await play(), ids['A']);
        expect(api.length, sameHost ? 3 : 2);
        expect(media.single.path, '/A.mp3');
      },
    );
  }
  for (final url in [
    'https://old.fixture.invalid/file.mp3',
    'http://audio.fixture.invalid/file.mp3',
  ]) {
    test(
      'a returned media URL still has to pass the operation policy: $url',
      () async {
        a = (send, scope) async {
          await firstMiss(send, scope);
          await ask(send, scope, second);
          return {'url': url};
        };
        expect(await play(), ids['B']);
        expect(media.map((u) => u.path), ['/B.mp3']);
      },
    );
  }
  test('preload does not spend extra requests trying to recover', () async {
    a = (send, scope) async {
      await firstMiss(send, scope);
      for (var i = 0; i < 5; i++) {
        await ask(send, scope, 'https://next.fixture.invalid/alternative/$i');
      }
      return {'error': 'unavailable'};
    };
    await expectLater(play(warm: true), throwsA(isA<OnlineException>()));
    expect(api.length, 4);
    expect(scripts, ['A']);
    expect(media, isEmpty);
  });
  test(
    'user cancellation after the issuer miss prevents the next request',
    () async {
      a = (send, scope) async {
        await firstMiss(send, scope);
        owner.cancel();
        await ask(send, scope, second);
        return {'error': 'unavailable'};
      };
      await expectLater(play(), throwsA(isA<PcmCancelled>()));
      expect(api.map((u) => u.host), [old]);
      expect(media, isEmpty);
      expect(scripts, ['A']);
    },
  );
  for (final other in ['public', 'same-host', 'custom-header']) {
    test(
      'a faster parallel reply counts only from an independent anonymous backend: $other',
      () async {
        final waiting = Completer<void>(), reject = Completer<void>();
        wire = (uri, method, headers, body, scope) async {
          if (uri.path == '/find' && uri.host == old) {
            waiting.complete();
            await reject.future;
            throw issuer;
          }
          return response();
        };
        a = (send, scope) async {
          final pending = firstMiss(send, scope);
          await waiting.future;
          final independent = Uri.https(
            other == 'same-host' ? old : next,
            '/peer',
          );
          await ask(send, scope, independent.toString(), {
            if (other == 'custom-header') 'headers': {'x-api-key': 'fixture'},
          });
          reject.complete();
          await pending;
          return {'url': 'https://audio.fixture.invalid/A.mp3'};
        };
        expect(await play(), ids[other == 'public' ? 'A' : 'B']);
        expect(api, hasLength(2));
        expect(media, hasLength(1));
      },
    );
  }
  test('certificate rejection on media remains terminal', () async {
    mediaWire = (_, _, _) async {
      throw issuer;
    };
    await expectLater(play(), throwsA(same(issuer)));
    expect(media, hasLength(1));
    expect(scripts, ['A']);
  });
}
