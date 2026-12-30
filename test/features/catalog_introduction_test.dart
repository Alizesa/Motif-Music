import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/search/catalog_detail_scaffold.dart';

void main() {
  Future<void> mount(
    WidgetTester tester,
    String? description, {
    Size size = const Size(390, 844),
    double scale = 1,
    Brightness brightness = Brightness.light,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: CatalogDetailScaffold(
          title: '详情页',
          cover: null,
          coverIcon: Icons.album_outlined,
          description: description,
          slivers: [
            SliverList.builder(
              itemCount: 50,
              itemBuilder: (_, index) =>
                  SizedBox(height: 56, child: Text('歌曲 $index')),
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('empty descriptions leave no introduction or toggle', (
    tester,
  ) async {
    await mount(tester, ' \n ');
    expect(find.byKey(const ValueKey('catalog-introduction')), findsNothing);
    expect(
      find.byKey(const ValueKey('catalog-introduction-toggle')),
      findsNothing,
    );
    expect(find.text('歌曲 0'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('short prose is readable without an expansion control', (
    tester,
  ) async {
    await mount(tester, '简短的真实简介。');
    expect(find.text('简短的真实简介。'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('catalog-introduction-toggle')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  for (final (size, scale, brightness) in [
    (const Size(360, 800), 1.0, Brightness.light),
    (const Size(390, 844), 2.5, Brightness.dark),
    (const Size(1440, 1000), 1.0, Brightness.dark),
  ]) {
    testWidgets('long prose expands in scroll flow at $size and scale $scale', (
      tester,
    ) async {
      await mount(
        tester,
        List.filled(12, '这是真实简介中的一个段落，需要完整阅读。').join('\n'),
        size: size,
        scale: scale,
        brightness: brightness,
      );
      final text = find.byKey(const ValueKey('catalog-introduction-text'));
      final toggle = find.byKey(const ValueKey('catalog-introduction-toggle'));
      final header = tester.widget<SliverPersistentHeader>(
        find.byType(SliverPersistentHeader),
      );
      final initialExtent = header.delegate.maxExtent;
      expect(tester.widget<Text>(text).maxLines, 2);
      expect(
        tester.getSize(find.byType(CustomScrollView)).width,
        lessThanOrEqualTo(900),
      );
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(text).maxLines, isNull);
      expect(
        tester
            .widget<SliverPersistentHeader>(find.byType(SliverPersistentHeader))
            .delegate
            .maxExtent,
        initialExtent,
      );
      expect(find.text('收起'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.scrollUntilVisible(toggle, 250, maxScrolls: 60);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(text, -250, maxScrolls: 60);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(text).maxLines, 2);
      expect(tester.takeException(), isNull);
      final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
