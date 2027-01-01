# 账号切换结论与修复

结论：修复前，单独点击头像打开账号页不会退出；在账号页点击「切换账号」进入登录页，会清除原登录态，返回也不会恢复。现改为新账号登录并安全保存成功后才替换；进入、切换登录方式、刷新二维码、失败、取消均保留原账号。当前仍只保存一个有效账号，没有新增账号列表。

## 代码依据

修复前代码见提交 `fddc840`：

1. `lib/features/home/motif_home_page.dart` 的 `_openAccount()` 打开 `QqAccountPage`，仅把 `_openLogin` 作为回调；账号页自身不会调用 logout。
2. `lib/features/account/qq_account_page.dart` 的「切换账号」触发 `onLogin`，进入 `QqLoginPage`。
3. `lib/features/account/qq_login_page.dart` 的 `initState()` 自动 `startPhone()`；`lib/online/qq/auth/qq_login_controller.dart` 的 `_begin()` 调用 `sessions.beginLogin()`。
4. 原 `lib/online/qq/auth/qq_session_manager.dart` 的 `beginLogin()` 立即 `_credential = null`，并写入 `encodeQqSession(deviceId, null)`；原 `cancelLogin()` 又调用 `logout()`，没有恢复逻辑。
5. `MotifMyTab` 和 `_openList()` 根据 `sessions.account == null` 显示未登录/要求登录。因此上述入口会使「我的」和「我喜欢」进入需要登录的状态；这里只确认代码路径及本地回归，没有读取用户设备上的真实凭据或服务器状态。

## 实现

- 登录尝试使用独立编号，不改变原账号凭据、会话 epoch、signedIn 状态或安全存储；原账号的播放、收藏请求和缓存继续有效。只有新凭据保存成功才发布账号变化。
- 取消时作废登录尝试；若恰好有新凭据写入尚未完成，串行写入器会恢复当前账号后结束。新尝试、主动退出、关闭和旧账号续期也经过此规则，防止迟到的登录结果写回。
- 真正的服务器过期仍清除失效凭据并保留过期原因；切换期间原账号过期不阻断新账号登录，旧账号的迟到拒绝也不能清除已登录的新账号。
- 登录页区分「切换 QQ 音乐账号」，显示当前账号及成功后替换、取消/失败保留的说明。

旧版已经清空的安全凭据无法由头像或账号 ID 恢复，需要重新登录一次；本次修复防止以后切换入口再次清空。

## 本地验证

新增测试先在原实现运行：`opening and cancelling a switch keeps the live and stored account` 失败，期望账号 `42`，实际 `null`，与上述代码路径一致。

以下 9 个测试文件共 188 项通过：

- `test/online/qq_session_switch_test.dart`（首轮 10 项）
- `test/online/qq_auth_contract_test.dart`
- `test/online/qq_login_controller_test.dart`
- `test/features/qq_login_page_test.dart`
- `test/features/motif_home_page_test.dart`
- `test/online/qq_search_session_test.dart`
- `test/online/qq_playback_tiers_test.dart`
- `test/online/qq_account_avatar_test.dart`
- `test/online/qq_liked_songs_test.dart`

随后补充真实过期后取消仍显示过期原因的测试，再运行 `qq_session_switch_test.dart`，11 项通过；两轮合计 189 个不同用例。包含重开安全存储、失败重试、写入中取消、续期、关闭、换号后旧响应隔离，以及完整「头像 → 切换账号 → 返回 → 我的 → 我喜欢」路由回归。

命令使用 `flutter test --no-pub --exclude-tags taglib-native --reporter expanded` 加上述路径；按 `tool/test-dart-only.ps1` 约定临时注入 reader hook，结束精确恢复 `pubspec.yaml`。全部网络及凭据使用 fixture，没有真实账号登录、构建应用或运行设备面板。

最终 `flutter analyze --no-pub` 无问题，`git diff --check` 通过；分享项与账号项分别本地提交，不 push。只读参考的 LX HEAD 与工作区状态在结束时仍与开始一致。

## 2027-01-02 昵称显示

「我的」、账号页和切换账号提示共用昵称组件。优先显示登录资料中的昵称；兼容嵌套字段、HTML 实体和当前账号的编码 cookie，续期缺少昵称时保留同账号的已有值。旧占位名视为缺失，切换账号不沿用旧资料。

缺少昵称时，与头像共用当前凭据 epoch 下的一次资料查询；网页资料缺失、被拒绝、格式异常或连接失败时，尝试 App 资料接口。整轮共用五秒期限，不进入播放请求队列，不触发验证、续期或账号失效。App 查询失败仍保留已获得的网页头像。

查询中显示省略号，失败后显示「QQ 用户」。切号、退出或关闭接口时取消请求并丢弃迟到结果；查询结果仅用于显示，不改写登录态或重启播放。主页未打开「我的」时不提前查询资料。

本轮一并审查 `db42015` 的通知栏元数据和 `0f0ff78` 的音质降级、预加载改动。新增的四种网页异常回归在补齐 App 兜底前均失败，修复后通过；昵称与头像专项共 23 项通过，覆盖共享请求、五秒总期限、账号隔离及迟到响应。

Linux 本地运行 `flutter test --no-pub --reporter expanded`，1,641 项通过、13 项因平台或可选 JDK 条件跳过，零失败，包含原生 TagLib 回归。`flutter analyze --no-pub`、修改的 Dart 文件格式检查及 `git diff --check` 均通过。尚未进行 Android / Windows 真机验证。
