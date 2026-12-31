import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../online/application/online_playback_controller.dart';
import '../../online/qq/qq_catalog_item.dart';
import '../../online/qq/qq_track.dart';

class SongArtwork extends StatelessWidget {
  const SongArtwork({super.key, this.track, this.size = 48});
  final QqTrack? track;
  final double size;

  @override
  Widget build(BuildContext context) {
    final artwork = track?.artwork;
    final placeholder = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Center(child: Icon(Icons.music_note_rounded, size: size * 0.45)),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(size > 80 ? 24 : 10),
      child: SizedBox.square(
        dimension: size,
        child: artwork == null
            ? placeholder
            : Image.network(
                artwork.toString(),
                fit: BoxFit.cover,
                cacheWidth: (size * 2).round().clamp(48, 600),
                errorBuilder: (_, _, _) => placeholder,
              ),
      ),
    );
  }
}

class CatalogArtwork extends StatelessWidget {
  const CatalogArtwork({super.key, required this.item});
  final QqCatalogItem item;
  @override
  Widget build(BuildContext context) {
    final icon = Icon(switch (item.kind) {
      QqSearchKind.singer => Icons.person_outline_rounded,
      QqSearchKind.album => Icons.album_outlined,
      _ => Icons.queue_music_rounded,
    });
    final uri = item.artwork;
    return ClipRRect(
      borderRadius: BorderRadius.circular(
        item.kind == QqSearchKind.singer ? 24 : 8,
      ),
      child: SizedBox.square(
        dimension: 48,
        child: ColoredBox(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          child: uri == null
              ? icon
              : Image.network(
                  uri.toString(),
                  fit: BoxFit.cover,
                  cacheWidth: 96,
                  errorBuilder: (_, _, _) => icon,
                ),
        ),
      ),
    );
  }
}

class CatalogMiniPlayer extends StatelessWidget {
  const CatalogMiniPlayer({
    super.key,
    required this.playback,
    required this.onOpenPlayer,
    required this.floating,
  });

  final OnlinePlaybackController playback;
  final VoidCallback onOpenPlayer;
  final bool floating;

  Widget _trackLink(ThemeData theme) => Semantics(
    button: true,
    hint: '打开正在播放',
    child: InkWell(
      key: const Key('mini-open-player'),
      onTap: onOpenPlayer,
      borderRadius: BorderRadius.circular(12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: kMinInteractiveDimension),
        child: Row(
          children: [
            ExcludeSemantics(
              child: SongArtwork(
                track: playback.currentTrack,
                size: floating ? 40 : 44,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playback.currentTitle ??
                        (playback.isLoading
                            ? '正在加载'
                            : playback.hasMedia
                            ? '播放队列'
                            : '暂无播放'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: floating ? theme.textTheme.titleSmall : null,
                  ),
                  if (playback.currentArtist.isNotEmpty)
                    Text(
                      playback.currentArtist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: playback,
    builder: (context, _) {
      final hasMedia = playback.hasMedia;
      if (!floating && !hasMedia) return const SizedBox.shrink();
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      final duration = playback.duration.inMilliseconds;
      final progress = LinearProgressIndicator(
        value: hasMedia && duration > 0
            ? (playback.position.inMilliseconds / duration).clamp(0.0, 1.0)
            : 0.0,
        semanticsLabel: '播放进度',
        minHeight: 2,
        stopIndicatorRadius: floating ? 0 : null,
      );
      final surface = Material(
        key: const Key('catalog-mini-player'),
        color: floating ? colors.surfaceContainerHigh : colors.surfaceContainer,
        elevation: floating ? 4 : 0,
        shadowColor: floating ? colors.shadow.withValues(alpha: 0.35) : null,
        shape: floating
            ? RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: BorderSide(color: colors.outlineVariant),
              )
            : null,
        clipBehavior: floating ? Clip.antiAlias : Clip.none,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!floating) progress,
            Padding(
              padding: floating
                  ? const EdgeInsets.fromLTRB(8, 4, 4, 2)
                  : const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                children: [
                  Expanded(child: _trackLink(theme)),
                  if (playback.isLoading)
                    const SizedBox.square(
                      dimension: kMinInteractiveDimension,
                      child: Center(
                        child: SizedBox.square(
                          dimension: 22,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            semanticsLabel: '正在加载',
                          ),
                        ),
                      ),
                    )
                  else
                    IconButton(
                      key: const Key('mini-toggle-play'),
                      tooltip: hasMedia && playback.isPlaying ? '暂停' : '播放',
                      style: floating
                          ? IconButton.styleFrom(
                              backgroundColor: colors.primary,
                              foregroundColor: colors.onPrimary,
                            )
                          : null,
                      onPressed: hasMedia
                          ? () => unawaited(playback.togglePlay())
                          : null,
                      icon: Icon(
                        hasMedia && playback.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                      ),
                    ),
                  IconButton(
                    tooltip: '播放队列',
                    onPressed: () =>
                        unawaited(showCatalogQueue(context, playback)),
                    icon: const Icon(Icons.queue_music_rounded),
                  ),
                ],
              ),
            ),
            if (floating)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 5),
                child: progress,
              ),
          ],
        ),
      );
      return SafeArea(
        top: false,
        bottom: false,
        child: floating
            ? Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 600),
                  child: surface,
                ),
              )
            : surface,
      );
    },
  );
}

const _minQueueRowHeight = 60.0;

// Match the two single-line ListTile text styles and its vertical padding.
double _queueRowHeight(BuildContext context) {
  final scaler = MediaQuery.textScalerOf(context);
  final text = Theme.of(context).textTheme;
  double height(TextStyle style) =>
      (scaler.scale(style.fontSize!) * (style.height ?? 1.5)).roundToDouble();
  return math.max(
    _minQueueRowHeight,
    height(text.bodyLarge!) + height(text.bodyMedium!) + 16,
  );
}

Widget _queueRow(OnlinePlaybackController playback, int index, bool selected) {
  final local = playback.localQueueTrack;
  final catalogIndex = index - (local == null ? 0 : 1);
  final track = catalogIndex < 0 ? null : playback.queue.tracks[catalogIndex];
  return ListTile(
    key: track == null ? null : ValueKey('queue-${track.identity}'),
    minTileHeight: _minQueueRowHeight,
    selected: selected,
    leading: selected
        ? const Icon(Icons.graphic_eq_rounded)
        : Text('${index + 1}'),
    title: Text(
      track?.title ?? local!.title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
    subtitle: Text(
      track?.artists.join('、') ?? local?.artist ?? '本地音乐',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
    onTap: track == null || playback.isLoading
        ? null
        : () => unawaited(playback.select(catalogIndex)),
  );
}

Future<void> showCatalogQueue(
  BuildContext context,
  OnlinePlaybackController playback,
) => showModalBottomSheet<void>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  builder: (context) => SafeArea(
    child: SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.65,
      child: AnimatedBuilder(
        animation: playback,
        builder: (_, _) => _QueueSheet(playback),
      ),
    ),
  ),
);

class _QueueSheet extends StatefulWidget {
  const _QueueSheet(this.playback);
  final OnlinePlaybackController playback;

  @override
  State<_QueueSheet> createState() => _QueueSheetState();
}

class _QueueSheetState extends State<_QueueSheet> {
  ScrollController? _scroll;

  int? get _currentRow {
    final playback = widget.playback;
    if (playback.localQueueTrack != null) return 0;
    final queue = playback.queue;
    final index = queue.currentIndex;
    // Adding songs to an empty queue sets index 0 without selecting a song.
    if (index < 0 ||
        index >= queue.tracks.length ||
        queue.tracks[index].identity != playback.currentTrack?.identity) {
      return null;
    }
    return index;
  }

  void _locate(int index, double rowHeight) {
    final scroll = _scroll;
    if (scroll == null || !scroll.hasClients) return;
    final position = scroll.position;
    final top = index * rowHeight;
    if (top >= position.pixels &&
        top + rowHeight <= position.pixels + position.viewportDimension) {
      // Cancel any remaining fling without moving the visible row.
      if (position.isScrollingNotifier.value) position.jumpTo(position.pixels);
      return;
    }
    scroll.jumpTo(
      top.clamp(position.minScrollExtent, position.maxScrollExtent),
    );
  }

  @override
  void dispose() {
    _scroll?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final playback = widget.playback;
    final count =
        playback.queue.tracks.length +
        (playback.localQueueTrack == null ? 0 : 1);
    final current = _currentRow;
    final rowHeight = _queueRowHeight(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '播放队列 · $count',
                  style: Theme.of(context).textTheme.titleLarge,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                tooltip: '定位当前歌曲',
                onPressed: current == null
                    ? null
                    : () => _locate(current, rowHeight),
                icon: const Icon(Icons.my_location_rounded),
              ),
              IconButton(
                tooltip: '关闭队列',
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
        ),
        if (playback.continuation.isLoading) const LinearProgressIndicator(),
        if (playback.continuation.error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                const Expanded(child: Text('推荐加载失败，可重试。')),
                TextButton(
                  onPressed: () =>
                      unawaited(playback.continuation.check(retry: true)),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        Expanded(
          child: count == 0
              ? Center(child: Text(playback.currentTitle ?? '队列为空'))
              : LayoutBuilder(
                  builder: (context, box) {
                    // Set the opening offset once so playback updates never
                    // move the list while the user browses it.
                    _scroll ??= ScrollController(
                      keepScrollOffset: false,
                      initialScrollOffset: math.min(
                        (current ?? 0) * rowHeight,
                        math.max(0.0, count * rowHeight - box.maxHeight),
                      ),
                    );
                    return ListView.builder(
                      controller: _scroll,
                      padding: EdgeInsets.zero,
                      itemExtent: rowHeight,
                      itemCount: count,
                      itemBuilder: (_, index) =>
                          _queueRow(playback, index, index == current),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

String formatPlaybackTime(Duration duration) {
  final seconds = duration.inSeconds.clamp(0, 8640000);
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}
