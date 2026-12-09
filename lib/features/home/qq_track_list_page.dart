import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../audio/controlled_pcm.dart';
import '../../online/application/online_playback_controller.dart';
import '../../online/domain/online_error.dart';
import '../../online/qq/auth/qq_session_manager.dart';
import '../../online/qq/qq_account_api.dart';
import '../../online/qq/qq_home_models.dart';
import '../../online/qq/qq_track.dart';
import '../player/catalog_player_widgets.dart';

enum QqTrackListKind { daily, radio, playlist, heartRadar }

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
  late final QqSessionSnapshot _session;
  late final StreamSubscription<QqSessionStatus> _subscription;
  List<QqTrack> _tracks = const [];
  bool _loading = true;
  bool _hasMore = false;
  int _offset = 0;
  int _generation = 0;
  PcmCancellation? _recommendationRequest;
  String? _error;
  @override
  void initState() {
    super.initState();
    _session = widget.api.sessions.snapshot;
    _subscription = widget.api.sessions.changes.listen((_) {
      if (!widget.api.sessions.isCurrent(_session) && mounted) {
        _generation++;
        _recommendationRequest?.cancel();
        setState(() {
          _tracks = const [];
          _loading = false;
          _hasMore = false;
          _error = '账号已变化，请返回首页。';
        });
      }
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _generation++;
    _recommendationRequest?.cancel();
    unawaited(_subscription.cancel());
    super.dispose();
  }

  Future<void> _load({int? requestedOffset}) async {
    if (!widget.api.sessions.isCurrent(_session)) return;
    final generation = ++_generation;
    _recommendationRequest?.cancel();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<QqTrack> tracks;
      var hasMore = false;
      final offset = requestedOffset ?? _offset;
      switch (widget.kind) {
        case QqTrackListKind.daily:
          tracks = await widget.api.daily();
        case QqTrackListKind.radio:
          tracks = await widget.api.radioBatch(
            session: _session,
            cancellation: _recommendationRequest = PcmCancellation(),
          );
        case QqTrackListKind.heartRadar:
          tracks = await widget.api.heartRadar(
            session: _session,
            cancellation: _recommendationRequest = PcmCancellation(),
          );
        case QqTrackListKind.playlist:
          final page = await widget.api.playlistPage(
            widget.playlist!,
            offset: offset,
          );
          tracks = page.tracks;
          hasMore = page.hasMore;
      }
      if (!mounted ||
          generation != _generation ||
          !widget.api.sessions.isCurrent(_session)) {
        return;
      }
      setState(() {
        _tracks = tracks;
        _hasMore = hasMore;
        _offset = offset;
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(
          () => _error = error is OnlineException
              ? error.toString()
              : '曲目获取失败，请重试。',
        );
      }
    } finally {
      if (mounted && generation == _generation) {
        _recommendationRequest = null;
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
    if (_loading) return const Center(child: Text('正在获取曲目…'));
    return Center(
      child: Text(widget.kind == QqTrackListKind.heartRadar ? '暂无推荐' : '暂无曲目'),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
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
                  FilledButton.icon(
                    onPressed: _loading || _tracks.isEmpty
                        ? null
                        : () => _play(0),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text(
                      widget.kind == QqTrackListKind.playlist ? '播放本页' : '播放全部',
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: _loading || _tracks.isEmpty
                        ? null
                        : () {
                            final count = widget.playback.append(_tracks);
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('已加入 $count 首')),
                            );
                          },
                    icon: const Icon(Icons.queue_music_rounded),
                    label: const Text('加入队列'),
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
                            : IconButton(
                                tooltip: '下载',
                                icon: const Icon(Icons.download_outlined),
                                onPressed: () {
                                  if (widget.api.sessions.isCurrent(_session)) {
                                    widget.onDownload!(track);
                                  }
                                },
                              ),
                      );
                    },
                  ),
          ),
          if (widget.kind == QqTrackListKind.playlist)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Wrap(
                spacing: 12,
                children: [
                  Text('第 ${_offset ~/ 50 + 1} 页 · ${_tracks.length} 首'),
                  if (_offset > 0)
                    TextButton(
                      onPressed: _loading
                          ? null
                          : () {
                              unawaited(_load(requestedOffset: _offset - 50));
                            },
                      child: const Text('上一页'),
                    ),
                  if (_hasMore)
                    TextButton(
                      onPressed: _loading
                          ? null
                          : () =>
                                unawaited(_load(requestedOffset: _offset + 50)),
                      child: const Text('下一页'),
                    ),
                ],
              ),
            ),
        ],
      ),
    ),
  );
}
