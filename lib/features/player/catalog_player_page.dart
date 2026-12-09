import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../online/application/online_playback_controller.dart';
import '../../online/qq/qq_track.dart';
import 'catalog_player_widgets.dart';
import 'track_lyrics_pane.dart';

class CatalogPlayerPage extends StatefulWidget {
  const CatalogPlayerPage({
    super.key,
    required this.playback,
    required this.loadLyrics,
    required this.onOpenSettings,
    this.onDownload,
  });
  final OnlinePlaybackController playback;
  final LoadTrackLyrics loadLyrics;
  final VoidCallback onOpenSettings;
  final void Function(QqTrack)? onDownload;
  @override
  State<CatalogPlayerPage> createState() => _CatalogPlayerPageState();
}

enum _PlayerAction { download, settings }

typedef _Details = ({
  QqTrack? track,
  String? title,
  String artist,
  bool loading,
  String? error,
});

class _CatalogPlayerPageState extends State<CatalogPlayerPage>
    with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: 3, initialIndex: 1, vsync: this);
  var _index = 1;
  late _Details _details;
  _Details get _snapshot {
    final p = widget.playback;
    return (
      track: p.currentTrack,
      title: p.currentTitle,
      artist: p.currentArtist,
      loading: p.isLoading,
      error: p.error,
    );
  }

  @override
  void initState() {
    super.initState();
    _details = _snapshot;
    _tabs.addListener(_tabChanged);
    widget.playback.addListener(_trackChanged);
  }

  @override
  void didUpdateWidget(CatalogPlayerPage old) {
    super.didUpdateWidget(old);
    if (old.playback != widget.playback) {
      old.playback.removeListener(_trackChanged);
      widget.playback.addListener(_trackChanged);
      _details = _snapshot;
    }
  }

  void _trackChanged() {
    final next = _snapshot;
    if (next != _details) setState(() => _details = next);
  }

  void _tabChanged() {
    if (_tabs.index != _index) setState(() => _index = _tabs.index);
  }

  @override
  void dispose() {
    widget.playback.removeListener(_trackChanged);
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final playback = widget.playback, info = _details;
    final track = info.track;
    final width = MediaQuery.sizeOf(context).width;
    final narrowToolbar =
        width < 380 && MediaQuery.textScalerOf(context).scale(20) > 26;
    return Scaffold(
      appBar: AppBar(
        title: const Text('正在播放', maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '播放队列',
            onPressed: () => unawaited(showCatalogQueue(context, playback)),
            icon: const Icon(Icons.queue_music_rounded),
          ),
          if (narrowToolbar)
            PopupMenuButton<_PlayerAction>(
              tooltip: '更多操作',
              itemBuilder: (_) => [
                if (widget.onDownload != null)
                  PopupMenuItem(
                    value: _PlayerAction.download,
                    enabled: track != null,
                    child: const Text('下载'),
                  ),
                const PopupMenuItem(
                  value: _PlayerAction.settings,
                  child: Text('设置'),
                ),
              ],
              onSelected: (action) {
                if (action == _PlayerAction.settings) {
                  widget.onOpenSettings();
                } else if (track != null &&
                    playback.currentTrack?.identity == track.identity) {
                  widget.onDownload?.call(track);
                }
              },
            )
          else ...[
            if (widget.onDownload != null)
              IconButton(
                tooltip: '下载',
                onPressed: track == null
                    ? null
                    : () => widget.onDownload!(track),
                icon: const Icon(Icons.download_outlined),
              ),
            IconButton(
              tooltip: '设置',
              onPressed: widget.onOpenSettings,
              icon: const Icon(Icons.settings_outlined),
            ),
          ],
        ],
        bottom: TabBar(
          controller: _tabs,
          isScrollable: width >= 760,
          tabAlignment: width >= 760 ? TabAlignment.center : null,
          labelPadding: width >= 760
              ? const EdgeInsets.symmetric(horizontal: 36)
              : null,
          tabs: const [
            Tab(text: '歌手'),
            Tab(text: '封面'),
            Tab(text: '歌词'),
          ],
        ),
      ),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, area) => Column(
            children: [
              Expanded(
                child: TabBarView(
                  key: const Key('play-detail-pages'),
                  controller: _tabs,
                  children: [
                    _SingerPane(info: info),
                    _CoverPane(info: info, onRetry: playback.retry),
                    TrackLyricsPane(
                      playback: playback,
                      track: track,
                      active:
                          _index == 2 &&
                          (ModalRoute.isCurrentOf(context) ?? true),
                      load: widget.loadLyrics,
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              _Transport(
                playback: playback,
                compact: area.maxHeight < 270 && area.maxWidth >= 480,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CoverPane extends StatelessWidget {
  const _CoverPane({required this.info, required this.onRetry});
  final _Details info;
  final VoidCallback onRetry;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (context, box) {
        final size = math
            .min(box.maxWidth * .68, box.maxHeight * .62)
            .clamp(80.0, 320.0);
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SongArtwork(track: info.track, size: size),
                const SizedBox(height: 20),
                Text(
                  info.title ?? '选择一首喜欢的歌曲',
                  style: theme.textTheme.headlineSmall,
                  textAlign: TextAlign.center,
                ),
                if (info.artist.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      info.artist,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                if (info.error case final error?) ...[
                  const SizedBox(height: 12),
                  Text(error, textAlign: TextAlign.center),
                  TextButton(
                    onPressed: info.loading ? null : onRetry,
                    child: const Text('重试'),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Only existing track credits; switching here does not search other songs or artists.
class _SingerPane extends StatelessWidget {
  const _SingerPane({required this.info});
  final _Details info;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final artists =
        info.track?.artists ?? [if (info.artist.isNotEmpty) info.artist];
    if (artists.isEmpty) return const Center(child: Text('暂无歌手信息'));
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
          children: [
            Text(
              '本曲歌手',
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            for (final artist in artists)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const CircleAvatar(
                  child: Icon(Icons.person_outline_rounded),
                ),
                title: Text(artist, style: theme.textTheme.titleLarge),
              ),
            if (info.track?.album.isNotEmpty == true) ...[
              const Divider(height: 32),
              Text('收录专辑', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Text(info.track!.album, style: theme.textTheme.titleMedium),
            ],
          ],
        ),
      ),
    );
  }
}

class _Transport extends StatelessWidget {
  const _Transport({required this.playback, required this.compact});
  final OnlinePlaybackController playback;
  final bool compact;
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: playback,
    builder: (context, _) {
      final max = playback.duration.inMilliseconds
          .clamp(1, 8640000000)
          .toDouble();
      final timing = Row(
        children: [
          Text(
            formatPlaybackTime(playback.position),
            style: Theme.of(context).textTheme.labelMedium,
          ),
          Expanded(
            child: Slider(
              key: const Key('catalog-seek'),
              value: playback.position.inMilliseconds.clamp(0, max).toDouble(),
              max: max,
              onChanged: playback.canSeek
                  ? (v) => unawaited(
                      playback.seek(Duration(milliseconds: v.round())),
                    )
                  : null,
            ),
          ),
          Text(
            formatPlaybackTime(playback.duration),
            style: Theme.of(context).textTheme.labelMedium,
          ),
        ],
      );
      final buttons = Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          IconButton(
            tooltip: '上一首',
            onPressed: !playback.isLoading && playback.canPrevious
                ? () => unawaited(playback.previous())
                : null,
            iconSize: 28,
            icon: const Icon(Icons.skip_previous_rounded),
          ),
          const SizedBox(width: 12),
          if (playback.isLoading)
            const SizedBox.square(
              dimension: 52,
              child: Center(child: CircularProgressIndicator()),
            )
          else
            IconButton.filled(
              key: const Key('catalog-toggle-play'),
              tooltip: playback.isPlaying ? '暂停' : '播放',
              iconSize: 32,
              onPressed: playback.hasMedia
                  ? () => unawaited(playback.togglePlay())
                  : null,
              icon: Icon(
                playback.isPlaying
                    ? Icons.pause_rounded
                    : Icons.play_arrow_rounded,
              ),
            ),
          const SizedBox(width: 12),
          IconButton(
            tooltip: '下一首',
            onPressed: !playback.isLoading && playback.canNext
                ? () => unawaited(playback.next())
                : null,
            iconSize: 28,
            icon: const Icon(Icons.skip_next_rounded),
          ),
        ],
      );
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              24,
              compact ? 0 : 4,
              24,
              compact ? 0 : 10,
            ),
            child: compact
                ? Row(
                    children: [
                      Expanded(child: timing),
                      const SizedBox(width: 16),
                      buttons,
                    ],
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [timing, buttons],
                  ),
          ),
        ),
      );
    },
  );
}
