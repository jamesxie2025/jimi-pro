# OpenClaw Sidebar v6（瘦身版 + App 实时对等）

定位：**只做侧边栏对话窗**。思考由本机 OpenClaw 网关的智能体负责，
网页操控由**官方 OpenClaw Browser 插件**负责。本插件不再自带 Relay、
不再直连 Gemini/DeepSeek、不注入页面、不申请 debugger 权限。

## 配合方式

1. Chrome 商店版 **OpenClaw Browser** 插件保持安装并启用，按它自己的
   方式配对网关、共享要操作的标签页。它负责“手”。
2. 本插件在 `chrome://extensions` 里以“加载已解压的扩展程序”指向本
   文件夹（或点刷新图标更新到 v5.0）。
3. 打开侧边栏，右上角 ⚙ 设置里确认网关地址（默认
   `http://127.0.0.1:18789`）。网关若要求令牌，把令牌直接填进设置框
   保存——不要把令牌发到任何聊天里。
4. 勾选“操控浏览器”时，指令会作为浏览器任务发给网关，并附带当前
   标签页标题/网址，要求智能体用 browser 工具经官方插件操作、逐步
   验证；不勾选则只是普通对话。
5. v5.1 起默认与 App 共用主会话 `agent:main:main`：侧边栏发的任务
   在 App 同一会话里可见、可接着操作；App 里发的消息，侧边栏每
   5 秒轮询网关历史接口同步显示（接口不可用时不影响发送，只是
   App 侧新消息要重开侧边栏或看 App）。旧版独立会话
   `agent:main:sidebar` 会在首次运行时自动迁移到主会话一次；想
   独立会话可在设置里改回，之后不再自动迁移。点“＋”开的是独立
   新会话，不与 App 同步。

## 密钥与权限（v5 的硬规则）

- 本插件**不保存任何模型 API 密钥**（Gemini/DeepSeek 等只在 OpenClaw
  网关配置里）。
- 唯一凭据是网关令牌：只存 `chrome.storage.local`，只由后台
  `background.js` 读取，只发往本机回环地址（127.0.0.1/localhost，
  代码里强制校验，非回环地址拒绝发送）；侧边栏页面永远拿不到令牌
  原文，只知道“是否已设置”。
- `manifest.json` 没有 `web_accessible_resources`：任何网站都读不到
  本插件的任何文件。v4 曾把含密钥的 `config/sidebar.local.json`
  对所有网页开放，该文件与 `config/local-secrets.js` 已于
  2026-12-25 移出插件目录；因存在过暴露窗口，建议轮换 Gemini、
  DeepSeek 密钥与网关令牌（在 OpenClaw 网关配置里换，并同步更新
  侧边栏设置里的令牌），并清空废纸篓里的旧文件。
- 权限只剩 `sidePanel / storage / tabs / contextMenus`，主机权限只
  有本机回环。v4 的 `debugger / management / nativeMessaging /
  scripting / <all_urls>` 全部移除，也不再有“停用冲突扩展”的逻辑
  ——官方插件与本插件是配合关系，不是冲突关系。
- 首次运行会自动把 v4 存在 `chrome.storage.local` 里的旧设置清掉
  （只迁移网关地址/令牌/Agent 到新设置，模型密钥与配对串直接删除）。

## 已知边界

- v5.2 起“停止”同时向网关发终止请求（POST /sessions/:key/kill
  等接口），并把网关确认结果显示在侧边栏；App 侧正在跑的任务，
  侧边栏历史同步发现后也会显示“停止 App 侧任务”按钮。
- 会话列表（☰）：主会话与侧边栏新建会话可切换，切换后重开侧边栏
  仍停在该会话；侧边栏新建会话发送第一条消息后在网关建档，
  App 会话列表里可见可打开（2026-12-25 实测 sidebar-my2rwatx）。
  v6 已改走网关 WebSocket RPC（sessions.list/create、chat.abort、
  sessions.messages.subscribe + Ed25519 设备身份签名握手）：
  会话列表与 App 双向同步、新建双向可见、消息实时事件推送、
  停止走协议级 chat.abort。首次连接需把扩展来源
  chrome-extension://<扩展ID> 加入网关
  gateway.controlUi.allowedOrigins，并在 App 设备页批准
  「OpenClaw Sidebar」配对（2026-12-25 已完成并实测：
  状态栏显示“网关已连接 · 实时同步”，列表含 App 侧会话，
  侧边栏新建由网关建档，chat.abort 停止后无后续输出）。
  HTTP 历史轮询保留作兜底。
- App 里在侧边栏建的会话继续发消息，可能弹 antigravity-cli
  原生权限确认：那是网关模型运行时配置，不是侧边栏问题；
  不授权就选其他模型，不要随手点继续。
- 网关流式响应若没有正文，v5.1 会报出 finish_reason、model 与
  SSE 事件数帮助定位（多为网关模型/工具回合没产出最终回复），
  不再只显示“网关没有返回文字”。
- 两边同时发消息时，同一会话的回合由网关串行排队；长任务执行中
  在另一边发的新指令会排在后面，不是并行执行。
- 网关智能体能否操控网页，取决于官方插件是否启用、标签页是否已
  共享、网关的 browser 工具是否开启。侧边栏顶部状态只代表网关
  连接，不代表官方插件已共享标签页。
- 旧版 v4 代码备份在同级 `openclaw-sidebar-backup-v4-20261225/`
  （已移除其中的密钥文件），确认 v5 好用后可删除。
