import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../audio/controlled_pcm.dart';
import '../../online/domain/online_error.dart';
import '../../online/qq/qq_track.dart';
import '../../online/qq/qq_track_comments.dart';
import 'track_comment_media.dart';

/// Each sort owns its pages, count, error and cancellation token.
class TrackCommentsFeed {
  List<QqTrackComment> _comments = const [];
  int? _total;
  int _page = 0;
  bool _loading = false, _hasMore = false;
  String? _error;
  PcmCancellation? _request;

  List<QqTrackComment> get comments => _comments;
  int? get total => _total;
  bool get loading => _loading;
  bool get hasMore => _hasMore;
  String? get error => _error;
}

/// One visible song owns both feeds. Old replies cannot publish after a song
/// change, even when an injected transport ignores cancellation.
class TrackCommentsController extends ChangeNotifier {
  TrackCommentsController({QqTrack? track, QqTrackCommentsLoader? loadPage}) {
    _track = track;
    _loadPage = loadPage;
  }

  QqTrack? _track;
  QqTrackCommentsLoader? _loadPage;
  final _feeds = {
    for (final sort in QqTrackCommentSort.values) sort: TrackCommentsFeed(),
  };
  int _generation = 0;
  bool _disposed = false;

  QqTrack? get track => _track;
  bool get available => _track != null && _loadPage != null;
  TrackCommentsFeed feed(QqTrackCommentSort sort) => _feeds[sort]!;
  TrackCommentsFeed get _latest => feed(QqTrackCommentSort.latest);
  List<QqTrackComment> get comments => _latest.comments;
  // The toolbar badge always uses latest's total, regardless of the open tab.
  int? get total => _latest.total;
  bool get loading => _latest.loading;
  bool get hasMore => _latest.hasMore;
  String? get error => _latest.error;

  void setTrack(QqTrack? track, QqTrackCommentsLoader? loadPage) {
    if (_disposed) return;
    final same =
        _track?.identity == track?.identity &&
        _track?.songId == track?.songId &&
        _loadPage == loadPage;
    _track = track;
    _loadPage = loadPage;
    if (same) return;
    _generation++;
    for (final sort in QqTrackCommentSort.values) {
      feed(sort)._request?.cancel();
      _feeds[sort] = TrackCommentsFeed();
    }
    notifyListeners();
    unawaited(load());
  }

  Future<void> load({QqTrackCommentSort sort = QqTrackCommentSort.latest}) {
    final current = feed(sort);
    return _loadPageNumber(sort, current._page == 0 ? 1 : current._page + 1);
  }

  Future<void> retry({QqTrackCommentSort sort = QqTrackCommentSort.latest}) =>
      load(sort: sort);

  Future<void> ensureLoaded(QqTrackCommentSort sort) async {
    final current = feed(sort);
    if (current.total == null && current.error == null) await load(sort: sort);
  }

  void cancelPending() {
    if (_disposed || !_feeds.values.any((feed) => feed.loading)) return;
    _generation++;
    for (final feed in _feeds.values) {
      feed._request?.cancel();
      feed._request = null;
      feed._loading = false;
    }
    notifyListeners();
  }

  Future<void> _loadPageNumber(QqTrackCommentSort sort, int page) async {
    final feed = this.feed(sort);
    final track = _track, loader = _loadPage;
    if (_disposed || feed.loading || track == null || loader == null) return;
    if (feed._page != 0 && !feed.hasMore) return;
    final generation = _generation;
    final request = feed._request = PcmCancellation();
    bool current() =>
        !_disposed &&
        generation == _generation &&
        identical(feed._request, request);
    feed._loading = true;
    feed._error = null;
    notifyListeners();
    try {
      final result = await loader(
        track,
        page: page,
        sort: sort,
        cancellation: request,
      );
      request.check();
      if (!current()) return;
      if (result.page != page || result.total < 0) {
        throw const OnlineException(OnlineErrorKind.malformedResponse);
      }
      final ids = feed.comments.map((item) => item.id).toSet();
      final added = result.comments.where((item) => ids.add(item.id)).toList();
      if (page > 1 && added.isEmpty && result.hasMore) {
        throw const OnlineException(OnlineErrorKind.malformedResponse);
      }
      feed._comments = List.unmodifiable([...feed.comments, ...added]);
      feed._page = page;
      feed._total = result.total;
      feed._hasMore = result.hasMore;
    } on PcmCancelled {
      // Cancellation belongs to the previous song or to a closed panel.
    } catch (error) {
      if (current()) {
        feed._error = _commentError(error);
      }
    } finally {
      if (current()) {
        feed._loading = false;
        feed._request = null;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    for (final feed in _feeds.values) {
      feed._request?.cancel();
    }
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
  Widget build(BuildContext context) => DefaultTabController(
    length: QqTrackCommentSort.values.length,
    child: AnimatedBuilder(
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
                                track.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: colors.onSurfaceVariant,
                                ),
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
                TabBar(
                  tabs: [
                    for (final sort in QqTrackCommentSort.values)
                      Tab(
                        key: ValueKey('comments-tab-${sort.name}'),
                        text:
                            '${sort == QqTrackCommentSort.hot ? '热门' : '最新'} · ${_controller.feed(sort).total ?? '—'}',
                      ),
                  ],
                ),
                Expanded(
                  child: TabBarView(
                    key: ValueKey((
                      _controller,
                      _controller.track?.identity,
                      _controller.track?.songId,
                      _controller._loadPage,
                    )),
                    children: [
                      for (final sort in QqTrackCommentSort.values)
                        _CommentFeedPage(controller: _controller, sort: sort),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

class _CommentFeedPage extends StatefulWidget {
  const _CommentFeedPage({required this.controller, required this.sort});
  final TrackCommentsController controller;
  final QqTrackCommentSort sort;

  @override
  State<_CommentFeedPage> createState() => _CommentFeedPageState();
}

class _CommentFeedPageState extends State<_CommentFeedPage>
    with AutomaticKeepAliveClientMixin {
  final _scroll = ScrollController(keepScrollOffset: false);

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(widget.controller.ensureLoaded(widget.sort));
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final controller = widget.controller;
    final feed = controller.feed(widget.sort);
    if (!controller.available) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('本地歌曲没有在线歌曲 ID，暂不支持评论。'),
        ),
      );
    }
    if (feed.comments.isEmpty &&
        (feed.loading || feed.total == null && feed.error == null)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (feed.comments.isEmpty && feed.error == null) {
      return const Center(child: Text('还没有评论'));
    }
    return ListView.separated(
      key: PageStorageKey(widget.sort),
      controller: _scroll,
      padding: const EdgeInsets.all(20),
      itemCount: feed.comments.length + 1,
      separatorBuilder: (_, _) => const Divider(height: 28),
      itemBuilder: (context, index) {
        if (index < feed.comments.length) {
          return _CommentRow(comment: feed.comments[index]);
        }
        if (feed.error case final error?) {
          return Column(
            children: [
              Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: feed.loading
                    ? null
                    : () => controller.retry(sort: widget.sort),
                child: const Text('重试'),
              ),
            ],
          );
        }
        if (feed.loading) {
          return const Center(child: CircularProgressIndicator());
        }
        if (feed.hasMore) {
          return Center(
            child: TextButton(
              onPressed: () => controller.load(sort: widget.sort),
              child: const Text('加载更多评论'),
            ),
          );
        }
        return Center(
          child: Text(
            feed.comments.length < (feed.total ?? 0) ? '暂无更多可显示的评论' : '已显示全部评论',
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
            TrackCommentAvatar(comment: comment),
            const SizedBox(width: 10),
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
        if (comment.text.isNotEmpty)
          Text(comment.text, style: const TextStyle(height: 1.5)),
        if (comment.images.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: TrackCommentImages(images: comment.images),
          ),
        if (comment.replies.isNotEmpty)
          ExpansionTile(
            key: PageStorageKey(comment.id),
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
