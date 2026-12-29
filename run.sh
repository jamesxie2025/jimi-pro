#!/usr/bin/env bash
# 吉米·智驱 v1 — 拉取 / 本地构建 / 启动
#   ./run.sh                    拉取并启动
#   ./run.sh --build            本地编译并启动
#   ./run.sh 2026.12.23         切换版本并拉取启动
#   ./run.sh 2026.12.23 --build 切换版本并本地编译启动
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT_DIR"

sed_i() { [[ "$OSTYPE" == darwin* ]] && sed -i "" -E "$@" || sed -i -E "$@"; }
env_get() { grep "^${1}=" .env | head -1 | cut -d= -f2- | tr -d "\"'\r " || true; }

# 1. 首次运行初始化 .env
if [ ! -f .env ]; then
  cp .env.example .env
  TOKEN=$(openssl rand -hex 24 2>/dev/null || python3 -c "import secrets; print(secrets.token_hex(24))")
  sed_i "s/^OPENCLAW_GATEWAY_TOKEN=.*/OPENCLAW_GATEWAY_TOKEN=${TOKEN}/" .env
  echo "✅ 已生成 .env（含随机网关令牌），请填入模型 API Key 后重新执行 ./run.sh"
  exit 1
fi

# 2. 解析参数
FORCE_BUILD=0; NEW_VER=""
for arg in "$@"; do
  if [[ "$arg" =~ ^202[0-9]\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)?$ ]]; then NEW_VER="$arg"
  elif [ "$arg" = "--build" ] || [ "$arg" = "-b" ]; then FORCE_BUILD=1
  else echo "用法: ./run.sh [--build] [版本号]"; exit 1; fi
done

if [ -n "$NEW_VER" ]; then
  grep -q "^IMAGE_TAG=" .env && sed_i "s/^IMAGE_TAG=.*/IMAGE_TAG=${NEW_VER}/" .env || printf "\nIMAGE_TAG=%s\n" "$NEW_VER" >> .env
  echo "已切换版本: ${NEW_VER}"
fi

docker info >/dev/null 2>&1 || { echo "Docker 未运行，请先启动 Docker Desktop"; exit 1; }

# 3. 持久化目录与 SSH 密钥
mkdir -p .openclaw/agy/gemini .openclaw/agy/config .openclaw/agy/local .openclaw/ssh Materials bin skills
chmod 700 .openclaw/ssh
if [ ! -f .openclaw/ssh/id_ed25519 ] && [ ! -f .openclaw/ssh/id_rsa ] && command -v ssh-keygen >/dev/null 2>&1; then
  ssh-keygen -t ed25519 -N "" -C "jimi-pro-container" -f .openclaw/ssh/id_ed25519 >/dev/null
  chmod 600 .openclaw/ssh/id_ed25519 && chmod 644 .openclaw/ssh/id_ed25519.pub
  echo "🔑 已生成容器 SSH 公钥: ${ROOT_DIR}/.openclaw/ssh/id_ed25519.pub（如需控宿主机请手动追加到 ~/.ssh/authorized_keys）"
fi

export IMAGE_TAG="$(env_get IMAGE_TAG)"
[ -n "$IMAGE_TAG" ] || { echo ".env 缺少 IMAGE_TAG"; exit 1; }
export IMAGE_REPO="$(env_get IMAGE_REPO)"; IMAGE_REPO="${IMAGE_REPO:-jimi-agent-pro}"
export HOST_USER="${USER:-$(whoami)}" HOST_HOME="${HOME:-/root}" HOST_PWD="${ROOT_DIR}"

# 4. 构建或拉取镜像
if [ "$FORCE_BUILD" = "1" ]; then
  UPSTREAM_REGISTRY="$(env_get UPSTREAM_REGISTRY)"; UPSTREAM_REGISTRY="${UPSTREAM_REGISTRY:-ghcr.io}"
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 4 --max-time 6 "https://${UPSTREAM_REGISTRY}/v2/" || true)
  if [[ "$CODE" != "200" && "$CODE" != "401" ]]; then
    NJU=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 4 --max-time 6 "https://ghcr.nju.edu.cn/v2/" || true)
    [[ "$NJU" = "200" || "$NJU" = "401" ]] && UPSTREAM_REGISTRY="ghcr.nju.edu.cn" && echo "ghcr 受限，切换 ghcr.nju.edu.cn"
  fi
  export UPSTREAM_REGISTRY
  docker compose build
elif [[ "$IMAGE_REPO" == */* ]]; then
  docker compose pull
elif ! docker image inspect "${IMAGE_REPO}:${IMAGE_TAG}" >/dev/null 2>&1; then
  echo "本地无镜像 ${IMAGE_REPO}:${IMAGE_TAG}，请配置 IMAGE_REPO 或执行 ./run.sh --build"; exit 1
fi

# 5. 首次空目录调用上游原生 setup --baseline，然后启动
if [ ! -s .openclaw/openclaw.json ]; then
  echo "首次启动：生成基线配置 openclaw.json..."
  docker compose run --rm --no-deps jimi-agent-pro node /app/openclaw.mjs setup --baseline
fi
docker compose up -d --no-build

# 6. 等待网关就绪
echo -n "等待网关就绪"
for _ in $(seq 1 60); do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:18789/ || true)
  if [[ "$CODE" =~ ^(200|301|302|401|403)$ ]]; then
    echo " ✅ http://localhost:18789"
    exit 0
  fi
  STATUS=$(docker inspect --format "{{.State.Status}}" jimi-agent-pro 2>/dev/null || echo unknown)
  RESTARTS=$(docker inspect --format "{{.RestartCount}}" jimi-agent-pro 2>/dev/null || echo 0)
  if [ "$STATUS" = "exited" ] || [ "$STATUS" = "dead" ] || { [ "$STATUS" = "restarting" ] && [ "${RESTARTS:-0}" -ge 2 ]; }; then
    echo ""; echo "容器异常（status=${STATUS}, restarts=${RESTARTS}）："; docker compose logs --tail 40; exit 1
  fi
  sleep 2; echo -n "."
done
echo ""; echo "等待超时，请查日志: docker compose logs -f"; exit 1
