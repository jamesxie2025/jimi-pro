# 吉米·智驱 v1 (jimi-pro)

原生优先、增强只做加法的 OpenClaw 满血版。2026-12-27 脱胎换骨重建，
旧版在同级目录 `jimi-pro-v0`（备份，勿删，待 v1 稳定后整体删除）。

## 设计原则
1. 上游 OpenClaw 镜像原封不动：不删 extensions/docs，不打 dist 补丁，
   不覆盖原生 ENTRYPOINT/CMD，没有 entrypoint.sh。
2. 只叠加一层 core 工具（国内镜像源）；重依赖走 `optional-packs.txt` 按需装。
3. 技能不进镜像：放在 `skills/`，复制到 `.openclaw/workspace/skills/` 使用，
   客户需要哪套直接复制哪套。
4. 版本号唯一来源：`.env` 的 `IMAGE_TAG`。升级改一处，`./run.sh <版本号>`（本地重编用 `./run.sh --build`）。
5. 客户版与 jimi 本人完全同构满血：root、/host 全盘、docker.sock、SSH
   宿主机控制全部保留，同一套文件。只差三点：密钥每户独立（首次启动
   生成）、个人数据不进包、客户从阿里云 ACR 拉预构建镜像。

## 常用命令
- 启动：`./run.sh`
- 重编：`./run.sh --build`
- 升级：`./run.sh <版本号>`（如 `./run.sh 2027.1.1`）
- 日志：`docker compose logs -f`
- 停止：`docker compose down`（数据在 `.openclaw/`，不丢）

## 目录
- `Dockerfile` / `docker-compose.yml` / `.env` / `run.sh` / `run.bat` / `run.ps1` / `INSTALL.md` — 运行时全部（Mac / Windows 统一包）
- `.openclaw/` — 配置、记忆、技能、工作区（持久化，勿删）
- `skills/` — 技能源头（复制使用，不进镜像）
- `bin/` — video-qc / whisper / dreamina-safe / xdg-open
- `Materials/` — 项目文件（容器内 /data）
- `openclaw-sidebar/` / `adobe-bridge/` — 配套资产
- `SMOKE-CHECK.md` — 每次升级后的验收清单
- `REGRESSION-CHECKLIST.md` / `scripts/regression-check.sh` — 升级上游版本或改 `run.ps1` / `docker-compose.yml` 时的强制回归门禁（先跑 `bash scripts/regression-check.sh`，再过 Windows PS 5.1 复测项）
