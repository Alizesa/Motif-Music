import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../audio/controlled_pcm.dart';
import '../../online/domain/online_error.dart';
import '../../online/qq/qq_track.dart';
import '../../online/qq/qq_track_comments.dart';

/// One visible song owns both its count and pages. Old replies cannot publish
/// after a song change, even when an injected transport ignores cancellation.
class TrackCommentsController extends ChangeNotifier {
  TrackCommentsController({QqTrack? track, QqTrackCommentsLoader? loadPage}) {
    _track = track;
    _loadPage = loadPage;
  }

  QqTrack? _track;
  QqTrackCommentsLoader? _loadPage;
  PcmCancellation? _request;
  int _generation = 0;
  int _page = 0;
  bool _disposed = false;
  List<QqTrackComment> _comments = const [];
  int? _total;
  bool _loading = false, _hasMore = false;
  String? _error;

  QqTrack? get track => _track;
  bool get available => _track != null && _loadPage != null;
  List<QqTrackComment> get comments => _comments;
  int? get total => _total;
  bool get loading => _loading;
  bool get hasMore => _hasMore;
  String? get error => _error;

  void setTrack(QqTrack? track, QqTrackCommentsLoader? loadPage) {
    final same =
        _track?.identity == track?.identity &&
        _track?.songId == track?.songId &&
        _loadPage == loadPage;
    _track = track;
    _loadPage = loadPage;
    if (same) return;
    _generation++;
    _request?.cancel();
    _request = null;
    _comments = const [];
    _total = null;
    _page = 0;
    _loading = false;
    _hasMore = false;
    _error = null;
    notifyListeners();
    unawaited(load());
  }

  Future<void> load() => _loadPageNumber(_page == 0 ? 1 : _page + 1);

  Future<void> retry() => _loadPageNumber(_page == 0 ? 1 : _page + 1);

  void cancelPending() {
    if (_disposed || !_loading) return;
    _generation++;
    _request?.cancel();
    _request = null;
    _loading = false;
    notifyListeners();
  }

  Future<void> _loadPageNumber(int page) async {
    final track = _track, loader = _loadPage;
    if (_disposed || _loading || track == null || loader == null) return;
    if (_page != 0 && !_hasMore) return;
    final generation = ++_generation;
    final request = _request = PcmCancellation();
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final result = await loader(track, page: page, cancellation: request);
      request.check();
      if (_disposed || generation != _generation) return;
      if (result.page != page || result.total < 0) {
        throw const OnlineException(OnlineErrorKind.malformedResponse);
      }
      final ids = _comments.map((item) => item.id).toSet();
      final added = result.comments.where((item) => ids.add(item.id)).toList();
      if (page > 1 && added.isEmpty && result.hasMore) {
        throw const OnlineException(OnlineErrorKind.malformedResponse);
      }
      _comments = List.unmodifiable([..._comments, ...added]);
      _page = page;
      _total = result.total;
      _hasMore = result.hasMore;
    } on PcmCancelled {
      // Cancellation belongs to the previous song or to a closed panel.
    } catch (error) {
      if (!_disposed && generation == _generation) {
        _error = _commentError(error);
      }
    } finally {
      if (!_disposed && generation == _generation) {
        _loading = false;
        _request = null;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _request?.cancel();
    super.dispose();
  }
}

String _commentError(Object error) {
  if (error is OnlineException) {
    return switch (error.kind) {
      OnlineErrorKind.malformedResponse => '评论接口返回的数据不完整，请稍后重试。',
      OnlineErrorKind.rejected ||
      OnlineErrorKind.operationRejected ||
      OnlineErrorKind.authenticationRequired ||
      OnlineErrorKind.sessionExpired => '评论接口暂不可用，来源拒绝了请求。',
      OnlineErrorKind.unsupported ||
      OnlineErrorKind.unavailable => '无法获取这首歌曲的评论，缺少可用的歌曲 ID。',
      _ => '评论加载失败：$error',
    };
  }
  return '评论加载失败，请稍后重试。';
}

typedef TrackCommentsButtonBuilder = Widget Function(
  BuildContext context,
  int? total,
  VoidCallback? open,
);

/// Optional [builder] lets the player keep a consistent toolbar layout.
/// A null `open` means the current local track has no online comment source.
class TrackCommentsButton extends StatefulWidget {
  const TrackCommentsButton({
    super.key,
    required this.track,
    required this.loadPage,
    this.builder,
  });

  final QqTrack? track;
  final QqTrackCommentsLoader? loadPage;
  final TrackCommentsButtonBuilder? builder;

  @override
  State<TrackCommentsButton> createState() => _TrackCommentsButtonState();
}

class _TrackCommentsButtonState extends State<TrackCommentsButton> {
  late final TrackCommentsController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TrackCommentsController(
      track: widget.track,
      loadPage: widget.loadPage,
    );
    unawaited(_controller.load());
  }

  @override
  void didUpdateWidget(TrackCommentsButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A modal route also listens to this controller. Publish after this build
    // to avoid notifying that sibling route while the player is rebuilding.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _controller.setTrack(widget.track, widget.loadPage);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _open() {
    if (_controller.total == null && _controller.error == null) {
      unawaited(_controller.load());
    }
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => FractionallySizedBox(
          heightFactor: 0.8,
          child: TrackCommentsSheet.controlled(controller: _controller),
        ),
      ).whenComplete(() {
        if (mounted) _controller.cancelPending();
      }),
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    builder: (context, _) {
      final open = _controller.available ? _open : null;
      if (widget.builder case final builder?) {
        return builder(context, _controller.total, open);
      }
      final colors = Theme.of(context).colorScheme;
      final tooltip = !_controller.available
          ? '本地歌曲没有在线歌曲 ID，暂不支持评论'
          : _controller.error ?? '查看歌曲评论';
      return Tooltip(
        message: tooltip,
        child: SizedBox(
          height: 68,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 64,
                height: 48,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    IconButton(
                      onPressed: open,
                      icon: const Icon(Icons.chat_bubble_outline_rounded),
                      iconSize: 26,
                      constraints: const BoxConstraints.tightFor(
                        width: 48,
                        height: 48,
                      ),
                    ),
                    Positioned(
                      top: 0,
                      right: 0,
                      child: IgnorePointer(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: colors.secondaryContainer,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            _countLabel(_controller.total),
                            style: TextStyle(
                              fontSize: 10,
                              height: 1.1,
                              color: colors.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Text('评论', style: TextStyle(fontSize: 16, height: 1.25)),
            ],
          ),
        ),
      );
    },
  );
}

String _countLabel(int? total) {
  if (total == null) return '—';
  if (total >= 10000) return '${(total / 10000).toStringAsFixed(1)}万';
  if (total > 999) return '999+';
  return '$total';
}

/// Standalone callers supply track/loader; the toolbar shares its controller
/// so opening a panel reuses the first page and follows subsequent song changes.
class TrackCommentsSheet extends StatefulWidget {
  const TrackCommentsSheet({
    super.key,
    required this.track,
    required this.loadPage,
  }) : controller = null;

  const TrackCommentsSheet.controlled({super.key, required this.controller})
    : track = null,
      loadPage = null;

  final QqTrack? track;
  final QqTrackCommentsLoader? loadPage;
  final TrackCommentsController? controller;

  @override
  State<TrackCommentsSheet> createState() => _TrackCommentsSheetState();
}

class _TrackCommentsSheetState extends State<TrackCommentsSheet> {
  late TrackCommentsController _controller;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  void _attach() {
    _controller =
        widget.controller ??
        TrackCommentsController(track: widget.track, loadPage: widget.loadPage);
    if (widget.controller == null) unawaited(_controller.load());
  }

  @override
  void didUpdateWidget(TrackCommentsSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller == null) _controller.dispose();
      _attach();
    } else if (widget.controller == null) {
      _controller.setTrack(widget.track, widget.loadPage);
    }
  }

  @override
  void dispose() {
    if (widget.controller == null) _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    builder: (context, _) {
      final colors = Theme.of(context).colorScheme;
      return Material(
        color: colors.surface,
        child: SafeArea(
          top: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 8, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '评论 · ${_controller.total ?? '—'}',
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                          if (_controller.track case final track?)
                            Text(
                              '${track.title} · 最新评论',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: colors.onSurfaceVariant),
                            ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭评论',
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(child: _body(context)),
            ],
          ),
        ),
      );
    },
  );

  Widget _body(BuildContext context) {
    if (!_controller.available) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('本地歌曲没有在线歌曲 ID，暂不支持评论。'),
        ),
      );
    }
    if (_controller.loading && _controller.comments.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_controller.comments.isEmpty && _controller.error == null) {
      return const Center(child: Text('还没有评论'));
    }
    return ListView.separated(
      key: ValueKey(_controller.track?.identity),
      padding: const EdgeInsets.all(20),
      itemCount: _controller.comments.length + 1,
      separatorBuilder: (_, _) => const Divider(height: 28),
      itemBuilder: (context, index) {
        if (index < _controller.comments.length) {
          return _CommentRow(comment: _controller.comments[index]);
        }
        if (_controller.error case final error?) {
          return Column(
            children: [
              Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _controller.loading ? null : _controller.retry,
                child: const Text('重试'),
              ),
            ],
          );
        }
        if (_controller.loading) {
          return const Center(child: CircularProgressIndicator());
        }
        if (_controller.hasMore) {
          return Center(
            child: TextButton(
              onPressed: _controller.load,
              child: const Text('加载更多评论'),
            ),
          );
        }
        return Center(
          child: Text(
            _controller.comments.length < (_controller.total ?? 0)
                ? '暂无更多可显示的评论'
                : '已显示全部评论',
          ),
        );
      },
    );
  }
}

class _CommentRow extends StatelessWidget {
  const _CommentRow({required this.comment});
  final QqTrackComment comment;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final time = comment.publishedAt?.toLocal();
    final date = time == null
        ? null
        : '${time.year}-${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')}';
    return Column(
      key: ValueKey(comment.id),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                comment.author,
                style: TextStyle(
                  color: colors.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (comment.likes case final likes?)
              Text(
                '赞 $likes',
                style: TextStyle(color: colors.onSurfaceVariant),
              ),
          ],
        ),
        if (date != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(date, style: Theme.of(context).textTheme.bodySmall),
          ),
        const SizedBox(height: 8),
        Text(comment.text, style: const TextStyle(height: 1.5)),
        if (comment.replies.isNotEmpty)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(left: 16),
            title: Text('查看 ${comment.replies.length} 条回复'),
            children: [
              for (final reply in comment.replies)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: _CommentRow(comment: reply),
                ),
            ],
          ),
      ],
    );
  }
}
