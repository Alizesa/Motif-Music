import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:material_ui/material_ui.dart';

import '../../online/qq/auth/qq_session_manager.dart';
import '../../online/qq/qq_account_api.dart';
import '../../online/qq/qq_home_controller.dart';
import '../../online/qq/qq_home_models.dart';
import '../account/qq_account_avatar.dart';
import '../account/qq_account_name.dart';
import '../player/catalog_player_widgets.dart';
import 'featured_card.dart';

class MotifHomeTab extends StatelessWidget {
  const MotifHomeTab({
    super.key,
    required this.onOpenSearch,
    this.controller,
    this.onDaily,
    this.onRadio,
    this.onHeartRadar,
    this.onPlaylist,
    this.onSong,
  });
  final VoidCallback onOpenSearch;
  final QqHomeController? controller;
  final VoidCallback? onDaily;
  final VoidCallback? onRadio;
  final VoidCallback? onHeartRadar;
  final void Function(QqPlaylist)? onPlaylist;
  final void Function(QqRecommendedSong)? onSong;

  @override
  Widget build(BuildContext context) {
    final home = controller;
    final signedIn = home != null && home.sessions.account != null;
    final list = ListView(
      key: const PageStorageKey('home-scroll'),
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.fromLTRB(
        20,
        8,
        20,
        28 + MediaQuery.paddingOf(context).bottom,
      ),
      children: [
        Text('为你推荐', style: Theme.of(context).textTheme.headlineSmall),
        const SizedBox(height: 12),
        _FeaturedCarousel(
          controller: home,
          onDaily: onDaily,
          onRadio: onRadio,
          onHeartRadar: onHeartRadar,
        ),
        if (signedIn) ...[
          const SizedBox(height: 24),
          if (home.loading('feed')) const LinearProgressIndicator(),
          _SongRecommendations(controller: home, onSong: onSong),
          const SizedBox(height: 24),
          _PlaylistRecommendations(controller: home, onPlaylist: onPlaylist),
          if (home.error('feed') case final error?)
            _RetryMessage(
              message: error,
              onRetry: () => unawaited(home.retry('feed')),
            ),
        ],
      ],
    );
    return Scaffold(
      appBar: AppBar(
        title: const Text('Motif'),
        actions: [
          IconButton(
            key: const Key('home-search-entry'),
            tooltip: '搜索',
            onPressed: onOpenSearch,
            icon: const Icon(Icons.search_rounded),
          ),
        ],
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080),
          child: ScrollConfiguration(
            behavior: ScrollConfiguration.of(context).copyWith(
              dragDevices: {
                ...ScrollConfiguration.of(context).dragDevices,
                PointerDeviceKind.mouse,
              },
            ),
            child: RefreshIndicator(
              onRefresh: () =>
                  home?.refresh(force: true) ?? Future<void>.value(),
              child: list,
            ),
          ),
        ),
      ),
    );
  }
}

// Preview the two list pages without querying recent playlists. Radio always
// uses the first track of its own batch, even when that track has no cover.
List<Uri> _featuredCovers(QqHomeController home) {
  final daily = home.daily.map((track) => track.artwork).whereType<Uri>();
  final covers = <Uri>{?daily.firstOrNull};
  for (final shelf in home.feed?.shelves ?? const <QqSongShelf>[]) {
    for (final song in shelf.pages.expand((page) => page)) {
      final uri = song.track?.artwork ?? song.artwork;
      if (uri != null) covers.add(uri);
      if (covers.length == 3) return covers.toList();
    }
  }
  return (covers..addAll(daily)).take(3).toList();
}

class _FeaturedCarousel extends StatefulWidget {
  const _FeaturedCarousel({
    this.controller,
    this.onDaily,
    this.onRadio,
    this.onHeartRadar,
  });
  final QqHomeController? controller;
  final VoidCallback? onDaily;
  final VoidCallback? onRadio;
  final VoidCallback? onHeartRadar;
  @override
  State<_FeaturedCarousel> createState() => _FeaturedCarouselState();
}

class _FeaturedCarouselState extends State<_FeaturedCarousel>
    with AutomaticKeepAliveClientMixin<_FeaturedCarousel> {
  // Keep this small header and its indicator together offscreen. Its page
  // number must never be saved to the vertical list's pixel-offset slot.
  final _controller = PageController(viewportFraction: 0.94, keepPage: false);
  int _page = 0;
  static const _cards = [
    ('每日推荐', '30 首', Icons.today_rounded, '每天为你精选'),
    ('猜你喜欢', null, Icons.auto_awesome_rounded, '让喜欢的旋律继续'),
    ('红心雷达', null, Icons.favorite_rounded, '根据你的喜好推荐歌曲'),
  ];

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = Theme.of(context);
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.5);
    final home = widget.controller;
    final loggedIn = home != null && home.sessions.account != null;
    final covers = loggedIn ? _featuredCovers(home) : const <Uri>[];
    final actions = [widget.onDaily, widget.onRadio, widget.onHeartRadar];
    return Column(
      children: [
        SizedBox(
          height: 180 * scale,
          child: PageView.builder(
            key: const Key('home-featured-carousel'),
            controller: _controller,
            onPageChanged: (index) => setState(() => _page = index),
            itemCount: _cards.length,
            itemBuilder: (context, index) {
              final (title, count, icon, subtitle) = _cards[index];
              var description = subtitle;
              var action = loggedIn ? '查看歌曲' : '登录后查看';
              var cover = index == 0 ? covers.firstOrNull : covers.lastOrNull;
              if (index == 1) {
                final first = home?.radio.firstOrNull;
                cover = first?.artwork;
                if (!loggedIn) {
                  action = '登录后播放';
                } else if (first != null) {
                  description = [
                    first.title,
                    if (first.artists.isNotEmpty) first.artists.join('、'),
                  ].join(' · ');
                  action = '直接播放';
                } else if (home.loading('radio')) {
                  description = '正在获取今日推荐…';
                  action = '直接播放';
                } else {
                  description = home.error('radio') != null ? '推荐获取失败' : '暂无推荐';
                  action = '重试并播放';
                }
              }
              return FeaturedCard(
                key: ValueKey('home-featured-$index'),
                title: title,
                count: count,
                icon: icon,
                subtitle: description,
                action: action,
                actionIcon: index == 1
                    ? Icons.play_arrow_rounded
                    : Icons.arrow_forward_rounded,
                cover: cover,
                onTap: actions[index],
              );
            },
          ),
        ),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var index = 0; index < _cards.length; index++)
              Semantics(
                key: ValueKey('home-featured-dot-$index'),
                label: '${_cards[index].$1}，第 ${index + 1} 页',
                selected: _page == index,
                button: true,
                child: InkWell(
                  onTap: () => _controller.animateToPage(
                    index,
                    duration: const Duration(milliseconds: 240),
                    curve: Curves.easeOut,
                  ),
                  child: SizedBox(
                    width: 40,
                    height: 32,
                    child: Center(
                      child: Container(
                        width: _page == index ? 20 : 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: _page == index
                              ? theme.colorScheme.primary
                              : theme.colorScheme.outlineVariant,
                          borderRadius: BorderRadius.circular(6),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _SongRecommendations extends StatelessWidget {
  const _SongRecommendations({required this.controller, this.onSong});
  final QqHomeController controller;
  final void Function(QqRecommendedSong)? onSong;
  @override
  Widget build(BuildContext context) {
    final shelves = controller.feed?.shelves ?? [];
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('歌曲推荐', style: Theme.of(context).textTheme.titleLarge),
        if (controller.feed != null &&
            shelves.isEmpty &&
            !controller.loading('feed') &&
            controller.error('feed') == null)
          const Padding(padding: EdgeInsets.all(16), child: Text('暂无歌曲推荐')),
        for (final shelf in shelves) ...[
          const SizedBox(height: 12),
          if (shelf.title.isNotEmpty)
            Text(shelf.title, style: Theme.of(context).textTheme.titleMedium),
          SizedBox(
            height: 228 * scale,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              key: PageStorageKey((
                'home-songs',
                controller.sessions.epoch,
                shelf.id,
                shelf.title,
              )),
              itemCount: shelf.pages.length,
              itemBuilder: (context, index) => SizedBox(
                width: 340,
                child: Card(
                  child: Column(
                    children: [
                      for (final song in shelf.pages[index])
                        Expanded(
                          child: ListTile(
                            leading: song.track != null
                                ? SongArtwork(track: song.track)
                                : _Cover(uri: song.artwork, size: 44),
                            title: Text(
                              song.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              song.artists.join('、'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onTap: onSong == null ? null : () => onSong!(song),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _PlaylistRecommendations extends StatelessWidget {
  const _PlaylistRecommendations({required this.controller, this.onPlaylist});
  final QqHomeController controller;
  final void Function(QqPlaylist)? onPlaylist;
  @override
  Widget build(BuildContext context) {
    final items = controller.playlists;
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('个性化歌单', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 12),
        if (controller.feed != null &&
            items.isEmpty &&
            !controller.loading('feed') &&
            controller.error('feed') == null)
          const Padding(padding: EdgeInsets.all(16), child: Text('暂无推荐歌单')),
        if (items.isNotEmpty)
          SizedBox(
            height: 220 * scale,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              key: PageStorageKey((
                'home-playlists',
                controller.sessions.epoch,
              )),
              itemCount: items.length,
              itemBuilder: (context, index) {
                final playlist = items[index];
                return SizedBox(
                  width: 176,
                  child: Card(
                    child: InkWell(
                      onTap: onPlaylist == null
                          ? null
                          : () => onPlaylist!(playlist),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _Cover(uri: playlist.artwork, size: 128),
                            const SizedBox(height: 10),
                            Text(
                              playlist.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (playlist.subtitle.isNotEmpty)
                              Text(
                                playlist.subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

class _Cover extends StatelessWidget {
  const _Cover({this.uri, required this.size});
  final Uri? uri;
  final double size;
  @override
  Widget build(BuildContext context) {
    final placeholder = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Center(child: Icon(Icons.music_note_rounded)),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: SizedBox.square(
        dimension: size,
        child: uri == null
            ? placeholder
            : Image.network(
                uri.toString(),
                fit: BoxFit.cover,
                cacheWidth: 256,
                errorBuilder: (_, _, _) => placeholder,
              ),
      ),
    );
  }
}

class _RetryMessage extends StatelessWidget {
  const _RetryMessage({required this.message, required this.onRetry});
  final String message;
  final VoidCallback onRetry;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(message),
        TextButton(onPressed: onRetry, child: const Text('重试')),
      ],
    ),
  );
}

class MotifMyTab extends StatelessWidget {
  const MotifMyTab({
    super.key,
    required this.onOpenLibrary,
    required this.onOpenPlayer,
    required this.onOpenSettings,
    this.onToggleTheme,
    this.onOpenDownloads,
    this.onOpenLiked,
    this.sessions,
    this.accountApi,
    this.onOpenAccount,
  });
  final VoidCallback onOpenLibrary;
  final VoidCallback onOpenPlayer;
  final VoidCallback onOpenSettings;
  final VoidCallback? onToggleTheme;
  final VoidCallback? onOpenDownloads;
  final VoidCallback? onOpenLiked;
  final QqSessionManager? sessions;
  final QqAccountApi? accountApi;
  final VoidCallback? onOpenAccount;
  @override
  Widget build(BuildContext context) {
    final account = sessions?.account;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      appBar: AppBar(
        title: const Text('我的'),
        actions: [
          if (onToggleTheme case final toggleTheme?)
            IconButton(
              key: const Key('my-theme-toggle'),
              tooltip: dark ? '当前深色模式，切换到浅色模式' : '当前浅色模式，切换到深色模式',
              onPressed: toggleTheme,
              icon: Icon(
                dark ? Icons.dark_mode_outlined : Icons.light_mode_outlined,
              ),
            ),
          IconButton(
            key: const Key('my-settings'),
            tooltip: '设置',
            onPressed: onOpenSettings,
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: EdgeInsets.fromLTRB(
              20,
              20,
              20,
              20 + MediaQuery.paddingOf(context).bottom,
            ),
            children: [
              Card(
                child: ListTile(
                  key: const Key('my-qq-account'),
                  onTap: onOpenAccount,
                  leading: QqAccountAvatar(account: account, api: accountApi),
                  title: account == null
                      ? const Text('QQ 音乐账号')
                      : QqAccountName(account: account, api: accountApi),
                  subtitle: account == null
                      ? Text(sessions?.error ?? '未登录')
                      : null,
                  trailing: const Icon(Icons.chevron_right_rounded),
                ),
              ),
              const SizedBox(height: 24),
              Text('我的音乐', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 12),
              Card(
                child: Column(
                  children: [
                    if (onOpenLiked != null) ...[
                      ListTile(
                        key: const Key('my-liked-songs'),
                        leading: const Icon(Icons.favorite_border_rounded),
                        title: const Text('我喜欢'),
                        subtitle: Text(
                          account == null ? '登录 QQ 音乐后查看喜欢的歌曲' : 'QQ 音乐收藏的歌曲',
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: onOpenLiked,
                      ),
                      const Divider(height: 1),
                    ],
                    ListTile(
                      key: const Key('my-local-library'),
                      leading: const Icon(Icons.library_music_outlined),
                      title: const Text('本地曲库'),
                      subtitle: const Text('管理目录并浏览本机音乐'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: onOpenLibrary,
                    ),
                    if (onOpenDownloads != null) ...[
                      const Divider(height: 1),
                      ListTile(
                        key: const Key('my-downloads'),
                        leading: const Icon(Icons.download_outlined),
                        title: const Text('下载管理'),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: onOpenDownloads,
                      ),
                    ],
                    const Divider(height: 1),
                    ListTile(
                      leading: const Icon(Icons.play_circle_outline_rounded),
                      key: const Key('my-player'),
                      title: const Text('播放器'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: onOpenPlayer,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
