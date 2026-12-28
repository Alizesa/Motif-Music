import 'package:material_ui/material_ui.dart';

import '../../online/qq/auth/qq_credential.dart';
import '../../online/qq/auth/qq_login_protocol.dart' show qqBrowserUserAgent;
import '../../online/qq/qq_account_api.dart';

class QqAccountAvatar extends StatelessWidget {
  const QqAccountAvatar({super.key, required this.account, this.api});

  final QqAccount? account;
  final QqAccountApi? api;
  static const double _size = 52;

  @override
  Widget build(BuildContext context) {
    final user = account;
    final name = user?.name.trim() ?? '';
    final placeholder = CircleAvatar(
      radius: _size / 2,
      child: Text(
        name.isEmpty ? '我' : name.characters.first,
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
    );

    Widget image(Uri url, Widget Function() onError) {
      // Image requests never inherit the profile request's cookies.
      final host = url.host;
      final referer =
          host == 'gtimg.cn' ||
          host.endsWith('.gtimg.cn') ||
          ((host == 'y.qq.com' || host.endsWith('.y.qq.com')) &&
              url.path.startsWith('/music/photo_new/'));
      return Image.network(
        url.toString(),
        key: ValueKey(url),
        headers: {
          'User-Agent': qqBrowserUserAgent,
          if (referer) 'Referer': 'https://y.qq.com/',
        },
        width: _size,
        height: _size,
        cacheWidth: (_size * 3).round(),
        fit: BoxFit.cover,
        frameBuilder: (_, child, frame, _) =>
            frame == null ? placeholder : child,
        errorBuilder: (_, _, _) => onError(),
      );
    }

    final primary = user?.avatar;
    final logo = user?.fallbackAvatar;
    Widget fallback() => logo == null || logo == primary
        ? placeholder
        : image(logo, () => placeholder);

    Widget profile() {
      final source = api;
      if (user == null || source == null) return fallback();
      return FutureBuilder<Uri?>(
        key: ValueKey(user),
        future: source.profileAvatar(user),
        builder: (_, result) {
          if (result.connectionState != ConnectionState.done) {
            return placeholder;
          }
          final url = result.data;
          if (url == null || url == primary || url == logo) return fallback();
          return image(url, fallback);
        },
      );
    }

    return Semantics(
      label: 'QQ 音乐账号头像',
      image: true,
      excludeSemantics: true,
      child: ClipOval(
        child: primary == null ? profile() : image(primary, profile),
      ),
    );
  }
}
