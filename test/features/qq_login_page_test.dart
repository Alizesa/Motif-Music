import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/features/account/qq_login_page.dart';
import 'package:motif/online/qq/auth/qq_auth_client.dart';
import 'package:motif/online/qq/auth/qq_session_manager.dart';
import 'package:motif/online/network/qq_account_transport.dart';

import '../online/qq_auth_fakes.dart';

void main() {
  late QqSessionManager session;
  late FakeQqAccountTransport transport;
  late QqAuthClient client;

  QqAccountResponse qrImage() => QqAccountResponse(
    status: 200,
    bytes: Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]),
    setCookies: ['qrsig=fixture; Path=/'],
  );

  void testPage(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      session = QqSessionManager(vault: MemoryQqVault());
      transport = FakeQqAccountTransport()
        ..reply = (request) async => switch (request.uri.path) {
          '/ptqrshow' || '/connect/qrcode/wx_fixture' => qrImage(),
          '/ptqrlogin' => accountResponse(
            "ptuiCB('66','0','','0','Waiting for scan');",
          ),
          '/connect/qrconnect' => accountResponse(
            '<img src="/connect/qrcode/wx_fixture">',
          ),
          _ => accountModuleResponse(request, {}),
        };
      client = QqAuthClient(transport: transport);
      try {
        await body(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        client.close();
        await session.close();
      }
    });
  }

  Future<void> mount(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double textScale = 1,
    Brightness brightness = Brightness.light,
    TargetPlatform platform = TargetPlatform.android,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: brightness, platform: platform),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: QqLoginPage(sessions: session, client: client),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tapCorner(WidgetTester tester, {bool settle = true}) async {
    final corner = find.byKey(const Key('qq-login-mode-toggle'));
    await tester.ensureVisible(corner);
    // The lower-left half is intentionally outside the triangular button.
    await tester.tapAt(tester.getTopRight(corner) + const Offset(-24, 24));
    if (settle) await tester.pumpAndSettle();
  }

  testPage('login opens directly in phone mode without a network request', (
    tester,
  ) async {
    await mount(tester);
    expect(find.text('手机号登录'), findsOneWidget);
    expect(find.byKey(const Key('qq-login-phone')), findsOneWidget);
    expect(find.byKey(const Key('qq-login-code')), findsOneWidget);
    expect(find.byType(SegmentedButton<bool>), findsNothing);
    expect(find.byTooltip('切换到扫码登录'), findsOneWidget);
    expect(find.byKey(const Key('qq-refresh-qr')), findsNothing);
    expect(transport.requests, isEmpty);

    await tester.tap(find.byKey(const Key('qq-send-code')));
    await tester.pumpAndSettle();
    expect(transport.requests, isEmpty);
    expect(find.text('请输入正确的手机号和地区码。'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('qq-login-phone')),
      '13800000000',
    );
    await tester.tap(find.byKey(const Key('qq-send-code')));
    await tester.pumpAndSettle();
    expect(transport.requests, hasLength(1));
    expect(
      (transport.requests.single.jsonBody!['phoneLogin'] as Map)['method'],
      'SendPhoneAuthCode',
    );
  });

  testPage(
    'switching modes, refreshing QR and cancelling keep the original account',
    (tester) async {
      await session.initialize();
      await session.completeLogin(await session.beginLogin(), testCredential());
      final old = session.snapshot;
      final vault = session.vault as MemoryQqVault;
      final saved = vault.value;
      await mount(tester);
      expect(find.text('切换 QQ 音乐账号'), findsOneWidget);
      expect(find.byKey(const Key('qq-switch-account-notice')), findsOneWidget);
      expect(session.isCurrent(old), isTrue);
      await tapCorner(tester);
      await tester.tap(find.byKey(const Key('qq-refresh-qr')));
      await tester.pumpAndSettle();
      expect(session.isCurrent(old), isTrue);
      await tapCorner(tester);
      expect(session.isCurrent(old), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(session.isCurrent(old), isTrue);
      expect(session.status, QqSessionStatus.signedIn);
      expect(vault.value, saved);
      expect(tester.takeException(), isNull);
    },
  );

  testPage('corner switches both ways, preserves input and stops QR polling', (
    tester,
  ) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField).first, '852');
    await tester.enterText(
      find.byKey(const Key('qq-login-phone')),
      '13800000000',
    );
    await tester.enterText(find.byKey(const Key('qq-login-code')), '123456');
    await tapCorner(tester);
    expect(find.text('扫码登录'), findsOneWidget);
    expect(find.byKey(const Key('qq-login-phone')), findsNothing);
    expect(find.byTooltip('切换到手机号登录'), findsOneWidget);
    expect(find.text('使用手机 QQ 扫码'), findsOneWidget);
    expect(transport.requests.single.uri.path, '/ptqrshow');
    expect(tester.testTextInput.isVisible, isFalse);

    await tapCorner(tester);
    expect(find.text('手机号登录'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      '852',
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('qq-login-phone')))
          .controller!
          .text,
      '13800000000',
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('qq-login-code')))
          .controller!
          .text,
      '123456',
    );
    await tester.pump(const Duration(seconds: 3));
    expect(transport.requests, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testPage('QR mode keeps QQ, WeChat, refresh and the selected provider', (
    tester,
  ) async {
    await mount(tester);
    await tapCorner(tester);
    await tester.tap(find.text('微信'));
    await tester.pumpAndSettle();
    expect(find.text('使用微信扫码'), findsOneWidget);
    expect(transport.requests.last.uri.path, '/connect/qrcode/wx_fixture');

    await tester.tap(find.byKey(const Key('qq-refresh-qr')));
    await tester.pumpAndSettle();
    expect(transport.requests, hasLength(5));
    await tapCorner(tester);
    await tapCorner(tester);
    expect(find.text('使用微信扫码'), findsOneWidget);
    expect(transport.requests, hasLength(7));
    await tester.tap(find.text('手机 QQ'));
    await tester.pumpAndSettle();
    expect(find.text('使用手机 QQ 扫码'), findsOneWidget);
    expect(transport.requests.last.uri.path, '/ptqrshow');
  });

  testPage('SMS requests keep the corner disabled and retain the cooldown', (
    tester,
  ) async {
    final pending = Completer<QqAccountResponse>();
    transport.reply = (_) => pending.future;
    await mount(tester);
    await tester.enterText(
      find.byKey(const Key('qq-login-phone')),
      '13800000000',
    );
    await tester.tap(find.byKey(const Key('qq-send-code')));
    await tester.pump();
    expect(
      tester
          .widget<InkWell>(find.byKey(const Key('qq-login-mode-toggle')))
          .onTap,
      isNull,
    );
    await tapCorner(tester, settle: false);
    expect(find.text('手机号登录'), findsOneWidget);
    expect(transport.requests, hasLength(1));

    pending.complete(accountModuleResponse(transport.requests.single, {}));
    await tester.pumpAndSettle();
    await tapCorner(tester);
    await tapCorner(tester);
    expect(
      tester
          .widget<OutlinedButton>(find.byKey(const Key('qq-send-code')))
          .onPressed,
      isNull,
    );
    expect(find.textContaining('秒后重试'), findsOneWidget);
  });

  testPage(
    'QR loading disables switching and a failed request permits return',
    (tester) async {
      final pending = Completer<QqAccountResponse>();
      transport.reply = (_) => pending.future;
      await mount(tester);
      await tapCorner(tester, settle: false);
      await tester.pump();
      expect(find.text('扫码登录'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(
        tester
            .widget<InkWell>(find.byKey(const Key('qq-login-mode-toggle')))
            .onTap,
        isNull,
      );
      pending.complete(QqAccountResponse(status: 500, bytes: Uint8List(0)));
      await tester.pumpAndSettle();
      expect(find.text('登录未完成，请重试'), findsOneWidget);
      await tapCorner(tester);
      expect(find.text('手机号登录'), findsOneWidget);
      expect(find.text('登录未完成，请重试'), findsNothing);
    },
  );

  testPage('successful SMS login still saves the account and closes the page', (
    tester,
  ) async {
    transport.reply = (request) async => accountModuleResponse(
      request,
      (request.jsonBody!['phoneLogin'] as Map)['method'] == 'Login'
          ? loginData()
          : {},
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) =>
                      QqLoginPage(sessions: session, client: client),
                ),
              ),
              child: const Text('打开登录'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开登录'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('qq-login-phone')),
      '13800000000',
    );
    await tester.tap(find.byKey(const Key('qq-send-code')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('qq-login-code')), '123456');
    await tester.tap(find.byKey(const Key('qq-submit-sms')));
    await tester.pumpAndSettle();
    expect(session.account?.id, '42');
    expect(find.byType(QqLoginPage), findsNothing);
    expect(find.text('打开登录'), findsOneWidget);
  });

  for (final (platform, size, scale, brightness) in [
    (TargetPlatform.android, const Size(320, 568), 1.0, Brightness.light),
    (TargetPlatform.android, const Size(390, 844), 2.0, Brightness.dark),
    (TargetPlatform.android, const Size(640, 360), 1.0, Brightness.light),
    (TargetPlatform.windows, const Size(1280, 800), 1.0, Brightness.light),
    (TargetPlatform.windows, const Size(800, 600), 1.5, Brightness.dark),
  ]) {
    testPage('login adapts to $platform at $size and text scale $scale', (
      tester,
    ) async {
      await mount(
        tester,
        size: size,
        textScale: scale,
        brightness: brightness,
        platform: platform,
      );
      final card = find.byKey(const Key('qq-login-card'));
      final corner = find.byKey(const Key('qq-login-mode-toggle'));
      expect(tester.getSize(card).width, lessThanOrEqualTo(460));
      expect(tester.getRect(card).left, greaterThanOrEqualTo(16));
      expect(tester.getRect(card).right, lessThanOrEqualTo(size.width - 16));
      expect(tester.getTopRight(corner), tester.getTopRight(card));
      expect(
        tester.getRect(find.text('手机号登录')).overlaps(tester.getRect(corner)),
        isFalse,
      );
      await tester.ensureVisible(find.byKey(const Key('qq-submit-sms')));
      expect(
        find.byKey(const Key('qq-submit-sms')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tapCorner(tester);
      expect(find.text('扫码登录'), findsOneWidget);
      expect(tester.getTopRight(corner), tester.getTopRight(card));
      await tester.ensureVisible(find.byKey(const Key('qq-refresh-qr')));
      expect(
        find.byKey(const Key('qq-refresh-qr')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tapCorner(tester);
      expect(find.byKey(const Key('qq-login-phone')), findsOneWidget);
    });
  }

  testPage('phone inputs and actions stay reachable above a mobile keyboard', (
    tester,
  ) async {
    await mount(tester, size: const Size(360, 640));
    await tester.enterText(
      find.byKey(const Key('qq-login-phone')),
      '13800000000',
    );
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('qq-login-code')));
    await tester.enterText(find.byKey(const Key('qq-login-code')), '123456');
    await tester.ensureVisible(find.byKey(const Key('qq-send-code')));
    await tester.tap(find.byKey(const Key('qq-send-code')));
    await tester.pumpAndSettle();
    expect(transport.requests, hasLength(1));
    await tester.ensureVisible(find.byKey(const Key('qq-submit-sms')));
    expect(
      find.byKey(const Key('qq-submit-sms')).hitTestable(),
      findsOneWidget,
    );
    expect(
      tester.getBottomRight(find.byKey(const Key('qq-submit-sms'))).dy,
      lessThanOrEqualTo(340),
    );
    expect(tester.takeException(), isNull);
  });
}
