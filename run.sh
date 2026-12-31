#!/usr/bin/env bash
# 吉米·智驱 v1 — 拉取 / 本地构建 / 启动
#   ./run.sh                    拉取并启动
#   ./run.sh --build            本地编译并启动
#   ./run.sh --setup-sidebar    自动放行侧栏扩展来源并批准待配对的 OpenClaw Sidebar
#   ./run.sh 2026.12.23         切换版本并拉取启动
#   ./run.sh 2026.12.23 --build 切换版本并本地编译启动
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT_DIR"

sed_i() { [[ "$OSTYPE" == darwin* ]] && sed -i "" -E "$@" || sed -i -E "$@"; }
env_get() { grep "^${1}=" .env | head -1 | cut -d= -f2- | sed -E 's/[[:space:]]+#.*$//' | tr -d "\"'\r " || true; }

# 1. 首次运行初始化 .env
if [ ! -f .env ]; then
  cp .env.example .env
  TOKEN=$(openssl rand -hex 24 2>/dev/null || python3 -c "import secrets; print(secrets.token_hex(24))")
  sed_i "s/^OPENCLAW_GATEWAY_TOKEN=.*/OPENCLAW_GATEWAY_TOKEN=${TOKEN}/" .env
  echo "✅ 已生成 .env（含随机网关令牌），请填入至少一个模型 API Key（GEMINI_API_KEY / DEEPSEEK_API_KEY / OPENROUTER_API_KEY）后重新执行 ./run.sh"
  exit 1
fi

# 2. 解析参数
FORCE_BUILD=0; SETUP_SIDEBAR=0; NEW_VER=""
for arg in "$@"; do
  if [[ "$arg" =~ ^202[0-9]\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)?$ ]]; then NEW_VER="$arg"
  elif [ "$arg" = "--build" ] || [ "$arg" = "-b" ]; then FORCE_BUILD=1
  elif [ "$arg" = "--setup-sidebar" ]; then SETUP_SIDEBAR=1
  else echo "用法: ./run.sh [--build] [--setup-sidebar] [2026.12.23]"; exit 1; fi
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
SSH_INIT_OUT=$(docker compose run -T --rm --no-deps jimi-agent-pro sh -c '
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

# 6. 统一初始化与 .env Key 真源同步（运行中 Key 未变走无锁快路径；需同步时先平滑停容器释放 gateway.state.lock）
CUR_STATUS=$(docker inspect --format "{{.State.Status}}" jimi-agent-pro 2>/dev/null || echo missing)
CUR_FP=$(printf "OPENROUTER_API_KEY=%s\nDEEPSEEK_API_KEY=%s\nGEMINI_API_KEY=%s\n" "$(env_get OPENROUTER_API_KEY)" "$(env_get DEEPSEEK_API_KEY)" "$(env_get GEMINI_API_KEY)" | (sha256sum 2>/dev/null || shasum -a 256) | awk '{print $1}')
OLD_FP=$(tr -d "\r\n " < .openclaw/.env-keys.sha256 2>/dev/null || true)
if [ "$CUR_STATUS" = "running" ] && [ -s .openclaw/openclaw.json ] && grep -q '"chatCompletions"' .openclaw/openclaw.json 2>/dev/null && grep -q '"defaultProfile"' .openclaw/openclaw.json 2>/dev/null && grep -q 'BEGIN_OPENCLAW_BROWSER_PROTOCOL' .openclaw/workspace/AGENTS.md 2>/dev/null && [ "$FORCE_BUILD" = "0" ] && [ -z "$NEW_VER" ] && [ -n "$OLD_FP" ] && [ "$CUR_FP" = "$OLD_FP" ]; then
  echo "网关运行中且 .env Key 指纹未变，跳过离线同步（零停机、无锁冲突）。"
  KEY_SYNC_STATUS="未变（容器运行中，.env env 引用已生效，无锁冲突）"
else
  if [ "$CUR_STATUS" = "running" ]; then
    echo "检测到配置/.env Key 变更，先平滑停止运行中的网关以释放 gateway.state.lock..."
    docker compose stop jimi-agent-pro >/dev/null 2>&1 || true
  fi
  echo "正在同步 .env 模型 Key（env 引用真源）与持久化日志配置..."
  SYNC_OUT=$(docker compose run -T --rm --no-deps jimi-agent-pro sh <<'SYNCEOF'
set -e
mkdir -p /var/log/openclaw
chmod 700 /var/log/openclaw
python3 - <<'PYEOF'
import hashlib, json, os, subprocess, sys

CFG = "/root/.openclaw/openclaw.json"
FP_FILE = "/root/.openclaw/.env-keys.sha256"
# Priority order: Gemini > DeepSeek > OpenRouter (onboard in reverse so highest priority becomes default primary when unset)
PROVIDERS = [
    ("openrouter", "OPENROUTER_API_KEY", "openrouter-api-key"),
    ("deepseek",   "DEEPSEEK_API_KEY",   "deepseek-api-key"),
    ("google",     "GEMINI_API_KEY",     "gemini-api-key"),
]

def run_cli(args, check=False):
    return subprocess.run(["node", "/app/openclaw.mjs"] + args, capture_output=True, text=True, check=check)

def get_cfg(key):
    p = run_cli(["config", "get", key])
    if p.returncode != 0:
        return ""
    lines = [l.strip().strip('"') for l in p.stdout.splitlines() if l.strip() and not l.startswith(("OpenClaw ", "│", "◇"))]
    val = lines[-1] if lines else ""
    return "" if val in ("undefined", "null") else val

def onboard_ref(choice):
    p = run_cli([
        "onboard", "--non-interactive", "--accept-risk",
        "--secret-input-mode", "ref", "--auth-choice", choice,
        "--gateway-bind", "lan", "--gateway-auth", "token",
        "--gateway-token-ref-env", "OPENCLAW_GATEWAY_TOKEN",
        "--skip-channels", "--skip-skills", "--skip-daemon", "--skip-health", "--skip-ui",
    ])
    if p.returncode != 0:
        sys.stderr.write(p.stderr or p.stdout)
        sys.exit(p.returncode)

def get_models_status():
    p = run_cli(["models", "status", "--json"])
    if p.returncode != 0:
        sys.stderr.write(p.stderr or p.stdout or "models status --json failed\n")
        sys.exit(p.returncode)
    idx = p.stdout.find("{")
    if idx == -1:
        return {}
    return json.loads(p.stdout[idx:])

filled = [(prov, var, choice) for (prov, var, choice) in PROVIDERS if os.environ.get(var, "").strip()]
# Compute secret-free SHA256 fingerprint of the 3 .env keys
h = hashlib.sha256()
for _, var, _ in PROVIDERS:
    h.update(f"{var}={os.environ.get(var, '').strip()}\n".encode("utf-8"))
cur_fp = h.hexdigest()
old_fp = ""
if os.path.exists(FP_FILE):
    try:
        old_fp = open(FP_FILE, "r", encoding="utf-8").read().strip()
    except Exception:
        pass

fresh = (not os.path.exists(CFG)) or (os.path.getsize(CFG) == 0)
changed_providers = []

if fresh:
    if filled:
        for prov, var, choice in filled:
            print(f"[INIT] 检测到 {var}，以原生 env 引用模式绑定 {prov}...")
            onboard_ref(choice)
            changed_providers.append(prov)
        # Fresh DeepSeek default model -> deepseek/deepseek-flash (vision-capable, ~3-4x lower cost; Pro kept optional)
        if get_cfg("agents.defaults.model.primary") == "deepseek/deepseek-v4-pro":
            run_cli(["models", "set", "deepseek/deepseek-flash"])
            print("[INIT] 默认模型已设为 deepseek/deepseek-flash（deepseek/deepseek-v4-pro 保留可选）")
    else:
        print("[INIT] 未在 .env 检测到模型 Key，调用原生 setup --baseline 生成基线配置...")
        p = run_cli(["setup", "--baseline"])
        if p.returncode != 0:
            sys.stderr.write(p.stderr or p.stdout)
            sys.exit(p.returncode)
    run_cli(["config", "set", "logging.file", "/var/log/openclaw/openclaw.log"])
    run_cli(["config", "set", "models.catalogRefresh.enabled", "false"])
else:
    # Existing openclaw.json: ensure safe logging.file if unset
    if not get_cfg("logging.file"):
        run_cli(["config", "set", "logging.file", "/var/log/openclaw/openclaw.log"])
    orig_primary = get_cfg("agents.defaults.model.primary")
    st = get_models_status()
    prov_map = {p.get("provider"): p for p in st.get("auth", {}).get("providers", [])}

    for prov, var, choice in filled:
        pinfo = prov_map.get(prov, {})
        labels = pinfo.get("profiles", {}).get("labels", []) or []
        plaintext_ids = [lbl.split("=", 1)[0] for lbl in labels if "ref(env:" not in lbl and "=" in lbl]
        has_env_ref = any("ref(env:" in lbl for lbl in labels)

        eff_kind = pinfo.get("effective", {}).get("kind", "")
        # 1. Remove any stale plaintext profiles (e.g. from r4): OpenClaw immediately falls back to live env:<VAR>
        if plaintext_ids:
            for pid in plaintext_ids:
                print(f"[KEY-SYNC] 移除旧明文档案 {pid}，恢复 .env 实时真源 (env:{var})...")
                run_cli(["models", "auth", "logout", pid, "--yes"])
            changed_providers.append(prov)
        # 2. Bind newly added key when primary was unset, or deepseek provider plugin not yet enabled
        ds_plugin_enabled = False
        if prov == "deepseek":
            try:
                cfg_obj = json.load(open(CFG, "r", encoding="utf-8"))
                ds_plugin_enabled = bool(cfg_obj.get("plugins", {}).get("entries", {}).get("deepseek", {}).get("enabled"))
            except Exception:
                ds_plugin_enabled = False
        if not plaintext_ids and not has_env_ref and eff_kind != "env" and (not orig_primary or (prov == "deepseek" and not ds_plugin_enabled)):
            print(f"[KEY-SYNC] 检测到新增 {var}，以原生 env 引用模式绑定 {prov}...")
            onboard_ref(choice)
            changed_providers.append(prov)

    # Preserve user's existing primary model if it was already configured before syncing;
    # only when orig_primary was unset (first-time key fill after baseline) default DeepSeek to deepseek/deepseek-flash
    if orig_primary and changed_providers:
        new_primary = get_cfg("agents.defaults.model.primary")
        if new_primary != orig_primary:
            run_cli(["config", "set", "agents.defaults.model.primary", orig_primary])
    elif not orig_primary and changed_providers:
        if get_cfg("agents.defaults.model.primary") == "deepseek/deepseek-v4-pro":
            run_cli(["models", "set", "deepseek/deepseek-flash"])
            print("[KEY-SYNC] 默认模型已设为 deepseek/deepseek-flash（deepseek/deepseek-v4-pro 保留可选）")

# Ensure Sidebar extension origin is allowed in gateway.controlUi.allowedOrigins (idempotent, preserves existing origins)
REQUIRED_ORIGINS = [
    "http://localhost:18789",
    "http://127.0.0.1:18789",
    "chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce",
]
try:
    cur_origins = []
    p_ao = run_cli(["config", "get", "gateway.controlUi.allowedOrigins", "--json"])
    if p_ao.returncode == 0:
        idx_a = p_ao.stdout.find("[")
        if idx_a != -1:
            parsed = json.loads(p_ao.stdout[idx_a:])
            if isinstance(parsed, list):
                cur_origins = [str(x) for x in parsed if isinstance(x, str)]
    merged_origins = list(cur_origins)
    for o in REQUIRED_ORIGINS:
        if o not in merged_origins:
            merged_origins.append(o)
    if merged_origins != cur_origins:
        run_cli(["config", "set", "gateway.controlUi.allowedOrigins", json.dumps(merged_origins), "--strict-json"])
        print("[SIDEBAR] 已自动放行扩展来源：chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce")
except Exception as ex:
    print(f"[SIDEBAR] allowedOrigins 同步跳过（非致命）：{ex}")

# Ensure chatCompletions HTTP endpoint is enabled for Sidebar POST /v1/chat/completions (idempotent)
try:
    if get_cfg("gateway.http.endpoints.chatCompletions.enabled") != "true":
        run_cli(["config", "set", "gateway.http.endpoints.chatCompletions.enabled", "true"])
        print("[SIDEBAR] 已自动启用 chatCompletions 接口（gateway.http.endpoints.chatCompletions.enabled=true）")
except Exception as ex:
    print(f"[SIDEBAR] chatCompletions 启用跳过（非致命）：{ex}")

# Ensure Docker browser defaults: official Chrome extension relay (profile="chrome") + Fake-IP SSRF safe (idempotent, never overwrites custom profile)
try:
    if not get_cfg("browser.enabled"):
        run_cli(["config", "set", "browser.enabled", "true"])
    if not get_cfg("browser.defaultProfile"):
        run_cli(["config", "set", "browser.defaultProfile", "chrome"])
        print("[BROWSER] 已设置默认浏览器配置 browser.defaultProfile=chrome（官方 OpenClaw Browser 扩展直连 18789）")
    if not get_cfg("browser.ssrfPolicy.allowRfc2544BenchmarkRange"):
        run_cli(["config", "set", "browser.ssrfPolicy.allowRfc2544BenchmarkRange", "true"])
    if not get_cfg("browser.extensionRelay.allowLegacyAuth"):
        run_cli(["config", "set", "browser.extensionRelay.allowLegacyAuth", "false"])
except Exception as ex:
    print(f"[BROWSER] browser 默认配置同步跳过（非致命）：{ex}")

# Seed browser control protocol into workspace AGENTS.md (idempotent, never duplicates on rerun)
AGENTS_MD = "/root/.openclaw/workspace/AGENTS.md"
PROTO_BEGIN = "<!-- BEGIN_OPENCLAW_BROWSER_PROTOCOL -->"
BROWSER_PROTO = """<!-- BEGIN_OPENCLAW_BROWSER_PROTOCOL -->
## 🌐 浏览器操控协议（OpenClaw Sidebar / 官方 Browser 扩展）

当收到网页/浏览器操作任务（或消息含 `[当前标签页：...]` 上下文）时，按以下规则执行（规则常驻系统侧，不在聊天记录中重复粘贴）：

1. **工具路由**：使用 `browser` 工具 `profile="chrome"` 经官方 OpenClaw Browser 扩展操作已共享标签页（不用容器托管浏览器，不凭记忆答页面）；无可用共享标签页时直说官方扩展未连通。`computer` 工具仅在 `browser` 的 `snapshot` + `screenshot` 都拿不到目标时兜底使用，且只限 Chrome 窗口，不操作其他 App。
2. **感知协议（混合打法，严格按顺序）**：第一步必须 `snapshot` 读取页面结构，禁止先 `screenshot`。`snapshot` 有目标元素引用就用引用动作；仅当 `snapshot` 缺内容（iframe 聊天窗、canvas、布局/图片验证码等视觉信息）时才 `screenshot` 看图，截图后能用引用动作仍优先用引用，坐标点击是最后手段。
3. **动作节奏**：一步一验证，每步只做一个动作，动作后重新 `snapshot` 确认页面到达预期状态；元素引用失效立即重新 `snapshot`，不凭旧引用硬点；页面加载等目标元素出现或网络空闲，不靠固定等待猜测。
4. **输入方式**：输入文字使用 `type` 并设置 `slowly=true` 逐字输入（尤其客服聊天框、搜索框、表单），避免整段灌入触发风控或丢字；长文分段输入（每段 ≤30 字，段间 wait 400ms）；输入后先 `snapshot` 核对文本无误再发送或提交。
5. **多轮沟通与收尾标准**：用户要求与客服/对方沟通询问时，在同一回合内自主多轮推进（发送后 wait + `snapshot` 轮询等待回复，每 15–30 秒查一次，最长 5 分钟），直到拿到具体事实或对方明确拒绝再汇报；未经用户明确要求发送的聊天消息先拟好停下确认。登录、验证码、付款、注册、承诺或提供个人信息等敏感环节必须停下汇报；做完用中文简要汇报结论与依据，没核实到的不编。
<!-- END_OPENCLAW_BROWSER_PROTOCOL -->
"""
try:
    os.makedirs(os.path.dirname(AGENTS_MD), exist_ok=True)
    cur_md = open(AGENTS_MD, "r", encoding="utf-8").read() if os.path.exists(AGENTS_MD) else ""
    if PROTO_BEGIN not in cur_md:
        if cur_md and not cur_md.endswith("\n"):
            sep = "\n\n"
        elif cur_md and not cur_md.endswith("\n\n"):
            sep = "\n"
        else:
            sep = ""
        with open(AGENTS_MD, "w", encoding="utf-8") as f:
            f.write(cur_md + sep + BROWSER_PROTO)
        print("[SIDEBAR] 已将浏览器操控协议写入 /root/.openclaw/workspace/AGENTS.md（幂等，不污染聊天记录）")
except Exception as ex:
    print(f"[SIDEBAR] workspace/AGENTS.md 写入跳过（非致命）：{ex}")

with open(FP_FILE, "w", encoding="utf-8") as f:
    f.write(cur_fp + "\n")

active_names = [prov for prov, _, _ in reversed(filled)]
if not filled:
    print("KEY_SYNC_STATUS=未配置（请在 .env 填入 GEMINI_API_KEY / DEEPSEEK_API_KEY / OPENROUTER_API_KEY 后重新运行，无需手动改配置）")
elif fresh or changed_providers or (old_fp and cur_fp != old_fp):
    print("KEY_SYNC_STATUS=已更新（.env env 引用已同步生效：" + ", ".join(active_names) + "）")
else:
    print("KEY_SYNC_STATUS=未变（.env env 引用已生效：" + ", ".join(active_names) + "）")
PYEOF

SYNCEOF
)
  echo "$SYNC_OUT" | grep -v "^KEY_SYNC_STATUS=" || true
  KEY_SYNC_STATUS=$(echo "$SYNC_OUT" | grep "^KEY_SYNC_STATUS=" | tail -n 1 | cut -d= -f2- || echo "未知")
  [ -s .openclaw/openclaw.json ] || { echo "初始化失败：.openclaw/openclaw.json 未生成"; exit 1; }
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
    echo "Key 同步: ${KEY_SYNC_STATUS}"
    echo "持久化日志: /var/log/openclaw/openclaw.log (Docker 卷 jimi-logs)"
    if [ "$SETUP_SIDEBAR" = "1" ]; then
      docker compose exec -T jimi-agent-pro python3 - <<'PYEOF'
import json, subprocess
SIDEBAR_EXT_ID = "dihoglbmnfbhcdkpeldbhdaidcoigjce"
def run_cli(args):
    return subprocess.run(["node", "/app/openclaw.mjs"] + args, capture_output=True, text=True)
def is_sidebar(item):
    name = str(item.get("displayName") or "").lower()
    origin = str(item.get("browserOrigin") or "").lower()
    return ("sidebar" in name) or (SIDEBAR_EXT_ID in origin)
p = run_cli(["devices", "list", "--json"])
idx = p.stdout.find("{")
if p.returncode != 0 or idx == -1:
    print("侧栏扩展: 查询设备列表失败")
    raise SystemExit(0)
d = json.loads(p.stdout[idx:])
pending_sb = [x for x in (d.get("pending", []) or []) if is_sidebar(x)]
paired_sb  = [x for x in (d.get("paired", []) or []) if is_sidebar(x)]
if pending_sb:
    approved = 0; failed = 0
    for item in pending_sb:
        rid = item.get("requestId") or item.get("id")
        if rid and run_cli(["devices", "approve", str(rid)]).returncode == 0:
            approved += 1
        else:
            failed += 1
    if failed > 0:
        print(f"侧栏扩展: ⚠️ 待批准 Sidebar 请求 {len(pending_sb)} 个：已批准 {approved} 个，失败 {failed} 个")
    else:
        print(f"侧栏扩展: ✅ 已自动批准 {approved} 个待配对 OpenClaw Sidebar 请求（共 {len(paired_sb) + approved} 个已配对实例）")
elif paired_sb:
    print(f"侧栏扩展: ✅ 已配对（无待批准请求，已有 {len(paired_sb)} 个 OpenClaw Sidebar 实例，幂等跳过）")
else:
    print("侧栏扩展: 待连接（Chrome/Edge 加载 openclaw-sidebar → ⚙ 填 .env 令牌 → 再跑 ./run.sh --setup-sidebar）")
PYEOF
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
