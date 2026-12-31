# 吉米·智驱 v1 — 发布前回归门禁清单（Regression Guard）

> **强制发布流程（jimi 定案）**：每次升级 OpenClaw 上游版本（修改 `.env.example` `IMAGE_TAG`）或修改 `run.ps1` / `run.bat` / `run.sh` / `docker-compose.yml` 后，必须按顺序通过以下三道门禁：
> 1. **Mac 侧自动化静态门禁**：执行 `bash scripts/regression-check.sh`（全部 PASS）；
> 2. **`ho` 静态审计先行**：由 `ho` 对 `run.ps1` / `run.bat` / `docker-compose.yml` 完成静态审计（重点：`.env` Key 同步真源、PS 5.1 引号/编码、原生命令 stderr、重跑幂等），审计通过后才进入 Windows 真机验证；
> 3. **Windows PowerShell 5.1 真机回归**：按下方 9 场景矩阵完成全新安装、换 Key、升级与直跑验证。

## 一、Mac / Linux 侧自动化静态门禁（每次必跑）

在仓库根目录执行：

```bash
bash scripts/regression-check.sh
```

自动校验以下 5 类硬门禁（任一失败直接退出非 0）：
1. **编码与行尾**：`run.ps1` 必须为 UTF-8 with BOM (`EF BB BF`) + CRLF；`run.bat` 必须为 CRLF；`.env.example` 必须为纯 ASCII + LF；`run.sh` 必须为 UTF-8 无 BOM + LF 且通过 `bash -n`。
2. **版本与架构红线**：`.env.example` 保留 `IMAGE_REPO`、`OPENCLAW_GATEWAY_BIND=lan`、`MEM_LIMIT=8g` 且不含 `SEARCH_PROVIDER=brave`；`Dockerfile` 无自定义 `ENTRYPOINT`/`CMD`；`docker-compose.yml` 保留满血配置与 `jimi-ssh`/`jimi-logs` 命名卷及 `${OPENCLAW_GATEWAY_HOST_BIND:-127.0.0.1}:18789:18789`。
3. **PowerShell 5.1 与 `.env` Key 真源防回归**：
   - `run.ps1` 不得使用 `Invoke-WebRequest` 做就绪轮询（必须走 `.NET HttpWebRequest`，防 `TerminatingError` 污染 `install.log`）；
   - `run.ps1` 不得使用 `Write-Host -NoNewline` 输出中文（防 PS 5.1 + `Start-Transcript` 宽字符重影）；
   - `run.ps1` 所有容器内 shell 脚本必须走 `Invoke-ContainerScript` Base64 无引号透传，且全部通过 `base64 -d | sh -n`；
   - `run.ps1` 与 `run.sh` 必须使用 `--secret-input-mode ref`（`.env` 为 Key 唯一真源），覆盖 Gemini/DeepSeek/OpenRouter 三家且支持已有配置自动同步，禁止提示用户手动删除 `openclaw.json`；
   - `run.ps1` 所有 `Invoke-ProcessCapture` 参数引号平衡；`--setup-ssh` 优先于被动探测并显式输出 `EXISTS` 幂等状态。
4. **敏感信息扫描**：全量发布文件 0 密钥/私密信息命中。
5. **版本一致性**：`.env.example` `IMAGE_TAG` 与 `INSTALL.md` / `run.sh` / `run.ps1` 示例版本一致。

如需同时在 Mac Docker 跑隔离容器实测（空 `.openclaw` `0777` + 换 Key 回归 + 重启日志持久化 + 缺 `IMAGE_REPO` 模拟），执行：

```bash
bash scripts/regression-check.sh --live
```

## 二、Windows PowerShell 5.1 真机 9 场景回归矩阵（需先过 `ho` 静态审计）

| # | 场景 | 操作 | 必过标准 |
|---|---|---|---|
| 1 | **全新空目录安装** | 删除旧目录与卷，官网下载 `jimi-pro.zip` 核对 SHA256，解压后双击 `run.bat` | 中文无乱码无重影；生成 `.env` + 随机令牌；`install.log` 无 `NativeCommandError` / `TerminatingError` |
| 2 | **填 Key 首次启动（含默认模型断言）** | `.env` 填 `DEEPSEEK_API_KEY` 或 `GEMINI_API_KEY`，再双击 `run.bat` | 拉取目标镜像；自动以 `--secret-input-mode ref` 绑定 `ref(env:<VAR>)`；**仅填 `DEEPSEEK_API_KEY` 全新安装时默认模型断言为 `deepseek/deepseek-flash`（且 `deepseek/deepseek-v4-pro` 保留可选）；已有客户原默认模型不被覆盖**；网关 `http://localhost:18789` 就绪；`install.log` 干净无报错 |
| 3 | **换 Key 回归闭环（含运行中换 Key，必测）** | (a) **网关运行中**直接修改 `.env` 占位 Key（如 `sk-test-111` → `sk-test-999`）并双击 `run.bat`；(b) 保持运行中不改 Key 再双击 `run.bat`；(c) 另由 jimi 实测改真 Key 后对话 | (a) 脚本自动停容器释放 `gateway.state.lock` → 同步并报 `Key 同步: 已更新` → 重建启动后 `models status --json` 掩码为新尾号 `99`；(b) 运行中未改 Key 命中快路径报 `Key 同步: 未变` 且无锁报错；(c) 真 Key 在 Control UI 直接对话成功 |
| 4 | **重启日志持久化** | 执行 `docker compose restart`，检查 `/var/log/openclaw/openclaw.log` | 日志字节数跨重启保留并增长；`docker compose logs` 零 `log directory unavailable` / `records dropped` / 私有 IP 报错 |
| 5 | **已有 `openclaw.json` 分支** | 保留 `.openclaw/openclaw.json` 直接再双击 `run.bat` | 不覆盖用户原有配置；若曾为旧明文档案自动迁移为 `ref(env:...)`；Key 未变时摘要报 `未变`；正常就绪 |
| 6 | **已有 `.env` 升级路径** | 保留现有 `.env` 与 `.openclaw/`，覆盖新包脚本后双击 `run.bat` | 原令牌/Key/记忆完整保留，零手动改配置直接拉起 |
| 7 | **`IMAGE_TAG` 切版升级** | 执行 `.\run.bat <目标版本号>` | 自动更新 `.env` 中 `IMAGE_TAG` 一处，拉取对应镜像并平滑重启 |
| 8 | **`--setup-ssh` 首次 + 运行中重跑幂等** | 网关运行中，管理员 PowerShell 执行 `.\run.bat --setup-ssh` 两次 | 首次写入正确 `authorized_keys`（管理员走 `C:\ProgramData\ssh\administrators_authorized_keys` + ACL）并验证 `hostname` 通过；**运行中重跑无 `gateway.state.lock` 报错，显式打印 `EXISTS` 且验证通过** |
| 9 | **异常分支（无 Key / 缺 `IMAGE_REPO`）** | (a) 全空 Key 首次启动，再填 Key 重跑；(b) 清空 `IMAGE_REPO=` + 改不存在 `IMAGE_TAG=2099.1.1` | (a) 首次回退 `setup --baseline`，填 Key 重跑后自动绑定模型（无需手删 `openclaw.json`）；(b) 输出友好中文提示 `MISSING_IMAGE`（非 `NativeCommandError`）并退出码 1 |
| 10 | **Sidebar 侧栏全新安装、纯净消息历史（零思考泄漏）与多浏览器实例** | (a) 加载 `openclaw-sidebar/` → 核对 ID `dihoglbmnfbhcdkpeldbhdaidcoigjce` 与版本 `6.1.5` → 确认「操控浏览器」复选框默认未勾选并可持久化 → 点右上角 **⚙** 粘贴 `.env` 中 `OPENCLAW_GATEWAY_TOKEN` 并保存 → **网关运行中**执行 `.\run.bat --setup-sidebar` 两次 → 普通对话与勾选「操控浏览器」分别发消息实测；(b) **已有 Chrome 同名已配对设备时**，在 Edge 加载并连接新 Sidebar 实例，再执行 `.\run.bat --setup-sidebar` | (a) `allowedOrigins`、`gateway.http.endpoints.chatCompletions.enabled=true` 与工作区 `AGENTS.md` 浏览器操控协议均已幂等写入（重跑不重复）；运行中无 `gateway.state.lock` 报错；普通发送与勾选「操控浏览器」发送的历史记录中均**零协议文本污染**（仅用户原文 + 勾选时最多 1 行 `[当前标签页：...]`），且**勾选「操控浏览器」或推理模型回复时，thinking/reasoning 内容绝不泄漏进侧边栏可见消息或历史记录**；若发送报错错误气泡不被历史同步刷掉；(b) **存在新 pending 时不得因已有同名 paired 而误报幂等跳过，必须批准全部 pending Sidebar 请求**，无 pending 后重跑才报幂等跳过 |
| 11 | **Docker 浏览器操控闭环（官方 Browser 插件 + `browser doctor`）** | 全新安装后检查 `openclaw.json` `browser` 段 → 用 `docker compose exec jimi-agent-pro openclaw browser extension pair --local-gateway` 配对官方 OpenClaw Browser 插件并共享标签页 → 容器内跑 `docker compose exec jimi-agent-pro openclaw browser doctor` → 侧栏勾选「操控浏览器」发指令导航 `example.com` / YouTube | `browser.defaultProfile="chrome"`、`browser.enabled=true`、`browser.ssrfPolicy.allowRfc2544BenchmarkRange=true` 已自动幂等写入（不覆盖已有自定义 profile）；Sidebar 保持最小权限（`operator.read`/`operator.write`，无 `operator.admin`）；容器内 `browser doctor` 零 `FAIL`；侧栏勾选「操控浏览器」成功导航 `example.com` / YouTube 且无思考泄漏 |
