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
  for (final vertical in [false, true]) {
    test(
      'translation off or absent leaves the original mask unchanged ($vertical)',
      () async {
        final settings = DesktopLyricSettings(vertical: vertical);
        final original = DesktopLyricLayout.build(
          LyricLine(0, 'AB'),
          settings,
          display,
        );
        addTearDown(original.dispose);
        final pixels = await original.raster(0);
        for (final text in [null, '', '  ', 'Translation']) {
          final layout = DesktopLyricLayout.build(
            LyricLine(0, 'AB', translation: text),
            settings,
            display,
            translation: text != 'Translation',
          );
          addTearDown(layout.dispose);
          expect(layout.width(0), original.width(0));
          expect(layout.height(0), original.height(0));
          expect(await layout.raster(0), pixels);
          expect(layout.highlights(0, 1000), original.highlights(0, 1000));
        }
      },
    );
    for (final timed in [false, true]) {
      test(
        'both layers render while only the original is highlighted ($vertical, $timed)',
        () async {
          final settings = DesktopLyricSettings(vertical: vertical);
          final words = timed
              ? [const LyricWord(0, 1000, 'AB')]
              : <LyricWord>[];
          final original = DesktopLyricLayout.build(
            LyricLine(0, 'AB', words: words),
            settings,
            display,
          );
          final layout = DesktopLyricLayout.build(
            LyricLine(0, 'AB', words: words, translation: 'Translated words'),
            settings,
            display,
          );
          addTearDown(original.dispose);
          addTearDown(layout.dispose);
          expect(layout.pages, hasLength(1));
          // Bounds follow the actual short text, without a reserved empty band.
          expect(vertical ? layout.width(0) : layout.height(0), lessThan(200));
          expect(vertical ? layout.height(0) : layout.width(0), lessThan(600));
          final dx = vertical
              ? layout.width(0) - original.width(0)
              : ((layout.width(0) - original.width(0)) / 2).round();
          final expected = original.highlights(0, 1000);
          final clips = layout.highlights(0, 1000);
          expect(clips, [
            for (var i = 0; i < expected.length; i++)
              expected[i] + (i.isEven ? dx : 0),
          ]);
          expect(layout.highlights(0, -1), isEmpty);
          final pixels = await layout.raster(0);
          var originalInk = 0, translatedInk = 0;
          for (var y = 0; y < layout.height(0); y++) {
            for (var x = 0; x < layout.width(0); x++) {
              final at = (y * layout.width(0) + x) * 4;
              if (pixels[at] <= 190 || pixels[at + 3] <= 190) continue;
              if (vertical ? x >= dx : y < original.height(0)) {
                originalInk++;
              } else {
                translatedInk++;
                for (var i = 0; i < clips.length; i += 4) {
                  expect(
                    x >= clips[i] &&
                        x < clips[i + 2] &&
                        y >= clips[i + 1] &&
                        y < clips[i + 3],
                    isFalse,
                  );
                }
              }
            }
          }
          expect(originalInk, greaterThan(0));
          expect(translatedInk, greaterThan(0));
        },
      );
    }
    for (final longTranslation in [false, true]) {
      test(
        'independent page clocks keep unequal layers visible and seek reversibly ($vertical, $longTranslation)',
        () async {
          final words = longTranslation
              ? [const LyricWord(0, 1000, 'AB')]
              : [
                  for (var i = 0; i < 40; i++)
                    LyricWord(i * 500, (i + 1) * 500, '中Hello!'),
                ];
          final layout = DesktopLyricLayout.build(
            LyricLine(
              0,
              words.map((w) => w.text).join(),
              words: words,
              translation: longTranslation ? 'Translated words ' * 80 : 'AB',
            ),
            DesktopLyricSettings(vertical: vertical),
            (width: 180, height: 160, scale: 1.0),
          );
          addTearDown(layout.dispose);
          expect(layout.pages.length, greaterThan(1));
          final first = layout.pageAt(1250, endMs: 20000);
          final last = layout.pageAt(19999, endMs: 20000);
          expect(first, isNot(last));
          expect(layout.pageAt(1250, endMs: 20000), first);
          for (final page in {first, last}) {
            expect(layout.width(page), lessThanOrEqualTo(180));
            expect(layout.height(page), lessThanOrEqualTo(160));
            final pixels = await layout.raster(page);
            final clips = layout.highlights(page, page == first ? 1250 : 19999);
            expect(clips, isNotEmpty);
            var sung = 0, rest = 0;
            for (var y = 0; y < layout.height(page); y++) {
              for (var x = 0; x < layout.width(page); x++) {
                final at = (y * layout.width(page) + x) * 4;
                if (pixels[at] <= 190 || pixels[at + 3] <= 190) continue;
                var highlighted = false;
                for (var i = 0; i < clips.length; i += 4) {
                  if (x >= clips[i] &&
                      x < clips[i + 2] &&
                      y >= clips[i + 1] &&
                      y < clips[i + 3]) {
                    highlighted = true;
                  }
                }
                if (highlighted) {
                  sung++;
                } else {
                  rest++;
                }
              }
            }
            expect(sung, greaterThan(0));
            expect(rest, greaterThan(0));
          }
        },
      );
    }
    test(
      'tiny and high-scale translated masks stay within display and pixel limits ($vertical)',
      () async {
        for (final screen in [
          (width: 16, height: 16, scale: 4.0),
          (width: 40, height: 28, scale: 4.0),
          (width: 1800, height: 1800, scale: 4.0),
        ]) {
          final layout = DesktopLyricLayout.build(
            LyricLine(0, 'Original text ' * 12, translation: '译文 Hello ' * 24),
            DesktopLyricSettings(vertical: vertical, fontSize: 48),
            screen,
          );
          addTearDown(layout.dispose);
          for (final page in {0, layout.pageAt(9999, endMs: 10000)}) {
            final w = layout.width(page), h = layout.height(page);
            expect(w, lessThanOrEqualTo(screen.width));
            expect(h, lessThanOrEqualTo(screen.height));
            expect(w * h, lessThanOrEqualTo(DesktopLyricLayout.maxPixels));
            expect((await layout.raster(page)).length, w * h * 4);
          }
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
