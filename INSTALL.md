# 吉米·智驱 — 安装说明（Mac / Windows 统一包 · 版本 2026.12.23）

一套包，两个系统通用：Mac 与 Windows 用的是同一套满血文件、同一个
`docker-compose.yml`、同一个云端镜像。镜像为双架构（Apple 芯片 / Intel /
Windows x64 自动匹配），你不用选架构，也不用开代理——镜像从阿里云深圳
仓库直连拉取，国内网络即可完成。

## 第一步：安装 Docker Desktop

- Mac：到 docker.com 下载 Docker Desktop（Apple 芯片选 Apple Silicon 版，
  Intel 芯片选 Intel 版），安装后启动，等菜单栏鲸鱼图标稳定。
- Windows：到 docker.com 下载 Docker Desktop（WSL 2 后端），安装后启动，
  等任务栏鲸鱼图标稳定。
- 如果 Docker Desktop 官网下载慢：装一个免费的 1.1.1.1 WARP
  （one.one.one.one）打开后再下载，装完即可关掉。日常运行不需要它。

## 第二步：解压

把本包解压到一个固定目录，不要放在下载文件夹里随手删：

- Mac：例如 `~/Public/jimi-pro`
- Windows：例如 `C:\jimi-pro`（路径尽量不要有中文和空格）

你的全部数据都保存在包内的 `.openclaw/` 目录以及 Docker 命名卷（`jimi-logs`
持久化日志、`jimi-ssh` 容器 SSH 密钥）里，不要单独删除 `.openclaw/` 目录。

## 第三步：首次启动（自动生成你的专属令牌）

- Mac：打开「终端」，进入解压目录，执行：

  ```bash
  cd ~/Public/jimi-pro
  bash run.sh
  ```

- **Windows（唯一推荐入口）**：**直接双击包里的 `run.bat`**（或在终端执行
  `.\run.bat`）。请不要直接双击或运行 `run.ps1`（会触发系统执行策略拦截或
  下载安全标记）。每次运行的完整输出都会自动保存到同目录的 `install.log`。

第一次运行会自动生成 `.env` 配置文件，并为你的电脑生成一个独立的随机
网关令牌（每台机器各不相同，不与任何人共用），然后停下来提示你填模型
API Key。

## 第四步：填模型 Key，再启动一次

用文本编辑器打开包里的 `.env`，填入至少一个模型 API Key：

- `GEMINI_API_KEY=` 后面填你的 Gemini Key，或
- `DEEPSEEK_API_KEY=` 后面填你的 DeepSeek Key，或
- `OPENROUTER_API_KEY=` 后面填你的 OpenRouter Key

保存后，再执行一次第三步的启动命令（Mac `bash run.sh` / Windows 双击
`run.bat`）。这次会自动完成：

1. 拉取双架构云端镜像（首次需要几分钟，窗口显示进度）；
2. 自动根据 `.env` 中填入的 Key 调用 OpenClaw 原生 `onboard`（`--secret-input-mode ref`）完成默认模型绑定（使用 `DEEPSEEK_API_KEY` 全新安装时默认模型为 `deepseek/deepseek-flash`，支持视觉且成本约便宜 3–4 倍，以实际账单为准；同时保留 `deepseek/deepseek-v4-pro` 可随时在 Control UI 或通过 `docker compose exec jimi-agent-pro openclaw models set deepseek/deepseek-v4-pro` 切换；已有客户配置不会被强改）；若暂未填 Key，则会生成基线配置，填好 Key 后再跑一次即可自动绑定；
3. 自动配置持久化日志（`/var/log/openclaw/openclaw.log`，重启不丢失）与
   本地内置模型目录（避免代理 Fake-IP 导致远端目录被拦截）；
4. 启动网关并在末尾打印访问地址、模型状态、SSH 状态与 `install.log` 路径。

## 第五步：打开使用

浏览器打开：**http://localhost:18789**

看到登录界面即安装成功，用 `.env` 里的 `OPENCLAW_GATEWAY_TOKEN` 登录即可
开始对话。

## 进阶配置（按需）

### 1. 启用容器 SSH 控制 Windows / Mac 宿主机
- 容器私钥保存在独立 Docker 命名卷 `jimi-ssh`（原生 `0700/0600` 权限，
  Windows 下不会出现 `0777 UNPROTECTED PRIVATE KEY` 报错）。
- **Windows 一键引导授权与自检**：以管理员身份运行 `.\run.bat --setup-ssh`
  （或首次启动完成后按提示确认）。脚本会自动检测 OpenSSH Server (`sshd`)
  服务、自动区分管理员（写入 `C:\ProgramData\ssh\administrators_authorized_keys`
  并修复 ACL）与普通用户（写入 `$HOME\.ssh\authorized_keys`）、去重防重复追加，
  并在容器内实测 `ssh <用户>@host.docker.internal hostname`。
- **Mac 手动授权**：执行窗口末尾打印的一行 `cat ... >> ~/.ssh/authorized_keys`
  即可。

### 2. 网页搜索插件（可选）
- 镜像默认不预装 Brave / Tavily 搜索插件，也不强行指定空的 `SEARCH_PROVIDER`。
- 如需开启网页搜索，在 `.env` 中填入 `BRAVE_API_KEY` 或 `TAVILY_API_KEY`，
  然后执行：
  ```bash
  docker compose exec jimi-agent-pro openclaw plugins install @openclaw/brave-plugin
  # 或
  docker compose exec jimi-agent-pro openclaw plugins install @openclaw/tavily-plugin
  ```

### 3. 透明代理 / Fake-IP 环境说明（Clash / Stash / Mihomo）
- 首次初始化默认关闭后台远端模型目录拉取（`models.catalogRefresh.enabled=false`），
  直接使用镜像内置的 `2026.12.23` 完整模型目录，避免代理 Fake-IP（`198.18.0.0/15`）
  触发 SSRF 私有 IP 拦截报错。
- 如需开启在线目录自动刷新，请先在代理软件的 Fake-IP 排除列表中添加
  `catalog.openclaw.ai`，再执行：
  ```bash
  docker compose exec jimi-agent-pro openclaw config set models.catalogRefresh.enabled true
  ```

### 4. 浏览器侧栏插件（OpenClaw Sidebar · 可选，推荐）
- **定位与边界说明**：
  - 本侧栏插件**只连接本机回环地址 `127.0.0.1:18789`**（符合本地私有化 OpenClaw 定位，拒绝向非本机地址发送令牌，令牌仅保存在浏览器扩展后台）。
  - 本侧栏插件**不含屏幕控制或页面注入权限**；如需让智能体操控网页，请额外在 Chrome 应用商店安装官方 **OpenClaw Browser** 插件并共享目标标签页（官方插件负责“手”，本侧栏负责对话窗口）。
- **四步安装与实时同步闭环（零手工改配置文件）**：
  1. **加载扩展**：Chrome 打开 `chrome://extensions`，打开右上角「开发者模式」，点「加载已解压的扩展程序」，选中包内 `openclaw-sidebar/` 目录（因内置固定公钥，扩展 ID 统一为 `dihoglbmnfbhcdkpeldbhdaidcoigjce`）。
  2. **自动放行来源、发送接口与浏览器协议（已由启动脚本自动写入）**：`run.bat` / `run.sh` 启动时会自动将 `chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce` 幂等合并进 `gateway.controlUi.allowedOrigins`，启用 `gateway.http.endpoints.chatCompletions.enabled=true`（`POST /v1/chat/completions`），并将浏览器操控协议幂等写入工作区 `AGENTS.md`（不向用户聊天消息前拼接协议文本，保持侧边栏与 App 历史记录纯净；「操控浏览器」复选框默认不勾选并记住用户选择，勾选时最多附带 1 行当前标签页链接上下文）。客户无需手工编辑 `openclaw.json`。
  3. **【必做】填入网关令牌并保存**：点击浏览器工具栏 OpenClaw Sidebar 图标打开侧边栏 → 点击右上角 **⚙ 齿轮图标**打开设置 → 确认网关地址为 `http://127.0.0.1:18789` → 从包内 `.env` 复制 `OPENCLAW_GATEWAY_TOKEN` 的值粘贴到令牌框 → 点击 **保存**（未填令牌会导致首次发送失败；切勿把令牌发到聊天框）。
  4. **批准设备配对**：首次连接侧栏会发起一次设备配对请求，运行以下命令即可自动批准并验证实时同步（也可在 Control UI → Devices 页手动点击批准）：
     - Windows：`.\run.bat --setup-sidebar`
     - Mac / Linux：`./run.sh --setup-sidebar`
     看到侧边栏顶部显示「网关已连接 · 实时同步」即完成闭环（侧栏遵循最小权限原则，仅授予 `operator.read`/`operator.write`，无需 `operator.admin`）。

### 5. 官方浏览器插件配对（让智能体操控本机 Chrome / Edge 网页）
- **Docker 模式默认走官方扩展中继（`browser.defaultProfile = "chrome"`）**：精简镜像内置不打包无头 Chromium，`run.bat` / `run.sh` 已自动幂等写入 `browser.enabled=true`、`browser.defaultProfile="chrome"`、`browser.ssrfPolicy.allowRfc2544BenchmarkRange=true`（兼容 Clash/Stash Fake-IP 代理不误拦外网）与 `browser.extensionRelay.allowLegacyAuth=false`，通过网关已映射的 `18789` 端口直连，无需额外开端口。
- **三步配对官方 OpenClaw Browser 插件**：
  1. 在 Chrome / Edge 商店安装官方 **OpenClaw Browser** 插件。
  2. 在包目录终端生成一次性配对串（直连本机 `ws://127.0.0.1:18789`，切勿把配对串发到聊天里）：
     ```bash
     docker compose exec jimi-agent-pro openclaw browser extension pair --local-gateway
     ```
  3. 将终端输出的配对串粘贴到官方 **OpenClaw Browser** 插件设置中完成连接，并在目标网页标签页点插件图标共享标签页。
- **浏览器健康检查（务必在容器内执行）**：
  ```bash
  docker compose exec jimi-agent-pro openclaw browser doctor
  ```
  > 注意：在 Windows 宿主机直接跑本机安装的 `openclaw browser doctor` 会探测 Docker Desktop 转发进程并误报 `local listener owner could not be verified`；务必通过上方 `docker compose exec jimi-agent-pro ...` 在容器内执行。配对并共享标签页后，`browser doctor` 全项通过（无 `FAIL`），侧栏勾选「操控浏览器」即可正常导航 `example.com` / YouTube。

## 日常操作

- 停止服务：在包目录执行 `docker compose down`（数据与日志不丢）。
- 再次启动：Mac `bash run.sh` / Windows 双击 `run.bat`。
- 查看日志：`docker compose logs -f`（或容器内 `openclaw logs --follow`）。
- 查看安装记录（Windows）：打开同目录 `install.log`。
- 升级版本：Mac `bash run.sh <版本号>` / Windows `.\run.bat <版本号>`
  （如 `2026.12.23`），版本号只改 `.env` 里 `IMAGE_TAG` 一处，其余配置与数据
  原样保留。

## 说明

- 智能体以满血模式运行：能操作你的电脑文件、浏览器与终端，网关默认仅监听
  本机 `127.0.0.1:18789`，外网访问不到。
- 模型 Key 只保存在你自己电脑的 `.env` 里，不经过任何第三方。
- 遇到问题先看窗口末尾摘要与同目录 `install.log`；多数情况是 Docker Desktop
  未启动，确认鲸鱼图标稳定后重跑 `run.bat` / `run.sh` 即可。
