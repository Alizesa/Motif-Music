import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_encoded.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_address_resolver.dart';
import 'package:motif/online/lx/lx_http_connection.dart';
import 'package:motif/online/lx/lx_native_worker.dart';
import 'package:motif/online/lx/lx_network.dart';
import 'package:motif/online/lx/lx_ordered_source.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/lx/lx_script_exchange.dart' show LxScriptExchange;
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_store.dart';

import '../support/lx_catalog_fixture.dart';
import '../support/lx_encoded_fixture.dart';
import 'playback_fakes.dart';

const old = 'old.fixture.invalid',
    next = 'next.fixture.invalid',
    cdn = 'audio.fixture.invalid';
const first = 'https://$old/find?id=1&level=128',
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
    root = await Directory.systemTemp.createTemp('motif-script-backend-');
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
      fetch: LxScriptHttpTransport(
        open: (uri, method, h, body, scope) {
          api.add(uri);
          apiHeaders.add(Map.of(h));
          return wire(uri, method, h, body, scope);
        },
      ).api,
      mediaOpen: (uri, h, scope) {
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
    await manager.store.urls.flush();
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
      'the source request deadline cancels I/O and waits for worker cleanup (preload: $warm)',
      () async {
        final entered = Completer<void>();
        final stopped = Completer<void>();
        final cleanup = Completer<void>();
        PcmCancellation? apiScope;
        wire = (_, _, _, _, scope) {
          apiScope = scope;
          entered.complete();
          return scope.until(Completer<LxWireResponse>().future);
        };
        a = (send, scope) async {
          try {
            await ask(send, scope, first, {'timeout': 30000});
          } on PcmCancelled {
            stopped.complete();
            await cleanup.future;
          }
          return {'url': 'https://$cdn/late.mp3'};
        };
        final result = play(warm: warm);
        try {
          await entered.future;
          await stopped.future.timeout(
            lxSourceRequestTimeout + const Duration(seconds: 2),
          );
          expect(apiScope!.cancelled, isTrue);
          expect(owner.cancelled, isFalse);
          expect(scripts, ['A']);
          expect(media, isEmpty);
        } finally {
          cleanup.complete();
        }
        expect(await result, ids['B']);
        expect(scripts, ['A', 'B']);
        expect(media.single.path, '/B.mp3');
        expect(
          events()
              .where((e) => e['event'] == 'lxScript' && e['state'] == 'failed')
              .single['reason'],
          'scriptTimeout',
        );
      },
    );
  }

  test(
    'foreground cancellation during source resolution never starts a backup',
    () async {
      final entered = Completer<void>();
      PcmCancellation? apiScope;
      wire = (_, _, _, _, scope) {
        apiScope = scope;
        entered.complete();
        return scope.until(Completer<LxWireResponse>().future);
      };
      a = (send, scope) async {
        await ask(send, scope, first, {'timeout': 30000});
        return {'url': 'https://$cdn/late.mp3'};
      };
      final result = expectLater(play(), throwsA(isA<PcmCancelled>()));
      await entered.future;
      owner.cancel();
      await result;
      expect(apiScope!.cancelled, isTrue);
      expect(scripts, ['A']);
      expect(media, isEmpty);
    },
  );

  test('desktop PUT and binary reply cross the JS and HTTP bridges', () async {
    final payload = Uint8List(512 * 1024)..last = 255;
    wire = (uri, method, headers, body, scope) async {
      expect(method, 'PUT');
      expect(utf8.decode(body!), '"' * 65535);
      return (
        status: 200,
        reason: 'OK',
        headers: {
          'content-length': ['${payload.length}'],
        },
        body: CatalogBody(payload),
      );
    };
    a = (send, work) async {
      final exchange = LxScriptExchange(work, send);
      final node = await Process.start(
        Platform.isWindows ? 'node.exe' : 'node',
        ['test/online/lx_request_bridge_checks.mjs', '--desktop-binary'],
      );
      final errors = node.stderr.transform(utf8.decoder).join();
      try {
        final request = await node.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        final ack = await exchange.reply(utf8.encode(request));
        var reply = ack;
        while (identical(reply, ack)) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
          reply = await exchange.reply(utf8.encode('P'));
        }
        node.stdin.add(reply);
        await node.stdin.close();
        expect(await node.exitCode, 0, reason: await errors);
        return {'url': 'https://$cdn/A.mp3'};
      } finally {
        node.kill();
        await exchange.close();
      }
    };
    expect(await play(backup: false), ids['A']);
    expect(api, hasLength(1));
  });

  for (final warm in [false, true]) {
    test(
      'script HTTP lookup and media keep their scheme (preload: $warm)',
      () async {
        wire = (_, _, _, _, _) async => response();
        a = (send, w) async {
          final reply = await ask(send, w, 'http://$old/find?mid=1', {
            'headers': {'X-Request-Key': fixtureKey},
          });
          expect(reply['response'], isNotNull);
          return {'url': 'http://$cdn/A.mp3'};
        };
        expect(await play(warm: warm), ids['A']);
        expect(api.single, Uri.parse('http://$old/find?mid=1'));
        expect(api.single.port, 80);
        expect(apiHeaders.single['x-request-key'], fixtureKey);
        expect(media.single, Uri.parse('http://$cdn/A.mp3'));
        expect(qq.calls, isEmpty);
        expect(
          events().singleWhere((e) => e['event'] == 'lxApiStart')['https'],
          false,
        );
        expect(jsonEncode(events()), isNot(contains(fixtureKey)));
      },
    );
  }
  for (final (issue, warm) in [
    (LxApiReplyIssue.redirectPort, false),
    (LxApiReplyIssue.truncatedBody, true),
    (LxApiReplyIssue.frameLimit, false),
    (LxApiReplyIssue.bodyLimit, true),
  ]) {
    test(
      'a single $issue lookup does not skip other script backends (preload: $warm)',
      () async {
        final redirected =
            issue == LxApiReplyIssue.truncatedBody ||
            issue == LxApiReplyIssue.bodyLimit;
        final failedStatus = issue == LxApiReplyIssue.redirectPort ? 302 : 200;
        wire = (u, _, _, _, _) async {
          if (u.host == next) return response();
          if (issue == LxApiReplyIssue.redirectPort) {
            return response(
              302,
              'https://$old:65536/never-opened?secret=fixture',
            );
          }
          if (redirected && u.scheme == 'http') {
            return response(302, 'https://$old/entity');
          }
          final bytes = Uint8List(
            issue == LxApiReplyIssue.frameLimit ? 200000 : 1,
          );
          return (
            status: 200,
            reason: 'OK',
            headers: {
              'content-length': [
                issue == LxApiReplyIssue.bodyLimit
                    ? '4000000'
                    : issue == LxApiReplyIssue.truncatedBody
                    ? '12'
                    : '200000',
              ],
            },
            body: CatalogBody(bytes),
          );
        };
        a = (send, w) async {
          expect(await ask(send, w, 'http://$old/find'), {'error': 'denied'});
          expect((await ask(send, w, second))['response'], isNotNull);
          return {'url': 'https://$cdn/A.mp3'};
        };
        expect(await play(warm: warm), ids['A']);
        expect(api.map((u) => u.host), [old, if (redirected) old, next]);
        final apiEvents = events();
        final failure = apiEvents.singleWhere(
          (e) => e['event'] == 'lxApiFailure',
        );
        expect(
          [
            failure['candidate'],
            failure['reason'],
            failure['status'],
            failure['redirects'],
            failure['https'],
          ],
          [1, issue.name, failedStatus, redirected ? 1 : 0, redirected],
        );
        expect(
          apiEvents
              .where((e) => e['event'] == 'lxApiStart')
              .map((e) => e['candidate']),
          [1, 2],
        );
        expect(
          apiEvents
              .where((e) => e['event'] == 'lxApiResponse')
              .map((e) => e['candidate']),
          [2],
        );
        expect(jsonEncode(apiEvents), isNot(contains('secret')));
        expect(qq.calls, isEmpty);
        expect(scripts, ['A']);
      },
    );
  }
  for (final status in [401, 403, 407, 429]) {
    test(
      'an unreadable HTTP $status page remains terminal, not a candidate miss',
      () async {
        wire = (_, _, _, _, _) async => (
          status: status,
          reason: 'fixture',
          headers: {
            'content-encoding': ['unsupported'],
          },
          body: CatalogBody(Uint8List(0)),
        );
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
        expect(api, hasLength(1));
        expect(media, isEmpty);
        expect(scripts, ['A']);
      },
    );
  }
  test('unusable redirects remain visible if alone and only a selected backup is eligible', () async {
    wire = (_, _, _, _, _) async => response(302, 'https://$old:65536/no');
    a = (send, w) async {
      await firstMiss(send, w);
      return {'error': 'unavailable'};
    };
    await expectLater(
      play(backup: false),
      throwsA(
        isA<LxApiReplyException>().having(
          (e) => e.issue,
          'why',
          LxApiReplyIssue.redirectPort,
        ),
      ),
    );
    expect(media, isEmpty);
    expect(await play(), ids['B']);
    expect(media.single.path, '/B.mp3');
    expect(qq.calls, isEmpty);
  });
  for (final adts in [false, true]) {
    test(
      'managed playback seeks within counted bytes and traces verified cache hits (ADTS: $adts)',
      () async {
        final data = adts ? aacFixture() : mp3Fixture(id3: false);
        final backend = EncodedFixtureTransport(data)
          ..ranges = false
          ..tag = null;
        mediaWire = (_, _, scope) => backend.open(0, null, scope);
        a = (_, _) async => {'url': 'https://$cdn/private-audio?key=unlogged'};
        final stream = await registry.resolve(
          track,
          quality,
          preferredSourceId: ids['A']!,
          fallbackOrder: const [],
          cancellation: owner,
          trace: recorder.begin(DiagnosticOperation.playback),
        ) as ControlledOnlineStream;
        final input = stream.input as ControlledEncodedInput;
        expect(input.seekable, isTrue);
        expect(backend.readers.single.closed, isTrue);
        final reader = await input.openAt(2500, PcmCancellation());
        expect(await reader.read(20), data.sublist(2500, 2520));
        reader.close();
        input.close();
        stream.owner.cancel();
        expect(backend.opens, hasLength(1));
        expect(await play(), ids['A']);
        expect(scripts, ['A']);
        final ready = events().where((e) => e['event'] == 'lxMediaReady');
        expect(ready.map((e) => e['cached']), [false, true]);
        for (final event in ready) {
          expect(event['probeBytes'], data.length);
          expect(event['elapsedMs'], isA<int>());
          expect(event['platform'], 'tx');
          expect(event['medium'], adts ? 'aac' : 'mp3');
          expect(event['measuredMs'], closeTo(12000, 100));
          if (!adts) expect(event['timingMethod'], 'countedFrames');
        }
        expect(jsonEncode(events()), isNot(contains('unlogged')));
      },
    );
  }

  test('a stalled preload probe stops at 15s, advances once and preserves a verified URL', () async {
    a = (_, _) async => {'url': 'https://$cdn/A.mp3'};
    expect(await play(), ids['A']);
    final normal = mediaWire;
    PcmCancellation? stalled;
    mediaWire = (uri, headers, scope) {
      if (uri.path != '/A.mp3') return normal(uri, headers, scope);
      stalled = scope;
      return scope.until(Completer<FixtureRangeResponse>().future);
    };
    final watch = Stopwatch()..start();
    expect(await play(warm: true), ids['B']);
    expect(watch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 14)));
    expect(stalled!.cancelled, isTrue);
    final timed = events().singleWhere((e) => e['event'] == 'lxMediaFailure');
    expect(timed['reason'], 'timeout');
    expect(timed['stage'], 'openResponse');
    expect(timed['cached'], isTrue);
    expect(owner.cancelled, isFalse);
    mediaWire = normal;
    expect(await play(), ids['A']);
    expect(scripts, ['A', 'B']);
    expect(media.map((u) => u.path), ['/A.mp3', '/A.mp3', '/B.mp3', '/A.mp3']);
  }, timeout: const Timeout(Duration(seconds: 24)));

  test(
    'a stalled foreground frame count times out without demoting the next play',
    () async {
      a = (_, _) async => {'url': 'https://$cdn/A.mp3'};
      final normal = mediaWire;
      final slow = _StalledCount(mp3Fixture(id3: false));
      mediaWire = (uri, headers, scope) async {
        if (uri.path != '/A.mp3') return normal(uri, headers, scope);
        return FixtureRangeResponse(
          status: 200,
          headers: {
            'content-length': ['${slow.bytes.length}'],
          },
          body: slow,
        );
      };
      expect(await play(), ids['B']);
      expect(slow.closed, isTrue);
      final timed = events().singleWhere((e) => e['event'] == 'lxMediaFailure');
      expect(timed['reason'], 'timeout');
      expect(timed['timingStep'], 'readForCount');
      expect(timed['elapsedMs'], greaterThanOrEqualTo(2900));
      mediaWire = normal;
      expect(await play(), ids['A']);
      expect(scripts, ['A', 'B', 'A']);
    },
    timeout: const Timeout(Duration(seconds: 9)),
  );

  test('an encoded body limit or timeout only fails that callback', () async {
    final started = Completer<void>(), release = Completer<void>();
    wire = (u, _, _, _, w) async {
      if (u.host == old) {
        throw const LxRequestException(LxRequestFailure.timeout);
      }
      started.complete();
      await release.future;
      w.check();
      return response();
    };
    a = (send, work) async {
      final good = ask(send, work, second);
      await started.future;
      try {
        for (final options in [
          {'body': '🎵' * 16384},
          {
            'form': {'text': '歌' * 8000},
          },
          {
            'formData': {'text': 'a' * 65535},
          },
        ]) {
          expect(await ask(send, work, first, {'method': 'POST', ...options}), {
            'error': 'denied',
          });
        }
        expect(await ask(send, work, first), {'error': 'timeout'});
      } finally {
        release.complete();
      }
      expect(await good, contains('response'));
      return {'url': 'https://$cdn/A.mp3'};
    };
    expect(await play(), ids['A']);
    expect(api.map((u) => u.host), [next, old]);
    expect(scripts, ['A']);
    expect(
      events()
          .where((e) => e['event'] == 'lxApiFailure')
          .map((e) => e['reason']),
      ['body', 'body', 'body', 'timeout'],
    );
  });

  test(
    'a malformed response cannot cancel a peer already awaiting headers',
    () async {
      final both = Completer<void>(), release = Completer<void>();
      var n = 0;
      wire = (u, _, _, _, w) async {
        if (++n == 2) both.complete();
        await both.future;
        if (u.host == old) {
          return (
            status: 200,
            reason: 'OK',
            headers: {
              'content-length': ['12'],
            },
            body: CatalogBody(Uint8List(1)),
          );
        }
        await release.future;
        w.check();
        return response();
      };
      a = (send, w) async {
        final bad = ask(send, w, first), good = ask(send, w, second);
        expect(await bad, {'error': 'denied'});
        release.complete();
        expect((await good)['response'], isNotNull);
        return {'url': 'https://$cdn/A.mp3'};
      };
      expect(await play(), ids['A']);
      expect(api, hasLength(2));
      expect(scripts, ['A']);
    },
  );
  test('numeric script media uses the same public peer policy, never the official QQ path', () async {
    a = (_, _) async => {'url': 'http://8.8.8.8/A.mp3'};
    expect(await play(), ids['A']);
    expect(media.single.host, '8.8.8.8');
    final strict = LxMediaTransport.qq(
      media.single,
      owner,
      open: (_, _, _) => throw StateError('numeric QQ candidate must not dial'),
    );
    await expectLater(
      strict.open(0, null, owner),
      throwsA(
        isA<LxRequestException>().having(
          (e) => e.reason,
          'reason',
          LxRequestFailure.mediaAddress,
        ),
      ),
    );
  });
  for (final hint in LxCertificateHint.values) {
    test(
      'a refused $hint HTTPS lookup reaches the callback, not the audio engine',
      () async {
        wire = (uri, _, _, _, _) async {
          if (uri.host == old) throw LxRequestException.certificate(hint);
          return response();
        };
        expect(await play(), ids['A']);
        expect(api.map((u) => u.toString()), [first, second]);
        expect(apiHeaders.last.containsKey('x-api-key'), false);
        expect(media.map((u) => u.host), [cdn]);
        final failure = events().singleWhere(
          (e) => e['event'] == 'lxApiFailure',
        );
        expect(
          [failure['https'], failure['reason'], failure['certificateHint']],
          [true, 'certificate', hint.name],
        );
        expect(
          events().where(
            (e) => e['event'] == 'lxApiFailure' && e['state'] == 'skipped',
          ),
          isEmpty,
        );
      },
    );
  }
  for (final status in [302, 307]) {
    test(
      'a trusted $status redirect cannot transfer a body or API keys across schemes',
      () async {
        wire = (uri, _, _, _, _) async => uri.scheme == 'https'
            ? response(status, 'http://$old/result')
            : response();
        a = (s, w) async {
          final r = await ask(s, w, first, {
            'method': 'POST',
            'body': 'some data',
            'headers': {'x-api-key': fixtureKey},
          });
          return r['response'] != null
              ? {'url': 'https://$cdn/A.mp3'}
              : {'error': 'unavailable'};
        };
        if (status == 302) {
          expect(await play(), ids['A']);
          expect(api.map((u) => u.scheme), ['https', 'http']);
          expect(apiHeaders.last.containsKey('x-api-key'), false);
        } else {
          expect(await play(), ids['B']);
          expect(scripts, ['A', 'B']);
          expect(api.map((u) => u.toString()), [first]);
          expect(media.single.path, '/B.mp3');
          expect(qq.calls, isEmpty);
          expect(
            events().singleWhere((e) => e['event'] == 'lxApiFailure')['reason'],
            'apiAddress',
          );
        }
      },
    );
  }
  test('cached HTTP media still obeys the current TLS refusal', () async {
    b = (_, _) async => {'url': 'http://$old/B.mp3'};
    final stream = await registry.resolve(
      track,
      quality,
      preferredSourceId: ids['B']!,
      cancellation: owner,
    ) as ControlledOnlineStream;
    stream.input.close();
    stream.owner.cancel();
    a = (send, work) async {
      await firstMiss(send, work);
      return {'error': 'unavailable'};
    };
    await expectLater(play(), throwsA(isA<LxRequestException>()));
    expect(scripts, ['B', 'A']);
    expect(media.single.host, old);
  });
  test('only the refused TLS hop is protected from cleartext, including redirect and media', () async {
    const relay = 'http://relay.fixture.invalid/start';
    wire = (uri, _, _, _, _) async {
      if (uri.toString() == relay) return response(302, first);
      if (uri.toString() == first) throw issuer;
      if (uri.host == next) return response(302, 'http://$old/media');
      return response();
    };
    a = (s, w) async {
      for (final u in [relay, 'http://$old/again', second]) {
        expect(await ask(s, w, u), {'error': 'denied'});
      }
      expect(
        (await ask(s, w, 'http://relay.fixture.invalid/other'))['response'],
        isNotNull,
      );
      return {'url': 'http://$old/audio'};
    };
    expect(await play(), ids['B']);
    expect(api.map((u) => u.toString()), [
      relay,
      first,
      second,
      'http://relay.fixture.invalid/other',
    ]);
    expect(media.single.path, '/B.mp3');
  });
  test('apart from TLS, a failed connection never changes another candidate or invents an upgrade', () async {
    wire = (uri, _, _, _, _) async {
      if (uri.host == old) {
        throw const LxRequestException(LxRequestFailure.connect);
      }
      return response();
    };
    a = (s, w) async {
      expect(await ask(s, w, 'http://$old/find'), {'error': 'denied'});
      expect((await ask(s, w, second))['response'], isNotNull);
      return {'url': 'https://$cdn/A.mp3'};
    };
    expect(await play(), ids['A']);
    expect(api.map((u) => u.origin), ['http://$old', 'https://$next']);
  });
  for (final mode in ['ordered', 'legacy', 'preload']) {
    test(
      'only selected backups inherit the cleartext guard for this $mode operation',
      () async {
        a = (s, w) async {
          await firstMiss(s, w);
          return {'error': 'unavailable'};
        };
        b = (s, w) async {
          expect(await ask(s, w, 'http://$old/file'), {'error': 'denied'});
          expect((await ask(s, w, second))['response'], isNotNull);
          return {'url': 'http://$cdn/B.mp3'};
        };
        expect(
          await play(legacy: mode == 'legacy', warm: mode == 'preload'),
          ids['B'],
        );
        expect(api.map((u) => u.host), [old, next]);
        wire = (_, _, _, _, _) async => response();
        a = (s, w) async {
          expect((await ask(s, w, 'http://$old/file'))['response'], isNotNull);
          return {'url': 'http://$cdn/A.mp3'};
        };
        expect(await play(), ids['A']);
      },
    );
  }
  test(
    'a verified HTTPS retry of the same host is allowed, never forced',
    () async {
      wire = (u, _, _, _, _) async {
        if (u.path == '/find') throw issuer;
        return response();
      };
      a = (s, w) async {
        await firstMiss(s, w);
        expect((await ask(s, w, 'https://$old/new'))['response'], isNotNull);
        return {'url': 'https://$cdn/A.mp3'};
      };
      expect(await play(), ids['A']);
      expect(api.map((u) => u.scheme), ['https', 'https']);
    },
  );
  for (final peerFirst in [true, false]) {
    test(
      'an independent answer survives failure with peerFirst=$peerFirst',
      () async {
        final both = Completer<void>(), release = Completer<void>();
        var n = 0;
        wire = (u, _, _, _, _) async {
          if (++n == 2) both.complete();
          await both.future;
          if ((u.host == next) != peerFirst) await release.future;
          if (u.host == old) throw issuer;
          return response();
        };
        a = (s, w) async {
          final bad = ask(s, w, first), good = ask(s, w, second);
          await (peerFirst ? good : bad);
          release.complete();
          expect(await bad, {'error': 'denied'});
          expect((await good)['response'], isNotNull);
          return {'url': 'https://$cdn/A.mp3'};
        };
        expect(await play(), ids['A']);
      },
    );
  }
  for (final status in [401, 403, 407, 429]) {
    test('HTTP $status still enforces authorization and cooldown', () async {
      wire = (u, _, _, _, _) async =>
          u.host == old ? throw issuer : response(status);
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
      expect(api.map((u) => u.host), [old, next]);
      expect(media, isEmpty);
      expect(scripts, ['A']);
    });
  }
  test(
    'failure to read trust anchors is not a script-backend TLS refusal',
    () async {
      wire = (_, _, _, _, _) async =>
          throw const OnlineException(OnlineErrorKind.trustStoreUnavailable);
      await expectLater(
        play(),
        throwsA(
          isA<OnlineException>().having(
            (e) => e.kind,
            'kind',
            OnlineErrorKind.trustStoreUnavailable,
          ),
        ),
      );
      expect(api, hasLength(1));
      expect(media, isEmpty);
    },
  );
  test(
    'a refused media hop never becomes an HTTP download from that host',
    () async {
      a = (_, _) async => {'url': 'https://untrusted.fixture.invalid/A.mp3'};
      b = (_, _) async => {'url': 'http://untrusted.fixture.invalid/B.mp3'};
      mediaWire = (u, h, w) async {
        if (u.host == 'untrusted.fixture.invalid') throw issuer;
        return EncodedFixtureTransport(bytes).open(0, null, w);
      };
      await expectLater(
        play(),
        throwsA(
          isA<LxRequestException>().having(
            (e) => e.certificateHint,
            'cause',
            LxCertificateHint.untrustedIssuer,
          ),
        ),
      );
      expect(media.map((u) => u.toString()), [
        'https://untrusted.fixture.invalid/A.mp3',
      ]);
      expect(scripts, ['A', 'B']);
      b = (_, _) async => {'url': 'https://$cdn/B.mp3'};
      expect(await play(), ids['B']);
      expect(media.last.host, cdn);
    },
  );
  test(
    'QQ media normalizes HTTP on every hop and keeps TLS refusals terminal',
    () async {
      final calls = <Uri>[];
      final transport = LxMediaTransport.qq(
        Uri.parse('http://$cdn/start'),
        owner,
        open: (u, h, w) async {
          calls.add(u);
          if (calls.length == 1) {
            return FixtureRangeResponse(
              status: 302,
              headers: {
                'location': ['http://$next/end'],
              },
              body: CatalogBody(Uint8List(0)),
            );
          }
          throw issuer;
        },
      );
      await expectLater(transport.open(0, null, owner), throwsA(same(issuer)));
      expect(calls.map((u) => u.toString()), [
        'https://$cdn/start',
        'https://$next/end',
      ]);
      expect(canTryNextSource(issuer), isFalse);
      await expectLater(
        openManagedWeb(
          Uri.parse('http://$cdn/file'),
          'GET',
          const {},
          null,
          owner,
        ),
        throwsA(
          isA<LxRequestException>().having(
            (e) => e.reason,
            'blocked before DNS',
            LxRequestFailure.apiAddress,
          ),
        ),
      );
    },
  );
  test('download follows HTTP to HTTPS with a fresh media request, without script headers', () async {
    wire = (_, _, _, _, _) async => response();
    a = (_, _) async => {'url': 'http://$cdn/A.mp3'};
    mediaWire = (uri, h, w) async {
      if (uri.scheme == 'http') {
        return FixtureRangeResponse(
          status: 302,
          headers: {
            'location': ['https://$cdn/file.mp3'],
          },
          body: EncodedFixtureRead(Uint8List(0), 0),
        );
      }
      return (EncodedFixtureTransport(bytes)..ranges = false).open(0, null, w);
    };
    final sink = BytesBuilder();
    final sizes = <int>[];
    expect(
      await registry.download(
        lxOrderedSourceId,
        track,
        quality,
        cancellation: owner,
        scriptOrder: [ids['A']!],
        write: (part) async {
          sink.add(part);
        },
        onTotal: sizes.add,
      ),
      'mp3',
    );
    expect(media.map((u) => u.scheme), ['http', 'https']);
    expect(sizes, [bytes.length]);
    expect(sink.takeBytes(), orderedEquals(bytes));
  });
}

final class _StalledCount implements ControlledPcmRead {
  _StalledCount(this.bytes);
  final Uint8List bytes;
  int offset = 0;
  bool closed = false;

  @override
  Future<Uint8List> read(int maximum) async {
    if (offset >= 4096) return Completer<Uint8List>().future;
    final start = offset;
    offset += maximum.clamp(0, 4096 - offset);
    return Uint8List.sublistView(bytes, start, offset);
  }

  @override
  void close() => closed = true;
}
