import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../audio/controlled_pcm.dart';
import '../../online/application/online_playback_controller.dart';
import '../../online/domain/online_error.dart';
import '../../online/qq/auth/qq_session_manager.dart';
import '../../online/qq/qq_account_api.dart';
import '../../online/qq/qq_home_models.dart';
import '../../online/qq/qq_track.dart';
import '../pagination_footer.dart';
import '../player/catalog_player_widgets.dart';
import '../player/catalog_playback_button.dart';
import '../player/track_action_menu.dart';
import '../search/catalog_detail_scaffold.dart';
import '../search/catalog_pagination.dart';

enum QqTrackListKind { daily, radio, playlist, heartRadar, liked }

class QqTrackListPage extends StatefulWidget {
  const QqTrackListPage({
    super.key,
    required this.title,
    required this.kind,
    required this.api,
    required this.playback,
    this.playlist,
    this.onDownload,
  });
  final String title;
  final QqTrackListKind kind;
  final QqAccountApi api;
  final OnlinePlaybackController playback;
  final QqPlaylist? playlist;
  final void Function(QqTrack)? onDownload;
  @override
  State<QqTrackListPage> createState() => _QqTrackListPageState();
}

class _QqTrackListPageState extends State<QqTrackListPage> {
  late QqSessionSnapshot _session;
  late final StreamSubscription<QqSessionStatus> _subscription;
  StreamSubscription<void>? _likesSubscription;
  List<QqTrack> _tracks = const [];
  bool _loading = false;
  QqPlaylistPage? _playlistPage;
  int _generation = 0;
  PcmCancellation? _request;
  String? _error;
  @override
  void initState() {
    super.initState();
    final sessions = widget.api.sessions;
    _session = sessions.snapshot;
    _subscription = sessions.changes.listen((_) {
      if (!mounted || sessions.isCurrent(_session)) return;
      if ((widget.kind == QqTrackListKind.playlist ||
              widget.kind == QqTrackListKind.liked) &&
          sessions.isSameLogin(_session)) {
        _session = sessions.snapshot;
        return;
      }
      _generation++;
      _request?.cancel();
      unawaited(_likesSubscription?.cancel());
      setState(() {
        _tracks = const [];
        _playlistPage = null;
        _loading = false;
        _error = widget.kind == QqTrackListKind.liked
            ? sessions.status == QqSessionStatus.expired
                  ? 'QQ 音乐登录已失效，请返回「我的」重新登录。'
                  : '账号已变化，请返回「我的」重新打开「我喜欢」。'
            : '账号已变化，请返回首页。';
      });
    });
    if (widget.kind == QqTrackListKind.liked) {
      final likes = widget.api.likes;
      _likesSubscription = likes.changes.listen((_) {
        if (!mounted ||
            _loading ||
            likes.loading ||
            !sessions.isSameLogin(_session)) {
          return;
        }
        final tracks = likes.tracks;
        final error = _likedError(likes.error);
        if (identical(_tracks, tracks) && _error == error) return;
        setState(() {
          _tracks = tracks ?? const [];
          _error = error;
        });
      });
      if (likes.tracks case final cached?) {
        _tracks = cached;
        likes.refreshIfStale();
        _error = _likedError(likes.error);
        return;
      }
    }
    unawaited(_load());
  }

  @override
  void dispose() {
    _generation++;
    _request?.cancel();
    unawaited(_likesSubscription?.cancel());
    unawaited(_subscription.cancel());
    super.dispose();
  }

  String? _likedError(Object? error) => switch (error) {
    null => null,
    OnlineException(kind: OnlineErrorKind.authenticationRequired) =>
      '请先登录 QQ 音乐后查看「我喜欢」。',
    _ when widget.api.likes.tracks != null => '「我喜欢」刷新失败，正在显示上次同步的结果。',
    OnlineException() => '「我喜欢」加载失败：$error',
    _ => '「我喜欢」加载失败，请稍后重试。',
  };

  Future<void> _load() async {
    if (_loading ||
        _playlistPage?.hasMore == false ||
        !widget.api.sessions.isCurrent(_session)) {
      return;
    }
    final generation = ++_generation;
    _request?.cancel();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<QqTrack> tracks;
      QqPlaylistPage? playlistPage;
      switch (widget.kind) {
        case QqTrackListKind.daily:
          tracks = await widget.api.daily();
        case QqTrackListKind.radio:
          tracks = await widget.api.radioBatch(
            session: _session,
            cancellation: _request = PcmCancellation(),
          );
        case QqTrackListKind.heartRadar:
          tracks = await widget.api.heartRadar(
            session: _session,
            cancellation: _request = PcmCancellation(),
          );
        case QqTrackListKind.liked:
          final likes = widget.api.likes;
          await likes.refresh();
          if (likes.error case final error?) throw error;
          tracks =
              likes.tracks ??
              (throw const OnlineException(
                OnlineErrorKind.authenticationRequired,
              ));
        case QqTrackListKind.playlist:
          final page = await widget.api.playlistPage(
            widget.playlist!,
            offset: _playlistPage?.nextOffset ?? 0,
            session: _session,
            cancellation: _request = PcmCancellation(),
          );
          playlistPage = appendTrackPage(_playlistPage, page);
          tracks = playlistPage.tracks;
      }
      if (!mounted ||
          generation != _generation ||
          !widget.api.sessions.isCurrent(_session)) {
        return;
      }
      setState(() {
        _tracks = tracks;
        _playlistPage = playlistPage;
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(
          () => _error = widget.kind == QqTrackListKind.liked
              ? _likedError(error)
              : error is OnlineException
              ? error.toString()
              : '曲目获取失败，请重试。',
        );
      }
    } finally {
      if (mounted && generation == _generation) {
        _request = null;
        setState(() => _loading = false);
      }
    }
  }

  void _play(int index) {
    if (!widget.api.sessions.isCurrent(_session) || _tracks.isEmpty) return;
    // The playing queue outlives this route; never capture its State/widget
    // in the continuation. Only the account snapshot and queue own future draws.
    final api = widget.api, session = _session;
    unawaited(
      widget.playback.playQueue(
        _tracks,
        startIndex: index,
        allowLargeCatalog:
            widget.kind == QqTrackListKind.liked ||
            widget.kind == QqTrackListKind.playlist,
        nextRecommendationBatch: widget.kind == QqTrackListKind.radio
            ? (seen, owner) => api.radioBatch(
                session: session,
                existingMids: seen,
                cancellation: owner,
              )
            : null,
      ),
    );
  }

  Widget _emptyState() {
    if (_error != null) return const SizedBox.shrink();
    if (widget.kind == QqTrackListKind.liked) {
      return Center(
        child: Text(
          _loading ? '正在获取全部喜欢的歌曲…' : '还没有喜欢的歌曲，点播放页的红心即可添加。',
          textAlign: TextAlign.center,
        ),
      );
    }
    if (_loading) return const Center(child: Text('正在获取曲目…'));
    return Center(
      child: Text(widget.kind == QqTrackListKind.heartRadar ? '暂无推荐' : '暂无曲目'),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.kind == QqTrackListKind.liked) {
      return PopScope(
        onPopInvokedWithResult: (didPop, _) {
          // Release interactive reads before the reverse transition finishes.
          if (didPop) unawaited(_likesSubscription?.cancel());
        },
        child: _buildPlaylist(context),
      );
    }
    if (widget.kind == QqTrackListKind.playlist) return _buildPlaylist(context);
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: SafeArea(
        child: Column(
          children: [
            if (_loading) const LinearProgressIndicator(),
            if (widget.kind != QqTrackListKind.heartRadar || _tracks.isNotEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  children: [
                    CatalogPlaybackButton.play(
                      onPressed: _loading || _tracks.isEmpty
                          ? null
                          : () => _play(0),
                    ),
                    CatalogPlaybackButton.queue(
                      onPressed: _loading || _tracks.isEmpty
                          ? null
                          : () {
                              final count = widget.playback.append(_tracks);
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text('已加入 $count 首')),
                              );
                            },
                    ),
                  ],
                ),
              ),
            if ((widget.kind == QqTrackListKind.radio ||
                    widget.kind == QqTrackListKind.heartRadar) &&
                !_loading &&
                _error == null &&
                _tracks.isNotEmpty)
              Text(
                '已加载 ${_tracks.length} 首',
                style: Theme.of(context).textTheme.labelMedium,
              ),
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    Text(error),
                    TextButton(
                      onPressed: _loading ? null : () => unawaited(_load()),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: _tracks.isEmpty
                  ? _emptyState()
                  : ListView.separated(
                      itemCount: _tracks.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final track = _tracks[index];
                        return ListTile(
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
                          onTap: () => _play(index),
                          trailing: widget.onDownload == null
                              ? null
                              : TrackActionMenu(
                                  onDownload: () {
                                    if (widget.api.sessions.isCurrent(
                                      _session,
                                    )) {
                                      widget.onDownload?.call(track);
                                    }
                                  },
                                ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPlaylist(BuildContext context) {
    final playlist = widget.playlist;
    final liked = widget.kind == QqTrackListKind.liked;
    final canRetry =
        widget.api.sessions.isCurrent(_session) &&
        (!liked || _session.credential != null);
    final actions = <Widget>[
      CatalogPlaybackButton.play(
        onPressed: _tracks.isEmpty ? null : () => _play(0),
        label: _playlistPage?.hasMore == true ? '播放已加载' : '播放全部',
      ),
      CatalogPlaybackButton.queue(
        onPressed: _tracks.isEmpty
            ? null
            : () {
                final count = widget.playback.append(
                  _tracks,
                  allowLargeCatalog: true,
                );
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text('已加入 $count 首')));
              },
      ),
    ];
    return CatalogDetailScaffold(
      title: widget.title,
      cover: liked ? _tracks.firstOrNull?.artwork : playlist?.artwork,
      coverIcon: liked ? Icons.favorite_rounded : Icons.queue_music_rounded,
      description: _playlistPage?.description,
      subtitle: liked
          ? 'QQ 音乐收藏的歌曲'
          : playlist == null || playlist.subtitle.isEmpty
          ? null
          : playlist.subtitle,
      metadata: [
        '歌单',
        if (liked && !_loading && _error == null) '${_tracks.length} 首',
        if (!liked && playlist?.count != null) '${playlist!.count} 首',
      ],
      actions: actions,
      scrollKey: ValueKey(liked ? 'liked-track-list' : 'playlist-track-list'),
      slivers: [
        if (_loading && _tracks.isEmpty)
          const SliverToBoxAdapter(child: LinearProgressIndicator()),
        if (_error case final error? when liked || _tracks.isEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(error),
                  TextButton(
                    onPressed: _loading
                        ? null
                        : canRetry
                        ? () => unawaited(_load())
                        : () => Navigator.of(context).maybePop(),
                    child: Text(
                      canRetry
                          ? '重试'
                          : liked
                          ? '返回「我的」'
                          : '返回首页',
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (_tracks.isEmpty && _error == null)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 32),
              child: _emptyState(),
            ),
          ),
        if (_tracks.isNotEmpty)
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverList.builder(
              itemCount: _tracks.length + (liked ? 0 : 1),
              itemBuilder: (context, index) {
                if (index == _tracks.length) {
                  return PaginationFooter(
                    hasMore: _playlistPage!.hasMore,
                    loading: _loading,
                    error: _error,
                    onLoad: _load,
                  );
                }
                final track = _tracks[index];
                final tile = ListTile(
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
                  onTap: () => _play(index),
                  trailing: widget.onDownload == null
                      ? null
                      : TrackActionMenu(
                          onDownload: () {
                            if (widget.api.sessions.isCurrent(_session)) {
                              widget.onDownload?.call(track);
                            }
                          },
                        ),
                );
                if (index == _tracks.length - 1) return tile;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [tile, const Divider(height: 1)],
                );
              },
            ),
          ),
      ],
    );
  }
}
