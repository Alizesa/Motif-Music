2027-01-01 诊断对比与 QQ 权限回退修复

新日志没有成功播放和预加载样本，无法证明播放加速或预加载命中率改善。两份日志都复现了同一错误：QQ 返回 HTTP 200、业务码 `104003` 后立即 `playbackFailed`，没有 `sourceFallback`。本次修复使此类取票失败继续进入已配置的备用音源顺序。

输入文件位于 `~/workspace/goals/motif-music/hidden_files/`：旧文件 `diagnostics-20270101.json`，新文件 `diagnostics-20270101-2.json`。两份均为 Android arm64 release，Flutter 3.50.1、Dart 3.14.0，注册音源数为 4。

| 指标 | 旧日志 | 新日志 |
| --- | ---: | ---: |
| 构建 revision | `597e883` | `8692285` |
| capture → export 窗口 | 246.013 秒 | 20.199 秒 |
| 保留 / 丢弃事件 | 345 / 0 | 14 / 0 |
| 导出时 recordingEnabled | true | false |
| 播放请求 | 6 | 2 |
| playbackReady / playbackFailed | 5 / 1 | 0 / 2 |
| sourceFallback，含预加载 | 26 | 0 |
| preloadStarted / Ready / Used | 6 / 2 / 1 | 0 / 0 / 0 |

新日志事件止于 `atMs=9992`；导出窗口不代表持续录制时长。日志不包含可用于配对的歌曲标识和完整网络条件，旧日志期间音源优先级也有变化：早期 QQ 优先，后期先走 LX。因此这里是样本描述，不是相同歌曲、相同优先级和网络下的 A/B 测试。

加载耗时按一次 `playbackRequested` 归组：`sourceReady` 和 `playbackReady` 使用 `operationMs`；原生开始播放使用该请求至下一次 `playbackRequested` 之前首个 `nativePlaying(playing=true)` 的 `atMs` 差。原生事件表示播放器报告开始播放，不是声卡实际出声测量。预加载的 `preloadUsed.operationMs` 包含后台等待，不能用作切歌加载耗时。

| 旧日志 playback operationId | 取址就绪 | playbackReady | 原生开始播放 |
| --- | ---: | ---: | ---: |
| 2，QQ 直接解析 | 677 ms | 732 ms | 1425 ms |
| 4，预加载命中 | 接管后 13 ms 开流 | 36 ms | 141 ms |
| 7，LX 顺序尝试 | 25949 ms | 25987 ms | 26730 ms |
| 9，LX 顺序尝试 | 29124 ms | 29163 ms | 30346 ms |
| 11，LX 顺序尝试 | 24700 ms | 24733 ms | 25927 ms |

旧日志成功的 5 次：`playbackReady` 平均 16.130 秒、中位 24.733 秒；原生开始播放平均 16.914 秒、中位 25.927 秒。三个 LX 慢路径的 ready 平均 26.628 秒，原生开始播放平均 27.668 秒。预加载命中的 36 / 141 ms，相比同日志 QQ 直接解析的 732 / 1425 ms，分别短 95.1% / 90.1%，但不是同一次请求的优化前后对照。

旧日志 op1 在 1629 ms 因 `104003` 失败。新日志 op1、op2 分别在 10 / 190 ms 失败，平均 100 ms，比旧同类失败短 93.9%。这只说明新样本更快报错，不能将其计为成功播放的加速，也不能归因于某一项代码优化。

预加载的实际结果与预算：

| 旧日志 preload operationId | 结果 |
| --- | --- |
| 3 | 696 ms 就绪，后被 playback op4 使用；启动至使用的 42794 ms 包含后台等待 |
| 5 | 1143 ms 就绪，14926 ms 时取消 |
| 6 | 未就绪时交接，500 ms 等待预算实际等待 504 ms 后 skipped，前台重新解析 |
| 8 | 10001 ms 时 failed，取消未完成请求 |
| 10 | 10000 ms 时 failed，取消未完成请求 |
| 12 | 6715 ms 时取消 |

以 6 次预加载启动为分母，就绪率 2/6 = 33.3%，使用率 1/6 = 16.7%，10 秒准备期限耗尽 2/6 = 33.3%；已就绪任务利用率为 1/2 = 50%。op6 交接失败后，playback op7 首次 `sourceRequest` 已到 518 ms，存在等待后重做的成本。

对照两个日志对应的提交，预算策略已在新日志版本之前调整，本次权限修复沿用这些策略：

| 策略 | 旧 revision `597e883` | 新 revision `8692285` |
| --- | --- | --- |
| 预加载准备期限 | 10 秒 | 60 秒 |
| 未完成任务的前台交接 | 最多等 500 ms，然后丢弃 | 接管原任务，等待同一次准备完成 |
| LX 脚本请求额度 | 整轮共享 4 次 | 每个 source/platform 候选 16 次 |
| 媒体候选额度 | 整轮共享 3 个 | 每个 source/platform 候选重置为 3 个 |
| 媒体字节预算 | 整轮 160 KiB | 整轮仍为 160 KiB |

新日志预加载启动数为 0，不能计算新的命中率、超时率或预算利用率；两个日志也没有完整的媒体字节预算消耗计数。扩大准备预算并不等于已经测得更快播放。需要同一歌单、优先级和音质下包含成功播放、稳定播放后预加载及手动切歌的新日志，才能验证上述改动的实际收益。

仍需复测的慢点，旧日志证据如下；新日志没有进入这些阶段，尚不能判定它们已消除：

- LX 接口连接失败 7 次，每次 7.020–7.163 秒，累计请求耗时 49.691 秒，其中前台 5 次、预加载 2 次；另有一次 TLS 失败耗时 1.204 秒。串行尝试使前台等待累加。
- 取得地址后的媒体检查超时 3 次，各 6.001–6.002 秒，累计 18.005 秒；另有 2 次 `wrongDuration`。接口返回地址之后仍需验证实际音频。
- playback op7 / op9 各请求 10 个 source 候选、回退 9 次；op11 请求 5 个、回退 4 次。op9 中 sourceIndex=4 单段约 20.233 秒，其后另一候选的媒体检查又耗时 6.002 秒。
- 引擎开流到 `playbackReady` 仅约 23–55 ms，主要耗时在选源、接口和媒体校验；`playbackReady` 后至原生开始播放仍有约 104–1193 ms，缓冲仍有优化空间。

以上请求耗时的累计包含后台工作，不能直接当作用户等待总时长。

根因与修复：`QqAccountApi` 把非零的单次操作失败保留为带层级和业务码的 `QqRpcException(operationRejected)`；`canTryNextSource` 不将此类别视为候选失败，顺序解析和预加载都会提前结束。`QqMusicClient._checked` 在播放票请求边界将 `operationRejected + 104003` 转为 `unavailable`，保留 HTTP 状态、业务码、层级与 retryAt，并交给现有顺序逻辑继续尝试。某个备用源成功即停止；所有可尝试候选失败后返回错误；QQ-only 配置仍直接返回带 `104003` 的错误。

转换仅发生在播放取票，不扩大通用 `operationRejected` 的回退范围。取消、账号变化、登录失效、限流和安全验证仍沿用已有处理；预加载预算耗尽的 `LxPreloadLimit` 也继续保持原行为。

只读参考了本地 LX-Music-X `074b0b5` 的 `src/core/music/sourcePriority.ts`，以及 MusicOne `aaac605` 的 `source-packs/qq/src/main/java/com/musicone/source/qq/internal/QqPlaybackErrors.kt` 和 `QqApiClient.kt`：参考其顺序尝试、单曲不可用与账号或验证错误分开的行为。没有复制其请求实现。

新增回归 `test/online/qq_playback_fallback_test.dart` 共 20 项：四种 RPC 层级的前台和预加载失败、备用源顺序与成功后停止、全部失败、取消、QQ-only、旧单备用源配置、预加载任务交接、其他业务码的原有行为，以及非播放账号接口保持原分类。所有账号响应及音源均使用 fixture。修复前 7 通过、13 失败；修复后 20 项全部通过。

扩大回归使用 `flutter test --no-pub --exclude-tags taglib-native --reporter expanded test/online test/downloads test/diagnostics`。Linux 本地沿用 `tool/test-dart-only.ps1` 的临时 `test-only-injected-reader` hook，结束精确移除临时配置。

结果：1038 项通过、6 项按既有条件跳过（5 项 Windows 专用文件系统测试；1 项 TLS 测试要求显式设置 `MOTIF_TEST_SOURCE_JDK=true`）。`flutter analyze --no-pub` 无问题，修改的 Dart 文件格式检查及 `git diff --check` 通过。尚未在 Android / Windows 设备上验证本修复后的真实音源响应及加载耗时。
