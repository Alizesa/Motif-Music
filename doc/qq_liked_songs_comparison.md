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
- 预加载失败不重试的既定行为未修改。
