import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/widgets.dart';

import '../timed_lyrics.dart';
import 'desktop_lyric_settings.dart';
import 'vertical_lyric_runs.dart';

typedef LyricDisplay = ({int width, int height, double scale});
typedef _Ink = ({Rect box, AxisDirection direction});
typedef _Cell = ({
  TextPainter painter,
  int start,
  int length,
  bool sideways,
  int column,
  double advance,
});

/// A shaped, transparent glyph mask per visible page, not a video stream.
/// Native hosts tint the same pixels within the time-dependent clipping boxes.
final class DesktopLyricLayout {
  DesktopLyricLayout._(
    this._original,
    this._translation,
    this._vertical,
    this._gap,
  );
  final _LyricMask _original;
  final _LyricMask? _translation;
  final bool _vertical;
  final int _gap;
  static const maxSide = 2048, maxPixels = 1024 * 1024;

  factory DesktopLyricLayout.build(
    LyricLine line,
    DesktopLyricSettings settings,
    LyricDisplay display, {
    bool translation = true,
  }) {
    final text = translation ? line.translation?.trim() : null;
    if (text == null || text.isEmpty || text.length > 4096) {
      return DesktopLyricLayout._(
        _LyricMask.build(line, settings, display),
        null,
        settings.vertical,
        0,
      );
    }
    final vertical = settings.vertical;
    final available = math.min(vertical ? display.width : display.height, 480);
    final gap = (4 * display.scale.clamp(.5, 4)).ceil().clamp(0, available - 2);
    final originalSpace = ((available - gap) * .6).floor().clamp(
      1,
      available - gap - 1,
    );
    final translatedSpace = available - gap - originalSpace;
    LyricDisplay region(int extent) => (
      width: vertical ? extent : display.width,
      height: vertical ? display.height : extent,
      scale: display.scale,
    );
    final original = _LyricMask.build(line, settings, region(originalSpace));
    try {
      final translated = _LyricMask.build(
        LyricLine(line.startMs, text),
        settings,
        region(translatedSpace),
        fontScale: .78,
      );
      return DesktopLyricLayout._(original, translated, vertical, gap);
    } catch (_) {
      original.dispose();
      rethrow;
    }
  }

  // Only the original has word timing. Translation pages use the entire line
  // interval independently, so either side can advance while both stay visible.
  // Encode the pair without allocating its potentially large Cartesian product.
  late final List<Rect> pages = _translation == null
      ? _original.pages
      : _CombinedPages(this);
  int pageAt(int ms, {int? endMs}) {
    final original = _original.pageAt(ms, endMs: endMs);
    final translated = _translation;
    return translated == null
        ? original
        : original * translated.pages.length +
              translated.pageAt(ms, endMs: endMs);
  }

  (int, int) _pair(int page) =>
      (page ~/ _translation!.pages.length, page % _translation.pages.length);
  Rect _bounds(int page) {
    final (a, b) = _pair(page);
    final translated = _translation!;
    return Rect.fromLTWH(
      0,
      0,
      (_vertical
              ? _original.width(a) + _gap + translated.width(b)
              : math.max(_original.width(a), translated.width(b)))
          .toDouble(),
      (_vertical
              ? math.max(_original.height(a), translated.height(b))
              : _original.height(a) + _gap + translated.height(b))
          .toDouble(),
    );
  }

  Offset _originalOffset(int page) {
    final (a, b) = _pair(page);
    return _vertical
        ? Offset((_translation!.width(b) + _gap).toDouble(), 0)
        : Offset((width(page) - _original.width(a)) / 2, 0);
  }

  int width(int page) =>
      _translation == null ? _original.width(page) : _bounds(page).width.ceil();
  int height(int page) => _translation == null
      ? _original.height(page)
      : _bounds(page).height.ceil();
  Int32List highlights(int page, int ms) {
    if (_translation == null) return _original.highlights(page, ms);
    final (a, _) = _pair(page);
    final offset = _originalOffset(page);
    // An untimed original's whole-mask highlight must exclude the translation.
    final rects = _original.highlights(a, ms);
    return Int32List.fromList([
      for (var i = 0; i < rects.length; i++)
        rects[i] + (i.isEven ? offset.dx : offset.dy).round(),
    ]);
  }

  Future<Uint8List> raster(int page) async {
    final w = width(page), h = height(page);
    if (w > maxSide || h > maxSide || w * h > maxPixels) {
      throw const FormatException('Oversized lyric mask');
    }
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final translated = _translation;
    if (translated == null) {
      _original.paint(canvas, page, Offset.zero);
    } else {
      final (a, b) = _pair(page);
      _original.paint(canvas, a, _originalOffset(page));
      translated.paint(
        canvas,
        b,
        _vertical
            ? Offset.zero
            : Offset(
                (w - translated.width(b)) / 2,
                (_original.height(a) + _gap).toDouble(),
              ),
      );
    }
    final picture = recorder.endRecording();
    try {
      final image = await picture.toImage(w, h);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (data == null) throw StateError('Missing lyric pixels');
        return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      } finally {
        image.dispose();
      }
    } finally {
      picture.dispose();
    }
  }

  void dispose() {
    _original.dispose();
    _translation?.dispose();
  }
}

final class _CombinedPages extends ListBase<Rect> {
  _CombinedPages(this.layout);
  final DesktopLyricLayout layout;
  @override
  int get length =>
      layout._original.pages.length * layout._translation!.pages.length;
  @override
  Rect operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return layout._bounds(index);
  }

  @override
  set length(int value) => throw UnsupportedError('Read-only lyric pages');
  @override
  void operator []=(int index, Rect value) =>
      throw UnsupportedError('Read-only lyric pages');
}

final class _LyricMask {
  _LyricMask._(
    this._picture,
    this.pages,
    this._line,
    this._words,
    this._ink,
    this._pad,
  );
  final ui.Picture _picture;
  final List<Rect> pages;
  final LyricLine _line;
  final List<LyricWord> _words;
  final List<List<_Ink>> _ink;
  final int _pad;

  factory _LyricMask.build(
    LyricLine line,
    DesktopLyricSettings settings,
    LyricDisplay display, {
    double fontScale = 1,
  }) {
    final scale = display.scale.clamp(0.5, 4.0);
    final pad = (3 * scale)
        .ceil()
        .clamp(
          0,
          math.max(0, (math.min(display.width, display.height) - 2) ~/ 2),
        )
        .toInt();
    final vertical = settings.vertical;
    final width = math.min(
      display.width - 2 * pad,
      (vertical ? 480 : 1800) - 2 * pad,
    );
    final height = math.min(
      display.height - 2 * pad,
      (vertical ? 1800 : 480) - 2 * pad,
    );
    if (width < 1 ||
        height < 1 ||
        line.text.length > 4096 ||
        line.words.length > 256) {
      throw const FormatException('Invalid lyric dimensions');
    }
    final font = math.min(
      settings.fontSize * fontScale * scale,
      math.min(width, height) / 1.65,
    );
    final style = TextStyle(
      fontFamily: defaultTargetPlatform == TargetPlatform.windows
          ? 'Microsoft YaHei UI'
          : 'sans-serif',
      fontFamilyFallback: const [
        'Noto Sans CJK SC',
        'Microsoft YaHei',
        'sans-serif',
      ],
      fontSize: font,
      fontWeight: FontWeight.w700,
      height: 1.22,
      color: const Color(0xffffffff),
      shadows: [
        Shadow(color: const Color(0xff000000), blurRadius: 2 * scale),
        Shadow(
          color: const Color(0xff000000),
          offset: Offset(0, scale),
          blurRadius: scale,
        ),
      ],
    );
    final joined = line.words.map((w) => w.text).join();
    final words = joined.length <= 4096 && joined.trim() == line.text.trim()
        ? line.words
        : const <LyricWord>[];
    final text = words.isEmpty ? line.text : joined;
    final ends = <int>[];
    var offset = 0;
    for (final word in words) {
      offset += word.text.length;
      ends.add(offset);
    }
    final ink = List.generate(words.length, (_) => <_Ink>[]);
    final pages = <Rect>[];
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final painters = <String, TextPainter>{};
    TextPainter shape(String value) => painters.putIfAbsent(
      value,
      () => TextPainter(
        text: TextSpan(text: value, style: style),
        textDirection: TextDirection.ltr,
        textAlign: vertical ? TextAlign.start : TextAlign.center,
        textWidthBasis: TextWidthBasis.longestLine,
      )..layout(maxWidth: vertical ? double.infinity : width.toDouble()),
    );
    // All selections are offsets in the original UTF-16 text, including the
    // punctuation between words in a single rotated run.
    void selections(int start, int end, void Function(int, int, int) visit) {
      var lo = 0, hi = ends.length;
      while (lo < hi) {
        final mid = (lo + hi) ~/ 2;
        if (ends[mid] <= start) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      for (var i = lo; i < ends.length; i++) {
        final from = i == 0 ? 0 : ends[i - 1];
        if (from >= end) break;
        final left = math.max(start, from), right = math.min(end, ends[i]);
        if (right > left) visit(i, left - start, right - start);
      }
    }

    try {
      if (!vertical) {
        final p = shape(text);
        p.paint(canvas, Offset.zero);
        final metrics = p.computeLineMetrics();
        var top = 0.0, bottom = 0.0;
        final extent = p.width.ceilToDouble().clamp(1.0, width.toDouble());
        for (final m in metrics) {
          final next = (m.baseline + m.descent).ceilToDouble();
          if (next - top > height && bottom > top) {
            pages.add(Rect.fromLTRB(0, top, extent, bottom));
            top = bottom;
          }
          bottom = next;
        }
        pages.add(
          Rect.fromLTRB(
            0,
            top,
            extent,
            math.max(top + 1, math.min(top + height, p.height.ceilToDouble())),
          ),
        );
        selections(0, text.length, (i, a, b) {
          for (final box in p.getBoxesForSelection(
            TextSelection(baseOffset: a, extentOffset: b),
          )) {
            ink[i].add((
              box: box.toRect(),
              direction: box.direction == TextDirection.rtl
                  ? AxisDirection.left
                  : AxisDirection.right,
            ));
          }
        });
      } else {
        final cells = <_Cell>[];
        var column = 0, along = 0.0, columnWidth = font * 1.35;
        final used = <double>[0];
        void place(String value, int start, bool sideways) {
          final p = shape(value);
          final advance = sideways ? p.width : p.height;
          if (along > 0 && along + advance > height) {
            column++;
            along = 0;
            used.add(0);
          }
          cells.add((
            painter: p,
            start: start,
            length: value.length,
            sideways: sideways,
            column: column,
            advance: along,
          ));
          along += advance;
          used[column] = along;
          columnWidth = math.max(columnWidth, sideways ? p.height : p.width);
        }

        for (final run in verticalLyricRuns(text)) {
          if (!run.sideways || shape(run.text).width <= height) {
            place(run.text, run.start, run.sideways);
            continue;
          }
          // Split only a run that cannot fit even an empty column. Its visible
          // fragments are still shaped and rotated as units, not letter stacks.
          // Let the shaper choose legal line/grapheme boundaries once; do not
          // retain a paragraph for every trial substring of a long Latin run.
          final wrapped = TextPainter(
            text: TextSpan(text: run.text, style: style),
            textDirection: TextDirection.ltr,
          )..layout(maxWidth: height.toDouble());
          try {
            var from = 0;
            while (from < run.text.length) {
              final end = wrapped
                  .getLineBoundary(TextPosition(offset: from))
                  .end;
              final next = end > from
                  ? end
                  : from + run.text.substring(from).characters.first.length;
              place(run.text.substring(from, next), run.start + from, true);
              from = next;
            }
          } finally {
            wrapped.dispose();
          }
        }
        columnWidth = columnWidth.ceilToDouble().clamp(1.0, width.toDouble());
        final count = column + 1;
        for (final c in cells) {
          final p = c.painter,
              x = (count - 1 - c.column) * columnWidth,
              y = c.advance;
          final left =
              x + (columnWidth - (c.sideways ? p.height : p.width)) / 2;
          if (c.sideways) {
            canvas.save();
            canvas.translate(left + p.height, y);
            canvas.rotate(math.pi / 2);
            p.paint(canvas, Offset.zero);
            canvas.restore();
            selections(c.start, c.start + c.length, (i, a, b) {
              for (final box in p.getBoxesForSelection(
                TextSelection(baseOffset: a, extentOffset: b),
              )) {
                ink[i].add((
                  box: Rect.fromLTRB(
                    left + p.height - box.bottom,
                    y + box.left,
                    left + p.height - box.top,
                    y + box.right,
                  ),
                  direction: box.direction == TextDirection.rtl
                      ? AxisDirection.up
                      : AxisDirection.down,
                ));
              }
            });
          } else {
            p.paint(canvas, Offset(left, y));
            selections(c.start, c.start + 1, (i, _, _) {
              ink[i].add((
                box: Rect.fromLTWH(left, y, p.width, p.height),
                direction: AxisDirection.down,
              ));
            });
          }
        }
        final perPage = math.max(1, width ~/ columnWidth);
        for (var i = 0; i < count; i += perPage) {
          final end = math.min(i + perPage, count);
          final h = used
              .sublist(i, end)
              .reduce(math.max)
              .ceilToDouble()
              .clamp(1.0, height.toDouble());
          pages.add(
            Rect.fromLTWH(
              (count - end) * columnWidth,
              0,
              (end - i) * columnWidth,
              h,
            ),
          );
        }
      }
      return _LyricMask._(
        recorder.endRecording(),
        pages,
        line,
        words,
        ink,
        pad,
      );
    } finally {
      if (recorder.isRecording) recorder.endRecording().dispose();
      for (final p in painters.values) {
        p.dispose();
      }
    }
  }

  static double _advance(_Ink i) => switch (i.direction) {
    AxisDirection.left || AxisDirection.right => i.box.width,
    _ => i.box.height,
  };
  double _distance(int i, int ms) =>
      _words[i].progressAt(ms.toDouble()) *
      _ink[i].fold<double>(0, (n, b) => n + _advance(b));
  int pageAt(int ms, {int? endMs}) {
    if (pages.length == 1 || ms < _line.startMs) return 0;
    if (_words.isEmpty) {
      // Exceptionally long LRC lines paginate over their known interval. This
      // changes the displayed page, never invents a per-word highlight.
      if (endMs == null || endMs <= _line.startMs) return 0;
      return ((ms - _line.startMs) * pages.length ~/ (endMs - _line.startMs))
          .clamp(0, pages.length - 1);
    }
    var index = _line.wordAt(ms);
    while (index >= 0 && _ink[index].isEmpty) {
      index--;
    }
    if (index < 0) return 0;
    var d = _distance(index, ms);
    var box = _ink[index].last.box;
    for (final item in _ink[index]) {
      if (d < _advance(item)) {
        box = item.box;
        break;
      }
      d -= _advance(item);
    }
    final p = pages.indexWhere((p) => p.contains(box.center));
    return p < 0 ? 0 : p;
  }

  int width(int page) => pages[page].width.ceil() + 2 * _pad;
  int height(int page) => pages[page].height.ceil() + 2 * _pad;
  Int32List highlights(int page, int ms) {
    final bounds = pages[page];
    if (ms < _line.startMs) return Int32List(0);
    if (_words.isEmpty) {
      return Int32List.fromList([0, 0, width(page), height(page)]);
    }
    final coordinates = <int>[];
    for (var i = 0; i < _words.length && _words[i].startMs <= ms; i++) {
      var d = _distance(i, ms);
      for (final item in _ink[i]) {
        if (d <= 0) break;
        final take = math.min(_advance(item), d);
        d -= take;
        final b = item.box;
        final clip = switch (item.direction) {
          AxisDirection.right => Rect.fromLTRB(
            b.left,
            b.top,
            b.left + take,
            b.bottom,
          ),
          AxisDirection.left => Rect.fromLTRB(
            b.right - take,
            b.top,
            b.right,
            b.bottom,
          ),
          AxisDirection.down => Rect.fromLTRB(
            b.left,
            b.top,
            b.right,
            b.top + take,
          ),
          AxisDirection.up => Rect.fromLTRB(
            b.left,
            b.bottom - take,
            b.right,
            b.bottom,
          ),
        };
        final rect = clip.intersect(bounds);
        if (rect.isEmpty) continue;
        coordinates.addAll([
          _pad + (rect.left - bounds.left).round(),
          _pad + (rect.top - bounds.top).round(),
          _pad + (rect.right - bounds.left).round(),
          _pad + (rect.bottom - bounds.top).round(),
        ]);
      }
    }
    return Int32List.fromList(coordinates);
  }

  void paint(Canvas canvas, int page, Offset offset) {
    final bounds = pages[page];
    // Leave the padding for shadows, but never draw the adjacent page in it.
    canvas.save();
    canvas.translate(
      offset.dx + _pad - bounds.left,
      offset.dy + _pad - bounds.top,
    );
    if (pages.length > 1) canvas.clipRect(bounds);
    canvas.drawPicture(_picture);
    canvas.restore();
  }

  void dispose() => _picture.dispose();
}
