# 音源管理整改核验

基线：`e534e32`。仅本地提交，不 push。以下代码原文与行号对应本轮最终实现；测试使用合成脚本、Release JSON 和本地 HTTP 服务。

## 1. URL 导入

基线 `lib/online/lx/lx_source_manager.dart:150` 只使用手动传入的替换 ID：

```dart
final previous = replaceId == null ? null : _byId(replaceId);
```

现在 `lib/online/lx/lx_source_manager.dart:167`：

```dart
final uri = parseLxSourceUri(value);
final remote = await _releases.download(uri, _closing);
```

HTTP/HTTPS 单次下载限制为 8 MiB、总计 30 秒、最多 5 次跳转，可随管理器关闭取消。下载后统一进入原有脚本校验和离线初始化流程。来源地址随清单保存；旧清单无需迁移。

## 2. 同源更新

`lib/online/lx/lx_source_identity.dart:14`：

```dart
if (oldId.isNotEmpty && newId.isNotEmpty) return oldId == newId;
if (origin != null && source.origin == origin) return true;
```

另识别同仓库、同资产的版本化下载地址，以及未截断的完整名称。名称匹配时，作者或主页冲突表示不同来源；多个候选时提示从详情手动选择。未声明名称的通用占位名不能作为匹配依据。

更新保留 ID、启用状态和固定通道；提示旧版本 → 新版本。版本号相同而内容改变时，明确提示内容更新。重复内容不新增；本地脚本再次通过 URL 导入可关联更新地址。

`lib/online/lx/lx_source_manager.dart:235` 在保存前校验通道：

```dart
final capabilities = await _capabilities(document);
_closing.check();
final pin = previous?.platform;
```

`lib/online/lx/lx_source_manager.dart:262` 在新清单保存成功后才清理旧文件：

```dart
if (previous != null) await _discard(previous.digest);
```

## 3. GitHub Releases

契约依据：GitHub 官方 Releases REST 文档 `https://docs.github.com/en/rest/releases/releases?apiVersion=2022-11-28`。已核对 `GET /repos/{owner}/{repo}/releases/latest`、`GET /repos/{owner}/{repo}/releases/tags/{tag}`、`assets[].browser_download_url` 等字段；没有推断第三方音源仓库的接口。

支持具体 `.js` 资产链接、Release 列表/最新版/指定 tag 页面及 `latest/download` 链接。页面存在多个 `.js` 资产时，提示使用具体下载地址。后续按仓库和资产名匹配；资产名含对应 tag 时可跟随版本变化。缺失或匹配不唯一时保留旧版。

自动更新跟随最新正式版，跳过可比较的旧版本。启用且打开自动更新的音源在启动后延迟 3 秒检查，此后每 12 小时检查；管理器忙时延迟重试。开关可持久保存；手动检查也可用于停用的音源。

`lib/online/lx/lx_source_manager.dart:384`：

```dart
_scheduleUpdates(const Duration(hours: 12));
```

下载、格式、标识、初始化、固定通道或写盘失败均保留旧清单与脚本。单个失败不会阻止同批其他来源检查。同内容的新 tag 仅更新跟踪信息，不清理当前脚本或重建播放实例。

## 4. 列表与详情

列表显示名称、版本、平台及启用状态；详细元数据、启用开关、固定通道、自动更新、检查更新、本地/网络更新和移除集中在可滚动弹窗。

`lib/features/settings/music_source_settings_page.dart:230`：

```dart
trailing: const Icon(Icons.chevron_right),
onTap: () => unawaited(_details(manager, source.id)),
```

弹窗使用 `MusicSourceDetailsDialog`（`lib/features/settings/music_source_details_dialog.dart:10`），监听实际管理器状态，更新后展示最新版本和结果。已验证 320px、1.8 倍字体、明暗主题，以及网络导入取消/错误/同源更新、开关保存、失败提示和移除确认。

## 验证范围

相关测试入口：`test/online/lx_source_remote_test.dart`、`lx_source_identity_test.dart`、`lx_github_release_test.dart`，以及 `test/features/music_source_settings_page_test.dart`、`music_source_import_flow_test.dart`。保留原有导入、播放、下载与固定平台回归。

本地 Flutter 测试沿用 `tool/test-dart-only.ps1` 的 reader 注入配置，结束后精确移除临时 hook；不构建 TagLib。未进行真实 GitHub 音源资产下载或 Android/Windows 真机验收。

2026-12-31 最终结果：`flutter analyze --no-pub` 无问题；以下扩大回归 448 通过、1 跳过（现有 TLS 测试要求显式设置 `MOTIF_TEST_SOURCE_JDK=true`）：

```bash
flutter test --no-pub --exclude-tags taglib-native --reporter expanded \
  test/online/lx_*_test.dart \
  test/features/music_source_settings_page_test.dart \
  test/features/music_source_import_flow_test.dart \
  test/features/application_settings_page_test.dart \
  test/online/online_playback_settings_controller_test.dart
```
