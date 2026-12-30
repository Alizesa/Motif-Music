# 播放详情页歌曲分享

右上角原「设置」改为「分享歌曲」；320px 大字体模式的「更多操作」菜单同样替换。播放设置仍可从底部歌曲菜单进入。

只读参考 `../LX-Music-X`，HEAD `074b0b53c51855504169f17a917191ea4ffb4fe6`，参考前工作区干净：

- `src/utils/tools.ts:399`：文案加详情链接，按系统/剪贴板方式分享；本地歌曲只分享文案。
- `src/config/defaultSetting.ts:88`：默认格式「歌名 - 歌手」。Motif 保留标题和歌手内的空格，方便阅读英文歌名。
- `src/utils/musicSdk/tx/index.js:23`：QQ 详情链接 `https://y.qq.com/n/yqq/song/{mid}.html`。Motif 当前播放页目录对象是 `QqTrack`，即使播放由 LX 音源解析，也使用这份 QQ 目录身份，不分享解析出的音频地址。
- `android/app/src/main/java/cn/toside/music/mobile/utils/UtilsModule.java:371`：`ACTION_SEND`、`text/plain`、系统 chooser。

使用固定版本 `share_plus: 13.3.1` 调起系统分享，更新锁文件与 Windows 生成的插件注册文件。调用前捕获当前曲目，面板期间切歌不会改动已提交的文案；等待面板期间禁用重复分享。系统面板取消不显示成功提示。无曲目禁用入口，本地曲目只发元数据，不发本地路径。打开面板异常时显示可选择的文案，并提供复制文案/链接按钮。

本地验证：`flutter test --no-pub --exclude-tags taglib-native --reporter expanded test/features/player_utility_bar_test.dart test/features/catalog_lyrics_page_test.dart`，37 项通过，含 6 项新增分享契约测试（参数、切歌、重复点击、本地曲目、空播放、窄屏、异常复制）。歌词覆盖路由测试改从底部「播放设置」进入。

测试沿用 `tool/test-dart-only.ps1` 的临时注入 reader hook，精确恢复 `pubspec.yaml` 后再提交；没有构建应用或 APK。系统面板调用参数经模拟插件通道验证，Android/Windows 真机面板尚未验证。
