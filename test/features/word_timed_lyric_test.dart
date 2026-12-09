import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/player/lyric_ink.dart';
import 'package:motif/features/player/word_timed_lyric.dart';
import 'package:motif/lyrics/timed_lyrics.dart';

void main() {
  test('pending, sung and auxiliary ink stay readable against the actual background', () {
    double contrast(Color a, Color b) {
      final x = a.computeLuminance() + .05, y = b.computeLuminance() + .05;
      return x > y ? x / y : y / x;
    }

    for (final bg in [
      Colors.white,
      Colors.black,
      const Color(0xff101311),
      const Color(0xff777777),
    ]) {
      for (final high in [false, true]) {
        final ink = LyricInk.against(
          bg,
          bg,
          bg.withValues(alpha: .1),
          highContrast: high,
        );
        for (final c in [ink.sung, ink.rest]) {
          expect(c.a, 1);
          expect(contrast(c, bg), greaterThanOrEqualTo(4.5));
        }
        if (high && bg != const Color(0xff777777)) {
          expect(contrast(ink.rest, bg), greaterThanOrEqualTo(7));
        }
        if (contrast(ink.sung, ink.rest) < 1.35) {
          expect(ink.needsUnderline, isTrue);
        }
      }
    }
  });
  for (final rtl in [false, true]) {
    testWidgets(
      'a measured ${rtl ? 'RTL' : 'wrapped'} segment sweeps partial glyphs, holds in gaps, and seeks back',
      (t) async {
        final clock = ValueNotifier<double>(0);
        addTearDown(clock.dispose);
        final key = GlobalKey();
        final text = rtl ? 'אבגד' : 'AAAA BBBB';
        final row = LyricLine(0, text, words: [LyricWord(100, 1100, text)]);
        await t.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(),
            child: Directionality(
              textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
              child: Align(
                alignment: Alignment.topLeft,
                child: RepaintBoundary(
                  key: key,
                  child: ColoredBox(
                    color: Colors.black,
                    child: SizedBox(
                      width: 102,
                      child: KaraokeText(
                        line: row,
                        clock: clock,
                        ink: const LyricInk(
                          Color(0xff00ff00),
                          Color(0xffeeeeee),
                        ),
                        style: const TextStyle(
                          fontFamily: 'Ahem',
                          fontSize: 20,
                          height: 1.25,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.bySemanticsLabel(text), findsOneWidget);
        Future<({int count, double x, int bottom})> sample(double ms) async {
          clock.value = ms;
          await t.pump();
          final boundary =
              key.currentContext!.findRenderObject() as RenderRepaintBoundary;
          return (await t.runAsync(() async {
            final img = await boundary.toImage();
            try {
              final pixels = (await img.toByteData(
                format: ui.ImageByteFormat.rawRgba,
              ))!.buffer.asUint8List();
              var n = 0, totalX = 0, bottom = 0;
              for (var y = 0; y < img.height; y++) {
                for (var x = 0; x < img.width; x++) {
                  final i = (y * img.width + x) * 4;
                  if (pixels[i + 1] > 160 &&
                      pixels[i] < 80 &&
                      pixels[i + 2] < 80) {
                    n++;
                    totalX += x;
                    bottom = y;
                  }
                }
              }
              return (count: n, x: n == 0 ? 0.0 : totalX / n, bottom: bottom);
            } finally {
              img.dispose();
            }
          }))!;
        }

        expect((await sample(99)).count, 0);
        final quarter = await sample(350),
            half = await sample(600),
            full = await sample(1100);
        expect(quarter.count, greaterThan(0));
        expect(half.count, greaterThan(quarter.count));
        expect(full.count, greaterThan(half.count));
        if (rtl) {
          expect(quarter.x, greaterThan(full.x));
        } else {
          expect(quarter.bottom, lessThan(full.bottom));
        }
        expect(await sample(2000), full);
        expect(await sample(350), quarter);
        expect((await sample(0)).count, 0);
      },
    );
  }
}
