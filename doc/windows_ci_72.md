# Windows CI #72 发布构建排查（2026-12-30）

判断：fddc840 引入的 share_plus 13.3.1 Windows 原生源码与项目 C++20 严格编译存在冲突，是高置信嫌疑。没有 #72 的编译日志，本机是 Linux，因此不把源码排查结论表述为已经复现该次 MSVC 错误或确认 Windows release 通过。

## 固定版本要求

核对固定版本 Pub 缓存中的 pubspec、README、Windows CMake 和 C++ 源码；同时查询了 Pub 官方 13.3.1 元数据，其 archive_sha256 与 fddc840 的锁文件一致。

| 项目 | 官方包要求 | 仓库情况／判断 |
| --- | --- | --- |
| share_plus 13.3.1 | Flutter >=3.38.1，Dart >=3.10.0 <4 | CI／本地均 Flutter 3.50.1、Dart 3.14.0，满足 |
| url_launcher_windows 3.1.7 | Flutter >=3.44.0，Dart ^3.12.0 | 锁定版本满足；由 share_plus 的 ^3.1.5 间接引入，无须再添加直接依赖 |
| CMake | share_plus 最低 3.14；url_launcher_windows 最低 3.10，policy 3.10...3.24 | 项目最低 3.14，policy 3.14...3.25，未见需要升级项目最低版本的依据 |
| Windows 原生工具链 | Visual Studio 的桌面 C++ 工具、MSVC、Windows SDK 的 WinRT／COM 头文件；share_plus 通过 pragma 链接 runtimeobject.lib | 新增了 WinRT 分享代码的编译；无该次 runner 工具版本日志，不能断言缺少 SDK |

这两个插件的正常 release CMake 配置均没有额外 NuGet／FetchContent 下载步骤；url_launcher_windows 的 googletest 下载仅在显式启用插件原生测试时执行。share_plus 在 Windows 10 build 17763 起走 WinRT 分享，旧系统用 url_launcher_windows 的 mailto 回退，不能简单认定该插件不支持 Windows。

官方来源：[share_plus 固定版本](https://pub.dev/packages/share_plus/versions/13.3.1)、[版本元数据](https://pub.dev/api/packages/share_plus/versions/13.3.1)、[固定版本源码包](https://pub.dev/api/archives/share_plus-13.3.1.tar.gz)、[url_launcher_windows 固定版本](https://pub.dev/packages/url_launcher_windows/versions/3.1.7)。

## 失败点证据与边界

`windows/CMakeLists.txt` 全局采用 C++20，`APPLY_STANDARD_SETTINGS` 开启 `/W4 /WX`；share_plus 的 Windows CMake 调用了该函数。固定版本源码中存在：

- `windows/share_plus_windows_plugin.h`：类内声明 `static std::wstring SharePlusWindowsPlugin::Utf16FromUtf8(...)`，含非法的多余类限定名；还使用 `std::optional`，却未显式包含 `<optional>`。
- `windows/vector.h`：模板依赖基类中的 `ElementType`／`Wrap` 未限定，`typedef Traits<T_abi> Traits` 与模板参数同名，且有未前置声明的模板类型等依赖宽松解析的写法。

将上述多余限定名、依赖基类类型和同名别名写法分别提取后，以本机 `g++ -std=c++20 -Werror -fsyntax-only` 检查，均报编译错误。这证明存在标准 C++ 编译缺陷，不能代替 Windows MSVC release 构建。相较于 SDK 版本不足，这些缺陷更符合「pub get／Dart 测试已过，仅 Windows Build release 失败」的表现。

fddc840 同时更新了原先落后的 WebView／secure storage 生成注册，但这两个包已存在于此前依赖中。修复保留它们，继续使用已有 WebView 兼容补丁。

## 修复

- 移除 share_plus，由 `flutter pub get --offline` 删除其平台接口、url_launcher 的四个实现／接口包及 uuid，共七项依赖；重新生成 Windows 插件文件。仅添加 Dart 平台分支、手删生成注册或只排除 CMake target 都不能可靠排除插件构建及后续重新生成。
- Windows 使用 Flutter Clipboard 和可选择文本对话框，支持复制 QQ 详情链接或完整文案；本地曲目仅分享元数据。
- Android 使用自有 `SongShareBridge` 调用 `ACTION_SEND` 系统 chooser，不再依赖 share_plus。调用等待选择／取消返回，保持曲目快照、防重复点击、无曲目禁用和异常复制行为；Activity 解绑会结束待处理调用并清理通道。
- Windows CI 增加 `--verbose`，始终尝试上传 `motif-windows-build-log` artifact（保留七天），并显式保留 Flutter 退出码，方便后续核对实际编译错误。

## 本地验证

- `flutter test --no-pub --exclude-tags taglib-native --reporter expanded test/features/player_utility_bar_test.dart test/features/catalog_lyrics_page_test.dart`：49 项通过，包括新增的 Windows 复制链接／文案、曲目快照、空播放、窄屏本地曲目、剪贴板失败、Android 通道缺失回退。沿用仓库 reader hook 临时注入约定，测试结束精确恢复 pubspec。
- `flutter analyze --no-pub`：无问题。Dart 格式检查、`git diff --check` 通过。
- 再次执行 `flutter pub get --offline --enforce-lockfile`：锁文件、pubspec 和两份 Windows 生成文件字节不变；解析后的包图与 Android／Windows 插件列表均不再包含上述七个分享依赖。
- CI YAML 可解析，已静态核对日志上传条件和退出码传递；本机没有运行 PowerShell 构建步骤。

Windows release 与 Android 编译／真机分享仍需相应平台验证；本轮仅本地提交，不 push，不触发远端构建。
