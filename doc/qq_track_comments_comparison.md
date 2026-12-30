# 当前歌曲评论接口与界面依据

2026-12-30，按本地 LX Music X 源码接入热门/最新双页、头像与评论图片。参考目录始终只读，未运行其中的构建或测试。协议与 Flutter 界面独立实现。

## Grounding

对照仓库：`/home/hatch/workspace/projects/LX-Music-X`，SHA `074b0b53c51855504169f17a917191ea4ffb4fe6`。以下路径和行号均相对于此 SHA。

| 项目 | LX 证据 | Motif 行为 |
| --- | --- | --- |
| 歌曲标识 | `src/utils/musicSdk/tx/comment.js:86–101` 的 `getSongId`；`tx/musicInfo.js` 精确 MID 详情查询 | 有数字 songId 直接使用；缺失时按精确 MID 查详情并验证录音身份，不按标题搜索。 |
| 最新接口 | `tx/comment.js:102–134` 的 `getComment` | 同 CGI、匿名 POST 表单及旧 IE UA，路径为 `/base/fcgi-bin/fcg_global_comment_h5.fcg`；Motif 使用 HTTPS。 |
| 最新参数 | `tx/comment.js:110–120` | `uin=0, format=json, cid=205360772, reqtype=2, biztype=1, topid=songId, cmd=8, needmusiccrit=1, pagenum=page-1, pagesize=20`。 |
| 热门接口 | `tx/comment.js:135–184` 的 `getHotComment` | POST `u.y.qq.com/cgi-bin/musicu.fcg`；JSON `req.module=music.globalComment.CommentRead`、`method=GetHotCommentList`；UA、Referer、Origin 与 LX 一致。 |
| 热门 comm | `tx/comment.js:141–150` | 原样使用 `cv=4747474, ct=24, format=json, inCharset=utf-8, outCharset=utf-8, notice=0, platform=yqq.json, needNewCode=1, uin=0`，数值/字符串类型与 LX 一致。 |
| 热门 param | `tx/comment.js:155–164` | `BizType=1, BizId=String(songId), LastCommentSeqNo='', PageSize=20, PageNum=page-1, HotType=1, WithAirborne=0, PicEnable=1`，字段和值与 LX 一致。 |
| 成功及总数 | 最新 `tx/comment.js:123–132`；热门 `:173–182` | HTTP 200、根 code=0；热门另检查 req.code=0。最新只取 `comment.commenttotal/commentlist`；热门只取 `req.data.CommentList.Total/Comments`，不混用。 |
| 最新正文/回复/头像 | `tx/comment.js:185–223` 的 `filterNewComment` | 复合 ID、昵称去协议首字符、正文/时间/点赞规则沿用原实现；`avatarurl` 取服务端 URL。有随附回复时，按 LX 将行头像给反序前第一条回复，根头像未知；不修改原响应、不推测头像。 |
| 热门正文/回复/头像/图片 | `tx/comment.js:224–255` 的 `filterHotComment` | `SeqNo/CmId, Content, PubTime, Nick, PraiseNum, Avatar, Pic, SubComments`；热门昵称不去首字符。根评论与回复都取 `Pic` 单个图片 URL，保留纯图片评论。 |
| 双页交互 | `src/screens/Comment/index.tsx:41–125` 的 hot/new、页签和 PagerView | 默认热门，Flutter TabBar + TabBarView 支持点击与横滑；每页分别保存列表、页码、总数、错误、取消令牌和滚动位置。 |
| 头像及图片 UI | `src/screens/Comment/components/CommentFloor.tsx:59–99`；`CommentImage.tsx:13–35` | 头像缺失/加载/失败均有 36px 占位。按本轮需求自动显示缩略图、点击进入可缩放大图；LX 此处原本是点击后在行内显示图片，未声称其已有全屏预览。 |

`tx/comment.js` 的完整路径为 `src/utils/musicSdk/tx/comment.js`。传输匿名依据另见 `src/utils/request.js`、`src/utils/httpRequest.js`：评论请求没有读取 QQ 登录存储或注入账号凭据。

## 方案与隔离

- `QqMusicClient.trackComments(track, page: 1, sort: QqTrackCommentSort.hot/latest, cancellation: token)`；默认仍为 latest，兼容原有角标语义。使用公共 `_transport` 和 `RequestCoordinator.runOptional`，已登录时也不走 `accountApi`，拒绝后不切账号通道。详情和评论均沿用调用方取消令牌。
- `TrackCommentsButton` 仅预取最新第一页供角标；打开面板后加载热门首屏。角标与面板标题始终使用最新总数，两个页签各显示自己的总数。未知或失败显示 `—`，只有有效空响应显示 0。纯本地歌曲仍禁用并说明原因。
- 双页分别分页和手动重试；某页失败不影响另一页或清空已加载内容。同一面板切页保留滚动位置，不重复加载已成功的首屏；关闭后同歌复用列表和计数，重新打开时滚动位置重置、默认热门。
- 切歌清空两页及旧计数、取消两页请求，并重置滚动位置；关闭面板取消未完成的两页请求。即使 loader 忽略取消，旧结果也无法发布。独立面板销毁取消自身请求。
- 图片仅使用响应提供的 URL，复用 `qqArtworkUri` 规范化为 HTTPS；无效协议、带凭据或 fragment 的 URL 被忽略。图片请求与账号通道独立，显式请求头仅 Referer，不添加 Cookie/Authorization/music key。
- 缩略图宽度适应可用空间、最大 180px；缩略图/大图等比解码边长上限分别为 540/2048px。大图支持 1–5 倍缩放、平移、关闭按钮和返回键。切歌移除旧评论时关闭旧预览；图片加载和失败显示占位。

## 有意保留的差异与边界

- 最新接口沿用 HTTPS 及公共 transport 的 `Referer: https://y.qq.com/`；LX 此入口为 HTTP 且没有显式 Referer。补详情仍复用 Motif 公共 Web comm（uin=0），LX 则为 ct=19/cv=1859/uin=0；Motif 另传 song_id=0，并沿用曲目的 song_type，LX 固定 0。热门和最新评论请求本身的业务参数均按上表对齐。
- 每页 20 条沿用 Motif，亦为 LX 两个 SDK 函数的默认 limit；LX 当前界面控制器另选 15 条、最多缓存 5 页。Motif 每类最多 500 页、按复合 ID 去重，随附回复最多 100 条。不将页数上限或无新增数据误报为“服务端全部评论”；最新排序变动仍可能造成跨页遗漏。
- LX 的最新版过滤器没有图片字段依据，因此不猜测最新评论的图片字段，也不从正文链接/HTML 拼接图片。当前图片覆盖热门评论及其随附回复中的 Pic；每条按该字段提供一张。预览沿用同一 URL，不改写为臆测的原图地址。
- 保持只读；不发布评论、不点赞、不拉独立楼中楼，不增加 IP 属地。QQ 表情仍显示为“[表情]”。无持久化图片下载或分享入口。
- 本轮没有发送真实歌曲接口或图片 CDN 请求，不能据此声称实网服务已验证。前次匿名详情及最新评论请求均约 12 秒超时，未得到业务响应；该记录不用于推断当前服务状态。本轮未打包或实机验证 Android/Windows。

## 本轮本地验证

- 62 项相关测试全部通过，范围为 `test/online/qq_track_comments_test.dart`、`test/online/qq_http_transport_test.dart`、`test/features/track_comments_sheet_test.dart`、`test/features/track_comment_media_test.dart`、`test/features/player_utility_bar_test.dart`。命令为 `flutter test --no-pub --exclude-tags taglib-native --reporter expanded` 加上述五个路径。
- 覆盖匿名参数、已登录/无数字 ID/拒绝场景、字段与头像归属、纯图片及回复图片、分页/去重、两页并发和错误隔离、首屏加载/空态、页签/横滑/滚动恢复、角标、切歌/关闭取消、图片失败占位、双指缩放、返回关闭，以及切歌关闭旧预览。保留浅深主题和播放栏窄屏/横屏/桌面回归。
- 协议夹具按 LX 字段构造，图片使用内存生成像素与加载/失败夹具；测试成功不等于取得真实接口回包或通过 CDN 验证。
- 沿用仓库 `tool/test-dart-only.ps1` 的临时原生钩子配置（`hooks.user_defines.motif_taglib.test-only-injected-reader: true`），测试结束精确恢复 `pubspec.yaml`；未编译 TagLib、未变更依赖。
- 九个涉及的 Dart 文件格式检查和 `git diff --check` 通过。`flutter analyze --no-pub` 无问题。LX SHA 和工作区状态复核与开始一致。分项本地提交，不 push。
