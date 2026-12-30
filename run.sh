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
  echo "✅ 已生成 .env（含随机网关令牌），请填入至少一个模型 API Key（GEMINI_API_KEY / DEEPSEEK_API_KEY / OPENROUTER_API_KEY）后重新执行 ./run.sh"
  exit 1
fi

# 2. 解析参数
FORCE_BUILD=0; NEW_VER=""
for arg in "$@"; do
  if [[ "$arg" =~ ^202[0-9]\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)?$ ]]; then NEW_VER="$arg"
  elif [ "$arg" = "--build" ] || [ "$arg" = "-b" ]; then FORCE_BUILD=1
  else echo "用法: ./run.sh [--build] [2026.12.23]"; exit 1; fi
done

if [ -n "$NEW_VER" ]; then
  grep -q "^IMAGE_TAG=" .env && sed_i "s/^IMAGE_TAG=.*/IMAGE_TAG=${NEW_VER}/" .env || printf "\nIMAGE_TAG=%s\n" "$NEW_VER" >> .env
  echo "已切换版本: ${NEW_VER}"
fi

docker info >/dev/null 2>&1 || { echo "Docker 未运行，请先启动 Docker Desktop"; exit 1; }

# 3. 持久化目录准备
mkdir -p .openclaw/agy/gemini .openclaw/agy/config .openclaw/agy/local .openclaw/ssh Materials bin skills
chmod 700 .openclaw/ssh 2>/dev/null || true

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

# 5. 初始化容器命名卷 SSH 密钥（jimi-ssh，原生 0700/0600，兼容迁移旧 .openclaw/ssh）
SSH_NEW=0
SSH_INIT_OUT=$(docker compose run --rm --no-deps jimi-agent-pro sh -c '
  set -e
  mkdir -p /root/.ssh /root/.openclaw/ssh
  chmod 700 /root/.ssh
  if [ ! -f /root/.ssh/id_ed25519 ] && [ ! -f /root/.ssh/id_rsa ]; then
    if [ -f /root/.openclaw/ssh/id_ed25519 ]; then
      cp /root/.openclaw/ssh/id_ed25519 /root/.ssh/id_ed25519
      [ -f /root/.openclaw/ssh/id_ed25519.pub ] && cp /root/.openclaw/ssh/id_ed25519.pub /root/.ssh/id_ed25519.pub
      chmod 600 /root/.ssh/id_ed25519
      [ -f /root/.ssh/id_ed25519.pub ] && chmod 644 /root/.ssh/id_ed25519.pub
      echo "SSH_MIGRATED"
    else
      ssh-keygen -t ed25519 -N "" -C "jimi-pro-container" -f /root/.ssh/id_ed25519 >/dev/null
      chmod 600 /root/.ssh/id_ed25519 && chmod 644 /root/.ssh/id_ed25519.pub
      cp /root/.ssh/id_ed25519.pub /root/.openclaw/ssh/id_ed25519.pub
      echo "SSH_CREATED"
    fi
  else
    chmod 600 /root/.ssh/id_ed25519 2>/dev/null || true
    [ -f /root/.ssh/id_ed25519.pub ] && cp /root/.ssh/id_ed25519.pub /root/.openclaw/ssh/id_ed25519.pub
    echo "SSH_OK"
  fi
')
[[ "$SSH_INIT_OUT" == *"SSH_CREATED"* ]] && SSH_NEW=1

# 6. 首次空目录调用上游原生 onboard / setup --baseline，并固化日志路径与本地模型目录策略
FRESH_INIT=0
if [ ! -s .openclaw/openclaw.json ]; then
  FRESH_INIT=1
  echo "首次启动：初始化 .openclaw/openclaw.json..."
  docker compose run --rm --no-deps jimi-agent-pro sh -c '
    set -e
    mkdir -p /var/log/openclaw && chmod 700 /var/log/openclaw
    if [ -n "${GEMINI_API_KEY:-}" ]; then
      echo "检测到 GEMINI_API_KEY，调用原生 onboard 配置默认 Gemini 模型..."
      node /app/openclaw.mjs onboard --non-interactive --accept-risk \
        --auth-choice gemini-api-key --gemini-api-key "$GEMINI_API_KEY" \
        --gateway-bind lan --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
        --skip-channels --skip-skills --skip-daemon --skip-health --skip-ui
    elif [ -n "${DEEPSEEK_API_KEY:-}" ]; then
      echo "检测到 DEEPSEEK_API_KEY，调用原生 onboard 配置默认 DeepSeek 模型..."
      node /app/openclaw.mjs onboard --non-interactive --accept-risk \
        --auth-choice deepseek-api-key --deepseek-api-key "$DEEPSEEK_API_KEY" \
        --gateway-bind lan --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
        --skip-channels --skip-skills --skip-daemon --skip-health --skip-ui
    elif [ -n "${OPENROUTER_API_KEY:-}" ]; then
      echo "检测到 OPENROUTER_API_KEY，调用原生 onboard 配置默认 OpenRouter 模型..."
      node /app/openclaw.mjs onboard --non-interactive --accept-risk \
        --auth-choice openrouter-api-key --openrouter-api-key "$OPENROUTER_API_KEY" \
        --gateway-bind lan --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
        --skip-channels --skip-skills --skip-daemon --skip-health --skip-ui
    else
      echo "未检测到模型 API Key，调用原生 setup --baseline 生成基线配置..."
      node /app/openclaw.mjs setup --baseline
    fi
    node /app/openclaw.mjs config set logging.file /var/log/openclaw/openclaw.log >/dev/null
    node /app/openclaw.mjs config set models.catalogRefresh.enabled false >/dev/null
  '
  [ -s .openclaw/openclaw.json ] || { echo "初始化失败：.openclaw/openclaw.json 未生成"; exit 1; }
else
  # 已有配置不覆盖用户自定义，仅确保日志命名卷目录存在且未配置 logging.file 时写入安全持久化路径
  docker compose run --rm --no-deps jimi-agent-pro sh -c '
    mkdir -p /var/log/openclaw && chmod 700 /var/log/openclaw
    CUR=$(node /app/openclaw.mjs config get logging.file 2>/dev/null || true)
    if [ -z "$CUR" ] || [ "$CUR" = "undefined" ] || [ "$CUR" = "null" ]; then
      node /app/openclaw.mjs config set logging.file /var/log/openclaw/openclaw.log >/dev/null 2>&1 || true
    fi
  ' >/dev/null 2>&1 || true
fi

docker compose up -d --no-build

# 7. 等待网关就绪
echo -n "等待网关就绪"
for _ in $(seq 1 60); do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:18789/ || true)
  if [[ "$CODE" =~ ^(200|301|302|401|403)$ ]]; then
    echo " ✅ http://localhost:18789"
    echo "------------------------------------------------------------"
    echo "版本: ${IMAGE_TAG} | 访问地址: http://localhost:18789 | 令牌位置: ${ROOT_DIR}/.env"
    echo "持久化日志: /var/log/openclaw/openclaw.log (Docker 卷 jimi-logs)"
    if [ "$FRESH_INIT" = "1" ] && [ -z "$(env_get GEMINI_API_KEY)$(env_get DEEPSEEK_API_KEY)$(env_get OPENROUTER_API_KEY)" ]; then
      echo "⚠️ 尚未配置模型 API Key：请编辑 .env 填入 Key 后重跑，或执行："
      echo "   docker compose exec jimi-agent-pro openclaw onboard"
    fi
    if [ "$SSH_NEW" = "1" ] && [ -f .openclaw/ssh/id_ed25519.pub ]; then
      echo "🔑 已生成容器 SSH 公钥: ${ROOT_DIR}/.openclaw/ssh/id_ed25519.pub"
      echo "   如需控宿主机，请确认后执行：mkdir -p ~/.ssh && cat \"${ROOT_DIR}/.openclaw/ssh/id_ed25519.pub\" >> ~/.ssh/authorized_keys"
    fi
    echo "------------------------------------------------------------"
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
