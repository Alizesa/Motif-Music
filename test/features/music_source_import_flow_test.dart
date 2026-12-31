import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/settings/music_source_settings_page.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/lx/lx_source_manager.dart';
import 'package:motif/online/lx/lx_source_remote.dart';
import 'package:motif/online/lx/lx_source_store.dart';
import 'package:motif/settings/online_playback_settings_controller.dart';

import '../online/playback_fakes.dart';

Uint8List _script(String version) => utf8.encode(
  '/*\n * @name UI fixture\n * @id ui-fixture\n * @version $version\n'
  ' * @author Fixture author\n * @description Details only description\n */',
);

class _Fixture {
  _Fixture(this.root) {
    sources = MusicSourceRegistry(qq: FakePlaybackSource('qq'));
    store = LxSourceStore(() async => root);
    managed = LxSourceManager(
      store: store,
      registry: sources,
      automaticUpdates: false,
      sourceFetch:
          (uri, {required cancellation, required maximum, accept}) async {
            downloads++;
            if (uri.host == 'api.github.com') {
              throw const LxSourceRemoteError('HTTP 403');
            }
            return bytes;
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
                for (final p in ['tx', 'kg'])
                  p: {
                    'type': 'music',
                    'actions': ['musicUrl'],
                    'qualitys': ['128k'],
                  },
              },
            },
          },
    );
  }

  final Directory root;
  late final MusicSourceRegistry sources;
  late final LxSourceStore store;
  late final LxSourceManager managed;
  final settings = OnlinePlaybackSettingsController(
    MemoryPlaybackPreferencesStore(),
  );
  var bytes = _script('1.0');
  var downloads = 0;

  Widget get page => MaterialApp(
    home: MusicSourceSettingsPage(
      sources: sources,
      managed: managed,
      settings: settings,
    ),
  );

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    managed.dispose();
    settings.dispose();
    sources.close();
    await t.runAsync(() => root.delete(recursive: true));
  }
}

Future<void> _commit(
  WidgetTester t,
  LxSourceManager manager,
  Future<void> Function() action,
) async {
  var saved = false;
  void changed() {
    if (!manager.busy) saved = true;
  }

  manager.addListener(changed);
  try {
    await action();
    // Dialog continuations use the widget clock; file I/O uses the real clock.
    // Advance both until the user's action has committed or reported failure.
    for (var i = 0; !saved && i < 500; i++) {
      await t.pump(const Duration(milliseconds: 16));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    expect(saved, isTrue, reason: 'The source action did not finish');
  } finally {
    manager.removeListener(changed);
  }
  await t.pumpAndSettle();
}

void main() {
  testWidgets(
    'URL import can cancel, updates the existing row and opens settings in details',
    (t) async {
      final root = (await t.runAsync(
        () => Directory.systemTemp.createTemp('motif-source-flow-'),
      ))!;
      final fixture = _Fixture(root);
      try {
        await t.runAsync(() => fixture.managed.import(_script('1.0')));
        final id = fixture.managed.sources.single.id;
        await t.pumpWidget(fixture.page);
        await t.pumpAndSettle();
        expect(find.byType(SwitchListTile), findsNothing);
        expect(find.text('Details only description'), findsNothing);
        final network = find.text('网络导入');
        await t.ensureVisible(network);
        await t.tap(network);
        await t.pumpAndSettle();
        await t.tap(find.text('取消'));
        await t.pumpAndSettle();
        expect(fixture.downloads, 0);
        expect(t.takeException(), isNull);

        await t.tap(network);
        await t.pumpAndSettle();
        await t.enterText(
          find.byKey(const ValueKey('source-url')),
          'file:///fixture.js',
        );
        await _commit(t, fixture.managed, () => t.tap(find.text('导入')));
        expect(find.text('请输入有效的 HTTP 或 HTTPS 下载地址。'), findsOneWidget);
        expect(fixture.downloads, 0);

        fixture.bytes = _script('2.0');
        await t.tap(network);
        await t.pumpAndSettle();
        await t.enterText(
          find.byKey(const ValueKey('source-url')),
          'https://example.test/source.js',
        );
        await _commit(t, fixture.managed, () => t.tap(find.text('导入')));
        expect(fixture.managed.sources.single.id, id);
        expect(find.textContaining('1.0 → 2.0'), findsOneWidget);
        final row = find.byKey(ValueKey('source-$id'));
        expect(
          t.widget<ListTile>(row).subtitle,
          isA<Text>().having((w) => w.data, 'summary', contains('2.0')),
        );
        await t.ensureVisible(row);
        await t.tap(row);
        await t.pumpAndSettle();
        expect(find.text('音源详情'), findsOneWidget);
        expect(find.text('Fixture author'), findsOneWidget);
        expect(find.text('Details only description'), findsOneWidget);
        final enable = find.byKey(ValueKey('enable-$id'));
        await t.ensureVisible(enable);
        await _commit(t, fixture.managed, () => t.tap(enable));
        expect(fixture.managed.sources.single.enabled, isFalse);
        await t.tap(find.text('完成'));
        await t.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(
          t.widget<ListTile>(row).subtitle,
          isA<Text>().having((w) => w.data, 'summary', contains('已停用')),
        );
        expect(t.takeException(), isNull);
      } finally {
        await fixture.close(t);
      }
    },
  );

  testWidgets(
    'release details save auto-update preference, retain failures and allow network update and removal',
    (t) async {
      final root = (await t.runAsync(
        () => Directory.systemTemp.createTemp('motif-release-flow-'),
      ))!;
      final fixture = _Fixture(root);
      const origin =
          'https://github.com/fixture/source/releases/download/v1.0/source.js';
      try {
        await t.runAsync(() => fixture.managed.importUrl(origin));
        final id = fixture.managed.sources.single.id;
        await t.pumpWidget(fixture.page);
        await t.pumpAndSettle();
        final row = find.byKey(ValueKey('source-$id'));
        await t.ensureVisible(row);
        await t.tap(row);
        await t.pumpAndSettle();
        expect(find.text(origin), findsOneWidget);
        final auto = find.byKey(ValueKey('auto-update-$id'));
        await t.ensureVisible(auto);
        await _commit(t, fixture.managed, () => t.tap(auto));
        expect(
          (await t.runAsync(() => fixture.store.load()))!.single.autoUpdate,
          isFalse,
        );
        final check = find.text('检查更新').hitTestable();
        await t.ensureVisible(find.widgetWithText(TextButton, '检查更新').last);
        await _commit(t, fixture.managed, () => t.tap(check));
        expect(fixture.managed.sources.single.info['version'], '1.0');
        expect(find.textContaining('更新失败，保留旧版。'), findsOneWidget);

        final update = find.text('网络更新');
        await t.ensureVisible(update);
        await t.tap(update);
        await t.pumpAndSettle();
        final field = find.byKey(const ValueKey('source-url'));
        expect(t.widget<TextField>(field).controller!.text, origin);
        fixture.bytes = _script('2.0');
        await t.enterText(field, origin.replaceFirst('v1.0', 'v2.0'));
        await _commit(t, fixture.managed, () => t.tap(find.text('更新')));
        expect(find.text('音源详情'), findsOneWidget);
        expect(fixture.managed.sources.single.id, id);
        expect(fixture.managed.sources.single.info['version'], '2.0');
        expect(fixture.managed.sources.single.autoUpdate, isFalse);
        expect(find.textContaining('1.0 → 2.0'), findsWidgets);

        final remove = find.text('移除').hitTestable();
        await t.ensureVisible(find.widgetWithText(TextButton, '移除'));
        await t.tap(remove);
        await t.pumpAndSettle();
        await t.tap(find.text('取消'));
        await t.pumpAndSettle();
        expect(fixture.managed.sources, hasLength(1));
        await t.tap(remove);
        await t.pumpAndSettle();
        await _commit(
          t,
          fixture.managed,
          () => t.tap(find.text('移除').hitTestable().last),
        );
        expect(find.byType(AlertDialog), findsNothing);
        expect(fixture.managed.sources, isEmpty);
        expect(fixture.sources.contains(id), isFalse);
        expect((await t.runAsync(() => fixture.store.load()))!, isEmpty);
        expect(t.takeException(), isNull);
      } finally {
        await fixture.close(t);
      }
    },
  );
}
