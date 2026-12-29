# 吉米·智驱 v1 使用专家手册（与 v0 的逐项不同）

## 能不能开 App
能。桌面 OpenClaw App、浏览器 http://localhost:18789、sidebar 插件连的都是
同一个网关（127.0.0.1:18789），令牌和配置随 .openclaw 迁过来了，直接开即可。
若 App 提示重新配对，按提示配一次，之后审批和登录态都会持久保存（v0 每次启动会清）。

## 逐项不同
1. 启动方式：v0 是 tini + entrypoint.sh（465 行）改完配置再启网关；
   v1 是上游原生入口（tini + docker-entrypoint.mjs + gateway），没有 entrypoint.sh。
2. 原生完整性：v0 删除上游 extensions/docs/qa 并打 dist 补丁；
   v1 原封不动，原生插件、文档、浏览器扩展都在。
3. 配置权威：v0 每次启动覆盖 gateway/模型/browser/tools 等配置，App 里改的重启被还原；
   v1 谁改谁算，重启不还原。注意：openclaw.json 是从 v0 迁来的，
   里面 entrypoint 时代写下的设置（插件白名单、browser headless、sandbox off 等）还在，
   v1 不再覆盖它们，但也不会自动清掉——下一步做配置清理审计。
4. 审批与登录：v0 每启动删 exec-approvals 并清 auth profiles；
   v1 原生持久化，OAuth 登录和命令审批重启不丢。
5. 插件：v0 靠 plugins-seed 种子目录 + 白名单；v1 走原生插件安装，
   npm 已配 npmmirror。旧种子链接已移除，deepseek/tavily/brave 等插件
   若提示缺失，在 App 里按原生方式装一次即可，之后持久。
6. 技能：v0 烘进镜像再 cp -ru 同步（只增不删）；
   v1 不进镜像，技能在 .openclaw/workspace/skills 直接生效，
   skills/ 是源头，客户需要哪套复制哪套，改技能不用重编镜像。
7. 工具依赖：v0 满血全装（torch/OCR/manim/paddle 等，镜像数 GB）；
   v1 只装 core（ffmpeg、文档、表格、yt-dlp、edge-tts、faster-whisper 本体、
   opencv、duckdb、dreamina、agy CLI 等）。重依赖见 optional-packs.txt，用到时装一次。
   暂时没有的：torch/easyocr/insightface/rembg/mediapipe/paddlepaddle、
   manim/librosa/docling/chromadb、akshare 等金融包、whisper small 预置模型
   （首次用自动下载）。
8. 更新：v0 版本号散在四五处、底座+热层两段构建；
   v1 只改 .env 的 IMAGE_TAG，bash run.sh <版本号> 一条命令（客户从 ACR 拉预构建镜像，不重编；本地编译加 --build 只重编一层）。
9. 权限：v0 root+挂 HOME+docker.sock+SSH 自动穿透写 authorized_keys；
   v1 满血全保留，SSH 改为每户独立密钥、首次启动生成后手动授权。
   客户版与 jimi 本人完全同构（root、/host、docker.sock、SSH 全保留），
   只差每户独立密钥、个人数据不进包、客户从阿里云 ACR 拉镜像。
10. 健康可见：v1 compose 带 healthcheck，Docker Desktop 能看 healthy 状态；
    restart 策略 unless-stopped（手动停了不会自己爬起来）。
11. 记忆与数据：.openclaw 整体迁入，记忆、会话、workspace、Materials 路径全不变。
12. win 版：已与 Mac 合并为同一套统一包（共用 Dockerfile / docker-compose.yml / 双架构镜像，Windows 双击 run.bat 调 run.ps1 启动）。

## 日常命令（在 ~/Public/jimi-pro 下）
- 启动：bash run.sh
- 重编：bash run.sh --build
- 升级：bash run.sh <版本号>
- 日志：docker compose logs -f
- 停止：docker compose down（数据不丢）

## 待办
- [ ] 配置清理审计：清掉 openclaw.json 里 entrypoint 时代的遗留设置
- [ ] 冒烟验收：按 SMOKE-CHECK.md 逐项过
- [ ] 验收通过后删旧容器与 OpenClaw 相关旧镜像
- [ ] v1 跑稳一段时间后，整体删除 jimi-pro-v0
- [x] 按 v1 结构做 win 版与客户包（同构满血、每户独立密钥、带 sidebar）
