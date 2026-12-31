import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../lyrics/lyric_display_controller.dart';
import '../../online/application/online_playback_controller.dart';
import '../../online/qq/qq_account_api.dart';
import '../../online/qq/qq_track.dart';
import '../../online/qq/qq_track_comments.dart';
import '../../online/qq/qq_catalog_item.dart';
import '../../settings/online_playback_preferences.dart';
import 'catalog_player_widgets.dart';
import 'player_favorite_button.dart';
import 'player_track_title.dart';
import 'track_lyrics_pane.dart';
import 'player_utility_bar.dart';
import 'song_share.dart';

class CatalogPlayerPage extends StatefulWidget {
  const CatalogPlayerPage({
    super.key,
    required this.playback,
    required this.loadLyrics,
    required this.lyricDisplay,
    required this.onOpenSettings,
    this.accountApi,
    this.onLogin,
    this.onDownload,
    this.onBrowseCredit,
    this.loadComments,
  });
  final OnlinePlaybackController playback;
  final LoadTrackLyrics loadLyrics;
  final LyricDisplayController lyricDisplay;
  final VoidCallback onOpenSettings;
  final QqAccountApi? accountApi;
  final VoidCallback? onLogin;
  final void Function(QqSearchKind kind, String name, String? mid)?
  onBrowseCredit;
  final void Function(QqTrack)? onDownload;
  final QqTrackCommentsLoader? loadComments;
  @override
  State<CatalogPlayerPage> createState() => _CatalogPlayerPageState();
}

enum _PlayerAction { share }

typedef _Details = ({
  QqTrack? track,
  String? title,
  String artist,
  String? album,
  String? quality,
  String? qualityNotice,
  bool canRetry,
  String? error,
});

class _CatalogPlayerPageState extends State<CatalogPlayerPage>
    with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: 3, initialIndex: 1, vsync: this);
  var _index = 1;
  var _sharing = false;
  late _Details _details;
  _Details get _snapshot {
    final p = widget.playback;
    return (
      track: p.currentTrack,
      title: p.currentTitle,
      artist: p.currentArtist,
      album: p.currentAlbum,
      quality: p.currentQualityLabel,
      qualityNotice: p.qualityNotice,
      canRetry: p.canRetry,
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

  Future<void> _share() async {
    final info = _details;
    if (_sharing || info.title == null) return;
    setState(() => _sharing = true);
    try {
      await sharePlayerSong(
        context,
        title: info.title!,
        artist: info.artist,
        qqMid: info.track?.mid,
      );
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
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
    final title = switch (info.title?.trim()) {
      null => '暂无播放',
      '' => '未知曲目',
      final name => name,
    };
    final artist = info.artist.trim();
    final theme = Theme.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final narrowToolbar =
        width < 380 && MediaQuery.textScalerOf(context).scale(20) > 26;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 64,
        title: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w600,
                height: 1.15,
              ),
            ),
            if (artist.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  height: 1.2,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
        actions: [
          if (narrowToolbar)
            PopupMenuButton<_PlayerAction>(
              tooltip: '更多操作',
              enabled: !_sharing && info.title != null,
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: _PlayerAction.share,
                  child: Text('分享歌曲'),
                ),
              ],
              onSelected: (_) => unawaited(_share()),
            )
          else ...[
            IconButton(
              tooltip: '分享歌曲',
              onPressed: _sharing || info.title == null
                  ? null
                  : () => unawaited(_share()),
              icon: const Icon(Icons.share_outlined),
            ),
          ],
        ],
        elevation: 0,
        scrolledUnderElevation: 0,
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
                    _SingerPane(info: info, onBrowse: widget.onBrowseCredit),
                    TickerMode(
                      enabled: _index == 1,
                      child: _CoverPane(
                        info: info,
                        onRetry: playback.retry,
                        favorite: PlayerFavoriteButton(
                          key: ValueKey(track?.identity),
                          api: widget.accountApi,
                          track: track,
                          onLogin: widget.onLogin,
                        ),
                      ),
                    ),
                    TrackLyricsPane(
                      display: widget.lyricDisplay,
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
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (final (i, label) in ['歌手', '封面', '歌词'].indexed)
                    Semantics(
                      selected: _index == i,
                      child: Tooltip(
                        message: '$label页',
                        child: InkWell(
                          key: ValueKey('player-pane-$i'),
                          borderRadius: BorderRadius.circular(16),
                          onTap: () => _tabs.animateTo(i),
                          child: SizedBox(
                            width: 40,
                            height: 28,
                            child: Center(
                              child: Container(
                                width: _index == i ? 16 : 5,
                                height: 5,
                                decoration: BoxDecoration(
                                  color: _index == i
                                      ? Theme.of(context).colorScheme.primary
                                      : Theme.of(context)
                                            .colorScheme
                                            .outlineVariant,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              _Transport(
                playback: playback,
                compact: area.maxHeight < 340 && area.maxWidth >= 600,
                onDownload: widget.onDownload,
                onOpenSettings: widget.onOpenSettings,
                onBrowseCredit: widget.onBrowseCredit,
                loadComments: widget.loadComments,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CoverPane extends StatelessWidget {
  const _CoverPane({
    required this.info,
    required this.onRetry,
    required this.favorite,
  });
  final _Details info;
  final VoidCallback onRetry;
  final Widget favorite;
  @override
  Widget build(BuildContext context) {
    final title = switch (info.title?.trim()) {
      null => '选择一首喜欢的歌曲',
      '' => '未知曲目',
      final name => name.replaceAll(RegExp(r'[\r\n]+'), ' '),
    };
    return LayoutBuilder(
      builder: (context, box) {
        final width = math.min(box.maxWidth * .84, 420.0);
        final wide = box.maxHeight < 220 && box.maxWidth >= 500;
        final gap = box.maxHeight < 360 && !wide ? 8.0 : 24.0;
        final scaler = MediaQuery.textScalerOf(context);
        final lines =
            math.max(48.0, scaler.scale(24) * 1.2) + 8 + scaler.scale(14) * 1.5;
        final size = wide
            ? (box.maxHeight - 8).clamp(64.0, 160.0)
            : math.min(width, math.max(80.0, box.maxHeight - 24 - gap - lines));
        final infoWidth = wide
            ? math.min(width, box.maxWidth - size - gap - 48)
            : math.max(size, math.min(width, 300.0));
        return Center(
          child: SingleChildScrollView(
            padding: EdgeInsets.symmetric(vertical: wide ? 4 : 12),
            child: Flex(
              direction: wide ? Axis.horizontal : Axis.vertical,
              mainAxisSize: MainAxisSize.min,
              children: [
                SongArtwork(track: info.track, size: size),
                SizedBox(width: gap, height: gap),
                SizedBox(
                  width: infoWidth,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: PlayerTrackTitle(
                              title,
                              key: ValueKey(info.track?.identity),
                            ),
                          ),
                          if (info.title != null) ...[
                            SizedBox(width: infoWidth * .12),
                            favorite,
                          ],
                        ],
                      ),
                      if (info.artist.trim().isNotEmpty || info.quality != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: _ArtistLine(info: info),
                        ),
                      if (info.error case final error?) ...[
                        const SizedBox(height: 12),
                        Text(error, textAlign: TextAlign.center),
                        if (info.canRetry)
                          TextButton(
                            onPressed: onRetry,
                            child: const Text('重试'),
                          ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ArtistLine extends StatelessWidget {
  const _ArtistLine({required this.info});
  final _Details info;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onSurfaceVariant;
    final artist = info.artist.trim();
    return Row(
      key: const Key('player-artist-line'),
      children: [
        if (artist.isNotEmpty)
          Flexible(
            child: Text(
              artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(color: color),
            ),
          ),
        if (info.quality case final quality?) ...[
          if (artist.isNotEmpty) const SizedBox(width: 10),
          Tooltip(
            message: info.qualityNotice ?? '播放音质：$quality',
            child: Container(
              key: const Key('player-quality'),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              decoration: BoxDecoration(
                border: Border.all(color: theme.colorScheme.outline),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                quality,
                maxLines: 1,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: color,
                  height: 1.2,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Browsing is explicit. Merely swiping here must not query every artist.
class _SingerPane extends StatelessWidget {
  const _SingerPane({required this.info, this.onBrowse});
  final _Details info;
  final void Function(QqSearchKind, String, String?)? onBrowse;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final artists =
        info.track?.artists ?? [if (info.artist.isNotEmpty) info.artist];
    final album = info.album;
    if (artists.isEmpty && (album == null || album.isEmpty)) {
      return const Center(child: Text('暂无歌手信息'));
    }
    Widget credit(QqSearchKind kind, String name, String? mid) => ListTile(
      key: ValueKey('credit-${kind.name}-$name'),
      contentPadding: EdgeInsets.zero,
      leading: mid != null
          ? CatalogArtwork(item: QqCatalogItem(kind, mid, name))
          : CircleAvatar(
              child: Icon(
                kind == QqSearchKind.singer
                    ? Icons.person_outline_rounded
                    : Icons.album_outlined,
              ),
            ),
      title: Text(name),
      trailing: onBrowse == null
          ? null
          : const Icon(Icons.chevron_right_rounded, size: 20),
      onTap: onBrowse == null ? null : () => onBrowse!(kind, name, mid),
    );
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
          children: [
            if (artists.isNotEmpty)
              Text('本曲歌手', style: theme.textTheme.titleMedium),
            for (final artist in artists)
              credit(
                QqSearchKind.singer,
                artist,
                info.track?.artistMids[artist],
              ),
            if (album != null && album.isNotEmpty && album != '空') ...[
              const SizedBox(height: 24),
              Text('收录专辑', style: theme.textTheme.titleMedium),
              credit(QqSearchKind.album, album, info.track?.albumMid),
            ],
          ],
        ),
      ),
    );
  }
}

class _Transport extends StatelessWidget {
  const _Transport({
    required this.playback,
    required this.compact,
    required this.onOpenSettings,
    this.onDownload,
    this.onBrowseCredit,
    this.loadComments,
  });
  final OnlinePlaybackController playback;
  final bool compact;
  final VoidCallback onOpenSettings;
  final ValueChanged<QqTrack>? onDownload;
  final void Function(QqSearchKind, String, String?)? onBrowseCredit;
  final QqTrackCommentsLoader? loadComments;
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
        mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          IconButton(
            key: const Key('catalog-mode'),
            tooltip: '播放模式：${playback.mode.label}',
            onPressed: !playback.canChangeMode
                ? null
                : () async {
                    final ok = await playback.cycleMode();
                    if (!ok && context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('未能保存播放模式，请重试。')),
                      );
                    }
                  },
            iconSize: 22,
            icon: Icon(switch (playback.mode) {
              PlaybackMode.listLoop => Icons.repeat_rounded,
              PlaybackMode.repeatOne => Icons.repeat_one_rounded,
              PlaybackMode.shuffle => Icons.shuffle_rounded,
            }),
          ),
          IconButton(
            tooltip: '上一首',
            onPressed: !playback.isLoading && playback.canPrevious
                ? () => unawaited(playback.previous())
                : null,
            iconSize: 30,
            icon: const Icon(Icons.skip_previous_rounded),
          ),
          SizedBox.square(
            dimension: 56,
            child: playback.isLoading
                ? const Center(
                    child: SizedBox.square(
                      dimension: 28,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    ),
                  )
                : IconButton.filled(
                    key: const Key('catalog-toggle-play'),
                    tooltip: playback.isPlaying ? '暂停' : '播放',
                    iconSize: 34,
                    onPressed: playback.hasMedia
                        ? () => unawaited(playback.togglePlay())
                        : null,
                    icon: Icon(
                      playback.isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                    ),
                  ),
          ),
          IconButton(
            tooltip: '下一首',
            onPressed: !playback.isLoading && playback.canNext
                ? () => unawaited(playback.next())
                : null,
            iconSize: 30,
            icon: const Icon(Icons.skip_next_rounded),
          ),
          IconButton(
            key: const Key('catalog-open-queue'),
            tooltip: '播放队列',
            onPressed: () => unawaited(showCatalogQueue(context, playback)),
            iconSize: 22,
            icon: const Icon(Icons.queue_music_rounded),
          ),
        ],
      );
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              MediaQuery.sizeOf(context).width < 380 ? 12 : 24,
              compact ? 0 : 4,
              MediaQuery.sizeOf(context).width < 380 ? 12 : 24,
              compact ? 4 : 18,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PlayerUtilityBar(
                  playback: playback,
                  onOpenSettings: onOpenSettings,
                  onDownload: onDownload,
                  onBrowseCredit: onBrowseCredit,
                  loadComments: loadComments,
                ),
                if (compact)
                  Row(
                    children: [
                      Expanded(child: timing),
                      const SizedBox(width: 16),
                      buttons,
                    ],
                  )
                else
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      timing,
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 380),
                        child: buttons,
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
