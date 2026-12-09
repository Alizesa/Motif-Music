import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../../lyrics/timed_lyrics.dart';
import '../../online/application/online_playback_controller.dart';
import 'lyric_ink.dart';

/// Only the currently sung paragraph repaints. Short interpolation follows
/// confirmed audio positions; it never advances a clock on its own in a gap.
class WordTimedLyric extends StatefulWidget {
  const WordTimedLyric({
    super.key,
    required this.line,
    required this.playback,
    required this.active,
    required this.style,
    required this.ink,
  });
  final LyricLine line;
  final OnlinePlaybackController playback;
  final bool active;
  final TextStyle style;
  final LyricInk ink;
  @override
  State<WordTimedLyric> createState() => _WordTimedLyricState();
}

class _WordTimedLyricState extends State<WordTimedLyric>
    with SingleTickerProviderStateMixin {
  late final _clock = AnimationController.unbounded(
    vsync: this,
    value: _position,
  );
  double get _position => widget.playback.position.inMicroseconds / 1000.0;
  late double _last;
  bool _reduce = false;
  @override
  void initState() {
    super.initState();
    _last = _position;
    if (widget.active) widget.playback.addListener(_tick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduce = MediaQuery.disableAnimationsOf(context);
    if (_reduce) _snap();
  }

  void _snap() {
    _last = _position;
    if (_clock.isAnimating || _clock.value != _last) _clock.value = _last;
  }

  void _tick() {
    final target = _position, delta = target - _last;
    if (!widget.active ||
        !widget.playback.isPlaying ||
        widget.playback.isLoading ||
        _reduce ||
        delta < 0 ||
        delta > 300) {
      _snap();
      return;
    }
    if (delta == 0) return;
    _last = target;
    _clock.animateTo(
      target,
      duration: Duration(milliseconds: delta.ceil().clamp(1, 100)),
      curve: Curves.linear,
    );
  }

  @override
  void didUpdateWidget(WordTimedLyric old) {
    super.didUpdateWidget(old);
    if (old.playback != widget.playback || old.active != widget.active) {
      if (old.active) old.playback.removeListener(_tick);
      if (widget.active) widget.playback.addListener(_tick);
      _snap();
    } else if (old.line != widget.line) {
      _snap();
    }
  }

  @override
  void dispose() {
    if (widget.active) widget.playback.removeListener(_tick);
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => KaraokeText(
    line: widget.line,
    clock: _clock,
    ink: widget.ink,
    style: widget.style,
  );
}

/// Full-shaped text under an identically shaped, clipped ink layer. The clock
/// invalidates paint only; highlighting doesn't split ligatures or reflow lines.
class KaraokeText extends StatelessWidget {
  const KaraokeText({
    super.key,
    required this.line,
    required this.clock,
    required this.ink,
    required this.style,
  });
  final LyricLine line;
  final ValueListenable<double> clock;
  final LyricInk ink;
  final TextStyle style;
  @override
  Widget build(BuildContext context) {
    final text = line.words.map((w) => w.text).join();
    RichText paragraph(Color color, {bool cue = false}) => RichText(
      text: TextSpan(
        text: text,
        style: style.copyWith(
          color: color,
          decoration: cue && ink.needsUnderline
              ? TextDecoration.underline
              : null,
          decorationColor: color,
        ),
      ),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
    );
    return Stack(
      alignment: AlignmentDirectional.topStart,
      children: [
        paragraph(ink.rest),
        ExcludeSemantics(
          child: _Sweep(
            words: line.words,
            clock: clock,
            child: paragraph(ink.sung, cue: true),
          ),
        ),
      ],
    );
  }
}

class _Sweep extends SingleChildRenderObjectWidget {
  const _Sweep({
    required this.words,
    required this.clock,
    required super.child,
  });
  final List<LyricWord> words;
  final ValueListenable<double> clock;
  @override
  _SweepBox createRenderObject(BuildContext context) => _SweepBox(words, clock);
  @override
  void updateRenderObject(BuildContext context, _SweepBox box) {
    box.update(words, clock);
  }
}

class _SweepBox extends RenderProxyBox {
  _SweepBox(this.words, this.clock);
  List<LyricWord> words;
  ValueListenable<double> clock;
  final _geometry = <({List<ui.TextBox> boxes, double width})>[];
  @override
  bool get isRepaintBoundary => true;
  void update(List<LyricWord> next, ValueListenable<double> position) {
    if (!identical(next, words)) {
      words = next;
      markNeedsLayout();
    }
    if (clock != position) {
      if (attached) clock.removeListener(markNeedsPaint);
      clock = position;
      if (attached) clock.addListener(markNeedsPaint);
      markNeedsPaint();
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    clock.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    clock.removeListener(markNeedsPaint);
    super.detach();
  }

  @override
  void performLayout() {
    super.performLayout();
    final paragraph = child! as RenderParagraph;
    _geometry.clear();
    var start = 0;
    for (final word in words) {
      final end =
          start + word.text.length; // TextSelection uses UTF-16 offsets.
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: end),
        boxHeightStyle: ui.BoxHeightStyle.max,
      );
      _geometry.add((
        boxes: boxes,
        width: boxes.fold(0.0, (s, b) => s + b.right - b.left),
      ));
      start = end;
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final ms = clock.value, path = Path();
    var all = true, any = false;
    for (var i = 0; i < words.length; i++) {
      final progress = words[i].progressAt(ms);
      if (progress <= 0) {
        all = false;
        break;
      }
      if (progress < 1) all = false;
      final geo = _geometry[i];
      var remaining = geo.width * progress;
      for (final box in geo.boxes) {
        if (remaining <= 0) break;
        final take = math.min(remaining, box.right - box.left);
        remaining -= take;
        if (take <= 0) continue;
        final left = box.direction == TextDirection.rtl
            ? box.right - take
            : box.left;
        path.addRect(Rect.fromLTWH(left, box.top, take, box.bottom - box.top));
        any = true;
      }
    }
    if (all) {
      super.paint(context, offset);
    } else if (any) {
      context.pushClipPath(
        child!.needsCompositing,
        offset,
        Offset.zero & size,
        path,
        super.paint,
        clipBehavior: Clip.hardEdge,
      );
    }
  }
}
