# QQ「我喜欢」接口对照

2026-12-29，对照本地 `/home/hatch/workspace/projects/MusicOne` 文本快照；未在该目录执行命令、测试或构建。下文 MusicOne 路径均相对该根目录。

| 项目 | MusicOne 证据 | Motif 对照结论 |
| --- | --- | --- |
| 入口与接口 | `source-packs/qq/src/main/java/com/musicone/source/qq/internal/QqLibraryClient.kt:9`、`QqLibraryClient.kt:14`；`source-packs/qq/src/main/java/com/musicone/source/qq/internal/QqPlaylistPaging.kt:8` | 同为登录后的虚拟歌单，使用 `music.srfDissInfo.DissInfo.CgiGetDiss`，不使用摘要或公开歌单兜底。 |
| 歌单参数 | `QqPlaylistPaging.kt:10`、`:11`、`:12`、`:13` | 一致：`disstid=0`、`dirid=201`、`song_begin=offset`、`song_num=100`，`tag/userinfo/orderlist=true`、`onlysonglist=false`。 |
| 请求身份 | `QqPlaylistPaging.kt:6`、`:7`、`:18` | 原 Motif「我喜欢」用移动端 comm；现复用普通歌单 profile：`ct=19`、`cv=0`、去掉 `v`，保留 Cookie、`qq/authst/tmeLoginType` 等认证字段，UA 为 `QQMusic 2005000982(android 14)`。MusicOne 明确记载移动端 comm 会导致歌曲 type 错乱。 |
| 分页 | `source-packs/qq/src/main/java/com/musicone/source/qq/internal/PlaylistTrackPage.kt:3`、`:17`、`:18`、`:26`、`:40` | 正常每页不超过 100 行时一致：按原始行数推进，先看 `hasmore`，再看总数，无总数时满页继续；跨页去重后才发布完整列表。Motif 共用解析器保留单页 size 边界，供雷达等有明确上限的调用使用。 |
| 字段 | `QqPlaylistPaging.kt:55`、`:60`；`source-packs/qq/src/main/java/com/musicone/source/qq/internal/QqJsonMappers.kt:55`、`:61`、`:67`、`:90`、`:100` | 都解析现代/旧版 MID、songId、歌名、singer、album、mediaMid、interval 和 type。补齐 Motif 的 `album.pmid` 备用字段；Motif 额外支持 `Track/track_info/songInfo` 等包装。 |
| 空态与失败 | `QqPlaylistPaging.kt:37`、`:38`、`:52`、`:56`、`:69`；`PlaylistTrackPage.kt:19`、`:31`、`:34` | 对齐首屏总数明确为 0、songlist 缺失或 null 的合法空态；其他缺失/错误类型仍失败。补齐空页却 `hasmore=1` 的失败判断。两者均检查顶层、模块及 data 的错误码，分页出错时不发布部分结果；Motif 另保留登录失效、限流、取消及会话隔离的明确错误。 |

## 保留的差异与限制

- MusicOne 可用纯数字 songId 建立缺 MID 的条目（`QqJsonMappers.kt:56`、`:81`、`:104`）。Motif 队列、缓存与取流依赖有效 MID，继续严格校验：跳过无效条目，整页没有有效歌曲则报错；未引入数字占位 MID 或额外逐曲补查。缺 MID 的条目仍可能不显示。
- MusicOne 拒绝完全重复的末页（`PlaylistTrackPage.kt:34`）。Motif 保留允许末页重复、按服务端游标完成去重的行为；只有仍有后续页却无进展时才报错，避免把合法重复收藏误报为加载失败。
- 未使用真实 QQ 账号发起请求；协议行为由本地假响应测试验证。10000 首是播放队列上限：加入队列返回实际加入数，超限的「播放全部」明确失败。
- 下一首音频预加载失败不重试的行为未修改。

## 播放页红心与账号同步

2026-12-31 只读核对 MusicOne `aaac6059fa8ba79783254f6f4959a0df2c173ec8`。下表中 Kotlin 文件位于 `source-packs/qq/src/main/java/com/musicone/source/qq/internal/`，Dart 文件位于 `lib/online/qq/`。

| 行为 | MusicOne 原文 | Motif 原文 |
| --- | --- | --- |
| 逐页读取后按 MID 或正整数歌曲编号识别 | `QqLibraryClient.kt:41` `return full.tracks.flatMapTo(hashSetOf()) { it.qqFavoriteIdentityIds() }` | `qq_liked_songs.dart` `_byMid[track.mid] ?? _byId[track.songId]` |
| 使用移动端认证参数写入 | `QqFavoriteProtocol.kt:32` `val comm = qqPlaybackComm(cookie)` | `qq_account_api.dart:475` `_Comm.playback || _Comm.playlist => qqPlaybackComm(credential),` |
| 选择增删操作 | `QqFavoriteProtocol.kt:38` `.put("method", if (mutation.liked) "AddSonglist" else "DelSonglist")` | `qq_account_api.dart:886` `liked ? 'AddSonglist' : 'DelSonglist',` |
| 写入固定目录 | `QqFavoriteProtocol.kt:40` `.put("dirId", 201)` | `qq_account_api.dart:888` `'dirId': 201,` |
| 校验操作结果 | `QqFavoriteProtocol.kt:63` `val retCode = data.requiredInt("retCode")` | `qq_account_api.dart:901` `final code = qqInt(data['retCode']);` |

请求使用 `req_0` 和 `music.musicasset.PlaylistDetailWrite`。只有顶层、模块和 `data.retCode` 均成功才更新红心与已打开的列表。缺少数字编号时按 MID 补查匹配的歌曲详情。纯本地文件禁用红心。没有登录时提供登录提示。

同一次登录下，收藏同步触发的凭据续期不会中断正在播放的 QQ 歌曲。切歌后写入失败，播放页会提示原歌名。已发起的写入可在退出播放页后完成，退出账号或重新登录会隔离旧请求。

## 红心查询与刷新时机

MusicOne 的 QQ 包在 `QqServices.kt:281–282` 提供单曲判定方法，内部仍取整个集合。`QqLibraryClient.kt:37–41` 按游标读完目录 201，跳过播放权限解析。播放器直接查内存中的身份集合。以下宿主文件均相对 `app/src/main/java/com/musicone/`。

| 环节 | MusicOne | Motif 原版 `e157468` | Motif 改后 |
| --- | --- | --- | --- |
| 加载时机 | `common/state/MusicFavoriteViewModel.kt` 在会话配置时预载。`MusicLibrarySynchronization.kt:24–36` 在起播、快切、进入「我的」时刷新 | 首次订阅才加载，每次订阅检查两分钟时效，最后一个订阅离开就取消。打开列表强制重读 | 恢复登录或登录成功即预载，同一登录共享在途读取。曲目变化、恢复前台或打开「我喜欢」时按两分钟时效刷新。已有完整结果时打开播放页不触发读取 |
| 判定和缓存 | `playerstyle/SelectedPlayer.kt:79` 查 `state.ids`。`common/data/MusicFavoriteRepository.kt:21–27` 另按账号更新磁盘音频缓存索引 | 每次查找线性扫描列表，刷新期间禁用按钮 | 播放页和列表共用内存快照。MID、正整数 songId 两个哈希索引提供平均 O(1) 查询。空列表也算命中。未新增磁盘存储 |
| 分页 | `QqPlaylistPaging.kt` 逐页发送，未见固定页间等待 | 与播放共用串行队列，默认相邻请求启动间隔至少 1.5 秒 | 仅目录 201 的读取独立串行翻页，每次最多一页在途，仍共享账号限流冷却与失效取消。写入和其他请求的间隔不变 |
| 失败与并发 | `common/state/MusicFavoriteRefresh.kt` 合并请求、保留旧结果、保护并发变更 | 失败清空列表，重新同步前无法操作 | 完整成功后才替换快照。后台刷新期间及失败后可继续操作，列表显示失败和重试。点红心先取消旧读取，写成功再更新索引和列表。首次没有快照时仍需等完整读取 |

### 本地模拟对照

同一套假响应，1,000 首共 10 页，每页模拟 100 毫秒，无其他请求。原版首轮耗时 13.6 秒，改后 1.0 秒。两者均读取 10 页。随后将时钟推进 3 分钟，连续订阅并退出播放页红心 5 次，额外分页请求由 10 次降到 0 次。这里衡量的是 Motif 客户端调度，未连接真实 QQ 账号或运行 MusicOne。

`test/widget_test.dart` 验证恢复已登录账号后预载。`test/online/qq_liked_songs_test.dart` 核对分页时钟、协议和登录隔离。`test/online/request_coordinator_test.dart` 验证与播放并行且共享冷却。`test/features/qq_liked_songs_page_test.dart` 覆盖双端红心、切歌、返回、失败重试及刷新中写入。`test/online/qq_preload_test.dart` 验证续期后音频仍可读取。
