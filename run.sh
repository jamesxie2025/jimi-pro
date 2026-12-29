#!/usr/bin/env bash
# 吉米·智驱 v1 — 拉取 / 构建 / 启动
#   ./run.sh                    默认（客户模式）：拉取阿里云 ACR 镜像并启动
#   ./run.sh --build            本地构建模式：重编 core 层并启动
#   ./run.sh 2027.1.1           切换 .env IMAGE_TAG 为指定版本并按拉取模式升级
#   ./run.sh 2027.1.1 --build   切换版本并本地构建升级
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT_DIR"

sed_inplace() {
  if [[ "$OSTYPE" == "darwin"* ]]; then
    sed -i '' -E "$@"
  else
    sed -i -E "$@"
  fi
}

# --- 首次运行自动初始化 .env 并生成独立网关令牌 -------------------------------
if [ ! -f .env ]; then
  cp .env.example .env
  TOKEN=$(openssl rand -hex 24 2>/dev/null || python3 -c 'import secrets; print(secrets.token_hex(24))')
  sed_inplace "s/^OPENCLAW_GATEWAY_TOKEN=.*/OPENCLAW_GATEWAY_TOKEN=${TOKEN}/" .env
  echo "✅ 已生成 .env 并自动填入随机 OPENCLAW_GATEWAY_TOKEN。"
  echo "👉 请编辑 .env 填写模型 API Key（如 GEMINI_API_KEY / DEEPSEEK_API_KEY）后重新执行 ./run.sh"
  exit 1
fi

# --- 参数解析（支持 --build 与版本号自由组合）---------------------------------
FORCE_BUILD=0
NEW_VER=""
for arg in "$@"; do
  if [[ "$arg" =~ ^202[0-9]\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)?$ ]]; then
    NEW_VER="$arg"
  elif [ "$arg" = "--build" ] || [ "$arg" = "-b" ]; then
    FORCE_BUILD=1
  else
    echo "未知参数：$arg"
    echo "用法：./run.sh [--build] [2026.12.21]"
    exit 1
  fi
done

if [ -n "$NEW_VER" ]; then
  if grep -q "^IMAGE_TAG=" .env; then
    sed_inplace "s/^IMAGE_TAG=.*/IMAGE_TAG=${NEW_VER}/" .env
  else
    printf "\nIMAGE_TAG=%s\n" "$NEW_VER" >> .env
  fi
  echo "已切换版本到 ${NEW_VER}（.env IMAGE_TAG）"
fi

command -v docker >/dev/null 2>&1 || { echo "未检测到 Docker，请先安装并启动 Docker Desktop"; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker 未运行，请先启动 Docker Desktop"; exit 1; }

# --- 预建持久化目录（含 agy 与 ssh 子目录）------------------------------------
mkdir -p .openclaw/agy/gemini .openclaw/agy/config .openclaw/agy/local .openclaw/ssh Materials bin skills
chmod 700 .openclaw/ssh

# --- 首次启动若无 SSH 密钥：生成一对并打印手动授权命令（绝不自动改宿主机）------
SSH_AUTH_HINT=0
if [ ! -f .openclaw/ssh/id_ed25519 ] && [ ! -f .openclaw/ssh/id_rsa ]; then
  if command -v ssh-keygen >/dev/null 2>&1; then
    ssh-keygen -t ed25519 -N "" -C "jimi-pro-container" -f .openclaw/ssh/id_ed25519 >/dev/null
    chmod 600 .openclaw/ssh/id_ed25519
    chmod 644 .openclaw/ssh/id_ed25519.pub
    SSH_AUTH_HINT=1
  else
    echo "⚠️ 未找到 ssh-keygen，跳过 SSH 密钥生成（可稍后手动生成至 .openclaw/ssh/id_ed25519）"
  fi
fi

TAG=$(grep "^IMAGE_TAG=" .env | head -1 | cut -d= -f2- | tr -d "\"'\r " || true)
[ -n "$TAG" ] || { echo ".env 缺少 IMAGE_TAG"; exit 1; }
export IMAGE_TAG="$TAG"

IMAGE_REPO=$(grep "^IMAGE_REPO=" .env | head -1 | cut -d= -f2- | tr -d "\"'\r " || true)
IMAGE_REPO="${IMAGE_REPO:-jimi-agent-pro}"
export IMAGE_REPO
export HOST_USER="${USER:-$(whoami)}"
export HOST_HOME="${HOME:-/root}"
export HOST_PWD="${ROOT_DIR}"

if [ "$FORCE_BUILD" = "1" ]; then
  # 本地构建模式：上游镜像源探测（ghcr 直连不通时切南大镜像）
  UPSTREAM_REGISTRY=$(grep "^UPSTREAM_REGISTRY=" .env | head -1 | cut -d= -f2- | tr -d "\"'\r " || true)
  UPSTREAM_REGISTRY="${UPSTREAM_REGISTRY:-ghcr.io}"
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 4 --max-time 6 "https://${UPSTREAM_REGISTRY}/v2/" || true)
  if [ "$CODE" != "200" ] && [ "$CODE" != "401" ]; then
    NJU=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 4 --max-time 6 "https://ghcr.nju.edu.cn/v2/" || true)
    if [ "$NJU" = "200" ] || [ "$NJU" = "401" ]; then
      echo "ghcr 直连受限，切换国内镜像 ghcr.nju.edu.cn"
      UPSTREAM_REGISTRY="ghcr.nju.edu.cn"
    fi
  fi
  export UPSTREAM_REGISTRY
  docker compose build
else
  # 客户默认模式：从镜像仓库拉取预构建镜像后启动（不触发本地编译）
  if [[ "$IMAGE_REPO" == */* ]]; then
    docker compose pull
  elif docker image inspect "${IMAGE_REPO}:${TAG}" >/dev/null 2>&1; then
    :
  else
    echo "未配置远程 IMAGE_REPO 且本地不存在镜像 ${IMAGE_REPO}:${TAG}。"
    echo "  • 客户使用：请在 .env 中填写阿里云 ACR 地址 IMAGE_REPO 后重试 ./run.sh"
    echo "  • 本地构建：请执行 ./run.sh --build"
    exit 1
  fi
fi

# --- 首次启动原生生成配置：空目录无 openclaw.json 时，启动前用镜像跑一次
#     上游原生 setup --baseline（已有配置绝不触碰），再正常 up -------------
if [ ! -s .openclaw/openclaw.json ]; then
  echo "首次启动：未发现 .openclaw/openclaw.json，调用原生 setup --baseline 生成基线配置..."
  docker compose run --rm --no-deps jimi-agent-pro node /app/openclaw.mjs setup --baseline
fi

docker compose up -d --no-build

echo -n "等待网关就绪"
READY=0
for _ in $(seq 1 60); do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:18789/ || true)
  if [[ "$CODE" =~ ^(200|301|302|401|403)$ ]]; then
    echo " ✅ http://localhost:18789"
    READY=1
    break
  fi
  STATUS=$(docker inspect --format '{{.State.Status}}' jimi-agent-pro 2>/dev/null || echo unknown)
  RESTARTS=$(docker inspect --format '{{.RestartCount}}' jimi-agent-pro 2>/dev/null || echo 0)
  if [ "$STATUS" = "exited" ] || [ "$STATUS" = "dead" ] || { [ "$STATUS" = "restarting" ] && [ "${RESTARTS:-0}" -ge 2 ]; }; then
    echo ""
    echo "容器异常（status=${STATUS}, restarts=${RESTARTS}），最近日志："
    docker compose logs --tail 40
    exit 1
  fi
  sleep 2
  echo -n "."
done

if [ "$READY" != "1" ]; then
  echo ""
  echo "等待超时，查看日志：docker compose logs -f"
  exit 1
fi

if [ "$SSH_AUTH_HINT" = "1" ]; then
  PUB_FILE="${ROOT_DIR}/.openclaw/ssh/id_ed25519.pub"
  echo ""
  echo "=================================================================="
  echo "🔑 已为本机生成独立 SSH 密钥对（公钥如下）："
  cat "$PUB_FILE"
  echo ""
  echo "👉 如需启用容器通过 SSH 控制宿主机，请确认后在本机终端执行："
  echo "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat \"${PUB_FILE}\" >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
  echo "=================================================================="
fi
