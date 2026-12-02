# 115多画面（iOS 原生版）

油猴脚本《115多画面播放器（随机探索 v2.0）》v2.0.24 的原生 SwiftUI 全量复刻。

- 登录：WKWebView 打开 115 官方网页登录（持久化 Cookie），原生请求带 Cookie + Referer 调 `webapi.115.com`；接口返回 911/验证时弹回 WebView 过验证。App 不收集、不保存账号密码。
- 目录/随机：`webapi.115.com/files`（type=4、limit=1、随机 offset 取样）、`/files/search` 关键词取样、`/offine/downpath` 识别账号。
- 播放：`115.com/api/video/m3u8/<pickcode>.m3u8` 多档 HLS，每格一个 AVPlayer 硬解（VideoToolbox）；大窗高画质、小窗 ≤720P（≥9 格 ≤480P），单格可手动切画质。
- 功能：布局 grid 2/4/6/9/12、main2（1大2小）、main5（1大5小）、mainDual（2大+1~7小）；单路出声、单格锁定、换一批（replaceCount）、播完循环/自动下一个、同目录连播、智能宽高比、焦点放大；筛选（关键词包含/排除、按行多关键词、父目录匹配、路径过滤、大小范围、仅收藏）与筛选方案；多收藏夹 CRUD/排序/移动、喜欢/不喜欢/排除标记、不喜欢经 `/rb/delete` 丢回收站（删前复核账号）；最近目录；备份 JSON 导出/导入（兼容脚本 `115-multiview-player-backup` v1 格式，合并/覆盖）。

构建：GitHub Actions（macos-15）出未签名 IPA，Bundle ID `app.cyan4457.coral6346`，最低 iOS 17，显示名「115多画面」。

<!-- Actions 第14次运行（a949157）被取消、无编译结论；本次提交仅重触发，代码未改。 -->
<!-- 重触发2：第15次运行因 GitHub macOS arm64 容量不足未抢到 Runner（job not acquired），代码未改。 -->
