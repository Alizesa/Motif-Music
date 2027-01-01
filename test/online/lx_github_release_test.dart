import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/playback_source.dart';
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
  Completer<void>? transferGate;
  late Completer<void> transferStarted;
  PcmCancellation? transferWork;
  Completer<void>? detailGate;
  late Completer<void> detailStarted;
  late List<String> resolvedVersions;
  Completer<void>? saveGate;
  late Completer<void> saveStarted;
  Completer<void>? cleanupGate;
  late Completer<void> cleanupStarted;
  var cleanupRequests = 0;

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
    transferGate = null;
    transferStarted = Completer<void>();
    transferWork = null;
    detailGate = null;
    detailStarted = Completer<void>();
    resolvedVersions = [];
    saveGate = null;
    saveStarted = Completer<void>();
    cleanupGate = null;
    cleanupStarted = Completer<void>();
    cleanupRequests = 0;
    store = LxSourceStore(() async {
      if (cleanupGate case final gate?) {
        cleanupRequests++;
        if (!cleanupStarted.isCompleted) cleanupStarted.complete();
        await gate.future;
      }
      if ((failSave || saveGate != null) && ++directoryCalls == 2) {
        if (failSave) throw const FileSystemException('fixture save');
        saveStarted.complete();
        await saveGate!.future;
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
              if (uri.pathSegments.contains('tags') &&
                  uri.pathSegments.last != release['tag_name']) {
                return utf8.encode(
                  jsonEncode(_release(tag: uri.pathSegments.last)),
                );
              }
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
            if (event != null) {
              resolvedVersions.add(info['version']!);
              return {
                'url': 'https://audio.example.test/${info['version']}.mp3',
              };
            }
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
      publicDetail: (_, {required songType}) async {
        if (!detailStarted.isCompleted) detailStarted.complete();
        if (detailGate != null) await detailGate!.future;
        return playbackTrack(1);
      },
      open: (_, _, _) async => _Input(),
      download: (_, work, write, onTotal) async {
        transferWork = work;
        if (!transferStarted.isCompleted) transferStarted.complete();
        if (transferGate != null) await work.until(transferGate!.future);
        work.check();
        onTotal(4);
        await write(Uint8List.fromList([1, 2, 3, 4]));
        return 'mp3';
      },
    );
  });

  tearDown(() async {
    manager.dispose();
    registry.close();
    await store.urls.flush();
    await root.delete(recursive: true);
  });

  Future<void> waitForActivation(Object resolver) async {
    final activated = Completer<void>();
    void changed() {
      if (registry.sources.last.resolver != resolver &&
          registry.sources.last.id != 'qq' &&
          !activated.isCompleted) {
        activated.complete();
      }
    }

    registry.changes.addListener(changed);
    try {
      changed();
      await activated.future.timeout(const Duration(seconds: 2));
    } finally {
      registry.changes.removeListener(changed);
    }
  }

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
    release = _release(
      tag: 'v1.0',
      assets: [_asset('source-v1.0.js', tag: 'v1.0')],
    );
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

  for (final sameBytes in [false, true]) {
    test(
      'a plain URL clears GitHub tracking with ${sameBytes ? 'identical' : 'new'} bytes',
      () async {
        await manager.importUrl('$_base/releases/download/v1.0/source.js');
        final before = manager.sources.single;
        final resolver = registry.sources.last.resolver;
        await manager.setAutoUpdate(before.id, false);
        if (!sameBytes) downloaded = _script('2.0');
        final origin = Uri.parse('https://example.test/source.js');
        expect(
          await manager.importUrl(origin.toString(), replaceId: before.id),
          isTrue,
        );
        final after = manager.sources.single;
        expect(after.id, before.id);
        expect(after.origin, origin);
        expect(after.github, isNull);
        expect(after.releaseSource, isNull);
        expect(after.autoUpdate, isFalse);
        final saved = (await store.load()).single;
        expect(saved.origin, origin);
        expect(saved.github, isNull);
        expect(saved.releaseSource, isNull);
        if (sameBytes) expect(registry.sources.last.resolver, same(resolver));
        await manager.setAutoUpdate(before.id, true);
        requests.clear();
        expect(await manager.checkForUpdates(automatic: true), isTrue);
        expect(requests, isEmpty);
      },
    );
  }

  test('local replacement retains remote tracking and its opt-out', () async {
    await manager.importUrl('$_base/releases/latest');
    final before = manager.sources.single;
    await manager.setAutoUpdate(before.id, false);
    expect(await manager.import(_script('2.0')), isTrue);
    final after = (await store.load()).single;
    expect(after.origin, before.origin);
    expect(after.github!.assetId, before.github!.assetId);
    expect(after.autoUpdate, isFalse);
  });

  test(
    'direct asset imports remember IDs and detect replacements within one tag',
    () async {
      release = _release(
        tag: 'v1.0',
        assets: [_asset('source.js', tag: 'v1.0', id: 1)],
      );
      expect(
        await manager.importUrl('$_base/releases/download/v1.0/source.js'),
        isTrue,
      );
      final before = manager.sources.single;
      expect(before.github!.assetId, 1);
      expect((await store.load()).single.github!.assetId, 1);
      requests.clear();
      expect(await manager.checkForUpdates(), isTrue);
      expect(requests, hasLength(1));
      release = _release(
        tag: 'v1.0',
        assets: [_asset('source.js', tag: 'v1.0', id: 3)],
      );
      downloaded = _script('1.0', body: '// replaced asset');
      expect(await manager.checkForUpdates(), isTrue);
      expect(manager.sources.single.id, before.id);
      expect(manager.sources.single.digest, isNot(before.digest));
      expect(manager.sources.single.github!.assetId, 3);
      expect((await store.load()).single.github!.assetId, 3);
    },
  );

  test('legacy assets without IDs download once before reporting the same tag current', () async {
    await manager.importUrl('$_base/releases/download/v2.0/source.js');
    final before = manager.sources.single;
    final manifest = File.fromUri(root.uri.resolve('sources.json'));
    final json = jsonDecode(await manifest.readAsString()) as Map;
    ((json['sources'] as List).single['github'] as Map).remove('assetId');
    await manifest.writeAsString(jsonEncode(json));
    manager.dispose();
    manager = LxSourceManager(
      store: store,
      registry: registry,
      automaticUpdates: false,
      sourceFetch:
          (uri, {required cancellation, required maximum, accept}) async {
            requests.add(uri);
            return uri.host == 'api.github.com'
                ? utf8.encode(jsonEncode(release))
                : downloaded;
          },
    );
    await manager.initialize();
    final resolver = registry.sources.last.resolver;
    requests.clear();
    expect(await manager.checkForUpdates(), isTrue);
    expect(requests, hasLength(2));
    expect(manager.sources.single.digest, before.digest);
    expect(manager.sources.single.github!.assetId, 2);
    expect(registry.sources.last.resolver, same(resolver));
    requests.clear();
    expect(await manager.checkForUpdates(), isTrue);
    expect(requests, hasLength(1));
  });

  for (final automatic in [false, true]) {
    test(
      '${automatic ? 'automatic' : 'manual'} updates wait for both playback and download leases',
      () async {
        await manager.importUrl('$_base/releases/download/v1.0/source.js');
        final before = manager.sources.single;
        final resolver = registry.sources.last.resolver;
        final stream = await registry.resolve(
          playbackTrack(1),
          OnlineQuality.standard,
          preferredSourceId: before.id,
        ) as ControlledOnlineStream;
        transferGate = Completer<void>();
        final bytes = <int>[];
        final pending = registry.download(
          before.id,
          playbackTrack(2),
          OnlineQuality.standard,
          cancellation: PcmCancellation(),
          write: (chunk) async => bytes.addAll(chunk),
          onTotal: (_) {},
        );
        await transferStarted.future;
        downloaded = _script('2.0');
        expect(await manager.checkForUpdates(automatic: automatic), isTrue);
        expect(manager.sources.single.info['version'], '2.0');
        expect((await store.load()).single.info['version'], '2.0');
        expect(stream.owner.cancelled, isFalse);
        expect(transferWork!.cancelled, isFalse);
        expect(registry.sources.last.resolver, same(resolver));
        expect((await store.read(before)).digest, before.digest);
        stream.input.close();
        await Future<void>.delayed(Duration.zero);
        expect(registry.sources.last.resolver, same(resolver));
        transferGate!.complete();
        expect(await pending, 'mp3');
        expect(bytes, [1, 2, 3, 4]);
        await waitForActivation(resolver);
        final next = await registry.resolve(
          playbackTrack(3),
          OnlineQuality.standard,
          preferredSourceId: before.id,
        ) as ControlledOnlineStream;
        expect(resolvedVersions.last, '2.0');
        next.input.close();
      },
    );
  }

  test(
    'an update retains the old blob while playback is still preparing metadata',
    () async {
      await manager.importUrl('$_base/releases/download/v1.0/source.js');
      final before = manager.sources.single;
      detailGate = Completer<void>();
      final pending = registry.resolve(
        playbackTrack(1),
        OnlineQuality.standard,
        preferredSourceId: before.id,
      );
      await detailStarted.future;
      downloaded = _script('2.0');
      expect(await manager.checkForUpdates(automatic: true), isTrue);
      expect((await store.read(before)).digest, before.digest);
      detailGate!.complete();
      final stream = await pending as ControlledOnlineStream;
      expect(stream.owner.cancelled, isFalse);
      expect(resolvedVersions, ['1.0']);
      stream.input.close();
    },
  );

  test(
    'a replaced same-tag asset with identical bytes only synchronizes its ID',
    () async {
      await manager.importUrl('$_base/releases/download/v2.0/source.js');
      final before = manager.sources.single;
      final resolver = registry.sources.last.resolver;
      release = _release(assets: [_asset('source.js', id: 3)]);
      expect(await manager.checkForUpdates(), isTrue);
      expect(manager.sources.single.github!.assetId, 3);
      expect((await store.load()).single.github!.assetId, 3);
      expect(manager.sources.single.version, before.version);
      expect(registry.sources.last.resolver, same(resolver));
      expect((await store.read(before)).digest, before.digest);
      requests.clear();
      expect(await manager.checkForUpdates(), isTrue);
      expect(requests, hasLength(1));
    },
  );

  test(
    'playback started during an update save keeps the old generation',
    () async {
      await manager.importUrl('$_base/releases/download/v1.0/source.js');
      final before = manager.sources.single;
      final resolver = registry.sources.last.resolver;
      saveGate = Completer<void>();
      downloaded = _script('2.0');
      final update = manager.checkForUpdates(automatic: true);
      await saveStarted.future;
      final stream = await registry.resolve(
        playbackTrack(1),
        OnlineQuality.standard,
        preferredSourceId: before.id,
      ) as ControlledOnlineStream;
      saveGate!.complete();
      expect(await update, isTrue);
      expect(stream.owner.cancelled, isFalse);
      expect(registry.sources.last.resolver, same(resolver));
      expect((await store.read(before)).digest, before.digest);
      stream.input.close();
      await waitForActivation(resolver);
    },
  );

  test(
    'an update save failure keeps the active registration and playback',
    () async {
      await manager.importUrl('$_base/releases/download/v1.0/source.js');
      final before = manager.sources.single;
      final resolver = registry.sources.last.resolver;
      final stream = await registry.resolve(
        playbackTrack(1),
        OnlineQuality.standard,
        preferredSourceId: before.id,
      ) as ControlledOnlineStream;
      downloaded = _script('2.0');
      failSave = true;
      expect(await manager.checkForUpdates(automatic: true), isFalse);
      failSave = false;
      expect(manager.sources.single, same(before));
      expect(stream.owner.cancelled, isFalse);
      expect(registry.sources.last.resolver, same(resolver));
      expect((await store.read(before)).digest, before.digest);
      stream.input.close();
    },
  );

  for (final action in ['idle', 'disable', 'remove']) {
    test('successive updates retain active bytes until $action', () async {
      await manager.importUrl('$_base/releases/download/v1.0/source.js');
      final before = manager.sources.single;
      final resolver = registry.sources.last.resolver;
      final stream = await registry.resolve(
        playbackTrack(1),
        OnlineQuality.standard,
        preferredSourceId: before.id,
      ) as ControlledOnlineStream;
      downloaded = _script('2.0');
      expect(await manager.checkForUpdates(automatic: true), isTrue);
      final middle = manager.sources.single;
      downloaded = _script('3.0');
      release = _release(tag: 'v3.0');
      expect(await manager.checkForUpdates(automatic: true), isTrue);
      expect(stream.owner.cancelled, isFalse);
      expect(registry.sources.last.resolver, same(resolver));
      expect((await store.read(before)).digest, before.digest);
      expect(
        await File.fromUri(root.uri.resolve('${middle.digest}.js')).exists(),
        isFalse,
      );
      switch (action) {
        case 'idle':
          stream.input.close();
          await waitForActivation(resolver);
          final next = await registry.resolve(
            playbackTrack(2),
            OnlineQuality.standard,
            preferredSourceId: before.id,
          ) as ControlledOnlineStream;
          expect(resolvedVersions.last, '3.0');
          next.input.close();
          expect(
            await File.fromUri(root.uri.resolve('${before.digest}.js'))
                .exists(),
            isFalse,
          );
        case 'disable':
          expect(await manager.configure(before.id, enable: false), isTrue);
          expect(stream.owner.cancelled, isTrue);
          stream.input.close();
          expect(
            await File.fromUri(root.uri.resolve('${before.digest}.js'))
                .exists(),
            isFalse,
          );
        case 'remove':
          expect(await manager.remove(before.id), isTrue);
          expect(stream.owner.cancelled, isTrue);
          stream.input.close();
          expect(
            await root.list().where((f) => f.path.endsWith('.js')).length,
            0,
          );
      }
    });
  }

  test(
    'reimporting retired bytes waits for cleanup before writing the blob',
    () async {
      await manager.importUrl('$_base/releases/download/v1.0/source.js');
      final before = manager.sources.single;
      final stream = await registry.resolve(
        playbackTrack(1),
        OnlineQuality.standard,
        preferredSourceId: before.id,
      ) as ControlledOnlineStream;
      downloaded = _script('2.0');
      expect(await manager.checkForUpdates(automatic: true), isTrue);
      cleanupGate = Completer<void>();
      stream.input.close();
      await cleanupStarted.future;
      final reimport = manager.import(_script('1.0'), replaceId: before.id);
      await Future<void>.delayed(Duration.zero);
      final requestsWhileCleaning = cleanupRequests;
      cleanupGate!.complete();
      expect(await reimport, isTrue);
      expect(requestsWhileCleaning, 1);
      expect(manager.sources.single.digest, before.digest);
      expect((await store.read(manager.sources.single)).digest, before.digest);
      expect((await store.load()).single.digest, before.digest);
    },
  );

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
      requests.clear();
      downloadGate = Completer<void>();
      downloaded = _script('2.0');
      final update = manager.checkForUpdates();
      while (requests.length < 2) {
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

final class _Input implements ControlledPcmInput {
  @override
  int get channels => 2;
  @override
  int get frames => 32000;
  @override
  int get sampleRate => 16000;
  @override
  bool get seekable => true;
  @override
  void close() {}
  @override
  Future<ControlledPcmRead> openAt(int frame, PcmCancellation cancellation) =>
      throw UnimplementedError();
}
