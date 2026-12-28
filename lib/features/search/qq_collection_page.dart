import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../../online/application/online_playback_controller.dart';
import '../../online/domain/online_error.dart';
import '../../online/qq/auth/qq_session_manager.dart';
import '../../online/qq/qq_catalog_item.dart';
import '../../online/qq/qq_home_models.dart';
import '../../online/qq/qq_music_client.dart';
import '../../online/qq/qq_track.dart' show QqTrack;
import '../player/catalog_player_widgets.dart';
import '../player/track_action_menu.dart';

/// All three result types open the songs of the exact chosen catalog ID.
class QqCollectionPage extends StatefulWidget {
  const QqCollectionPage({
    super.key,
    required this.client,
    required this.playback,
    required this.item,
    this.onDownload,
    this.diagnostics,
  });
  final QqMusicClient client;
  final DiagnosticRecorder? diagnostics;
  final OnlinePlaybackController playback;
  final QqCatalogItem item;
  final ValueChanged<QqTrack>? onDownload;
  @override
  State<QqCollectionPage> createState() => _QqCollectionPageState();
}

class _QqCollectionPageState extends State<QqCollectionPage> {
  QqPlaylistPage? _page;
  PcmCancellation? _owner;
  StreamSubscription<QqSessionStatus>? _sessionChanges;
  final _previous = <int>[];
  int _requested = 0;
  String? _error;
  bool _changed = false;
  @override
  void initState() {
    super.initState();
    // Only session-routed collections are invalidated on an account change.
    final sessions = widget.item.kind == QqSearchKind.album
        ? null
        : widget.client.accountApi?.sessions;
    final epoch = sessions?.epoch;
    _sessionChanges = sessions?.changes.listen((_) {
      if (!mounted || sessions.epoch == epoch) return;
      _owner?.cancel();
      setState(() {
        _changed = true;
        _owner = null;
        _page = null;
        _error = '账号已变化，请返回后重新打开。';
      });
    });
    unawaited(_load(0));
  }

  @override
  void dispose() {
    _owner?.cancel();
    unawaited(_sessionChanges?.cancel());
    super.dispose();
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

  @override
  Widget build(BuildContext context) {
    final page = _page, item = widget.item;
    final tracks = page?.tracks ?? const <QqTrack>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: ListView(
              key: ValueKey('collection-${item.kind.name}-${page?.offset}'),
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                Text(
                  [
                    item.kind.label,
                    if (item.subtitle.isNotEmpty) item.subtitle,
                    if (page?.total != null) '${page!.total} 首',
                  ].join(' · '),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                if (_owner != null) const LinearProgressIndicator(),
                if (_error case final error?) ...[
                  Text(error),
                  if (!_changed)
                    TextButton(
                      onPressed: () => _load(_requested),
                      child: const Text('重试'),
                    ),
                ],
                if (page != null &&
                    tracks.isEmpty &&
                    _owner == null &&
                    _error == null)
                  const Center(child: Text('暂无曲目')),
                if (tracks.isNotEmpty)
                  Wrap(
                    spacing: 12,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: () => widget.playback.playQueue(tracks),
                        icon: const Icon(Icons.play_arrow_rounded),
                        label: const Text('播放本页'),
                      ),
                      TextButton(
                        onPressed: () {
                          final added = widget.playback.append(tracks);
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('已加入 $added 首')),
                          );
                        },
                        child: const Text('加入队列'),
                      ),
                    ],
                  ),
                for (final (i, track) in tracks.indexed)
                  ListTile(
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
                    onTap: () =>
                        widget.playback.playQueue(tracks, startIndex: i),
                    trailing: widget.onDownload == null
                        ? null
                        : TrackActionMenu(
                            onDownload: () {
                              if (!_changed) widget.onDownload?.call(track);
                            },
                          ),
                  ),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 16,
                  children: [
                    if (_previous.isNotEmpty && !_changed)
                      TextButton(
                        onPressed: _owner == null
                            ? () => _load(_previous.last)
                            : null,
                        child: const Text('上一页'),
                      ),
                    if (page != null &&
                        page.hasMore &&
                        page.nextOffset <= 10000)
                      TextButton(
                        onPressed: _owner == null
                            ? () => _load(page.nextOffset)
                            : null,
                        child: const Text('下一页'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
