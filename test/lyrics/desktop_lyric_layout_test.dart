import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/lyrics/desktop/desktop_lyric_layout.dart';
import 'package:motif/lyrics/desktop/desktop_lyric_settings.dart';
import 'package:motif/lyrics/desktop/vertical_lyric_runs.dart';
import 'package:motif/lyrics/timed_lyrics.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const display = (width: 800, height: 600, scale: 1.0);
  test(
    'vertical runs match LX phrase, fullwidth punctuation and bracket rules',
    () {
      List<String> cells(String text) =>
          verticalLyricRuns(text)
              .map((r) => '${r.sideways ? "R" : "U"}:${r.text}')
              .toList();
      expect(cells('天S.O.S / Hello, world!海'), [
        'U:天',
        'R:S.O.S / Hello, world!',
        'U:海',
      ]);
      expect(cells('ＡＢ１２，９！...【】…﹁'), [
        'R:ＡＢ１２',
        'U:，',
        'R:９',
        'U:！',
        'U:.',
        'U:.',
        'U:.',
        'R:【',
        'R:】',
        'R:…',
        'U:﹁',
      ]);
      final glyphs = verticalLyricRuns('🎵e\u0301　「歌」');
      expect(glyphs.map((r) => r.start), [0, 2, 4, 5, 6, 7]);
      expect(glyphs.map((r) => r.sideways), [
        false,
        true,
        false,
        true,
        false,
        true,
      ]);
      expect(cells('👨‍👩‍👧‍👦1️⃣'), ['U:👨‍👩‍👧‍👦', 'U:1️⃣']);
    },
  );
  for (final vertical in [false, true]) {
    test(
      'real glyph raster, exact start/end and reversible ${vertical ? "vertical" : "horizontal"} word sweep',
      () async {
        final line = LyricLine(
          1000,
          'AB',
          words: [const LyricWord(1000, 2000, 'AB')],
        );
        final layout = DesktopLyricLayout.build(
          line,
          DesktopLyricSettings(vertical: vertical),
          display,
        );
        addTearDown(layout.dispose);
        final pixels = await layout.raster(0);
        expect(pixels.length, layout.width(0) * layout.height(0) * 4);
        final alpha = [for (var i = 3; i < pixels.length; i += 4) pixels[i]];
        expect(alpha, contains(0));
        expect(alpha.any((a) => a > 190), isTrue);
        expect(layout.highlights(0, 1000), isEmpty);
        final quarter = layout.highlights(0, 1250),
            half = layout.highlights(0, 1500),
            end = layout.highlights(0, 2000);
        expect(quarter.length, 4);
        expect(half.first, quarter.first);
        expect(half[1], quarter[1]);
        expect(quarter[vertical ? 3 : 2], lessThan(half[vertical ? 3 : 2]));
        expect(half[vertical ? 3 : 2], lessThan(end[vertical ? 3 : 2]));
        expect(layout.highlights(0, 1250), quarter);
        expect(layout.highlights(0, 2500), end);
      },
    );
  }
  for (final manualBreak in [false, true]) {
    test(
      'horizontal ${manualBreak ? "explicit" : "automatic"} wraps center both glyphs and highlight boxes',
      () async {
        final text = manualBreak ? 'AAAAAA\nAA' : 'AAAAAAAAAAA';
        final layout = DesktopLyricLayout.build(
          LyricLine(0, text, words: [LyricWord(0, 1000, text)]),
          const DesktopLyricSettings(),
          (width: manualBreak ? 800 : 160, height: 600, scale: 1.0),
        );
        addTearDown(layout.dispose);
        expect(layout.pages, hasLength(1));
        final width = layout.width(0);
        final pixels = await layout.raster(0);
        final boxes = layout.highlights(0, 1000);
        expect(boxes.length, greaterThanOrEqualTo(8));
        expect(
          boxes[boxes.length - 2] - boxes[boxes.length - 4],
          lessThan(boxes[2] - boxes[0]),
        );
        for (var i = 0; i < boxes.length; i += 4) {
          expect((boxes[i] + boxes[i + 2]) / 2, closeTo(width / 2, 1));
          // Verify the actual white glyph mask uses the same centered origin
          // as the per-word clipping boxes; ignore the dark shadow pixels.
          var left = width, right = -1;
          for (var y = boxes[i + 1]; y < boxes[i + 3]; y++) {
            for (var x = 0; x < width; x++) {
              final at = (y * width + x) * 4;
              if (pixels[at] > 190 && pixels[at + 3] > 190) {
                if (x < left) left = x;
                if (x > right) right = x;
              }
            }
          }
          expect(right, greaterThanOrEqualTo(left));
          expect((left + right + 1) / 2, closeTo(width / 2, 2));
        }
      },
    );
  }
  for (final vertical in [false, true]) {
    test(
      'long mixed lyrics page within the display and word clock ($vertical)',
      () async {
        final words = [
          for (var i = 0; i < 40; i++)
            LyricWord(i * 500, (i + 1) * 500, '中Hello!'),
        ];
        final line = LyricLine(
          0,
          words.map((w) => w.text).join(),
          words: words,
        );
        final layout = DesktopLyricLayout.build(
          line,
          DesktopLyricSettings(vertical: vertical, fontSize: 36),
          (width: 180, height: 160, scale: 1.0),
        );
        addTearDown(layout.dispose);
        expect(layout.pages.length, greaterThan(1));
        expect(layout.pageAt(0), 0);
        expect(layout.pageAt(20000), layout.pages.length - 1);
        for (final p in {0, layout.pages.length - 1}) {
          expect(layout.width(p), lessThanOrEqualTo(180));
          expect(layout.height(p), lessThanOrEqualTo(160));
          expect(
            (await layout.raster(p)).length,
            layout.width(p) * layout.height(p) * 4,
          );
        }
      },
    );
  }
  test('untimed lyrics have no simulated word sweep, even when paginated', () {
    final layout = DesktopLyricLayout.build(
      LyricLine(1000, 'Hello 世界 ' * 25),
      const DesktopLyricSettings(),
      (width: 160, height: 110, scale: 1.0),
    );
    addTearDown(layout.dispose);
    expect(layout.pages.length, greaterThan(1));
    expect(layout.highlights(0, 999), isEmpty);
    expect(layout.highlights(0, 1000), [
      0,
      0,
      layout.width(0),
      layout.height(0),
    ]);
    expect(layout.highlights(0, 1500), layout.highlights(0, 1000));
    expect(layout.pageAt(3999, endMs: 4000), layout.pages.length - 1);
  });
  test(
    'settings persist separately, bound values and refuse malformed files',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'motif-lyric-settings-',
      );
      final store = FileDesktopLyricStore(() async => dir);
      try {
        expect((await store.load()).enabled, isFalse);
        final s = const DesktopLyricSettings().copyWith(
          enabled: true,
          locked: true,
          vertical: true,
          fontSize: 999,
          opacity: 0,
        );
        await store.save(s);
        final restored = await FileDesktopLyricStore(() async => dir).load();
        expect(restored.toJson(), s.toJson());
        expect(restored.locked, isTrue);
        final legacy = DesktopLyricSettings.fromJson(
          s.toJson()..remove('locked'),
        );
        expect(legacy.locked, isFalse);
        expect(legacy.enabled, isTrue);
        expect(legacy.vertical, isTrue);
        expect(
          () => DesktopLyricSettings.fromJson({...s.toJson(), 'locked': 1}),
          throwsFormatException,
        );
        expect(restored.fontSize, 48);
        expect(restored.opacity, 20);
        final f = File.fromUri(dir.uri.resolve('desktop-lyrics.json'));
        await f.writeAsString('{"enabled":true}');
        await expectLater(store.load(), throwsFormatException);
        await f.writeAsString(' ' * 4097);
        await expectLater(store.load(), throwsFormatException);
        expect((await dir.list().toList()).length, 1);
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
}
