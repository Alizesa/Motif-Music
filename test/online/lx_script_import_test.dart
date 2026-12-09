import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/lx/lx_native_worker.dart' show pickAndroidLxScript;
import 'package:motif/online/lx/lx_script_file.dart' show LxScriptFileError;
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_store.dart';

import 'playback_fakes.dart';

const _max = 8 * 1024 * 1024;
Uint8List _script(int size) {
  final header = utf8.encode('/*!\n * @name 大音源\n */\n/*');
  const tail =
      '*/\nlx.send("inited",{sources:{tx:{type:"music",actions:["musicUrl"],qualitys:["128k"]}}});';
  return Uint8List(size)
    ..fillRange(0, size, 32)
    ..setAll(0, header)
    ..setAll(size - tail.length, tail.codeUnits);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('empty input and a provider read failure are not oversize', () async {
    await expectLater(
      readLxScript(const Stream.empty()),
      throwsA(LxScriptFileError.empty),
    );
    final error = FileSystemException('fixture');
    await expectLater(readLxScript(Stream.error(error)), throwsA(same(error)));
  });
  test('Android picker maps size, extension, empty and read errors separately; cancel is silent', () async {
    const channel = MethodChannel('motif/lx_fixture');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    String? failure;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickScript');
      if (failure case final code?) throw PlatformException(code: code);
      return null;
    });
    expect(await pickAndroidLxScript(), isNull);
    for (final (code, reason) in [
      ('pick-too-large', LxScriptFileError.tooLarge),
      ('pick-not-js', LxScriptFileError.wrongExtension),
      ('pick-empty', LxScriptFileError.empty),
      ('pick-unreadable', LxScriptFileError.unreadable),
    ]) {
      failure = code;
      await expectLater(pickAndroidLxScript(), throwsA(reason));
      expect(
        reason.message.contains('8 MiB'),
        reason == LxScriptFileError.tooLarge,
      );
    }
  });
  test('stream chunks may be reused by the file provider', () async {
    final buffer = Uint8List.fromList([1, 2]);
    Stream<Uint8List> chunks() async* {
      yield buffer;
      buffer.setAll(0, [3, 4]);
      yield buffer;
    }

    expect(await readLxScript(chunks()), [1, 2, 3, 4]);
  });
  for (final size in [768 * 1024 + 1, _max]) {
    test('a $size byte JS stream preserves its full UTF-8 document', () async {
      final original = _script(size);
      final read = await readLxScript(
        Stream.fromIterable([
          for (var i = 0; i < size; i += 32768)
            Uint8List.sublistView(original, i, (i + 32768).clamp(0, size)),
        ]),
      );
      expect(read.length, size);
      expect(sha256.convert(read), sha256.convert(original));
      expect(LxScriptDocument.parse(read).info['name'], '大音源');
    });
  }
  test('rejects one byte over the cap without consuming the rest', () async {
    var drained = false;
    Stream<List<int>> input() async* {
      yield Uint8List(_max);
      yield [0];
      drained = true;
      yield [1];
    }

    await expectLater(
      readLxScript(input()),
      throwsA(LxScriptFileError.tooLarge),
    );
    expect(drained, isFalse);
  });
  test(
    'large replacement survives restart and failed replacement preserves it',
    () async {
      final root = await Directory.systemTemp.createTemp('motif-script-cap-');
      final registry = MusicSourceRegistry(qq: FakePlaybackSource('qq'));
      final store = LxSourceStore(() async => root);
      final sizes = <int>[];
      final manager = LxSourceManager(
        store: store,
        registry: registry,
        run:
            (
              bytes, {
              required info,
              event,
              required onRequest,
              required cancellation,
            }) async {
              sizes.add(bytes.length);
              expect(info['name'], '大音源');
              expect(bytes.last, 59);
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
        expect(await manager.import(_script(512)), isTrue);
        final id = manager.sources.single.id;
        final large = _script(_max);
        final hash = sha256.convert(large).toString();
        expect(await manager.import(large, replaceId: id), isTrue);
        expect(sizes, [512, _max]);
        expect(await manager.import(_script(_max + 1), replaceId: id), isFalse);
        expect(manager.error, contains('8 MiB'));
        expect(sizes, [512, _max]);
        final restarted = LxSourceStore(() async => root);
        final current = (await restarted.load()).single;
        expect(current.id, id);
        expect(current.version, 2);
        expect(current.enabled, isTrue);
        expect(current.digest, hash);
        expect(registry.contains(id), isTrue);
        final document = await restarted.read(current);
        expect(document.bytes.length, _max);
        expect(sha256.convert(document.bytes).toString(), hash);
        // Non-UTF-8 at the *end* cannot pass a header-only validation.
        large[large.length - 1] = 255;
        expect(await manager.import(large, replaceId: id), isFalse);
        expect(sizes, [512, _max]);
        expect(manager.error, '脚本格式有误。');
        expect((await restarted.load()).single.digest, hash);
        // A valid UTF-8 blob of the same size must still match its digest.
        final file = File.fromUri(root.uri.resolve('$hash.js'));
        document.bytes[document.bytes.length - 1] = 32;
        await file.writeAsBytes(document.bytes, flush: true);
        await expectLater(restarted.read(current), throwsFormatException);
      } finally {
        manager.dispose();
        registry.close();
        await for (final file in root.list()) {
          await file.delete();
        }
        await root.delete();
      }
    },
  );
}
