import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_store.dart';

import 'playback_fakes.dart';

Uint8List _script({
  String name = 'Fixture',
  String version = '1.0',
  String? id,
  String? author,
  String body = '',
}) => utf8.encode(
  [
    '/*',
    ' * @name $name',
    ' * @version $version',
    if (id != null) ' * @id $id',
    if (author != null) ' * @author $author',
    ' */',
    body,
  ].join('\n'),
);

void main() {
  late Directory root;
  late LxSourceStore store;
  late MusicSourceRegistry registry;
  late LxSourceManager manager;
  late Uint8List download;
  var failSave = false;
  var directoryCalls = 0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('motif-source-identity-');
    failSave = false;
    directoryCalls = 0;
    store = LxSourceStore(() async {
      if (failSave && ++directoryCalls == 2) {
        throw const FileSystemException('save fixture');
      }
      return root;
    });
    registry = MusicSourceRegistry(qq: FakePlaybackSource('qq'));
    download = _script();
    manager = LxSourceManager(
      store: store,
      registry: registry,
      sourceFetch: (
        _, {
        required cancellation,
        required maximum,
        accept,
      }) async => download,
      run:
          (
            bytes, {
            required info,
            event,
            required onRequest,
            required cancellation,
          }) async => utf8.decode(bytes).contains('invalid')
          ? {'error': 'fixture'}
          : {
              'capabilities': {
                'sources': {
                  for (final platform in ['tx', 'kg'])
                    platform: {
                      'type': 'music',
                      'actions': ['musicUrl'],
                      'qualitys': ['128k'],
                    },
                },
              },
            },
    );
  });

  tearDown(() async {
    manager.dispose();
    registry.close();
    await root.delete(recursive: true);
  });

  test(
    'a same-name import updates in place and preserves disabled state and pin',
    () async {
      expect(await manager.import(_script()), isTrue);
      final id = manager.sources.single.id;
      await manager.selectPlatform(id, LxPlatform.kg);
      await manager.configure(id, enable: false);
      final revision = manager.sources.single.version;
      expect(await manager.import(_script(version: '2.0')), isTrue);
      final source = manager.sources.single;
      expect(source.id, id);
      expect(source.version, revision + 1);
      expect(source.enabled, isFalse);
      expect(source.platform, LxPlatform.kg);
      expect(manager.notice, contains('1.0 → 2.0'));
      expect(registry.contains(id), isFalse);
      final restored = (await store.load()).single;
      expect(restored.id, id);
      expect(restored.info['version'], '2.0');
      expect(restored.identity['name'], 'Fixture');
      expect(restored.enabled, isFalse);
    },
  );

  test('explicit IDs survive a rename and distinguish equal names', () async {
    await manager.import(_script(id: 'fixture-a'));
    final id = manager.sources.single.id;
    expect(
      await manager.import(
        _script(name: 'Renamed', id: 'fixture-a', version: '2.0'),
      ),
      isTrue,
    );
    expect(manager.sources.single.id, id);
    expect(
      await manager.import(_script(name: 'Renamed', id: 'fixture-b')),
      isTrue,
    );
    expect(manager.sources, hasLength(2));
  });

  test('the persisted origin identifies a source whose name changes', () async {
    const origin = 'https://example.test/source.js';
    expect(await manager.importUrl(origin), isTrue);
    final id = manager.sources.single.id;
    download = _script(name: 'New name', version: '2.0');
    expect(await manager.importUrl(origin), isTrue);
    expect(manager.sources.single.id, id);
    expect((await store.load()).single.origin.toString(), origin);
  });

  test('matching uses complete names before display truncation', () async {
    final prefix = List.filled(300, 'A').join();
    await manager.import(_script(name: '${prefix}One'));
    final id = manager.sources.single.id;
    await manager.import(_script(name: '${prefix}Two'));
    expect(manager.sources, hasLength(2));
    await manager.import(_script(name: '${prefix}One', version: '2.0'));
    expect(manager.sources, hasLength(2));
    expect(manager.sources.first.id, id);
    expect(manager.sources.first.info['version'], '2.0');
  });

  test('ambiguous names do not overwrite either author', () async {
    await manager.import(_script(author: 'One'));
    await manager.import(_script(author: 'Two'));
    final before = [...manager.sources];
    expect(await manager.import(_script(version: '2.0')), isFalse);
    expect(manager.error, contains('多个同源'));
    expect(manager.sources, before);
  });

  test(
    'identical content remains a no-op and same-version changes are reported',
    () async {
      await manager.import(_script());
      final before = manager.sources.single;
      expect(await manager.import(_script()), isFalse);
      expect(manager.sources.single, same(before));
      expect(await manager.import(_script(body: '// changed')), isTrue);
      expect(manager.sources.single.id, before.id);
      expect(manager.notice, contains('脚本内容（1.0）'));
    },
  );

  for (final diskFailure in [false, true]) {
    test(
      'a ${diskFailure ? 'save' : 'probe'} failure preserves the installed source',
      () async {
        await manager.import(_script());
        final before = manager.sources.single;
        failSave = diskFailure;
        expect(
          await manager.import(
            _script(version: '2.0', body: diskFailure ? '' : 'invalid'),
          ),
          isFalse,
        );
        failSave = false;
        expect(manager.sources.single, same(before));
        expect(registry.contains(before.id), isTrue);
        expect((await store.load()).single.digest, before.digest);
        expect((await store.read(before)).bytes, _script());
        expect(
          await root.list().where((f) => f.path.endsWith('.js')).length,
          1,
        );
      },
    );
  }

  test(
    'an existing source can update when the source count is at the limit',
    () async {
      for (var i = 0; i < lxSourceCountLimit; i++) {
        expect(await manager.import(_script(name: 'Source $i')), isTrue);
      }
      final id = manager.sources.first.id;
      expect(
        await manager.import(_script(name: 'Source 0', version: '2.0')),
        isTrue,
      );
      expect(manager.sources, hasLength(lxSourceCountLimit));
      expect(manager.sources.first.id, id);
      expect(await manager.import(_script(name: 'One more')), isFalse);
    },
  );
}
