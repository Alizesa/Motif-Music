import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../online/qq/auth/qq_auth_client.dart';
import '../../online/qq/auth/qq_credential.dart';
import '../../online/qq/auth/qq_login_controller.dart';
import '../../online/qq/auth/qq_login_protocol.dart';
import '../../online/qq/auth/qq_session_manager.dart';
import '../../online/qq/qq_account_api.dart';
import 'qq_account_name.dart';
import 'qq_verification_page.dart';

class QqLoginPage extends StatefulWidget {
  const QqLoginPage({
    super.key,
    required this.sessions,
    required this.client,
    this.accountApi,
    this.verifier,
  });
  final QqSessionManager sessions;
  final QqAuthClient client;
  final QqAccountApi? accountApi;
  final QqVerify? verifier;
  @override
  State<QqLoginPage> createState() => _QqLoginPageState();
}

class _QqLoginPageState extends State<QqLoginPage> {
  late final QqLoginController _login;
  final _phone = TextEditingController();
  final _country = TextEditingController(text: '86');
  final _code = TextEditingController();
  bool _phoneLogin = true;
  QqQrMethod _method = QqQrMethod.qq;
  bool _popping = false;
  late final QqAccount? _previousAccount;
  @override
  void initState() {
    super.initState();
    _previousAccount = widget.sessions.account;
    _login = QqLoginController(
      sessions: widget.sessions,
      client: widget.client,
      verify:
          widget.verifier ??
          (challenge) => showQqVerification(context, challenge),
    )..addListener(_listen);
    unawaited(_login.startPhone());
  }

  void _listen() {
    if (_login.status == QqLoginUiStatus.success && !_popping) {
      _popping = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).pop();
      });
    }
  }

  @override
  void dispose() {
    _login.removeListener(_listen);
    _login.dispose();
    _phone.dispose();
    _country.dispose();
    _code.dispose();
    super.dispose();
  }

  void _toggleLoginMode() {
    FocusScope.of(context).unfocus();
    setState(() => _phoneLogin = !_phoneLogin);
    if (_phoneLogin) {
      unawaited(_login.startPhone());
    } else {
      unawaited(_login.startQr(_method));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(_previousAccount == null ? '登录 QQ 音乐' : '切换 QQ 音乐账号'),
    ),
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: (constraints.maxHeight - 32).clamp(0, double.infinity),
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: AnimatedBuilder(
                  animation: _login,
                  builder: (context, _) => _buildLoginCard(context),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _buildLoginCard(BuildContext context) => Card(
    key: const Key('qq-login-card'),
    margin: EdgeInsets.zero,
    elevation: 0,
    color: Theme.of(context).colorScheme.surfaceContainerLow,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(24),
      side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
    ),
    clipBehavior: Clip.antiAlias,
    child: Stack(
      children: [
        Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 56),
                child: Text(
                  _phoneLogin ? '手机号登录' : '扫码登录',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
              ),
              if (_previousAccount case final account?) ...[
                const SizedBox(height: 16),
                QqAccountName(
                  account: account,
                  api: widget.accountApi,
                  builder: (name) => Text(
                    '当前账号：$name\n新账号登录成功后才替换，取消或失败保留原账号。',
                    key: const Key('qq-switch-account-notice'),
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ),
              ],
              const SizedBox(height: 32),
              if (!_phoneLogin) ...[
                SegmentedButton<QqQrMethod>(
                  segments: const [
                    ButtonSegment(value: QqQrMethod.qq, label: Text('手机 QQ')),
                    ButtonSegment(value: QqQrMethod.wechat, label: Text('微信')),
                  ],
                  selected: {_method},
                  onSelectionChanged: _login.working
                      ? null
                      : (values) {
                          setState(() => _method = values.single);
                          unawaited(_login.startQr(_method));
                        },
                ),
                const SizedBox(height: 24),
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 240),
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: _login.qr == null
                          ? _login.status == QqLoginUiStatus.loading
                                ? const Center(
                                    child: CircularProgressIndicator(),
                                  )
                                : const Icon(Icons.qr_code_rounded, size: 96)
                          : ColoredBox(
                              color: Colors.white,
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Image.memory(
                                  _login.qr!.image,
                                  fit: BoxFit.contain,
                                  errorBuilder: (_, _, _) =>
                                      const Icon(Icons.error_outline_rounded),
                                ),
                              ),
                            ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(_login.message, textAlign: TextAlign.center),
                const SizedBox(height: 16),
                OutlinedButton.icon(
                  key: const Key('qq-refresh-qr'),
                  onPressed: _login.working
                      ? null
                      : () => unawaited(_login.startQr(_method)),
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('刷新二维码'),
                ),
              ] else ...[
                Row(
                  children: [
                    SizedBox(
                      width: 96,
                      child: TextField(
                        controller: _country,
                        keyboardType: TextInputType.phone,
                        decoration: const InputDecoration(
                          labelText: '地区码',
                          prefixText: '+',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        key: const Key('qq-login-phone'),
                        controller: _phone,
                        keyboardType: TextInputType.phone,
                        autofillHints: const [
                          AutofillHints.telephoneNumberNational,
                        ],
                        decoration: const InputDecoration(labelText: '手机号'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                TextField(
                  key: const Key('qq-login-code'),
                  controller: _code,
                  keyboardType: TextInputType.number,
                  obscureText: true,
                  autofillHints: const [AutofillHints.oneTimeCode],
                  decoration: const InputDecoration(labelText: '验证码'),
                ),
                const SizedBox(height: 16),
                OutlinedButton(
                  key: const Key('qq-send-code'),
                  onPressed: _login.working || _login.sendWaitSeconds > 0
                      ? null
                      : () => unawaited(
                          _login.sendCode(_phone.text, _country.text),
                        ),
                  child: Text(
                    _login.sendWaitSeconds > 0
                        ? '${_login.sendWaitSeconds} 秒后重试'
                        : '获取验证码',
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton(
                  key: const Key('qq-submit-sms'),
                  onPressed: _login.working
                      ? null
                      : () => unawaited(
                          _login.loginPhone(
                            _phone.text,
                            _country.text,
                            _code.text,
                          ),
                        ),
                  child: const Text('登录'),
                ),
                if (_login.working)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: LinearProgressIndicator(),
                  ),
              ],
              if (_login.error case final error?) ...[
                const SizedBox(height: 20),
                Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
        Positioned(
          top: 0,
          right: 0,
          child: _LoginModeCorner(
            phoneLogin: _phoneLogin,
            onPressed: _login.working ? null : _toggleLoginMode,
          ),
        ),
      ],
    ),
  );
}

class _LoginModeCorner extends StatelessWidget {
  const _LoginModeCorner({required this.phoneLogin, required this.onPressed});

  final bool phoneLogin;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: phoneLogin ? '切换到扫码登录' : '切换到手机号登录',
      child: Semantics(
        button: true,
        enabled: onPressed != null,
        child: ClipPath(
          clipper: const _LoginCornerClipper(),
          child: Material(
            color: onPressed == null
                ? colors.surfaceContainerHighest
                : colors.primaryContainer,
            child: InkWell(
              key: const Key('qq-login-mode-toggle'),
              onTap: onPressed,
              child: SizedBox.square(
                dimension: 80,
                child: Icon(
                  phoneLogin
                      ? Icons.qr_code_rounded
                      : Icons.phone_android_rounded,
                  size: 56,
                  color: onPressed == null
                      ? colors.onSurface.withValues(alpha: 0.38)
                      : colors.onPrimaryContainer,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LoginCornerClipper extends CustomClipper<Path> {
  const _LoginCornerClipper();

  @override
  Path getClip(Size size) => Path()
    ..lineTo(size.width, 0)
    ..lineTo(size.width, size.height)
    ..close();

  @override
  bool shouldReclip(_LoginCornerClipper oldClipper) => false;
}
