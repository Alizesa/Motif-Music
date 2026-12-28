import 'package:material_ui/material_ui.dart';

import '../../online/qq/auth/qq_credential.dart';

class QqAccountAvatar extends StatelessWidget {
  const QqAccountAvatar({super.key, required this.account});

  final QqAccount? account;
  static const double _size = 52;

  @override
  Widget build(BuildContext context) {
    final name = account?.name.trim() ?? '';
    final avatar = account?.avatar;
    final placeholder = CircleAvatar(
      radius: _size / 2,
      child: Text(
        name.isEmpty ? '我' : name.characters.first,
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
    );
    return Semantics(
      label: 'QQ 音乐账号头像',
      image: true,
      excludeSemantics: true,
      child: avatar == null
          ? placeholder
          : ClipOval(
              child: Image.network(
                avatar.toString(),
                width: _size,
                height: _size,
                cacheWidth: (_size * 3).round(),
                fit: BoxFit.cover,
                frameBuilder: (_, child, frame, _) =>
                    frame == null ? placeholder : child,
                errorBuilder: (_, _, _) => placeholder,
              ),
            ),
    );
  }
}
