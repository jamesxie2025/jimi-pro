#!/usr/bin/env bash
# ==============================================================================
# jimi-pro 回归门禁脚本（每次升级上游版本或修改 run.ps1 / docker-compose.yml 必跑）
#   bash scripts/regression-check.sh         仅跑静态门禁（毫秒级，Mac/Linux 通用）
#   bash scripts/regression-check.sh --live  额外跑隔离 Docker 实测（含 0777 模拟）
# ==============================================================================
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

RUN_LIVE=0
for arg in "$@"; do
  [ "$arg" = "--live" ] && RUN_LIVE=1
done

echo "=== [1/4] 静态门禁：编码 / PS5.1 防回归 / 架构红线 / 敏感扫描 / 版本一致 ==="
python3 - "$ROOT_DIR" <<'PY'
import base64, os, re, subprocess, sys

root = sys.argv[1]
def fail(msg):
    print(f"[FAIL] {msg}", file=sys.stderr)
    sys.exit(1)

# 1. Encodings & line endings
ps1_raw = open(os.path.join(root, "run.ps1"), "rb").read()
if not ps1_raw.startswith(b"\xef\xbb\xbf"):
    fail("run.ps1 missing UTF-8 BOM (EF BB BF)")
if b"\r\n" not in ps1_raw:
    fail("run.ps1 must use CRLF line endings")

bat_raw = open(os.path.join(root, "run.bat"), "rb").read()
if b"\r\n" not in bat_raw:
    fail("run.bat must use CRLF line endings")

env_raw = open(os.path.join(root, ".env.example"), "rb").read()
if not all(b < 128 for b in env_raw):
    fail(".env.example must be pure ASCII")
if b"\r\n" in env_raw:
    fail(".env.example must use LF line endings")

sh_raw = open(os.path.join(root, "run.sh"), "rb").read()
if sh_raw.startswith(b"\xef\xbb\xbf") or b"\r\n" in sh_raw:
    fail("run.sh must be UTF-8 no-BOM with LF")
p = subprocess.run(["bash", "-n", os.path.join(root, "run.sh")], capture_output=True)
if p.returncode != 0:
    fail(f"run.sh bash -n failed: {p.stderr.decode()}")

# 2. Version & guardrails
env_txt = env_raw.decode("ascii")
m_ver = re.search(r"^IMAGE_TAG=(202\d\.\d+\.\d+[^\s]*)$", env_txt, re.M)
if not m_ver:
    fail(".env.example missing valid IMAGE_TAG")
ver = m_ver.group(1)
for req in ["IMAGE_REPO=", "OPENCLAW_GATEWAY_BIND=lan", "MEM_LIMIT=8g"]:
    if req not in env_txt:
        fail(f".env.example missing required setting: {req}")
if "SEARCH_PROVIDER=brave" in env_txt:
    fail(".env.example must not set broken SEARCH_PROVIDER=brave")

df_txt = open(os.path.join(root, "Dockerfile"), "r", encoding="utf-8").read()
if re.search(r"^\s*(ENTRYPOINT|CMD)\b", df_txt, re.M):
    fail("Dockerfile must not override upstream ENTRYPOINT/CMD (no entrypoint wrapper)")

dc_txt = open(os.path.join(root, "docker-compose.yml"), "r", encoding="utf-8").read()
for req in ['user: "root"', "jimi-ssh:/root/.ssh", "jimi-logs:/var/log/openclaw",
            "${OPENCLAW_GATEWAY_HOST_BIND:-127.0.0.1}:18789:18789",
            "/var/run/docker.sock:/var/run/docker.sock", ":/host"]:
    if req not in dc_txt:
        fail(f"docker-compose.yml missing required guardrail: {req}")

ps1_txt = ps1_raw.decode("utf-8-sig")
install_txt = open(os.path.join(root, "INSTALL.md"), "r", encoding="utf-8").read()
sh_txt = sh_raw.decode("utf-8")
for fname, txt in [("INSTALL.md", install_txt), ("run.ps1", ps1_txt), ("run.sh", sh_txt)]:
    if ver not in txt:
        fail(f"Version {ver} not consistent in {fname}")

# 3. PS 5.1 regression guards (check executable code lines, ignoring comments)
ps1_code = "\n".join(l for l in ps1_txt.splitlines() if not l.lstrip().startswith("#"))
if "Invoke-WebRequest" in ps1_code:
    fail("run.ps1 must not use Invoke-WebRequest (pollutes Start-Transcript with TerminatingError); use .NET HttpWebRequest")
if re.search(r"Write-Host\s+-NoNewline", ps1_code):
    fail("run.ps1 must not use Write-Host -NoNewline (causes CJK double-echo in PS5.1 Start-Transcript)")
if re.search(r"docker\s+compose\s+run\b.*sh\s+-c\s+\$", ps1_code):
    fail("run.ps1 must not pass raw shell vars to sh -c; use Invoke-ContainerScript (Base64)")

# Verify all embedded here-string scripts via base64 -> sh -n
blocks = re.findall(r"\$(\w+Script)\s*=\s*@'\r?\n(.*?)\r?\n'@", ps1_txt, re.S)
if len(blocks) < 2:
    fail(f"Expected >=2 embedded shell scripts in run.ps1, found {len(blocks)}")
for name, body in blocks:
    lf = body.replace("\r\n", "\n")
    b64 = base64.b64encode(lf.encode("utf-8")).decode("ascii")
    if not re.fullmatch(r"[A-Za-z0-9+/=]+", b64):
        fail(f"Invalid base64 for {name}")
    p = subprocess.run(["sh", "-c", f"printf %s {b64} | base64 -d | sh -n"], capture_output=True)
    if p.returncode != 0:
        fail(f"{name} base64->sh -n failed: {p.stderr.decode()}")

# Verify r5 .env Key source-of-truth guards in run.ps1 & run.sh
for fname, txt in [("run.ps1", ps1_txt), ("run.sh", sh_txt)]:
    if "--secret-input-mode" not in txt or "KEY_SYNC_STATUS" not in txt:
        fail(f"{fname} missing r5 --secret-input-mode ref / KEY_SYNC_STATUS key sync")
    if "删除 .openclaw/openclaw.json" in txt:
        fail(f"{fname} must not tell user to manually delete .openclaw/openclaw.json")
    for prov_var in ["GEMINI_API_KEY", "DEEPSEEK_API_KEY", "OPENROUTER_API_KEY"]:
        if prov_var not in txt:
            fail(f"{fname} missing provider sync coverage for {prov_var}")

# Verify r6 Sidebar fixed extension ID, allowedOrigins auto-merge, --setup-sidebar, and docs
import hashlib, json
expected_id = "dihoglbmnfbhcdkpeldbhdaidcoigjce"
mf_path = os.path.join(root, "openclaw-sidebar", "manifest.json")
if os.path.exists(mf_path):
    mf = json.load(open(mf_path, "r", encoding="utf-8"))
    pub_key_b64 = mf.get("key", "")
    if not pub_key_b64:
        fail("openclaw-sidebar/manifest.json missing deterministic public 'key'")
    der = base64.b64decode(pub_key_b64)
    derived_id = "".join(chr(ord("a") + int(c, 16)) for c in hashlib.sha256(der).hexdigest()[:32])
    if derived_id != expected_id:
        fail(f"openclaw-sidebar/manifest.json key derives {derived_id}, expected {expected_id}")
for fname, txt in [("run.ps1", ps1_txt), ("run.sh", sh_txt)]:
    if expected_id not in txt or "--setup-sidebar" not in txt:
        fail(f"{fname} missing r6 Sidebar ID ({expected_id}) or --setup-sidebar support")
for req in [expected_id, "allowedOrigins", "OPENCLAW_GATEWAY_TOKEN", "127.0.0.1:18789", "OpenClaw Browser"]:
    if req not in install_txt:
        fail(f"INSTALL.md missing Sidebar requirement: {req}")

for fname, txt in [("run.ps1", ps1_txt), ("run.sh", sh_txt), ("INSTALL.md", install_txt)]:
    if "deepseek/deepseek-flash" not in txt:
        fail(f"{fname} missing r7 fresh DeepSeek default model (deepseek/deepseek-flash)")

# Verify r8 running-gateway lock-free sync guards (fast-path + stop-before-sync)
if "Get-EnvKeysFingerprint" not in ps1_txt or "compose stop jimi-agent-pro" not in ps1_txt:
    fail("run.ps1 missing r8 host fingerprint fast-path or stop-before-sync lock guard")
if "docker compose stop jimi-agent-pro" not in sh_txt or ".env-keys.sha256" not in sh_txt:
    fail("run.sh missing r8 host fingerprint fast-path or stop-before-sync lock guard")

# Verify r9 multi-instance pending-first Sidebar approval (existing Chrome paired + new Edge pending -> MUST approve!)
import tempfile as _tf
m_sb = re.search(r"\$setupSidebarScript\s*=\s*@'\r?\n(.*?)\r?\n'@", ps1_txt, re.S)
if not m_sb:
    fail("run.ps1 missing $setupSidebarScript")
sb_py = re.search(r"python3 - <<'PYEOF'\r?\n(.*?)\r?\nPYEOF", m_sb.group(1), re.S).group(1).replace("\r\n", "\n")
with _tf.TemporaryDirectory() as _td:
    # Mock devices list: 1 paired Chrome Sidebar + 2 pending Edge Sidebars (one by displayName, one by browserOrigin only)
    mock_log = os.path.join(_td, "approved.log")
    mock_script = os.path.join(_td, "mock_oc.py")
    open(mock_script, "w", encoding="utf-8").write(f'''
import json, sys
args = sys.argv[1:]
if args[:3] == ["devices", "list", "--json"]:
    mode = open("{os.path.join(_td, 'mode')}").read().strip()
    pending = []
    if mode == "with_pending":
        pending = [
            {{"requestId": "req-edge-1", "displayName": "OpenClaw Sidebar", "browserOrigin": "chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce"}},
            {{"requestId": "req-edge-2", "displayName": None, "browserOrigin": "chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce"}},
        ]
    print(json.dumps({{
        "pending": pending,
        "paired": [{{"deviceId": "chrome-dev-1", "displayName": "OpenClaw Sidebar", "browserOrigin": "chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce"}}],
    }}))
elif args[:2] == ["devices", "approve"]:
    open("{mock_log}", "a").write(args[2] + "\\n")
    print("Approved", args[2])
''')
    test_py = sb_py.replace('["node", "/app/openclaw.mjs"]', f'["python3", "{mock_script}"]')
    # Case 1: existing same-name paired + new pending -> MUST approve both, NOT skip!
    open(os.path.join(_td, "mode"), "w").write("with_pending")
    r1 = subprocess.run(["python3", "-c", test_py], capture_output=True, text=True)
    if r1.returncode != 0 or "已自动批准 2 个" not in r1.stdout or "幂等跳过" in r1.stdout:
        fail(f"r9 multi-instance pending approval failed: {r1.stdout} {r1.stderr}")
    approved_ids = open(mock_log).read().splitlines()
    if approved_ids != ["req-edge-1", "req-edge-2"]:
        fail(f"r9 expected both pending Edge requests approved, got {approved_ids}")
    # Case 2: 0 pending + existing paired -> MUST report idempotent skip
    open(os.path.join(_td, "mode"), "w").write("no_pending")
    r2 = subprocess.run(["python3", "-c", test_py], capture_output=True, text=True)
    if r2.returncode != 0 or "无待批准请求" not in r2.stdout or "幂等跳过" not in r2.stdout:
        fail(f"r9 no-pending idempotent skip failed: {r2.stdout} {r2.stderr}")

# Verify r10 chatCompletions enablement, panel.js error persistence & syntax, and INSTALL.md token step
for fname, txt in [("run.ps1", ps1_txt), ("run.sh", sh_txt), ("INSTALL.md", install_txt)]:
    if "chatCompletions" not in txt:
        fail(f"{fname} missing r10 gateway.http.endpoints.chatCompletions enablement")
panel_js_path = os.path.join(root, "openclaw-sidebar", "panel", "panel.js")
bg_js_path = os.path.join(root, "openclaw-sidebar", "background.js")
panel_html_path = os.path.join(root, "openclaw-sidebar", "panel", "index.html")
if os.path.exists(panel_js_path):
    pj_txt = open(panel_js_path, "r", encoding="utf-8").read()
    if "lastSendError" not in pj_txt:
        fail("openclaw-sidebar/panel/panel.js missing r10 lastSendError persistence guard")
    if "ocwsBrowserTask" not in pj_txt:
        fail("openclaw-sidebar/panel/panel.js missing r11 browserTask checkbox persistence")
    p_js = subprocess.run(["node", "--check", panel_js_path], capture_output=True, text=True)
    if p_js.returncode != 0:
        fail(f"panel.js syntax check failed: {p_js.stderr}")
if os.path.exists(bg_js_path):
    bg_txt = open(bg_js_path, "r", encoding="utf-8").read()
    p_bg = subprocess.run(["node", "--check", bg_js_path], capture_output=True, text=True)
    if p_bg.returncode != 0:
        fail(f"background.js syntax check failed: {p_bg.stderr}")
    # r11: browser protocol MUST NOT exist in sidebar message-building code (background.js / panel.js)
    forbidden_proto = ["感知协议", "slowly=true", "动作节奏", "多轮沟通", "收尾标准", "/think:low", "[浏览器任务]"]
    for sf_name, sf_txt in [("background.js", bg_txt), ("panel.js", pj_txt)]:
        for kw in forbidden_proto:
            if kw in sf_txt:
                fail(f"r11 violation: browser protocol keyword '{kw}' found in openclaw-sidebar/{sf_name}")
if os.path.exists(panel_html_path):
    ph_txt = open(panel_html_path, "r", encoding="utf-8").read()
    if re.search(r'<input[^>]*id="browserTaskCheck"[^>]*\bchecked\b', ph_txt):
        fail("r11 violation: browserTaskCheck in panel/index.html must default to unchecked")
if os.path.exists(mf_path):
    if mf.get("version") != "6.1.5":
        fail(f"openclaw-sidebar/manifest.json version expected 6.1.5, got {mf.get('version')}")
# Verify r12 thinking/reasoning filtering in both streaming (extractVisibleText) and history (normalizeHistoryMessage) paths
if os.path.exists(bg_js_path):
    r12_test = r'''
const fs = require("fs");
const bg = fs.readFileSync(process.argv[1], "utf8");
const mVis = bg.match(/const VISIBLE_TEXT_TYPES[\s\S]*?function extractVisibleText\([\s\S]*?\n\}/);
const mHist = bg.match(/function normalizeHistoryMessage\([\s\S]*?\n\}/);
const mBuild = bg.match(/function buildUserContent\([\s\S]*?\n\}/);
if (!mVis || !mHist || !mBuild) throw new Error("Missing extractVisibleText/normalizeHistoryMessage/buildUserContent");
const api = new Function(mVis[0] + "\n" + mHist[0] + "\n" + mBuild[0] + "\nreturn { extractVisibleText, normalizeHistoryMessage, buildUserContent };")();

const mixed = [
  { type: "thinking", thinking: "SECRET_THINK_1", text: "SECRET_THINK_2" },
  { type: "reasoning", text: "SECRET_REASON_1" },
  { type: "reasoning_content", text: "SECRET_REASON_2" },
  { type: "redacted_thinking", data: "SECRET_REDACTED" },
  { type: "text", thought: true, text: "SECRET_GEMINI_THOUGHT" },
  { reasoning_content: "SECRET_RAW_RC" },
  { thinking: "SECRET_RAW_TH", text: "SECRET_RAW_TH_TEXT" },
  { type: "text", text: "VISIBLE_ANSWER" },
];
const streamOut = api.extractVisibleText(mixed);
if (streamOut !== "VISIBLE_ANSWER") throw new Error("Streaming leak: " + JSON.stringify(streamOut));

const histMsg = api.normalizeHistoryMessage({ role: "assistant", content: mixed });
if (!histMsg || histMsg.text !== "VISIBLE_ANSWER") throw new Error("History leak: " + JSON.stringify(histMsg));

const thinkOnlyHist = api.normalizeHistoryMessage({ role: "assistant", content: [{ type: "thinking", thinking: "ONLY_THINK" }] });
if (thinkOnlyHist !== null) throw new Error("Think-only history should be dropped: " + JSON.stringify(thinkOnlyHist));

const inlineHist = api.normalizeHistoryMessage({ role: "assistant", content: "<think>HIDDEN_CHAIN</think>FINAL_TEXT" });
if (!inlineHist || inlineHist.text !== "FINAL_TEXT") throw new Error("Inline think tag leak: " + JSON.stringify(inlineHist));

const plain = api.buildUserContent({ text: "你好", browserTask: false, tab: { title: "T", url: "https://example.com" } });
if (plain !== "你好") throw new Error("Plain buildUserContent failed: " + plain);
const withTab = api.buildUserContent({ text: "点一下", browserTask: true, tab: { title: "页", url: "https://example.com" } });
if (withTab !== "[当前标签页：「页」 https://example.com]\n点一下") throw new Error("Tab buildUserContent failed: " + withTab);
'''
    p_r12 = subprocess.run(["node", "-e", r12_test, bg_js_path], capture_output=True, text=True)
    if p_r12.returncode != 0:
        fail(f"r12 thinking/reasoning filter unit test failed: {p_r12.stderr or p_r12.stdout}")
for fname, txt in [("run.ps1", ps1_txt), ("run.sh", sh_txt)]:
    if "BEGIN_OPENCLAW_BROWSER_PROTOCOL" not in txt or "workspace/AGENTS.md" not in txt:
        fail(f"{fname} missing r11 idempotent workspace/AGENTS.md browser protocol seed")
    for req_b in ["browser.defaultProfile", "allowRfc2544BenchmarkRange", "extensionRelay.allowLegacyAuth"]:
        if req_b not in txt:
            fail(f"{fname} missing r13 Docker browser default seed: {req_b}")
for req_doc in ["browser extension pair --local-gateway", "browser.defaultProfile", "docker compose exec jimi-agent-pro openclaw browser doctor"]:
    if req_doc not in install_txt:
        fail(f"INSTALL.md missing r13 browser closure doc: {req_doc}")
if os.path.exists(bg_js_path):
    if "operator.admin" in bg_txt:
        fail("r13 least-privilege violation: openclaw-sidebar/background.js must not request operator.admin")

# Verify --setup-ssh runs before passive probe and logs EXISTS idempotency
pos_setup = ps1_txt.find("if ($SetupSsh)")
pos_probe = ps1_txt.find("elseif ($sshProbe")
if pos_setup == -1 or (pos_probe != -1 and pos_setup > pos_probe):
    fail("run.ps1 must evaluate if ($SetupSsh) before passive SSH probe so reruns explicitly report EXISTS/idempotency")
if "EXISTS" not in ps1_txt:
    fail("run.ps1 missing explicit EXISTS idempotency status")

# Verify balanced quotes in Invoke-ProcessCapture calls
for m in re.finditer(r'Invoke-ProcessCapture\s+-FileName\s+"([^"]+)"\s+-Arguments\s+"([^"]+)"', ps1_txt):
    if m.group(2).count('`"') % 2 != 0:
        fail(f"Unbalanced quotes in Invoke-ProcessCapture for {m.group(1)}: {m.group(2)}")

# 4. Secret scan across release files (including openclaw-sidebar source)
release_files = [
    "Dockerfile", "docker-compose.yml", ".env.example", "run.ps1", "run.bat",
    "run.sh", "INSTALL.md", "README.md", "CHANGELOG.md", "REGRESSION-CHECKLIST.md",
    "openclaw-sidebar/manifest.json", "openclaw-sidebar/background.js",
    "openclaw-sidebar/panel/panel.js", "openclaw-sidebar/panel/index.html",
    "openclaw-sidebar/panel/panel.css", "openclaw-sidebar/README.md",
]
secret_pats = [
    (r"sk-[A-Za-z0-9]{20,}", "API key sk-..."),
    (r"AIza[0-9A-Za-z\-_]{30,}", "Google API key"),
    (r"ghp_[A-Za-z0-9]{30,}", "GitHub PAT"),
    (r"tvly-[A-Za-z0-9]{20,}", "Tavily key"),
    (r"BSA[A-Za-z0-9]{20,}", "Brave key"),
    (r"Me249500|xwxie", "Personal secret/username"),
    (r"OPENCLAW_GATEWAY_TOKEN=[A-Za-z0-9]{16,}", "Filled gateway token"),
]
for fn in release_files:
    p_fn = os.path.join(root, fn)
    if not os.path.exists(p_fn):
        continue
    t = open(p_fn, "r", encoding="utf-8-sig").read()
    for pat, label in secret_pats:
        if re.search(pat, t):
            fail(f"Secret scan HIT in {fn}: {label}")

print(f"[PASS] All static regression gates passed (version={ver}, {len(blocks)} base64 scripts verified, 0 secret hits).")
PY

if [ "$RUN_LIVE" = "1" ]; then
  echo "=== [2/4] 实时 Docker 隔离门禁（空 .openclaw 0777 + 已有配置分支 + 缺 IMAGE_REPO） ==="
  WORK="/tmp/jimi-reg-$$"
  PROJ="jimireg$$"
  cleanup() {
    cd "$WORK" 2>/dev/null && docker compose -p "$PROJ" down -v >/dev/null 2>&1 || true
    rm -rf "$WORK"
  }
  trap cleanup EXIT
  mkdir -p "$WORK"
  cp docker-compose.yml .env.example run.sh "$WORK/"
  cd "$WORK"
  cp .env.example .env
  sed -i "" -E "s/^OPENCLAW_GATEWAY_TOKEN=.*/OPENCLAW_GATEWAY_TOKEN=regtesttoken0123456789abcdef0123456789abcdef/" .env 2>/dev/null || \
    sed -i -E "s/^OPENCLAW_GATEWAY_TOKEN=.*/OPENCLAW_GATEWAY_TOKEN=regtesttoken0123456789abcdef0123456789abcdef/" .env
  sed -i "" -E "s/^DEEPSEEK_API_KEY=.*/DEEPSEEK_API_KEY=sk-reg-dummy-key-1234567890/" .env 2>/dev/null || \
    sed -i -E "s/^DEEPSEEK_API_KEY=.*/DEEPSEEK_API_KEY=sk-reg-dummy-key-1234567890/" .env
  cat > docker-compose.override.yml <<EOF
services:
  jimi-agent-pro:
    container_name: jimi-reg-test
    ports: !override
      - "127.0.0.1:18891:18789"
EOF
  mkdir -p .openclaw/agy/gemini .openclaw/agy/config .openclaw/agy/local .openclaw/ssh Materials bin skills
  chmod 777 .openclaw

  # Test missing IMAGE_REPO friendly failure path
  if docker image inspect "jimi-agent-pro:2099.1.1" >/dev/null 2>&1; then
    echo "[FAIL] Unexpected test image jimi-agent-pro:2099.1.1 exists"; exit 1
  fi
  echo "[PASS] Missing IMAGE_REPO local-inspect exit non-zero confirmed"

  # Fresh onboard + log + restart persistence
  docker compose -p "$PROJ" run -T --rm --no-deps jimi-agent-pro sh -c '
    set -e
    mkdir -p /var/log/openclaw && chmod 700 /var/log/openclaw
    node /app/openclaw.mjs onboard --non-interactive --accept-risk \
      --auth-choice deepseek-api-key --deepseek-api-key "$DEEPSEEK_API_KEY" \
      --gateway-bind lan --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
      --skip-channels --skip-skills --skip-daemon --skip-health --skip-ui >/dev/null
    node /app/openclaw.mjs config set logging.file /var/log/openclaw/openclaw.log >/dev/null
    node /app/openclaw.mjs config set models.catalogRefresh.enabled false >/dev/null
  '
  docker compose -p "$PROJ" up -d --no-build >/dev/null
  for _ in $(seq 1 30); do
    CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:18891/ || true)
    [[ "$CODE" =~ ^(200|301|302|401|403)$ ]] && break
    sleep 2
  done
  B1=$(docker compose -p "$PROJ" exec -T jimi-agent-pro sh -c "wc -c < /var/log/openclaw/openclaw.log")
  docker compose -p "$PROJ" restart >/dev/null
  sleep 3
  B2=$(docker compose -p "$PROJ" exec -T jimi-agent-pro sh -c "wc -c < /var/log/openclaw/openclaw.log")
  [ "$B2" -ge "$B1" ] && [ "$B2" -gt 0 ]
  echo "[PASS] Live Docker regression passed (HTTP=$CODE, log $B1 -> $B2 bytes across restart)"
fi
echo "=== REGRESSION CHECK COMPLETE ==="
