import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../../online/application/online_playback_controller.dart';
import '../../online/domain/online_error.dart';
import '../../online/qq/auth/qq_session_manager.dart';
import '../../online/qq/qq_catalog_item.dart';
import '../../online/qq/qq_catalog_metadata.dart';
import '../../online/qq/qq_home_models.dart';
import '../../online/qq/qq_music_client.dart';
import '../../online/qq/qq_singer_albums.dart';
import '../../online/qq/qq_track.dart' show QqTrack;
import '../pagination_footer.dart';
import '../player/catalog_player_widgets.dart';
import '../player/catalog_playback_button.dart';
import '../player/track_action_menu.dart';
import 'catalog_detail_scaffold.dart';
import 'catalog_pagination.dart';

/// All three result types open the songs of the exact chosen catalog ID.
class QqCollectionPage extends StatefulWidget {
  const QqCollectionPage({
    super.key,
    required this.client,
    required this.playback,
    required this.item,
    this.onDownload,
    this.diagnostics,
    this.onOpenCollection,
  });
  final QqMusicClient client;
  final DiagnosticRecorder? diagnostics;
  final OnlinePlaybackController playback;
  final QqCatalogItem item;
  final ValueChanged<QqTrack>? onDownload;
  final ValueChanged<QqCatalogItem>? onOpenCollection;
  @override
  State<QqCollectionPage> createState() => _QqCollectionPageState();
}

class _QqCollectionPageState extends State<QqCollectionPage>
    with SingleTickerProviderStateMixin {
  QqPlaylistPage? _page;
  PcmCancellation? _owner;
  PcmCancellation? _metadataOwner;
  QqCatalogMetadata? _metadata;
  StreamSubscription<QqSessionStatus>? _sessionChanges;
  String? _error;
  bool _changed = false;
  TabController? _tabs;
  PcmCancellation? _albumsOwner;
  QqSingerAlbumPage? _albumPage;
  List<QqCatalogItem> _albums = const [];
  String? _albumsError;
  bool _albumsAttempted = false;
  @override
  void initState() {
    super.initState();
    if (widget.item.kind == QqSearchKind.singer) {
      _tabs = TabController(length: 2, vsync: this)..addListener(_tabChanged);
    }
    // Only session-routed collections are invalidated on an account change.
    final sessions = widget.item.kind == QqSearchKind.album
        ? null
        : widget.client.accountApi?.sessions;
    final epoch = sessions?.epoch;
    _sessionChanges = sessions?.changes.listen((_) {
      if (!mounted || sessions.epoch == epoch) return;
      _owner?.cancel();
      _metadataOwner?.cancel();
      _albumsOwner?.cancel();
      setState(() {
        _changed = true;
        _owner = null;
        _page = null;
        _metadata = null;
        _error = '账号已变化，请返回后重新打开。';
        _albumsOwner = null;
        _albumPage = null;
        _albums = const [];
        _albumsError = _error;
      });
    });
    unawaited(_load());
    if (widget.item.kind == QqSearchKind.singer ||
        widget.item.kind == QqSearchKind.album) {
      unawaited(_loadMetadata());
    }
  }

  @override
  void dispose() {
    _owner?.cancel();
    _metadataOwner?.cancel();
    _albumsOwner?.cancel();
    _tabs?.dispose();
    unawaited(_sessionChanges?.cancel());
    super.dispose();
  }

  void _tabChanged() {
    if (_tabs?.index == 1 && !_albumsAttempted && !_changed) {
      unawaited(_loadAlbums());
    }
  }

  Future<void> _loadAlbums() async {
    if (_changed || _albumsOwner != null || _albumPage?.hasMore == false) {
      return;
    }
    final owner = PcmCancellation();
    final offset = _albumPage?.nextOffset ?? 0;
    setState(() {
      _albumsOwner = owner;
      _albumsAttempted = true;
      _albumsError = null;
    });
    try {
      final page = await widget.client.singerAlbums(
        widget.item,
        offset: offset,
        cancellation: owner,
      );
      if (!mounted || owner.cancelled || _changed) return;
      final albums = appendCatalogItems(
        _albums,
        page.items,
        (album) => album.id,
        hasMore: page.hasMore,
      );
      setState(() {
        _albums = albums;
        _albumPage = page;
      });
    } catch (error) {
      if (mounted && !owner.cancelled && !_changed) {
        setState(
          () => _albumsError = error is OnlineException
              ? '歌手专辑加载失败：$error'
              : '专辑获取失败，请重试。',
        );
      }
    } finally {
      if (mounted && identical(_albumsOwner, owner)) {
        setState(() => _albumsOwner = null);
      }
    }
  }

  void _openAlbum(QqCatalogItem album) {
    if (_changed) return;
    if (widget.onOpenCollection case final open?) {
      open(album);
      return;
    }
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => QqCollectionPage(
            client: widget.client,
            playback: widget.playback,
            item: album,
            onDownload: widget.onDownload,
            diagnostics: widget.diagnostics,
            onOpenCollection: widget.onOpenCollection,
          ),
        ),
      ),
    );
  }

  Future<void> _load() async {
    if (_changed || _owner != null || _page?.hasMore == false) return;
    final offset = _page?.nextOffset ?? 0;
    final owner = PcmCancellation();
    final trace = widget.item.kind == QqSearchKind.album
        ? widget.diagnostics?.begin(DiagnosticOperation.catalog)
        : null;
    setState(() {
      _owner = owner;
      _error = null;
    });
    try {
      final page = await widget.client.collectionTracks(
        widget.item,
        offset: offset,
        cancellation: owner,
      );
      if (!mounted || owner.cancelled) return;
      final combined = appendTrackPage(_page, page);
      setState(() => _page = combined);
    } catch (e) {
      if (mounted && !owner.cancelled) {
        trace?.record(DiagnosticEvent.albumTracksFailure, {
          DiagnosticField.offset: offset,
          ...diagnosticFailure(e),
        });
        setState(
          () => _error = e is OnlineException
              ? '${widget.item.kind.label}曲目加载失败：$e'
              : '曲目获取失败，请重试。',
        );
      }
    } finally {
      if (mounted && identical(_owner, owner)) setState(() => _owner = null);
    }
  }

  Future<void> _loadMetadata() async {
    final owner = _metadataOwner = PcmCancellation();
    try {
      final metadata = await widget.client.collectionMetadata(
        widget.item,
        cancellation: owner,
      );
      if (!mounted || owner.cancelled || _changed) return;
      setState(() => _metadata = metadata);
    } catch (_) {
      // Optional prose must not replace a usable song page with an error.
    } finally {
      if (identical(_metadataOwner, owner)) _metadataOwner = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final page = _page, item = widget.item;
    final tracks = page?.tracks ?? const <QqTrack>[];
    final actions = tracks.isEmpty
        ? const <Widget>[]
        : <Widget>[
            CatalogPlaybackButton.play(
              onPressed: () =>
                  widget.playback.playQueue(tracks, allowLargeCatalog: true),
              label: page!.hasMore ? '播放已加载' : '播放全部',
            ),
            CatalogPlaybackButton.queue(
              onPressed: () {
                final added = widget.playback.append(
                  tracks,
                  allowLargeCatalog: true,
                );
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text('已加入 $added 首')));
              },
            ),
          ];
    return CatalogDetailScaffold(
      title: item.title,
      cover: item.artwork,
      coverIcon: switch (item.kind) {
        QqSearchKind.singer => Icons.person_outline_rounded,
        QqSearchKind.album => Icons.album_outlined,
        QqSearchKind.playlist => Icons.queue_music_rounded,
        QqSearchKind.song => Icons.music_note_rounded,
      },
      subtitle: item.subtitle.isEmpty ? null : item.subtitle,
      description: _changed
          ? null
          : page?.description ??
                (_metadata?.description.isNotEmpty == true
                    ? _metadata!.description
                    : item.description),
      metadata: [
        item.kind.label,
        if (page?.total != null) '${page!.total} 首',
        ?(_metadata?.publishDate ?? item.publishDate),
      ],
      actions: actions,
      circularCover: item.kind == QqSearchKind.singer,
      scrollKey: item.kind == QqSearchKind.singer
          ? const ValueKey('singer-detail')
          : ValueKey('collection-${item.kind.name}-${item.id}'),
      tabController: _tabs,
      tabs: _tabs == null
          ? const []
          : [
              CatalogDetailTab(
                label: '歌曲',
                scrollKey: const PageStorageKey('singer-songs'),
                slivers: _songSlivers(page, tracks),
              ),
              CatalogDetailTab(
                label: '专辑',
                scrollKey: const PageStorageKey('singer-albums'),
                slivers: _albumSlivers(),
              ),
            ],
      slivers: _tabs == null ? _songSlivers(page, tracks) : const [],
    );
  }

  List<Widget> _songSlivers(QqPlaylistPage? page, List<QqTrack> tracks) => [
    if (_owner != null && tracks.isEmpty)
      const SliverToBoxAdapter(child: LinearProgressIndicator()),
    if (_error case final error? when tracks.isEmpty)
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(error),
              if (!_changed)
                TextButton(onPressed: _load, child: const Text('重试')),
            ],
          ),
        ),
      ),
    if (page != null && tracks.isEmpty && _owner == null && _error == null)
      const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Center(child: Text('暂无曲目')),
        ),
      ),
    if (tracks.isNotEmpty)
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList.builder(
          itemCount: tracks.length + 1,
          itemBuilder: (context, index) {
            if (index == tracks.length) {
              return PaginationFooter(
                hasMore: page!.hasMore,
                loading: _owner != null,
                error: _error,
                onLoad: _load,
              );
            }
            final track = tracks[index];
            return ListTile(
              key: ValueKey('collection-track-${track.mid}'),
              contentPadding: EdgeInsets.zero,
              leading: SongArtwork(track: track),
              title: Text(
                track.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                track.artists.join('、'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => widget.playback.playQueue(
                tracks,
                startIndex: index,
                allowLargeCatalog: true,
              ),
              trailing: widget.onDownload == null
                  ? null
                  : TrackActionMenu(
                      onDownload: () {
                        if (!_changed) widget.onDownload?.call(track);
                      },
                    ),
            );
          },
        ),
      ),
  ];

  List<Widget> _albumSlivers() => [
    if (_albumsOwner != null && _albums.isEmpty)
      const SliverToBoxAdapter(child: LinearProgressIndicator()),
    if (_albums.isNotEmpty)
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList.builder(
          itemCount: _albums.length + 1,
          itemBuilder: (context, index) {
            if (index == _albums.length) {
              return PaginationFooter(
                hasMore: _albumPage!.hasMore,
                loading: _albumsOwner != null,
                error: _albumsError,
                onLoad: _loadAlbums,
                retryLabel: '重试专辑',
              );
            }
            final album = _albums[index];
            return ListTile(
              key: ValueKey('singer-album-${album.id}'),
              contentPadding: EdgeInsets.zero,
              leading: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.network(
                  album.artwork.toString(),
                  width: 48,
                  height: 48,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const SizedBox(
                    width: 48,
                    height: 48,
                    child: Icon(Icons.album_outlined),
                  ),
                ),
              ),
              title: Text(
                album.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                [
                  if (album.subtitle.isNotEmpty) album.subtitle,
                  ?album.publishDate,
                ].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => _openAlbum(album),
            );
          },
        ),
      ),
    if (_albumPage != null && _albums.isEmpty && _albumsError == null)
      const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Center(child: Text('暂无专辑')),
        ),
      ),
    if (_albumsError case final error? when _albums.isEmpty)
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Text(error),
              if (!_changed)
                TextButton(
                  onPressed: _albumsOwner == null ? _loadAlbums : null,
                  child: const Text('重试专辑'),
                ),
            ],
          ),
        ),
      ),
  ];
}
