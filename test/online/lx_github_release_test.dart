import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/lx/lx_github_release.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_remote.dart';
import 'package:motif/online/lx/lx_source_store.dart';

import 'playback_fakes.dart';

const _base = 'https://github.com/fixture/source';
Uint8List _script(
  String version, {
  String id = 'fixture',
  String body = '',
}) => utf8.encode(
  '/*\n * @name Release fixture\n * @id $id\n * @version $version\n */\n$body',
);
Map<String, Object?> _asset(String name, {String tag = 'v2.0', int id = 2}) => {
  'id': id,
  'name': name,
  'state': 'uploaded',
  'size': 128,
  'browser_download_url': '$_base/releases/download/$tag/$name',
};
Map<String, Object?> _release({
  String tag = 'v2.0',
  List<Map<String, Object?>>? assets,
}) => {
  'tag_name': tag,
  'draft': false,
  'prerelease': false,
  'assets': assets ?? [_asset('source.js', tag: tag)],
};

void main() {
  late Directory root;
  late LxSourceStore store;
  late MusicSourceRegistry registry;
  late LxSourceManager manager;
  late Map<String, Object?> release;
  late Uint8List downloaded;
  late List<Uri> requests;
  Object? networkFailure;
  var failSave = false;
  var directoryCalls = 0;
  Completer<void>? downloadGate;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('motif-release-');
    registry = MusicSourceRegistry(qq: FakePlaybackSource('qq'));
    requests = [];
    release = _release();
    downloaded = _script('1.0');
    networkFailure = null;
    failSave = false;
    directoryCalls = 0;
    downloadGate = null;
    store = LxSourceStore(() async {
      if (failSave && ++directoryCalls == 2) {
        throw const FileSystemException('fixture save');
      }
      return root;
    });
    manager = LxSourceManager(
      store: store,
      registry: registry,
      automaticUpdates: false,
      sourceFetch:
          (uri, {required cancellation, required maximum, accept}) async {
            requests.add(uri);
            if (networkFailure != null) throw networkFailure!;
            if (uri.host == 'api.github.com') {
              expect(accept, 'application/vnd.github+json');
              return utf8.encode(jsonEncode(release));
            }
            final gate = downloadGate;
            if (gate != null) await cancellation.until(gate.future);
            return downloaded;
          },
      run:
          (
            bytes, {
            required info,
            event,
            required onRequest,
            required cancellation,
          }) async {
            if (utf8.decode(bytes).contains('invalid')) {
              return {'error': 'fixture'};
            }
            return {
              'capabilities': {
                'sources': {
                  for (final p
                      in utf8.decode(bytes).contains('no-kg')
                          ? ['tx']
                          : ['tx', 'kg'])
                    p: {
                      'type': 'music',
                      'actions': ['musicUrl'],
                      'qualitys': ['128k'],
                    },
                },
              },
            };
          },
    );
  });

  tearDown(() async {
    manager.dispose();
    registry.close();
    await root.delete(recursive: true);
  });

  test(
    'a release page and latest asset link resolve actual JS assets',
    () async {
      downloaded = _script('2.0');
      expect(await manager.importUrl('$_base/releases/latest'), isTrue);
      final source = manager.sources.single;
      expect(
        source.origin.toString(),
        '$_base/releases/download/v2.0/source.js',
      );
      expect(source.releaseSource!.tag, 'v2.0');
      expect(source.github!.assetId, 2);
      expect(
        requests.first.toString(),
        'https://api.github.com/repos/fixture/source/releases/latest',
      );
      expect((await store.load()).single.github!.assetId, 2);
      release = _release(tag: 'v3.0');
      downloaded = _script('3.0');
      expect(
        await manager.importUrl('$_base/releases/latest/download/source.js'),
        isTrue,
      );
      expect(manager.sources.single.id, source.id);
      expect(manager.notice, contains('2.0 → 3.0'));
    },
  );

  test('a tag page imports the requested tag rather than latest', () async {
    release = _release(tag: 'v1.0');
    expect(await manager.importUrl('$_base/releases/tag/v1.0'), isTrue);
    expect(requests.first.path, '/repos/fixture/source/releases/tags/v1.0');
    expect(manager.sources.single.releaseSource!.tag, 'v1.0');
  });

  test('multiple initial assets require a concrete download URL', () async {
    release = _release(assets: [_asset('one.js'), _asset('two.js', id: 3)]);
    expect(await manager.importUrl('$_base/releases'), isFalse);
    expect(manager.error, contains('多个匹配'));
    expect(requests, hasLength(1));
    expect(manager.sources, isEmpty);
  });

  test(
    'a pinned asset checks, updates in place, and skips unchanged releases',
    () async {
      await manager.importUrl('$_base/releases/download/v1.0/source.js');
      final before = manager.sources.single;
      await manager.selectPlatform(before.id, LxPlatform.kg);
      downloaded = _script('2.0');
      expect(await manager.checkForUpdates(id: before.id), isTrue);
      final after = manager.sources.single;
      expect(after.id, before.id);
      expect(after.info['version'], '2.0');
      expect(after.platform, LxPlatform.kg);
      expect(after.releaseSource!.tag, 'v2.0');
      expect(manager.updateMessage(before.id), contains('1.0 → 2.0'));
      expect(
        await File.fromUri(root.uri.resolve('${before.digest}.js')).exists(),
        isFalse,
      );
      requests.clear();
      expect(await manager.checkForUpdates(), isTrue);
      expect(requests, hasLength(1));
      expect(manager.updateMessage(before.id), '已是最新版本。');
      expect((await store.load()).single.id, before.id);
    },
  );

  test('versioned asset names retain their family without selecting sibling scripts', () async {
    await manager.importUrl('$_base/releases/download/v1.0/source-v1.0.js');
    final id = manager.sources.single.id;
    release = _release(
      assets: [_asset('source-v2.0.js'), _asset('other-v2.0.js', id: 3)],
    );
    downloaded = _script('2.0');
    expect(await manager.checkForUpdates(), isTrue);
    expect(manager.sources.single.id, id);
    expect(
      requests.last.path,
      '/fixture/source/releases/download/v2.0/source-v2.0.js',
    );
  });

  test('same asset bytes can advance their tag without replacing playback or deleting the blob', () async {
    await manager.importUrl('$_base/releases/download/v1.0/source.js');
    final before = manager.sources.single;
    final resolver = registry.sources.last.resolver;
    expect(await manager.checkForUpdates(), isTrue);
    expect(manager.sources.single.releaseSource!.tag, 'v2.0');
    expect(manager.sources.single.version, before.version);
    expect(registry.sources.last.resolver, same(resolver));
    expect((await store.read(manager.sources.single)).digest, before.digest);
    expect(manager.updateMessage(before.id), contains('脚本内容未变化'));
  });

  test('reimporting a local blob by URL adds update tracking without interrupting playback', () async {
    await manager.import(downloaded);
    final before = manager.sources.single;
    final resolver = registry.sources.last.resolver;
    expect(
      await manager.importUrl('$_base/releases/download/v1.0/source.js'),
      isTrue,
    );
    expect(manager.sources.single.id, before.id);
    expect(manager.sources.single.releaseSource!.tag, 'v1.0');
    expect(registry.sources.last.resolver, same(resolver));
  });

  for (final failure in [
    'network',
    'missing',
    'ambiguous',
    'format',
    'probe',
    'identity',
    'pin',
    'older-script',
    'save',
  ]) {
    test(
      '$failure update failure leaves the old script, settings and registry usable',
      () async {
        await manager.importUrl('$_base/releases/download/v1.0/source.js');
        final id = manager.sources.single.id;
        await manager.selectPlatform(id, LxPlatform.kg);
        final before = manager.sources.single;
        downloaded = _script('2.0');
        switch (failure) {
          case 'network':
            networkFailure = const LxSourceRemoteError('HTTP 403');
          case 'missing':
            release = _release(assets: [_asset('different.js')]);
          case 'ambiguous':
            release = _release(
              assets: [_asset('source.js'), _asset('source.js', id: 3)],
            );
          case 'format':
            downloaded = utf8.encode('<html>error</html>');
          case 'probe':
            downloaded = _script('2.0', body: 'invalid');
          case 'identity':
            downloaded = _script('2.0', id: 'different-source');
          case 'pin':
            downloaded = _script('2.0', body: 'no-kg');
          case 'older-script':
            downloaded = _script('0.9');
          case 'save':
            failSave = true;
        }
        expect(await manager.checkForUpdates(id: id), isFalse);
        failSave = false;
        expect(manager.sources.single, same(before));
        expect(registry.contains(id), isTrue);
        expect((await store.load()).single.digest, before.digest);
        expect((await store.read(before)).bytes, _script('1.0'));
        expect(manager.updateMessage(id), contains('保留旧版'));
        expect(
          await root.list().where((f) => f.path.endsWith('.js')).length,
          1,
        );
      },
    );
  }

  test(
    'older latest tags do not downgrade a newer installed release',
    () async {
      downloaded = _script('3.0');
      await manager.importUrl('$_base/releases/download/v3.0/source.js');
      final before = manager.sources.single;
      requests.clear();
      expect(await manager.checkForUpdates(), isTrue);
      expect(requests, hasLength(1));
      expect(manager.sources.single, same(before));
    },
  );

  test(
    'automatic checks respect the persisted opt-out and disabled sources',
    () async {
      await manager.importUrl('$_base/releases/download/v1.0/source.js');
      final id = manager.sources.single.id;
      final resolver = registry.sources.last.resolver;
      await manager.setAutoUpdate(id, false);
      expect(registry.sources.last.resolver, same(resolver));
      expect((await store.load()).single.autoUpdate, isFalse);
      requests.clear();
      await manager.checkForUpdates(automatic: true);
      expect(requests, isEmpty);
      await manager.setAutoUpdate(id, true);
      await manager.configure(id, enable: false);
      await manager.checkForUpdates(automatic: true);
      expect(requests, isEmpty);
      downloaded = _script('2.0');
      expect(await manager.checkForUpdates(id: id), isTrue);
      expect(manager.sources.single.enabled, isFalse);
      expect(manager.sources.single.info['version'], '2.0');
    },
  );

  test(
    'closing the manager cancels an in-flight update before it can publish',
    () async {
      await manager.importUrl('$_base/releases/download/v1.0/source.js');
      final before = manager.sources.single;
      downloadGate = Completer<void>();
      downloaded = _script('2.0');
      final update = manager.checkForUpdates();
      while (requests.length < 3) {
        await Future<void>.delayed(Duration.zero);
      }
      manager.dispose();
      // Replace the disposed manager so tearDown owns only a live instance.
      manager = LxSourceManager(
        store: store,
        registry: registry,
        automaticUpdates: false,
      );
      expect(await update, isFalse);
      expect((await store.load()).single.digest, before.digest);
      downloadGate!.complete();
    },
  );

  test('startup schedules an automatic release update', () async {
    await manager.importUrl('$_base/releases/download/v1.0/source.js');
    final id = manager.sources.single.id;
    manager.dispose();
    final finished = Completer<void>();
    manager = LxSourceManager(
      store: store,
      registry: registry,
      sourceFetch:
          (uri, {required cancellation, required maximum, accept}) async {
            return uri.host == 'api.github.com'
                ? utf8.encode(jsonEncode(_release()))
                : _script('2.0');
          },
      run:
          (
            _, {
            required info,
            event,
            required onRequest,
            required cancellation,
          }) async => {
            'capabilities': {
              'sources': {
                'tx': {
                  'type': 'music',
                  'actions': ['musicUrl'],
                  'qualitys': ['128k'],
                },
              },
            },
          },
    );
    manager.addListener(() {
      if (!manager.busy &&
          manager.sources.any((s) => s.info['version'] == '2.0') &&
          !finished.isCompleted) {
        finished.complete();
      }
    });
    await manager.initialize();
    expect(manager.sources.single.id, id);
    await finished.future.timeout(const Duration(seconds: 6));
    expect(manager.sources.single.id, id);
    expect(manager.sources.single.info['version'], '2.0');
  });

  test('numeric and prerelease versions are compared without guessing arbitrary tags', () {
    expect(compareLxVersions('v1.10.0', '1.9'), greaterThan(0));
    expect(compareLxVersions('2026-12-31', '2026-12-30'), greaterThan(0));
    expect(compareLxVersions('1.0.0', '1.0'), 0);
    expect(compareLxVersions('1.0-beta.10', '1.0-beta.2'), greaterThan(0));
    expect(compareLxVersions('1.0', '1.0-beta'), greaterThan(0));
    expect(compareLxVersions('nightly', 'stable'), isNull);
  });
}
