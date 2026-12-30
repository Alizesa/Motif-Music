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
import '../player/catalog_player_widgets.dart';
import '../player/catalog_playback_button.dart';
import '../player/track_action_menu.dart';
import 'catalog_detail_scaffold.dart';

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
  String? _playlistDescription;
  StreamSubscription<QqSessionStatus>? _sessionChanges;
  final _previous = <int>[];
  int _requested = 0;
  String? _error;
  bool _changed = false;
  TabController? _tabs;
  PcmCancellation? _albumsOwner;
  QqSingerAlbumPage? _albumPage;
  final _albums = <QqCatalogItem>[];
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
        _playlistDescription = null;
        _error = '账号已变化，请返回后重新打开。';
        _albumsOwner = null;
        _albumPage = null;
        _albums.clear();
        _albumsError = _error;
      });
    });
    unawaited(_load(0));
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
    if (_changed || _albumsOwner != null) return;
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
      setState(() {
        final seen = _albums.map((album) => album.id).toSet();
        _albums.addAll(page.items.where((album) => seen.add(album.id)));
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

  Future<void> _load(int offset) async {
    if (_changed || _owner != null) return;
    final owner = PcmCancellation();
    final trace = widget.item.kind == QqSearchKind.album
        ? widget.diagnostics?.begin(DiagnosticOperation.catalog)
        : null;
    setState(() {
      _owner = owner;
      _requested = offset;
      _error = null;
    });
    try {
      final page = await widget.client.collectionTracks(
        widget.item,
        offset: offset,
        cancellation: owner,
      );
      if (!mounted || owner.cancelled) return;
      setState(() {
        if (_page case final old?) {
          if (page.offset > old.offset) _previous.add(old.offset);
          if (page.offset < old.offset && _previous.isNotEmpty) {
            _previous.removeLast();
          }
        }
        _page = page;
        _playlistDescription = page.description ?? _playlistDescription;
      });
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
              label: '播放本页',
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
          : _playlistDescription ??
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
          : ValueKey('collection-${item.kind.name}-${page?.offset}'),
      tabController: _tabs,
      tabs: _tabs == null
          ? const []
          : [
              CatalogDetailTab(
                label: '歌曲',
                scrollKey: PageStorageKey('singer-songs-${page?.offset}'),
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
    if (_owner != null)
      const SliverToBoxAdapter(child: LinearProgressIndicator()),
    if (_error case final error?)
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(error),
              if (!_changed)
                TextButton(
                  onPressed: () => _load(_requested),
                  child: const Text('重试'),
                ),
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
          itemCount: tracks.length,
          itemBuilder: (context, index) {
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
    SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 16,
          children: [
            if (_previous.isNotEmpty && !_changed)
              TextButton(
                onPressed: _owner == null ? () => _load(_previous.last) : null,
                child: const Text('上一页'),
              ),
            if (page != null && page.hasMore && page.nextOffset <= 10000)
              TextButton(
                onPressed: _owner == null ? () => _load(page.nextOffset) : null,
                child: const Text('下一页'),
              ),
          ],
        ),
      ),
    ),
  ];

  List<Widget> _albumSlivers() => [
    if (_albumsOwner != null)
      const SliverToBoxAdapter(child: LinearProgressIndicator()),
    if (_albums.isNotEmpty)
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList.builder(
          itemCount: _albums.length,
          itemBuilder: (context, index) {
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
    if (_albumsError case final error?)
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
    if (_albumPage?.hasMore == true && _albumsError == null && !_changed)
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          child: Center(
            child: TextButton(
              onPressed: _albumsOwner == null ? _loadAlbums : null,
              child: const Text('加载更多专辑'),
            ),
          ),
        ),
      ),
  ];
}
