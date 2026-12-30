# 当前歌曲评论接口依据

2026-12-30，按本地 LX Music X 源码重新核对。结论：Motif 已使用与 LX 相同的匿名最新评论协议，接口、表单参数、UA 和总数字段一致，无需修改请求逻辑。本次更新依据和匿名回归测试；实网结果见下。LX 目录仅只读检查，未运行构建、测试或下载音频。

- 对照仓库：`/home/hatch/workspace/projects/LX-Music-X`，SHA `074b0b53c51855504169f17a917191ea4ffb4fe6`。接口依据：`src/utils/musicSdk/tx/comment.js:85–183`；传输依据：`src/utils/request.js` 和 `src/utils/httpRequest.js`。最新评论为 `getComment`，热评为独立的 `getHotComment`，不能混用总数。
- Motif：`lib/online/qq/qq_track_comments.dart`、`qq_music_client.dart::trackComments` 和 `lib/online/network/qq_http_transport.dart`。协议和字段为独立 Dart 实现。

| 项目 | 上游证据 | Motif 行为 |
| --- | --- | --- |
| 歌曲标识 | `getSongId` 直接取 `songId`；缺失时调用 `music.pf_song_detail_svr/get_song_detail_yqq` 按 `songmid` 查详情 | 同样使用数字 ID；缺失时按精确 MID 查同一详情接口并验证录音身份，不使用标题搜索。 |
| 最新评论入口 | `getComment`：POST `http://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg`，`form` 和旧 IE UA | 相同 CGI、POST 表单及 UA；同路径使用 HTTPS。不是热评 RPC。 |
| 参数 | `comment.js:110–121`：`uin=0`、`format=json`、`cid=205360772`、`reqtype=2`、`biztype=1`、`topid=songId`、`cmd=8`、`needmusiccrit=1`、`pagenum=page-1`、`pagesize=limit` | 字段和值一致，每页固定 20 条。 |
| 登录凭据 | 评论函数和通用请求封装没有读取 QQ 登录存储或注入账号 Cookie/Authorization；`uin=0` 是匿名标记 | 评论和补详情始终走公共 `_transport`，已登录也不走 `accountApi`；不携带账号 Cookie、Authorization、music key 或登录令牌。拒绝时也不转账号请求。 |
| 成功与总数 | `comment.js:123–132`：HTTP 200、根 `code=0`；`comment.commentlist`、`comment.commenttotal` | 复用 HTTP/根错误码检查；总数取最新评论总数。不完整数据明确失败，失败和未知计数不显示 0。 |
| 列表字段 | `filterNewComment`：`rootcommentid`、`commentid`、`rootcommentcontent`、`rootcommentnick.substring(1)`、`praisenum`、秒级 `time` | 保留复合 ID，去掉昵称协议首字符，显示纯文本正文、点赞数、日期。实体解码、还原换行；QQ 表情编码显示为“[表情]”。 |
| 随附回复 | `middlecommentcontent` 反序；`subcommentid`、`subcommentcontent`、`replynick` | 不改变响应对象，按对话顺序显示可折叠回复。当前回复的点赞数/时间不误挂给根评论。 |
| 热评协议 | `getHotComment`：`music.globalComment.CommentRead/GetHotCommentList`、`CommentList.Total` | 已核实但未接入；界面标注“最新评论”，角标不混用热评总数。 |

有意保留的传输差异：Motif 使用 HTTPS 并由公共 transport 添加 `Referer: https://y.qq.com/`；LX 最新评论入口使用 HTTP 且没有显式 Referer。补详情时 Motif 复用公共 Web comm（`uin=0`），LX 使用 `ct=19/cv=1859/uin=0`；Motif 另传 `song_id=0`，并使用曲目的 `song_type`（LX 固定 0）。这些差异均不引入账号凭据。

## 接入和隔离

`QqMusicClient.trackComments(track, page: 1, cancellation: token)` 可直接作为 `QqTrackCommentsLoader`。请求使用既有 `RequestCoordinator.runOptional` 和匿名 `QqHttpTransport`：共享节流及限流退避，普通评论拒绝不阻断播放，也不让悬挂的评论占住串行槽。详情和评论均使用调用方取消令牌。

`TrackCommentsButton(track: currentQqTrack, loadPage: client.trackComments)` 首屏用于角标并在打开面板时复用。可选 `builder(context, total, open)` 用于工具栏；`total == null` 为未知，`open == null` 为禁用。默认高度 68、图标点击区 48、图标 26、标签 16。纯本地歌曲传 `track: null` 并显示禁用说明。

独立面板：`TrackCommentsSheet(track: track, loadPage: client.trackComments)`；共享控制器：`TrackCommentsSheet.controlled(controller: controller)`。切歌清空旧计数/列表并取消旧请求；loader 即使忽略取消，旧结果也无法发布。已打开面板跟随按钮切歌；关闭面板取消未完成分页。独立面板销毁取消自身请求。错误仅手动重试，后续页失败保留已加载内容。

## 边界与验证

- 本次实网选择 LX 自带 `tests/qq-lyrics.test.cjs:75` 的公开歌曲标识：MID `001EvkSS4O999t`、songId `101825875`。仅请求歌曲详情和评论，不请求音频/歌词；两个独立匿名 POST 均在约 12 秒超时，没有 HTTP/业务响应。额外使用 curl 重验一次同样的 HTTPS 评论 POST，退出码 28、HTTP `000`、0 字节、12.002 秒。未取得评论计数，也未能实网复核歌曲名称/ID 对应关系；计数仍未知，不能声称匿名实网成功或据此判断评论服务状态。
- 实网显式请求头为 UA、Accept、Content-Type、Referer；表单 `uin=0`，没有 Cookie、Authorization、账号 music key 或登录令牌，未读取本地账号存储。请求使用环境既有出口代理，无代理账号凭据。
- 只读最新评论及随附回复，不发送评论、不点赞、不拉独立楼中楼，不展示头像/图片/IP 属地，不提供热评切换。
- 每页最多 20 条、最多 500 页，跨页按复合 ID 去重。最新评论分页时可能因新评论产生重复或遗漏；无新增却仍报告后续时明确失败。总数是服务端报告，不等于已加载数。
- 每条随附回复最多保留 100 项，日期只接受合理秒级时间。无效行跳过；整页非空却无有效行时失败。达到本地页数边界时不声称已展示服务端全部条目。
- 测试覆盖字段/表单编码/匿名边界、精确 songId/MID 分流、补详情、取消、错误与空态、分页/去重/回复、计数、浅深主题、手动重试、旧回包隔离、打开面板后切歌和关闭取消。本次增加已登录场景：有/无数字 ID × 成功/拒绝，确认评论及补详情仍匿名，且不调用账号通道；公共 transport 测试直接使用生产评论请求对象，确认不含 Cookie/Authorization。
- 本次执行 `flutter test --no-pub --exclude-tags taglib-native --reporter expanded`，范围为 `test/online/qq_track_comments_test.dart`、`test/online/qq_http_transport_test.dart`、`test/features/track_comments_sheet_test.dart`、`test/features/player_utility_bar_test.dart`，42 项全部通过。使用仓库既有 Dart-only 原生钩子配置并在结束后恢复 `pubspec.yaml`，未编译 TagLib。
- `flutter analyze --no-pub` 无问题；三个涉及的 Dart 文件格式检查通过；`git diff --check` 通过。本地提交，不 push。
