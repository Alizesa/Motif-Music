import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/player/catalog_playback_button.dart';
import 'package:motif/features/search/catalog_detail_scaffold.dart';

ThemeData _theme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  return ThemeData(
    colorScheme: ColorScheme.fromSeed(
      seedColor: const Color(0xFF91C8B0),
      brightness: brightness,
      primary: dark ? null : const Color(0xFF14664D),
      surface: dark ? null : const Color(0xFFF3F7F4),
    ),
    scaffoldBackgroundColor: dark
        ? const Color(0xFF101311)
        : const Color(0xFFF3F7F4),
    useMaterial3: true,
  );
}

double _contrast(Color a, Color b) {
  final x = a.computeLuminance() + .05, y = b.computeLuminance() + .05;
  return x > y ? x / y : y / x;
}

Color _gradientAt(LinearGradient gradient, double fraction) {
  final stops = gradient.stops!;
  final t = fraction.clamp(0.0, 1.0);
  for (var i = 1; i < stops.length; i++) {
    if (t <= stops[i]) {
      return Color.lerp(
        gradient.colors[i - 1],
        gradient.colors[i],
        (t - stops[i - 1]) / (stops[i] - stops[i - 1]),
      )!;
    }
  }
  return gradient.colors.last;
}

void main() {
  for (final brightness in Brightness.values) {
    for (final (size, scale) in [
      (const Size(360, 800), 1.0),
      (const Size(390, 844), 2.5),
      (const Size(1440, 1000), 1.0),
    ]) {
      testWidgets(
        'catalog actions remain readable and tappable in $brightness at $size / $scale',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          addTearDown(tester.view.reset);
          var plays = 0, queues = 0;
          final theme = _theme(brightness);
          final actions = [
            CatalogPlaybackButton.play(onPressed: () => plays++),
            CatalogPlaybackButton.queue(onPressed: () => queues++),
          ];
          for (final hero in [true, false]) {
            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!,
                ),
                home: hero
                    ? CatalogDetailScaffold(
                        title: '歌手、专辑与歌单详情',
                        cover: null,
                        coverIcon: Icons.album_outlined,
                        metadata: const ['歌单', '205 首'],
                        subtitle: '真实曲目',
                        actions: actions,
                        slivers: [
                          SliverList.builder(
                            itemCount: 50,
                            itemBuilder: (_, i) =>
                                SizedBox(height: 56, child: Text('歌曲 $i')),
                          ),
                        ],
                      )
                    : Scaffold(
                        appBar: AppBar(title: const Text('每日推荐')),
                        body: SafeArea(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Wrap(
                              spacing: 12,
                              runSpacing: 10,
                              children: actions,
                            ),
                          ),
                        ),
                      ),
              ),
            );
            await tester.pumpAndSettle();
            final buttons = find.byType(TextButton);
            expect(buttons, findsNWidgets(2));
            for (final element in buttons.evaluate()) {
              final button = element.widget as TextButton;
              final target = find.byWidget(button);
              expect(target.hitTestable(), findsOneWidget);
              expect(tester.getSize(target).height, greaterThanOrEqualTo(48));
              final rect = tester.getRect(target);
              expect(rect.left, greaterThanOrEqualTo(0));
              expect(rect.right, lessThanOrEqualTo(size.width));
              final backgrounds = [theme.scaffoldBackgroundColor];
              if (hero) {
                final backdrop = find.byWidgetPredicate(
                  (widget) =>
                      widget is DecoratedBox &&
                      widget.decoration is BoxDecoration &&
                      (widget.decoration as BoxDecoration).gradient
                          is LinearGradient,
                );
                expect(backdrop, findsOneWidget);
                final bounds = tester.getRect(backdrop);
                final gradient =
                    (tester.widget<DecoratedBox>(backdrop).decoration
                                as BoxDecoration)
                            .gradient!
                        as LinearGradient;
                for (final y in [rect.top, rect.center.dy, rect.bottom]) {
                  backgrounds.add(
                    _gradientAt(gradient, (y - bounds.top) / bounds.height),
                  );
                }
              }
              final style = button.style!;
              for (final background in backgrounds) {
                final fill = Color.alphaBlend(
                  style.backgroundColor!.resolve({})!,
                  background,
                );
                final ink = Color.alphaBlend(
                  style.foregroundColor!.resolve({})!,
                  fill,
                );
                expect(
                  _contrast(ink, fill),
                  greaterThanOrEqualTo(4.5),
                  reason: 'ink=$ink fill=$fill',
                );
              }
            }
            await tester.tap(find.text('播放全部'));
            await tester.tap(find.text('加入队列'));
            expect(tester.takeException(), isNull);
            if (hero) {
              final header = tester.widget<SliverPersistentHeader>(
                find.byType(SliverPersistentHeader),
              );
              expect(header.pinned, isTrue);
              expect(
                tester.getSize(find.byType(CustomScrollView)).width,
                lessThanOrEqualTo(900),
              );
              await tester.drag(
                find.byType(CustomScrollView),
                const Offset(0, -1000),
              );
              await tester.pumpAndSettle();
              expect(find.text('播放全部').hitTestable(), findsNothing);
              expect(find.text('加入队列').hitTestable(), findsNothing);
              expect(tester.takeException(), isNull);
            }
          }
          expect(plays, 2);
          expect(queues, 2);
        },
      );
    }

    testWidgets('disabled actions cannot fire in $brightness', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(brightness),
          home: const Scaffold(
            body: Wrap(
              children: [
                CatalogPlaybackButton.play(onPressed: null),
                CatalogPlaybackButton.queue(onPressed: null),
              ],
            ),
          ),
        ),
      );
      final buttons = find.byType(TextButton);
      expect(buttons, findsNWidgets(2));
      for (final button in tester.widgetList<TextButton>(buttons)) {
        expect(button.enabled, isFalse);
      }
      await tester.tap(find.text('播放全部'));
      await tester.tap(find.text('加入队列'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
