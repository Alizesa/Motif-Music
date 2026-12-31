import 'dart:async';

import 'package:flutter/rendering.dart'
    show RenderAbstractViewport, ScrollDirection;
import 'package:material_ui/material_ui.dart';

import '../../lyrics/timed_lyrics.dart';
import '../../online/application/online_playback_controller.dart';
import 'lyric_ink.dart';
import 'word_timed_lyric.dart';

/// Two lazy slivers meet at the reading anchor. A far seek/reopen can put its
/// target there immediately, without estimating the heights of unseen lyrics.
class LyricTimeline extends StatefulWidget {
  const LyricTimeline({
    super.key,
    required this.lyrics,
    required this.identity,
    required this.playback,
    required this.active,
    required this.translation,
    required this.romanization,
  });
  final TimedLyrics lyrics;
  final String identity;
  final OnlinePlaybackController playback;
  final bool active, translation, romanization;
  @override
  State<LyricTimeline> createState() => _LyricTimelineState();
}

class _LyricTimelineState extends State<LyricTimeline> {
  static const _anchor = .37;
  static const _resumeDelay = Duration(seconds: 3);
  final _scroll = ScrollController(keepScrollOffset: false);
  final _originals = <int, GlobalKey>{};
  GlobalKey _center = GlobalKey();
  (Size, TextScaler)? _viewport;
  Timer? _resumeTimer;
  int _pointersDown = 0;
  int _focusMoves = 0;
  int _pivot = 0, _generation = 0, _line = -1;
  bool _manual = false, _scheduled = false, _animate = false, _seekable = false;
  @override
  void initState() {
    super.initState();
    _readPosition();
    _pivot = _line < 0 ? 0 : _line;
    if (widget.active) widget.playback.addListener(_tick);
  }

  void _readPosition() {
    final ms = widget.playback.position.inMilliseconds;
    _line = widget.lyrics.lineAt(ms);
    _seekable = widget.playback.canSeek;
  }

  void _tick() {
    if (!widget.active ||
        widget.playback.currentTrack?.identity != widget.identity ||
        widget.playback.isLoading) {
      return;
    }
    final oldLine = _line, oldSeekable = _seekable;
    _readPosition();
    if (oldLine == _line && oldSeekable == _seekable) {
      return;
    }
    setState(() {});
    if (!_manual && oldLine != _line) {
      _focus(animate: (_line - oldLine).abs() == 1);
    }
  }

  @override
  void didUpdateWidget(LyricTimeline old) {
    super.didUpdateWidget(old);
    if (old.playback != widget.playback || old.active != widget.active) {
      _resetManual();
      if (old.active) old.playback.removeListener(_tick);
      if (widget.active) {
        widget.playback.addListener(_tick);
        _readPosition();
        _focus();
      }
    }
    if (old.translation != widget.translation ||
        old.romanization != widget.romanization) {
      _focus();
    }
  }

  void _focus({bool animate = false}) {
    _animate = animate;
    if (_scheduled || _manual || !widget.active) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _scheduled = false;
      if (!mounted ||
          !widget.active ||
          _manual ||
          !_scroll.hasClients ||
          widget.playback.currentTrack?.identity != widget.identity) {
        return;
      }
      final position = _scroll.position;
      if (!position.hasContentDimensions || position.viewportDimension <= 0) {
        return;
      }
      final target = _line < 0 ? 0 : _line;
      final box = _originals[target]?.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) {
        if (_pivot == target && position.pixels == 0) return;
        setState(() {
          // Measure the original text once the new pivot has been laid out.
          _viewport = null;
          _pivot = target;
          _generation++;
          _center = GlobalKey();
          _originals.clear();
        });
        return;
      }
      // The pivot already starts at the anchor. Move by the measured distance
      // to the original text, not another fraction of the row with its layers.
      // For very tall paragraphs keep the beginning visible.
      final top = box
          .localToGlobal(Offset.zero, ancestor: RenderAbstractViewport.of(box))
          .dy;
      final desiredTop =
          (position.viewportDimension * _anchor - box.size.height / 2).clamp(
            0.0,
            position.viewportDimension,
          );
      if (!top.isFinite || (top - desiredTop).abs() < .5) return;
      // A new line can start moving before the previous move completes.
      _focusMoves++;
      try {
        await position.moveTo(
          position.pixels + top - desiredTop,
          clamp: true,
          duration: _animate && !MediaQuery.disableAnimationsOf(context)
              ? const Duration(milliseconds: 230)
              : Duration.zero,
          curve: Curves.easeOutCubic,
        );
      } finally {
        _focusMoves--;
      }
    });
  }

  void _resetManual() {
    _resumeTimer?.cancel();
    _resumeTimer = null;
    _manual = false;
  }

  void _scheduleResume() {
    if (!_manual || _pointersDown != 0) return;
    _resumeTimer?.cancel();
    _resumeTimer = Timer(_resumeDelay, () {
      _resumeTimer = null;
      if (!_scroll.hasClients || _scroll.position.isScrollingNotifier.value) {
        return;
      }
      // Schedule a frame even when paused, and use the latest playback time.
      setState(() {
        _manual = false;
        _readPosition();
      });
      _focus(animate: true);
    });
  }

  bool _onScroll(ScrollNotification event) {
    if (event.depth != 0 || !widget.active) return false;
    // Keyboard and scrollbar paging have no drag details or user direction.
    // A page that interrupts a follow animation may only send updates.
    final externalMove =
        _focusMoves == 0 &&
        (event is ScrollStartNotification ||
            (event is ScrollUpdateNotification && !_manual));
    if (externalMove ||
        (event is UserScrollNotification &&
            event.direction != ScrollDirection.idle)) {
      _resumeTimer?.cancel();
      _manual = true;
    } else if (event is ScrollEndNotification) {
      // A fling ends after the finger lifts. Wait for the list to settle.
      _scheduleResume();
    }
    return false;
  }

  void _pointerReleased(PointerEvent _) {
    _pointersDown--;
    if (_scroll.hasClients && !_scroll.position.isScrollingNotifier.value) {
      _scheduleResume();
    }
  }

  void _seek(int index, LyricLine line) {
    final p = widget.playback;
    if (!widget.active ||
        p.currentTrack?.identity != widget.identity ||
        !p.canSeek ||
        line.startMs > p.duration.inMilliseconds) {
      return;
    }
    _resetManual();
    unawaited(p.seek(Duration(milliseconds: line.startMs)));
    if (index == _line) _focus();
  }

  Widget _row(int index, LyricInk ink) {
    final row = widget.lyrics.lines[index], active = index == _line;
    final theme = Theme.of(context);
    final style =
        (theme.textTheme.headlineSmall ?? DefaultTextStyle.of(context).style)
            .copyWith(
              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
              height: 1.35,
              color: active ? ink.sung : ink.rest,
            );
    final enabled =
        _seekable && row.startMs <= widget.playback.duration.inMilliseconds;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Semantics(
        key: ValueKey('lyric-line-${row.startMs}'),
        selected: active,
        button: enabled,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: enabled ? () => _seek(index, row) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                KeyedSubtree(
                  key: _originals.putIfAbsent(index, GlobalKey.new),
                  child: active && row.words.isNotEmpty
                      ? WordTimedLyric(
                          key: const Key('active-lyric-words'),
                          line: row,
                          playback: widget.playback,
                          active: widget.active,
                          style: style,
                          ink: ink,
                        )
                      : Text(row.text, style: style),
                ),
                if (widget.romanization && row.romanization != null)
                  _layer(row.romanization!, theme, ink),
                if (widget.translation && row.translation != null)
                  _layer(row.translation!, theme, ink),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _layer(String text, ThemeData theme, LyricInk ink) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Text(
      text,
      style: theme.textTheme.bodyMedium?.copyWith(color: ink.rest),
    ),
  );
  @override
  void dispose() {
    _resumeTimer?.cancel();
    widget.playback.removeListener(_tick);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final ink = LyricInk.of(context);
      final viewport = (box.biggest, MediaQuery.textScalerOf(context));
      if (_viewport != viewport) _focus();
      _viewport = viewport;
      return Listener(
        onPointerDown: (_) {
          _pointersDown++;
          _resumeTimer?.cancel();
        },
        onPointerUp: _pointerReleased,
        onPointerCancel: _pointerReleased,
        child: NotificationListener<ScrollNotification>(
          onNotification: _onScroll,
          child: CustomScrollView(
            key: ValueKey('lyric-view-$_generation'),
            controller: _scroll,
            primary: false,
            center: _center,
            anchor: _anchor,
            slivers: [
              SliverToBoxAdapter(
                child: SizedBox(height: box.maxHeight * _anchor),
              ),
              SliverList.builder(
                itemCount: _pivot,
                itemBuilder: (_, i) => _row(_pivot - 1 - i, ink),
              ),
              SliverList.builder(
                key: _center,
                itemCount: widget.lyrics.lines.length - _pivot,
                itemBuilder: (_, i) => _row(_pivot + i, ink),
              ),
              SliverToBoxAdapter(
                child: SizedBox(height: box.maxHeight * (1 - _anchor)),
              ),
            ],
          ),
        ),
      );
    },
  );
}
