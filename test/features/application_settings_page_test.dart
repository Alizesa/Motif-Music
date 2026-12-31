import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/settings/application_settings_page.dart';

void main() {
  for (final brightness in Brightness.values) {
    for (final (size, platform, scale) in [
      (const Size(320, 700), TargetPlatform.android, 1.8),
      (const Size(390, 844), TargetPlatform.android, 1.0),
      (const Size(1440, 900), TargetPlatform.windows, 1.2),
    ]) {
      testWidgets(
        'all settings remain reachable at ${size.width} in ${brightness.name} theme',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final opened = <String>[];
          var mode = brightness == Brightness.dark
              ? ThemeMode.dark
              : ThemeMode.light;
          ThemeData theme(Brightness brightness) => ThemeData(
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF91C8B0),
              brightness: brightness,
            ),
            platform: platform,
          );
          await tester.pumpWidget(
            StatefulBuilder(
              builder: (context, setState) => MaterialApp(
                theme: theme(Brightness.light),
                darkTheme: theme(Brightness.dark),
                themeMode: mode,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!,
                ),
                home: ApplicationSettingsPage(
                  onThemeChanged: (value) => setState(() => mode = value),
                  onOpenQuality: () => opened.add('播放设置'),
                  onOpenDesktopLyrics: () => opened.add('桌面歌词'),
                  onOpenSources: () => opened.add('音源管理'),
                  onOpenAudioTest: () => opened.add('音频测试'),
                  onOpenDiagnostics: () => opened.add('调试与诊断'),
                ),
              ),
            ),
          );
          final toggle = find.byType(SwitchListTile);
          expect(
            tester.widget<SwitchListTile>(toggle).value,
            brightness == Brightness.dark,
          );
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(
            Theme.of(tester.element(toggle)).brightness,
            brightness == Brightness.dark ? Brightness.light : Brightness.dark,
          );
          for (final title in ['播放设置', '音源管理', '桌面歌词', '音频测试', '调试与诊断']) {
            final entry = find.widgetWithText(ListTile, title);
            await tester.scrollUntilVisible(entry, 180);
            await tester.pumpAndSettle();
            final rect = tester.getRect(entry);
            expect(rect.left, greaterThanOrEqualTo(0));
            expect(rect.right, lessThanOrEqualTo(size.width));
            expect(rect.height, greaterThanOrEqualTo(48));
            await tester.tap(entry);
            await tester.pumpAndSettle();
            expect(opened.last, title);
          }
          expect(opened, hasLength(5));
          expect(find.text('播放音质设置'), findsNothing);
          expect(find.text('播放音质'), findsNothing);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
