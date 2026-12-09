import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../audio/controlled_pcm.dart';
import '../../lyrics/timed_lyrics.dart';
import '../../online/application/online_playback_controller.dart';
import '../../online/domain/online_error.dart';
import '../../online/qq/qq_track.dart';
import 'lyric_timeline.dart';
import 'lyric_ink.dart';

typedef LoadTrackLyrics = Future<TimedLyrics> Function(
  QqTrack,
  PcmCancellation,
);

class TrackLyricsPane extends StatefulWidget {
  const TrackLyricsPane({
    super.key,
    required this.track,
    required this.active,
    required this.playback,
    required this.load,
  });
  final QqTrack? track;
  final bool active;
  final OnlinePlaybackController playback;
  final LoadTrackLyrics load;
  @override
  State<TrackLyricsPane> createState() => _TrackLyricsPaneState();
}

class _TrackLyricsPaneState extends State<TrackLyricsPane>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  @override
  bool get wantKeepAlive => true;
  bool _foreground = true;
  bool get _visible => widget.active && _foreground;
  static bool _canDisplay(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;
  PcmCancellation? _work;
  TimedLyrics? _lyrics;
  String? _error;
  bool _translation = true, _romanization = false;
  @override
  void initState() {
    super.initState();
    _foreground = _canDisplay(WidgetsBinding.instance.lifecycleState);
    WidgetsBinding.instance.addObserver(this);
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = _canDisplay(state);
    if (foreground == _foreground) return;
    // Do not wait for another frame to retire network work when screen locks.
    setState(() {
      _foreground = foreground;
      _sync();
    });
  }

  @override
  void didUpdateWidget(TrackLyricsPane old) {
    super.didUpdateWidget(old);
    if (old.track?.identity != widget.track?.identity ||
        old.track?.songId != widget.track?.songId ||
        old.load != widget.load ||
        old.playback != widget.playback) {
      _cancel();
      _lyrics = null;
      _error = null;
    }
    _sync();
  }

  void _cancel() {
    _work?.cancel();
    _work = null;
  }

  void _sync() {
    final track = widget.track;
    if (!_visible ||
        track == null ||
        widget.playback.isLoading ||
        widget.playback.currentTrack?.identity != track.identity) {
      _cancel();
      return;
    }
    if (_work != null || _lyrics != null || _error != null) return;
    final owner = _work = PcmCancellation();
    unawaited(_fetch(track, owner));
  }

  bool _current(QqTrack track, PcmCancellation owner) =>
      mounted &&
      identical(owner, _work) &&
      !owner.cancelled &&
      _visible &&
      !widget.playback.isLoading &&
      widget.playback.currentTrack?.identity == track.identity;
  Future<void> _fetch(QqTrack track, PcmCancellation owner) async {
    try {
      final doc = await Future.sync(() => widget.load(track, owner));
      if (_current(track, owner)) {
        setState(() {
          _lyrics = doc;
          _work = null;
        });
      }
    } catch (error) {
      if (_current(track, owner)) {
        setState(() {
          _work = null;
          _error = switch (error) {
            OnlineException(kind: OnlineErrorKind.rateLimited) =>
              '歌词请求过于频繁，请稍后重试。',
            OnlineException(
              kind: OnlineErrorKind.rejected ||
                  OnlineErrorKind.authenticationRequired ||
                  OnlineErrorKind.sessionExpired,
            ) =>
              '歌词服务暂未允许此请求。',
            _ => '歌词暂时未能加载。',
          };
        });
      }
    } finally {
      if (identical(_work, owner)) _work = null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancel();
    super.dispose();
  }

  Widget _message(String text, {bool loading = false, bool retry = false}) =>
      Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (loading)
                const SizedBox.square(
                  dimension: 26,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  Icons.lyrics_outlined,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  size: 32,
                ),
              const SizedBox(height: 12),
              Text(
                text,
                textAlign: TextAlign.center,
                style: TextStyle(color: LyricInk.of(context).rest),
              ),
              if (retry)
                TextButton.icon(
                  key: const Key('lyrics-retry'),
                  onPressed: () {
                    setState(() {
                      _error = null;
                      _sync();
                    });
                  },
                  icon: const Icon(Icons.refresh),
                  label: const Text('重新加载'),
                ),
            ],
          ),
        ),
      );
  @override
  Widget build(BuildContext context) {
    super.build(context);
    // Keep an already displayed document (and its popup anchor) mounted when
    // a route covers it, but detach the timeline and cancel outstanding I/O.
    if (!_visible && _lyrics == null) return const SizedBox.shrink();
    if (widget.playback.isLoading) return _message('正在切换歌曲…', loading: true);
    final track = widget.track;
    if (track == null) {
      return _message(
        widget.playback.hasMedia ? '当前曲目没有关联的在线歌词' : '播放一首歌后，在这里看歌词',
      );
    }
    if (_error case final message?) return _message(message, retry: true);
    final doc = _lyrics;
    if (doc == null) return _message('正在加载歌词…', loading: true);
    if (doc.instrumental) return _message('纯音乐，无歌词');
    if (doc.lines.isEmpty) return _message('暂无歌词');
    final theme = Theme.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: LayoutBuilder(
          builder: (context, box) => Column(
            children: [
              if (box.maxHeight >= 144)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(26, 4, 16, 0),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: LyricInk.of(context).rest,
                          ),
                        ),
                      ),
                      if (doc.hasTranslation || doc.hasRomanization)
                        PopupMenuButton<bool>(
                          key: const Key('lyric-layers'),
                          tooltip: '歌词显示选项',
                          icon: const Icon(Icons.translate_rounded),
                          onSelected: (translation) => setState(() {
                            if (translation) {
                              _translation = !_translation;
                            } else {
                              _romanization = !_romanization;
                            }
                          }),
                          itemBuilder: (_) => [
                            if (doc.hasTranslation)
                              CheckedPopupMenuItem(
                                value: true,
                                checked: _translation,
                                child: const Text('译文'),
                              ),
                            if (doc.hasRomanization)
                              CheckedPopupMenuItem(
                                value: false,
                                checked: _romanization,
                                child: const Text('音译'),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              Expanded(
                child: LyricTimeline(
                  key: ObjectKey(doc),
                  active: _visible,
                  lyrics: doc,
                  identity: track.identity,
                  playback: widget.playback,
                  translation: _translation,
                  romanization: _romanization,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
