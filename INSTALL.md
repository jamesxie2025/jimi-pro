# 吉米·智驱 — 安装说明（Mac / Windows 统一包）

一套包，两个系统通用：Mac 与 Windows 用的是同一套满血文件、同一个
docker-compose.yml、同一个云端镜像。镜像为双架构（Apple 芯片 / Intel /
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

你的全部数据都保存在包内的 `.openclaw/` 目录里，备份或迁移时整包复制即可，
不要单独删除这个目录。

## 第三步：首次启动（自动生成你的专属令牌）

- Mac：打开「终端」，进入解压目录，执行：

  ```bash
  cd ~/Public/jimi-pro
  bash run.sh
  ```

- Windows：双击包里的 `run.bat`。

第一次运行会自动生成 `.env` 配置文件，并为你的电脑生成一个独立的随机
网关令牌（每台机器各不相同，不与任何人共用），然后停下来提示你填模型
API Key。

## 第四步：填模型 Key，再启动一次

用文本编辑器打开包里的 `.env`，填入至少一个模型 API Key：

- `GEMINI_API_KEY=` 后面填你的 Gemini Key，或
- `DEEPSEEK_API_KEY=` 后面填你的 DeepSeek Key

保存后，再执行一次第三步的启动命令（Mac `bash run.sh` / Windows 双击
`run.bat`）。这次会自动拉取镜像并启动服务，首次拉取需要几分钟，
窗口里会显示进度；就绪后会打印访问地址。首次启动若还没有
`.openclaw/openclaw.json`，启动脚本会自动调用 OpenClaw 原生
`setup --baseline` 生成基线配置，无需手动创建；已有配置不会被改动。

## 第五步：打开使用

浏览器打开：**http://localhost:18789**

看到登录界面即安装成功，用 `.env` 里的网关令牌登录即可开始使用。

## 浏览器侧栏插件（可选，推荐）

包内 `openclaw-sidebar/` 是配套的 Chrome 侧栏插件：Chrome 打开
`chrome://extensions`，打开右上角「开发者模式」，点「加载已解压的
扩展程序」，选中 `openclaw-sidebar` 目录即可。装好后在任意网页侧边
就能直接指挥你的智能体。

## 日常操作

- 停止服务：在包目录执行 `docker compose down`（数据不丢）。
- 再次启动：Mac `bash run.sh` / Windows 双击 `run.bat`。
- 查看日志：`docker compose logs -f`。
- 升级版本：Mac `bash run.sh <版本号>` / Windows `run.bat <版本号>`
  （如 `2027.1.1`），版本号只改 `.env` 里 IMAGE_TAG 一处，
  其余配置和数据原样保留。

## 说明

- 智能体以满血模式运行：能操作你的电脑文件、浏览器与终端，
  这正是它能真正替你干活的原因。网关只监听本机 127.0.0.1，
  外网访问不到。
- SSH 密钥首次启动时自动生成一对，只在窗口打印公钥和授权命令，
  绝不自动改你的系统设置；要启用宿主机控制，照窗口打印的命令
  手动执行一次即可。
- 模型 Key 只保存在你自己电脑的 `.env` 里，不经过任何第三方。
- 遇到问题先看窗口最后一行提示；多数情况是 Docker Desktop 没启动，
  先确认鲸鱼图标稳定再重试。
