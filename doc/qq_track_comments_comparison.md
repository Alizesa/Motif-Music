# 当前歌曲评论接口依据

2026-12-30，实现依据为本地上游源码和 Git 对象；另作一次有界元数据实网核验，结果见下。未在上游目录运行构建、测试或下载音频。

- 优先检查 MusicOne：仓库 https://github.com/HGODLK/MusicOne ，本地 `/home/hatch/workspace/projects/MusicOne`，SHA `aaac6059fa8ba79783254f6f4959a0df2c173ec8`。检索 `source-packs/qq/src` 的 `comment`、`Comment`、`评论`，只有首页标签过滤等内容，没有歌曲评论查询实现；未虚构 MusicOne 评论 API。
- 采用 LX mobile：仓库 https://github.com/lyswhut/lx-music-mobile ，本地 `/home/hatch/workspace/projects/lx-music-mobile`，SHA `c7ea485b7c4009fb708c043b4003269ddbe1b54f`，文件 `src/utils/musicSdk/tx/comment.js`。固定版本：https://github.com/lyswhut/lx-music-mobile/blob/c7ea485b7c4009fb708c043b4003269ddbe1b54f/src/utils/musicSdk/tx/comment.js 。本次是协议和字段的独立 Dart 实现，未复用上游全局请求对象或表情映射表。

| 项目 | 上游证据 | Motif 行为 |
| --- | --- | --- |
| 歌曲标识 | `getSongId` 直接取 `songId`；缺失时按 `songmid` 查音乐详情 | 使用 `QqTrack.songId`，绝不把 MID 当数字 ID；缺失时复用现有 `get_song_detail_yqq` 精确 MID 详情协议，并验证录音身份。不使用标题搜索。 |
| 最新评论入口 | `getComment`：POST `c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg`，`form` 和旧 IE UA | 保持 POST 表单、路径和 UA。既有匿名 transport 仅允许 HTTPS，因此同路径只使用 HTTPS，不降级 HTTP。 |
| 参数 | `comment.js:100–110`：`uin=0`、`format=json`、`cid=205360772`、`reqtype=2`、`biztype=1`、`topid=songId`、`cmd=8`、`needmusiccrit=1`、`pagenum=page-1`、`pagesize=limit` | 完全按字段协议请求，每页 20 条，不带登录 Cookie。 |
| 成功与总数 | `:113–123`：HTTP 200、根 `code=0`；`comment.commentlist`、`comment.commenttotal` | 复用 HTTP/根错误码检查；总数取最新评论总数。不完整数据明确失败，失败和未知计数不显示 0。 |
| 列表字段 | `filterNewComment`：`rootcommentid`、`commentid`、`rootcommentcontent`、`rootcommentnick.substring(1)`、`praisenum`、秒级 `time` | 保留复合 ID，去掉昵称协议首字符，显示纯文本正文、点赞数、日期。实体解码、还原换行；QQ 表情编码显示为“[表情]”。 |
| 随附回复 | `middlecommentcontent` 反序；`subcommentid`、`subcommentcontent`、`replynick` | 不改变响应对象，按对话顺序显示可折叠回复。当前回复的点赞数/时间不误挂给根评论。 |
| 热评协议 | `getHotComment`：`music.globalComment.CommentRead/GetHotCommentList`、`CommentList.Total` | 已核实但未接入；界面标注“最新评论”，角标不混用热评总数。 |

## 接入和隔离

`QqMusicClient.trackComments(track, page: 1, cancellation: token)` 可直接作为 `QqTrackCommentsLoader`。请求使用既有 `RequestCoordinator.runOptional` 和匿名 `QqHttpTransport`：共享节流及限流退避，普通评论拒绝不阻断播放，也不让悬挂的评论占住串行槽。详情和评论均使用调用方取消令牌。

`TrackCommentsButton(track: currentQqTrack, loadPage: client.trackComments)` 首屏用于角标并在打开面板时复用。可选 `builder(context, total, open)` 用于工具栏；`total == null` 为未知，`open == null` 为禁用。默认高度 68、图标点击区 48、图标 26、标签 16。纯本地歌曲传 `track: null` 并显示禁用说明。

独立面板：`TrackCommentsSheet(track: track, loadPage: client.trackComments)`；共享控制器：`TrackCommentsSheet.controlled(controller: controller)`。切歌清空旧计数/列表并取消旧请求；loader 即使忽略取消，旧结果也无法发布。已打开面板跟随按钮切歌；关闭面板取消未完成分页。独立面板销毁取消自身请求。错误仅手动重试，后续页失败保留已加载内容。

## 边界与验证

- 单次实网 smoke 在精确 MID → 数字歌曲 ID 核验阶段 12 秒超时，没有 HTTP/业务响应；未继续猜 ID 请求评论，未重试。没有取得真实评论响应，总数未知，不能据此判断评论端点服务状态。HTTPS 评论服务在不同地区的可用性以实际运行为准。HTTP 错误、挑战页面、错误码、无效响应均明确报错，不自动改协议或反复请求。
- 只读最新评论及随附回复，不发送评论、不点赞、不拉独立楼中楼，不展示头像/图片/IP 属地，不提供热评切换。
- 每页最多 20 条、最多 500 页，跨页按复合 ID 去重。最新评论分页时可能因新评论产生重复或遗漏；无新增却仍报告后续时明确失败。总数是服务端报告，不等于已加载数。
- 每条随附回复最多保留 100 项，日期只接受合理秒级时间。无效行跳过；整页非空却无有效行时失败。达到本地页数边界时不声称已展示服务端全部条目。
- 测试覆盖字段/表单编码/匿名边界、精确 songId/MID 分流、补详情、取消、错误与空态、分页/去重/回复、计数、浅深主题、手动重试、旧回包隔离、打开面板后切歌和关闭取消。
- 未本地构建或 push；测试使用仓库既有 Dart-only 原生钩子配置。
