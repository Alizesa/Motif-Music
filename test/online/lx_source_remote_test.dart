import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_remote.dart';
import 'package:motif/online/lx/lx_source_store.dart';

import 'playback_fakes.dart';

const _script = '/*\n * @name Remote fixture\n * @version 1.0\n */';

void main() {
  test('URL import verifies the script and persists its origin', () async {
    final root = await Directory.systemTemp.createTemp('motif-source-url-');
    final registry = MusicSourceRegistry(qq: FakePlaybackSource('qq'));
    final store = LxSourceStore(() async => root);
    var downloads = 0;
    var invalid = false;
    final manager = LxSourceManager(
      store: store,
      registry: registry,
      sourceFetch:
          (uri, {required cancellation, required maximum, accept}) async {
            downloads++;
            expect(
              uri,
              Uri.parse('https://example.test/source.js?token=fixture'),
            );
            return utf8.encode(invalid ? '<html>Not a script</html>' : _script);
          },
      run:
          (
            _, {
            required info,
            event,
            required onRequest,
            required cancellation,
          }) async {
            expect(await onRequest({}, cancellation), {'error': 'denied'});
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
          },
    );
    try {
      expect(await manager.importUrl('file:///fixture.js'), isFalse);
      expect(downloads, 0);
      expect(
        await manager.importUrl(
          ' https://example.test/source.js?token=fixture ',
        ),
        isTrue,
      );
      final source = manager.sources.single;
      expect(
        source.origin.toString(),
        'https://example.test/source.js?token=fixture',
      );
      expect((await store.load()).single.origin, source.origin);
      invalid = true;
      expect(
        await manager.importUrl(source.origin.toString(), replaceId: source.id),
        isFalse,
      );
      expect(manager.sources.single, same(source));
      expect(registry.contains(source.id), isTrue);
      expect((await store.read(source)).bytes, utf8.encode(_script));
    } finally {
      manager.dispose();
      registry.close();
      await root.delete(recursive: true);
    }
  });

  test('HTTP download follows relative redirects, bounds streams and reports status', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = Uri.parse('http://127.0.0.1:${server.port}');
    final requests = <String>[];
    final subscription = server.listen((request) async {
      requests.add(request.uri.path);
      expect(request.headers.value(HttpHeaders.cookieHeader), isNull);
      switch (request.uri.path) {
        case '/redirect':
          request.response.statusCode = 302;
          request.response.headers.set(HttpHeaders.locationHeader, '/script');
        case '/script':
          request.response.write(_script);
        case '/large':
          request.response.write('123456789');
        case '/loop':
          request.response.statusCode = 302;
          request.response.headers.set(HttpHeaders.locationHeader, '/loop');
        default:
          request.response.statusCode = 404;
      }
      await request.response.close();
    });
    try {
      Future<List<int>> fetch(String path, [int maximum = 1024]) =>
          const LxSourceHttpClient().fetch(
            base.resolve(path),
            cancellation: PcmCancellation(),
            maximum: maximum,
          );
      expect(utf8.decode(await fetch('/redirect')), _script);
      expect(requests, ['/redirect', '/script']);
      await expectLater(
        fetch('/large', 8),
        throwsA(isA<LxSourceRemoteError>()),
      );
      await expectLater(
        fetch('/missing'),
        throwsA(
          isA<LxSourceRemoteError>().having(
            (e) => e.message,
            'message',
            contains('404'),
          ),
        ),
      );
      await expectLater(fetch('/loop'), throwsA(isA<LxSourceRemoteError>()));
      expect(requests.where((p) => p == '/loop'), hasLength(6));
    } finally {
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('a stalled response can time out or be cancelled', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final entered = Completer<void>();
    final subscription = server.listen((request) {
      if (!entered.isCompleted) entered.complete();
    });
    final uri = Uri.parse('http://127.0.0.1:${server.port}/stall');
    try {
      await expectLater(
        const LxSourceHttpClient(timeout: Duration(milliseconds: 100))
            .fetch(uri, cancellation: PcmCancellation(), maximum: 1024),
        throwsA(isA<LxSourceRemoteError>()),
      );
      final cancellation = PcmCancellation();
      final pending = const LxSourceHttpClient().fetch(
        uri,
        cancellation: cancellation,
        maximum: 1024,
      );
      final check = expectLater(pending, throwsA(isA<PcmCancelled>()));
      await entered.future;
      cancellation.cancel();
      await check;
    } finally {
      await subscription.cancel();
      await server.close(force: true);
    }
  });
}
