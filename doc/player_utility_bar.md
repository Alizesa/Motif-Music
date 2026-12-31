# 播放页功能栏交付记录（2026-12-30）

五个入口按“定时、音效、下载、评论、更多”均分一排，位于进度条上方。实现以现有播放控制器、音频引擎、下载入口和歌曲菜单为依据；本轮消息未附可读取的截图，布局按文字要求落实，未作像素级截图对照。

| 功能 | 方案与行为 |
| --- | --- |
| 定时 | 播放会话持有 `PlaybackSleepTimer`，离开页面仍生效。可选自定义时长（1–1440 分钟）或时钟时间（已过则顺延至明天）。「播完当前歌曲」默认关闭，开关选择在本次会话内保留，不改变定时时间。到点前可正常切歌。开启后，到点时若正在播放，角标显示「待停」，曲终后暂停，拦截三种播放模式的自动切歌。等待中手动切歌或关闭开关会取消定时。暂停、加载或等待推荐续批时到点，仍按原有到点暂停逻辑处理。 |
| 音效 | 播放页与音频测试页共享 `AudioEffectsController`。按已生效的 10 段 EQ 和前级增益匹配平直、低音、人声、明亮四个预设，面板勾选对应预设，未匹配时标为「自定义」。标题下方和播放页角标显示生效名称。展开均衡器可调节各频段和前级（±12 dB）。旁路保留参数，重置会恢复平直并关闭音效。应用失败恢复前值，恢复也失败时显示未知状态并提供关闭入口。设置仅保留到本次应用进程结束。 |
| 下载 | 调用原有 `MotifHomePage._download → showTrackDownloadSheet → DownloadController`，不新增取址或写文件流程。 |
| 评论 | 已对照 LX Music X 固定 SHA 核实匿名 POST 协议一致。数字 songId、热门/最新双页（页签与横滑、各自分页）、头像、评论图片与缩放预览、总数角标、手动重试、切歌取消和旧回包隔离。角标仍取最新总数。详情与字段证据见 `qq_track_comments_comparison.md`。未知总数显示 —，错误不伪装为 0，纯本地歌曲明确禁用并说明原因。 |
| 更多 | 复用 `TrackActionMenu`，增加可配置图标/禁用态；播放页使用横向三点，包含歌曲下载、可用的歌手/专辑浏览和播放设置。已打开菜单保留打开时的歌曲快照。原列表菜单默认外观不变。 |

工具栏使用五个 `Expanded`，48px 图标点击区与主题色角标。窄屏调整边距，矮横屏保留紧凑的进度/播放控制行；标签随系统字体缩放，角标限制放大并由 tooltip 提供完整状态/计数。移除标题栏重复下载入口，保留设置入口。

本地提交：

- `83b7b91`：定时控制器、选择面板及加载/完成保护。
- `7999448`：共享音效控制器、EQ/前级设置面板及音频测试页同步。
- `efaabc9`：评论协议、取消/分页面板、角标和接口证据。
- `9c91073`：定时到期后，等待中的推荐续批不能继续自动切歌。
- 五按钮集成、下载/更多复用和本报告同一提交，具体 SHA 见本次交付消息及本地 git log。未 push。

验证使用仓库 `tool/test-dart-only.ps1` 同样的临时 `hooks.user_defines.motif_taglib.test-only-injected-reader: true`，跳过 TagLib 原生编译；所有测试带 `--no-pub --exclude-tags taglib-native --reporter expanded`。临时配置在结束前精确移除，不进入提交。首次直接运行 test 意外触发 TagLib 依赖原生编译，发现后立即终止；未执行应用构建或产出 APK/Windows 包。

以下为首次功能栏交付的验证记录；本轮评论升级的 62 项测试范围和结果另见 `qq_track_comments_comparison.md`。

| 范围 | 文件/结果 |
| --- | --- |
| 定时/播放 | `playback_sleep_timer_test`、`online_playback_controller_test`，42 项；包含推荐续批竞态先红后绿。 |
| 音效 | `audio_effects_controller_test`、`mpv_audio_engine_test`，16 项。 |
| 评论/传输 | `qq_track_comments_test`、`track_comments_sheet_test`、`qq_http_transport_test`，26 项。 |
| 播放页/导航 | `player_utility_bar_test`、`catalog_lyrics_page_test`、`motif_home_page_test`，83 项。深浅主题、320×568 的 2 倍字体、720×320 横屏、1280×720 桌面，五等分/位于进度条上方/播放控件可点击，以及切歌和菜单快照。 |
| 下载/预加载 | `download_controller_test`、`lx_download_test`、`download_page_test`、`next_track_preload_test`、`qq_preload_test`，104 项通过，另 1 项带 `taglib-native` 标记的原生测试按约定跳过。 |

共 271 项测试通过，1 项原生测试按约定跳过。恢复原始 pubspec 后运行 `flutter analyze --no-pub`，无问题；`git diff --check` 通过。

下载严格校验和预加载失败不重试的实现未修改。回归覆盖截断/超长/错误格式拒绝、取消、写入失败，以及预加载错误隔离和不重复请求。

遗留边界：真实评论服务仍未验证成功，前次匿名详情和评论请求均超时，详见 `qq_track_comments_comparison.md`；评论已升级为只读热门/最新双页及随附回复，头像和热门 Pic 图片/大图预览见上述对照文档；不含发布/点赞。未打包或实机验证 Android/Windows 的 EQ、系统媒体事件顺序和后台挂起后 Timer 的唤醒时机。定时不跨进程恢复；进程被系统结束后无法保证到时回调。
