import 'package:material_ui/material_ui.dart';

import '../../online/qq/auth/qq_credential.dart';
import '../../online/qq/qq_account_api.dart';

class QqAccountName extends StatelessWidget {
  const QqAccountName({
    super.key,
    required this.account,
    this.api,
    this.builder,
  });

  final QqAccount account;
  final QqAccountApi? api;
  final Widget Function(String name)? builder;

  @override
  Widget build(BuildContext context) {
    Widget label(String name) =>
        builder?.call(name) ??
        Text(name, maxLines: 1, overflow: TextOverflow.ellipsis);

    final nickname = account.nickname;
    if (nickname != null) return label(nickname);
    final source = api;
    if (source == null) return label(QqAccount.fallbackName);
    return FutureBuilder<String?>(
      // Do not retain the previous account's data while the next one loads.
      key: ObjectKey(account),
      future: source.profileNickname(account),
      builder: (_, result) => label(
        result.connectionState == ConnectionState.done
            ? result.data ?? QqAccount.fallbackName
            : '…',
      ),
    );
  }
}
