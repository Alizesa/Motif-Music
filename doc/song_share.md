# 播放详情页歌曲分享

右上角原「设置」改为「分享歌曲」；320px 大字体模式的「更多操作」菜单同样替换。播放设置仍可从底部歌曲菜单进入。

只读参考 `../LX-Music-X`，HEAD `074b0b53c51855504169f17a917191ea4ffb4fe6`，参考前工作区干净：

- `src/utils/tools.ts:399`：文案加详情链接，按系统/剪贴板方式分享；本地歌曲只分享文案。
- `src/config/defaultSetting.ts:88`：默认格式「歌名 - 歌手」。Motif 保留标题和歌手内的空格，方便阅读英文歌名。
- `src/utils/musicSdk/tx/index.js:23`：QQ 详情链接 `https://y.qq.com/n/yqq/song/{mid}.html`。Motif 当前播放页目录对象是 `QqTrack`，即使播放由 LX 音源解析，也使用这份 QQ 目录身份，不分享解析出的音频地址。
- `android/app/src/main/java/cn/toside/music/mobile/utils/UtilsModule.java:371`：`ACTION_SEND`、`text/plain`、系统 chooser。

Android 通过 `motif/song_share` 通道调用自有 `SongShareBridge`，以 `ACTION_SEND`、`text/plain` 和 `Intent.createChooser` 打开系统分享面板；选择或取消返回后才结束等待。MainActivity 分发分享返回结果，并在解绑时关闭通道、结束未完成的调用。Windows 直接显示可选择文案及「复制链接／复制文案」按钮；Android 打开面板失败时使用同一复制界面。

调用前捕获当前曲目，分享期间切歌不会改动已提交的文案；等待面板期间禁用重复分享。系统面板取消不显示成功提示。无曲目禁用入口，本地曲目只发元数据，不发本地路径。复制失败保留可选择文案。

初版 fddc840 使用 `share_plus: 13.3.1`；Windows CI #72 排查后移除了该插件及其专属依赖，通过 `flutter pub get --offline` 重新生成锁文件和 Windows 注册文件。仅在 Dart 中判断平台仍会编译 pubspec 声明的原生插件，不能解决原生编译失败。构建要求、源码缺陷和本轮验证见 [Windows CI #72 排查记录](windows_ci_72.md)。

回归命令：`flutter test --no-pub --exclude-tags taglib-native --reporter expanded test/features/player_utility_bar_test.dart test/features/catalog_lyrics_page_test.dart`。测试沿用 `tool/test-dart-only.ps1` 的临时注入 reader hook，结束精确恢复 `pubspec.yaml`。系统面板调用参数经模拟通道验证；Android 真机面板和 Windows release 尚未在本地验证。
