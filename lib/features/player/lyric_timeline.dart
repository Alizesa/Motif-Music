import 'dart:async';

import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:material_ui/material_ui.dart';

import '../../lyrics/timed_lyrics.dart';
import '../../online/application/online_playback_controller.dart';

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
  static const _anchor = .33;
  final _scroll = ScrollController(keepScrollOffset: false);
  final _marks = <int, GlobalKey>{};
  GlobalKey _center = GlobalKey();
  (Size, TextScaler)? _viewport;
  int _pivot = 0, _generation = 0, _line = -1, _word = -1;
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
    _word = _line < 0 ? -1 : widget.lyrics.lines[_line].wordAt(ms);
    _seekable = widget.playback.canSeek;
  }

  void _tick() {
    if (!widget.active ||
        widget.playback.currentTrack?.identity != widget.identity ||
        widget.playback.isLoading) {
      return;
    }
    final oldLine = _line, oldWord = _word, oldSeekable = _seekable;
    _readPosition();
    if (oldLine == _line && oldWord == _word && oldSeekable == _seekable) {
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
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted ||
          !widget.active ||
          _manual ||
          !_scroll.hasClients ||
          widget.playback.currentTrack?.identity != widget.identity) {
        return;
      }
      final target = _line < 0 ? 0 : _line;
      final box = _marks[target]?.currentContext?.findRenderObject();
      if (box == null || !box.attached) {
        setState(() {
          _pivot = target;
          _generation++;
          _center = GlobalKey();
          _marks.clear();
        });
        return;
      }
      unawaited(
        _scroll.position.ensureVisible(
          box,
          alignment: _anchor,
          duration: _animate && !MediaQuery.disableAnimationsOf(context)
              ? const Duration(milliseconds: 230)
              : Duration.zero,
          curve: Curves.easeOutCubic,
        ),
      );
    });
  }

  bool _onScroll(ScrollNotification event) {
    if (event.depth == 0 &&
        !_manual &&
        ((event is ScrollStartNotification && event.dragDetails != null) ||
            (event is UserScrollNotification &&
                event.direction != ScrollDirection.idle))) {
      setState(() => _manual = true);
    }
    return false;
  }

  void _seek(int index, LyricLine line) {
    final p = widget.playback;
    if (!widget.active ||
        p.currentTrack?.identity != widget.identity ||
        !p.canSeek ||
        line.startMs > p.duration.inMilliseconds) {
      return;
    }
    if (_manual) setState(() => _manual = false);
    unawaited(p.seek(Duration(milliseconds: line.startMs)));
    if (index == _line) _focus();
  }

  Widget _row(int index) {
    final row = widget.lyrics.lines[index], active = index == _line;
    final theme = Theme.of(context), colors = theme.colorScheme;
    final style = theme.textTheme.headlineSmall?.copyWith(
      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
      height: 1.35,
      color: active ? colors.primary : colors.onSurfaceVariant,
    );
    final enabled =
        _seekable && row.startMs <= widget.playback.duration.inMilliseconds;
    return Padding(
      key: _marks.putIfAbsent(index, GlobalKey.new),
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
                if (active && row.words.isNotEmpty)
                  Text.rich(
                    TextSpan(
                      children: [
                        for (var i = 0; i < row.words.length; i++)
                          TextSpan(
                            text: row.words[i].text,
                            style: TextStyle(
                              color: i <= _word
                                  ? colors.primary
                                  : colors.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                    key: const Key('active-lyric-words'),
                    style: style,
                  )
                else
                  Text(row.text, style: style),
                if (widget.romanization && row.romanization != null)
                  _layer(row.romanization!, theme),
                if (widget.translation && row.translation != null)
                  _layer(row.translation!, theme),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _layer(String text, ThemeData theme) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Text(
      text,
      style: theme.textTheme.bodyMedium?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    ),
  );
  @override
  void dispose() {
    widget.playback.removeListener(_tick);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final viewport = (box.biggest, MediaQuery.textScalerOf(context));
      if (_viewport != null && _viewport != viewport) _focus();
      _viewport = viewport;
      return Stack(
        children: [
          NotificationListener<ScrollNotification>(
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
                  itemBuilder: (_, i) => _row(_pivot - 1 - i),
                ),
                SliverList.builder(
                  key: _center,
                  itemCount: widget.lyrics.lines.length - _pivot,
                  itemBuilder: (_, i) => _row(_pivot + i),
                ),
                SliverToBoxAdapter(
                  child: SizedBox(height: box.maxHeight * (1 - _anchor)),
                ),
              ],
            ),
          ),
          // Feather only the clipped edges. The overlay never intercepts lyric taps.
          for (final top in [true, false])
            Positioned(
              left: 0,
              right: 0,
              top: top ? 0 : null,
              bottom: top ? null : 0,
              height: (box.maxHeight * .075).clamp(0.0, 24.0),
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: top ? Alignment.topCenter : Alignment.bottomCenter,
                      end: top ? Alignment.bottomCenter : Alignment.topCenter,
                      colors: [
                        Theme.of(context).scaffoldBackgroundColor,
                        Theme.of(context).scaffoldBackgroundColor
                            .withValues(alpha: 0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (_manual)
            PositionedDirectional(
              end: 16,
              bottom: 8,
              child: FilledButton.tonalIcon(
                key: const Key('lyric-refocus'),
                onPressed: () {
                  setState(() => _manual = false);
                  _focus();
                },
                icon: const Icon(Icons.my_location_rounded, size: 18),
                label: const Text('回到当前句'),
              ),
            ),
        ],
      );
    },
  );
}
