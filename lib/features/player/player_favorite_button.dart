import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../online/domain/online_error.dart';
import '../../online/qq/auth/qq_session_manager.dart';
import '../../online/qq/qq_account_api.dart';
import '../../online/qq/qq_track.dart';

class PlayerFavoriteButton extends StatelessWidget {
  const PlayerFavoriteButton({
    super.key,
    required this.track,
    required this.api,
    this.onLogin,
  });

  final QqTrack? track;
  final QqAccountApi? api;
  final VoidCallback? onLogin;

  void _notice(BuildContext context, String message, {bool login = false}) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          action: login && onLogin != null
              ? SnackBarAction(label: '登录', onPressed: onLogin!)
              : null,
        ),
      );
  }

  void _login(BuildContext context) => _notice(
    context,
    api?.sessions.status == QqSessionStatus.expired
        ? 'QQ 音乐登录已失效，请重新登录。'
        : '请先登录 QQ 音乐后使用「我喜欢」。',
    login: true,
  );

  Future<void> _save(
    BuildContext context,
    QqSessionSnapshot session,
    bool liked,
  ) async {
    // Changing tracks replaces the button while the player stays mounted.
    final player = Scaffold.of(context);
    final account = api!, song = track!;
    try {
      await account.likes.setLiked(song, liked: liked, session: session);
    } catch (error) {
      if (!player.mounted) return;
      if (account.sessions.status == QqSessionStatus.expired) {
        _login(player.context);
      } else if (account.sessions.isSameLogin(session)) {
        final reason = error is OnlineException ? error.toString() : '请稍后重试。';
        final failure = liked ? '添加到「我喜欢」失败' : '取消喜欢失败';
        _notice(player.context, '《${song.title}》$failure：$reason');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final song = track, account = api;
    final dark = Theme.of(context).brightness == Brightness.dark;
    Widget button(
      String label,
      VoidCallback? action, {
      bool liked = false,
      bool busy = false,
      bool failed = false,
    }) => IconButton(
      key: const Key('player-favorite'),
      tooltip: label,
      onPressed: action,
      iconSize: 30,
      padding: EdgeInsets.zero,
      alignment: Alignment.centerRight,
      constraints: const BoxConstraints.tightFor(width: 48, height: 48),
      isSelected: liked,
      icon: Stack(
        children: [
          Icon(
            liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            color: liked
                ? (dark ? const Color(0xFFFF737A) : const Color(0xFFD82943))
                : null,
          ),
          if (busy || failed)
            Positioned(
              right: 0,
              bottom: 0,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Theme.of(context).colorScheme.surface,
                ),
                child: failed
                    ? const Icon(Icons.refresh_rounded, size: 16)
                    : const SizedBox.square(
                        dimension: 12,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
              ),
            ),
        ],
      ),
    );
    if (song == null) return button('仅支持收藏 QQ 音乐歌曲', null);
    if (account == null) return button('添加到我喜欢', () => _login(context));
    final likes = account.likes;
    return _FavoriteStatusBuilder(
      likes: likes,
      builder: (context) {
        final session = account.sessions.snapshot;
        if (account.sessions.status == QqSessionStatus.loading) {
          return button('正在读取账号', null, busy: true);
        }
        if (session.credential == null) {
          return button('添加到我喜欢', () => _login(context));
        }
        final liked = likes.isLiked(song);
        if (likes.saving || (likes.loading && likes.tracks == null)) {
          return button('正在同步「我喜欢」', null, liked: liked, busy: true);
        }
        if (likes.tracks == null) {
          return button('「我喜欢」同步失败，点击重试', () async {
            await likes.refresh();
            if (context.mounted && likes.error != null) {
              _notice(context, '「我喜欢」同步失败，请稍后重试。');
            }
          }, failed: true);
        }
        return button(
          liked ? '取消喜欢' : '添加到我喜欢',
          () => unawaited(_save(context, session, !liked)),
          liked: liked,
        );
      },
    );
  }
}

// A cold subscription can start an interactive retry. Release it as soon as
// the player pops so a late response cannot open verification on the way out.
class _FavoriteStatusBuilder extends StatefulWidget {
  _FavoriteStatusBuilder({required this.likes, required this.builder})
    : super(key: ObjectKey(likes));

  final QqLikedSongs likes;
  final WidgetBuilder builder;

  @override
  State<_FavoriteStatusBuilder> createState() => _FavoriteStatusBuilderState();
}

class _FavoriteStatusBuilderState extends State<_FavoriteStatusBuilder> {
  StreamSubscription<void>? _subscription;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A track change can rebuild the button during the reverse transition.
    if (ModalRoute.of(context)?.isActive == false) return;
    _subscription ??= widget.likes.changes.listen((_) => setState(() {}));
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) unawaited(_subscription?.cancel());
    },
    child: widget.builder(context),
  );
}
