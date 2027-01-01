# 2027-01-01 音源兼容性与播放延迟复查

本轮以 Motif Music `0c14582` 为基线，只读对照 LX Music X `074b0b5`。基线已有 `1e0fea4` 的取址 12 秒及预加载 60 秒预算、`8692285` 的过期缓存冷却修正和 `0c14582` 的 QQ 业务码 `104003` 顺延。下文单列本轮的新增效果。

## 日志定位

输入为 `~/workspace/goals/motif-music/hidden_files/` 下两份 Android arm64 release 日志。按同一操作的 `operationId` 归组，播放耗时取 `playbackReady.operationMs`。原生播放取该次请求后首个 `nativePlaying(playing=true)` 的时间差。更多旧样本见[前次诊断](diagnostics_20270101_qq_fallback.md)。

| 文件 | 构建 | 事件 | 播放请求 / 就绪 / 失败 | 预加载启动 / 就绪 / 使用 |
| --- | --- | ---: | ---: | ---: |
| `diagnostics-20270101.json` | `597e883` | 345 | 6 / 5 / 1 | 6 / 2 / 1 |
| `diagnostics-20270101-2.json` | `8692285` | 14 | 2 / 0 / 2 | 0 / 0 / 0 |

第二份只录到两次 QQ `104003` 失败，早于该问题的修复。第一份使用旧的 10 秒预加载预算，其中两次耗尽预算，一次交接等待 504 ms 后重新解析，唯一一次命中时前台就绪 36 ms、原生报告播放 141 ms。两份日志都不能衡量本轮的真机命中率变化。

第一份的三次 LX 慢播放中，5 次脚本连接失败和 3 次媒体首响应超时占总就绪耗时的 **67.0%**。下表单位均为毫秒。

| 播放操作 | 前台就绪 | 脚本 connect 失败等待 | 媒体 timeout 等待 | 假设连接等待全在 TCP 时可缩短 |
| --- | ---: | ---: | ---: | ---: |
| 7 | 25,987 | 7,020 | 6,001 | 4,020 |
| 9 | 29,163 | 7,063 + 7,156 | 6,002 | 8,219 |
| 11 | 24,733 | 7,112 + 7,163 | 6,002 | 8,275 |
| 合计 | 79,883 | 35,514 | 18,005 | 20,514 |

若候选路径不变，5 次连接都在等待 TCP 建连，按每次 3 秒截止估算，合计可少等 35,514 − 5 × 3,000 = 20,514 ms。每次慢播放平均约 6.838 秒，占原样本耗时的 25.7%。旧日志没有逐段拆出 DNS、建连和调度耗时。3 次媒体超时发生的网络阶段也不确定，均未计入节省。实际成功顺序、外层超时或备用地址可用性变化都会改变结果。

31 次 `lxApiStart` 的 `inFlight` 均为 1，最长成功 API 用了 7,106 ms。本轮保留慢响应机会和用户指定的串行选源顺序。14 次跨平台匹配已有 9 次命中缓存，23 次 `lxCatalog` 都跳过了补详情。详情复用的主要受益者是元数据不足的歌曲。

## 逐项修复

### 脚本、请求和等待

对照 LX 的 `src/core/userApiRuntime.ts`、`src/core/init/userApi/{index.ts,request.js}`、`src/utils/{httpRequest.js,index.ts}` 和 Android 的 `assets/script/user-api-preload.js`，复核了 `musicUrl` 参数、事件时序、脚本请求、取消和响应解码。

| 发现 | 修改与边界 | 回归位置 |
| --- | --- | --- |
| 部分移动端脚本先上报 `inited`，随后才注册请求处理器。缓冲区编码和事件错误也有差异 | `f123520` 在初始化期限内处理延后注册，补齐移动端 binary、奇数位 hex、未知编码回退、重复初始化和更新提示的行为。启动和导入仍离线 | `lx_request_bridge_checks.mjs`、`script_size_test.cpp` |
| 单个请求编码后超过 64 KiB 可能影响同批请求，脚本难以识别超时 | `f123520` 仅让超限回调失败，超时传递 `Aborted`，保留 IPC 边界。已完成的原生回调立即交付，仅在轮询未完成时等待 15 ms | `lx_script_backend_test.dart`、`script_deadline_test.cpp` |
| 按 UTF-8 固定解码会误读部分移动端文本，临时 HTTP 响应可能盖过最终响应 | `138e9e0` 识别 UTF-8、Latin-1、UTF-16 大小端及 BOM。保留二进制与桌面原始字节。脚本 API 和播放媒体兼容合法字段名、HTTP/1.0、100/102/103，最多 4 个临时响应共享 16 KiB 和 64 字段限额 | `lx_api_response_test.dart`、`lx_connection_test.dart` |
| 首个公网地址不可达会堵住整次请求，播放时请求身份也可能导致 CDN 切换内容 | `70383e5` 对脚本 API 与自定义播放媒体最多错开 250 ms 尝试两个已筛选公网地址，首选先失败则立即拨第二个，共用 3 秒 TCP 期限。只给一个核验过 IP 和端口的连接发送 TLS 和 HTTP。首播、重定向、拖动使用相同固定 User-Agent。播放规范化明确的单值音频 MIME 别名，仍检查实际字节 | `lx_connection_test.dart`、`lx_script_backend_test.dart` |
| 原生队列中取消的任务仍会排队，排队占用取址执行时间 | `7eb1dc1` 排队取消立即移出，已运行的任务等清理结束再让位。排队最多 12 秒，实际分派时重新计 12 秒，未分派不冷却。外层单次 LX 选择 34 秒、有序选择和预加载各 60 秒的期限照常计时 | `lx_script_exchange_test.dart`、`lx_script_backend_test.dart` |

脚本仍受 64 个在途槽位、每个 origin 5 个并发和 2,400 条交换消息约束。TCP 错峰只用于建连，POST 只发一次。TLS 拒绝不降级，直接下载媒体及宿主管理的 HTTPS 请求保留原单地址策略。

### 候选顺延、预加载和缓存

对照 `src/core/music/sourcePriority.ts`、`src/core/init/player/preloadNextMusic.ts`、`src/core/player/preload.ts`，保留 Motif 的本地曲库优先、显式备用顺序和单次预加载策略。

| 发现 | 修改与边界 | 回归位置 |
| --- | --- | --- |
| 单脚本预加载只访问第一个平台，旧版显式备用可能被遗漏 | `b254099` 等待已配置的脚本注册。空备用列表仍尝试所选脚本支持的 tx → kw → kg。连续脚本按平台优先，QQ 保持原位。旧双源配置先遍历主源平台再进入指定备用源。预加载遇到无法安全准备的来源就停下 | `lx_ordered_source_test.dart`、`next_track_preload_test.dart` |
| 同轮多个脚本可能重复补详情或查询同一跨平台目录，详情可能改变原曲匹配依据 | `58a4acb` 同歌共用一次详情结果和 5 秒期限，酷我、酷狗同一查询在当轮复用成功或失败。按各脚本支持档位独立匹配，核对录音身份，保留原曲时长 | `lx_platform_catalog_test.dart`、`lx_managed_source_test.dart` |
| 已登录 QQ 标准档取票前会等待不影响档位的会员查询 | `a830f3d` 省去一次冷查询，原上限 4 秒。仍使用当前账号和真实播放票。高档位的会员判断与账号变更检查保留 | `qq_playback_tiers_test.dart`、`qq_playback_fallback_test.dart` |
| 后台进度事件稀疏、缓冲只报告长度、PCM 分段拖动或停止缓冲后可能漏触发 | `b254099`、`f4d2b79` 每 3 秒补查原生状态，要求真实向前播放 3 秒。当前为在线流时，剩余缓冲至少 10 秒或已缓冲至距曲尾 0.5 秒内。优先绝对缓冲终点，缺失时用位置加缓冲长度，并换算到整曲时间 | `mpv_audio_engine_test.dart`、`next_track_preload_test.dart` |
| 同一首歌重建队列对象后可能丢失命中，查本地库时还可能丢掉已就绪资源 | `b254099` 按曲目标识、媒体 ID、时长、标题、歌手、专辑和音质信息核对。前台选中后保留资源，冻结就绪资源的 20 秒闲置计时。未完成准备沿用原 60 秒期限，接管不会另启写盘 | `next_track_preload_test.dart` |
| 接管要等临时目录、慢写盘或关文件，连续读反复定位 | `266edcc` 只等占用同一游标的打开或读取。按顺序衔接磁盘、内存中待写字节和原连接，跨过异步写完的时点也不丢字节、不重复。顺序读省去多余定位 | `preload_disk_cache_test.dart` |
| 命中、冷却或目录未匹配时仍读脚本。短暂媒体故障可能淘汰已验证地址 | `58a4acb` 临到执行才读取脚本并校验摘要。缓存命中仍检查实际媒体。短暂超时与证据不足只在当轮去重，确定的错误仍按地址、档位或曲目范围处置 | `lx_ordered_source_test.dart`、`lx_script_backend_test.dart` |
| 地址更新、失效和重定向解绑等待持久化，阻塞成功开流或顺延 | `58a4acb`、`7b0604d` 同步发布内存状态，后台串行写入，正在写时最多再排一次最新快照。可用 `flush()` 等待写完。突然退出可能丢失最后一次缓存变更，下次播放仍会复验 | `lx_url_cache_test.dart`、`lx_ordered_source_test.dart` |

**预加载失败不自动重试。** 同一轮只能按配置顺延到下一个合格候选。整次失败后，进度、定时检查、暂停恢复、拖动和等价队列行重建都不会重新发起该任务。LX 的延时重试没有引入。预加载遇到过期缓存不刷新，用户主动播放仍可正常解析。每轮媒体探测共享 160 KiB 上限，每个源和平台组合最多 16 个脚本请求、3 个媒体候选。

### 媒体检查和本地量化

对照 `src/core/musicUrlValidation.ts` 和 Android 的 `RemoteAudioProbe.java`。单次读超时无法覆盖多次重定向、分块小流量响应和辅助 Range 的累计耗时。`53022eb` 为每个 LX 播放或预加载媒体探测设 15 秒总期限，前台为完整帧计数读取剩余字节另限 3 秒。成功后撤销探测计时，播放流继续有效。超时允许顺延，保留已验证地址供后续播放复查。

| 场景 | 本地验证结果 | 条件与回归 |
| --- | --- | --- |
| 64 个已就绪的脚本回调逆序返回 | 基线中位 979.554 ms → 10.652 ms，少 968.902 ms，约 98.9% | `f123520` 的 `script_deadline_test.cpp` 中 `ReadyContract`，Linux 同机同 QuickJS-NG、同一合成脚本，分别链接基线与改后运行时各 7 轮。未计入网络和 Android 进程通信 |
| 长 CBR MP3 采样 | 普通文件辅助 Range 3 → 2 次，单个 ID3v1 尾标签 4 → 2 次。加上初始 GET，改后都为 3 次 | `0382f45`，`lx_mp3_evidence_test.dart`。复用末尾 8,320 字节，仍校验强 ETag、长度、206 和帧链。大 APE 标签可能需要额外读取，预算有限时先小读 |
| 含 1 MiB 图片、STREAMINFO 已能判错的 FLAC | 前台读取量由原路径的 1,048,622 B 降至 42 B。预加载同样在 42 B 关闭 | `0382f45`，`lx_flac_integrity_test.dart`。仅提前排除确定错误，匹配时仍检查帧和完整性。跳过元数据时省去额外数组复制 |
| 已完整计帧的 MP3 / ADTS 拖动 | 首播加拖动仅 1 次 GET | `53022eb`，`lx_script_backend_test.dart`。只复用已完整验证的字节，不为此额外下载整首歌 |
| 首次写盘尚未结束，连续 10 轮地址失效和替换 | 21 次状态更新合并为 2 次写盘，重建缓存后读到最后的有效地址 | `7b0604d`，`lx_url_cache_test.dart`。持久化失败不阻塞播放 |

以上各项不可直接相加。并发回调基准只衡量本地运行时，旧日志的脚本请求均为串行。3 秒 TCP 上限和 3 秒帧计数读取上限可能让极慢但可用的候选提前顺延。错峰连接在慢网络上最多多开一个 TCP 连接。大尾标签有时会多读约 8 KiB。

**下载严格校验保留。** 下载独立取址、按原档位验证格式、时长、实际音质和完整性，仍使用整文件 GET 和原有 MIME 规则。已向目标写入后不再拼接其他源。授权、限流、TLS 与取消的终止条件保留。

## 验证和覆盖范围

- 在 Linux 上启用 JDK 证书测试及原生 TagLib，运行 `MOTIF_TEST_SOURCE_JDK=true flutter test --no-pub --reporter expanded`，1,612 项通过，0 项失败。12 项 Windows 专属测试跳过，含 7 项原生 mpv 和 5 项下载目录或控制器测试。
- `flutter analyze --no-pub` 无问题。`node test/online/lx_request_bridge_checks.mjs` 通过，`node --test tool/lx_prototype/host_network/broker.test.mjs` 通过 17/17。
- 使用项目固定版本 QuickJS-NG 和 C++20 编译运行 `script_deadline_test.cpp`、`script_size_test.cpp`，两项通过。覆盖 64 个逆序响应、并发取消、6.2 秒后候选恢复、大脚本和二进制边界。

宿主提供真实曲目标识的平台仍为 tx（QQ）、kw（酷我）、kg（酷狗）。wy 和 mg 需要相应的目录和真实 ID。本轮范围为播放取址，未加入本地歌词、图片动作和启动联网。移动端未识别的字符集（如 GBK）仍回退到 UTF-8。

本轮没有 Android、Windows 真机或外部实际音源的同条件 A/B。真机复测可固定歌曲列表、音源顺序、网络和档位，分冷缓存、热缓存、后台播完和手动切歌统计以下指标。

1. 按播放操作比较 `playbackRequested` 至 `playbackReady`、首次 `nativePlaying` 的中位和 P95，另报失败数。原生播放事件只反映播放器状态。
2. 以 `preloadStarted` 为分母，分别记录就绪率和使用率。`preloadUsed.ready` 区分接管时是否已经就绪，`elapsedMs` 记录接管等待，`operationMs` 包含后台驻留时间。
3. 按平台、档位和 `lxMediaReady.cached` 分组，结合 `probeBytes`、`timingMethod`、`elapsedMs`、`lxMediaFailure` 阶段和 `sourceFallback`，判断耗时来自取址、媒体开流还是时长检查。探测字节计入辅助读取，不等于实际链路流量。
