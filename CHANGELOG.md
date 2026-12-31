# Changelog

## 2026.12.23 (2026-12-30)

### Fixed (Windows & Cross-Platform Fresh Install 10-Item Closure)
1. **Persistent file logging on Windows**: Added Docker named volume `jimi-logs:/var/log/openclaw` and configured `logging.file=/var/log/openclaw/openclaw.log` via native `openclaw config set` during init, eliminating `log directory unavailable; records dropped` caused by Windows bind-mount `0777` ancestor permissions.
2. **Container-to-host SSH on Windows & Mac**: Migrated `/root/.ssh` to Docker named volume `jimi-ssh` (native POSIX `0700/0600`, fixing `UNPROTECTED PRIVATE KEY FILE` on Windows) with automatic legacy key migration from `.openclaw/ssh/`. Added guided Windows host SSH setup (`.\run.bat --setup-ssh`): detects OpenSSH Server (`sshd`), handles Admin (`C:\ProgramData\ssh\administrators_authorized_keys` + `icacls` ACL) vs standard user (`$HOME\.ssh\authorized_keys`), deduplicates entries, and verifies `ssh <user>@host.docker.internal hostname`.
3. **Fresh model onboarding closure**: On empty `.openclaw/`, `run.ps1` and `run.sh` detect filled API keys (`GEMINI_API_KEY` -> `DEEPSEEK_API_KEY` -> `OPENROUTER_API_KEY`) inside container env and run native `openclaw onboard --non-interactive` to bind default model + auth profile automatically (falling back to `setup --baseline` with explicit next-step guidance if no key is filled).
4. **Model catalog private-IP / Fake-IP protection**: Fresh init sets `models.catalogRefresh.enabled=false` to cleanly use the bundled `2026.12.23` catalog without SSRF private-IP errors under Clash/Stash Fake-IP proxies; documented `catalog.openclaw.ai` Fake-IP exclusion in `INSTALL.md`.
5. **Single Windows entry & persistent transcript**: Standardized Windows entry on `run.bat` (`-ExecutionPolicy Bypass`), added UTF-8 `install.log` transcript logging and structured end summary (status, URL, token path, model status, SSH status, log path) on both success and failure.
6. **PowerShell native stderr handling**: Added `Invoke-NativeSilent` helper in `run.ps1` so native stderr (`docker image inspect`, `docker info`, `docker inspect`) never triggers terminating `NativeCommandError` under `$ErrorActionPreference = "Stop"`, keeping missing `IMAGE_REPO` prompt reachable.
7. **Clean search provider defaults**: Confirmed `.env.example` contains no broken `SEARCH_PROVIDER=brave` default; documented optional `BRAVE_API_KEY` / `TAVILY_API_KEY` with native `openclaw plugins install` commands.
8. **Empty `.openclaw` regression closure**: Verified fresh empty `.openclaw/` always generates valid non-empty `.openclaw/openclaw.json` before `docker compose up -d --no-build`.
9. **Windows PowerShell 5.1 encoding**: Enforced UTF-8 with BOM (`EF BB BF`) + CRLF on `run.ps1` across master, GitHub, R2 package, and website download; pure ASCII LF on `.env.example`.
10. **Version alignment & plugin audit**: Aligned all release surfaces (Mac master, GitHub, Aliyun ACR dual-arch image, R2 `jimi-pro.zip`, `michelle-consulting.cn/install/`) to OpenClaw `2026.12.23`; audited custom plugins (`@cavi-ai/antigravity`, `@openclaw/brave-plugin`, `@openclaw/tavily-plugin`) via `openclaw plugins doctor` with zero deprecated sync SDK APIs.

### Round 2 Hotfix (2026-12-30 r3 — Windows PowerShell 5.1)
- **Fixed PS 5.1 native-command inner-quote splitting**: Migrated all 3 `run.ps1` container init scripts (`sshInit`, `firstInit`, `logFix`) to quote-free Base64 transport (`Invoke-ContainerScript` -> `sh -c "printf %s <b64> | base64 -d | sh"`), fixing `Syntax error: Unterminated quoted string` and `end of file unexpected (expecting "fi")` on Windows PowerShell 5.1.
- **Eliminated `NativeCommandError` pollution in `install.log`**: Replaced PowerShell `2>&1` native capture with `[System.Diagnostics.Process]` (`Invoke-ProcessCapture`), keeping `install.log` clean and deterministic.

### Round 3 Polish & Regression Guard (2026-12-30 r4)
- **Zero `TerminatingError` in `install.log`**: Replaced `Invoke-WebRequest` readiness polling with `.NET HttpWebRequest` (`Test-GatewayHttpReady`).
- **Explicit `--setup-ssh` rerun idempotency**: Running `.\run.bat --setup-ssh` always reports `EXISTS` (no duplicate append) or `ADDED` and verifies container→host SSH.
- **Fixed console CJK double-echo**: Replaced `Write-Host -NoNewline` CJK dot-polling with clean single-line status updates.
- **Hardened empty `IMAGE_REPO` handling**: Strips inline comments/whitespace and exits cleanly with `MISSING_IMAGE` friendly prompt.
- **Added permanent regression guard**: `scripts/regression-check.sh` + `REGRESSION-CHECKLIST.md` (mandatory gate for all future version bumps and script/compose updates).

### Round 4 Key-Sync Closure (2026-12-30 r5)
- **Restored `.env` as live single source of truth for API keys**: Switched native `openclaw onboard` in `run.ps1` and `run.sh` to `--secret-input-mode ref` across all 3 providers (`GEMINI_API_KEY`, `DEEPSEEK_API_KEY`, `OPENROUTER_API_KEY`).
- **Auto-migration & multi-key sync on every run**: Existing installs with legacy plaintext profiles (e.g. `sk-test` from r4) are automatically migrated via native `openclaw models auth logout` + `onboard --secret-input-mode ref` while preserving existing default model; adding or changing any of the 3 keys in `.env` takes effect on next `run.bat` / `run.sh` with zero manual config edits.
- **Secret-free key sync status in summary**: End summary explicitly reports `Key 同步: 已更新 / 未变 / 未配置` via SHA256 fingerprint only (never prints key values); removed old manual `openclaw.json` deletion tip.
- **Updated regression gate**: Added `ho` static-audit-first workflow rule and key-swap regression scenario to `REGRESSION-CHECKLIST.md` and `scripts/regression-check.sh`.

### Round 5 Sidebar Install Closure (2026-12-30 r6)
- **Deterministic Sidebar Extension ID**: Added MV3 public `"key"` to `openclaw-sidebar/manifest.json` so unpacked extension ID is fixed to `dihoglbmnfbhcdkpeldbhdaidcoigjce` on all Windows/macOS/Linux installs.
- **Auto-configured `gateway.controlUi.allowedOrigins`**: `run.ps1` and `run.sh` automatically merge `chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce` (preserving existing origins) into `gateway.controlUi.allowedOrigins` with zero manual config edits.
- **One-command Sidebar pairing approval (`--setup-sidebar`)**: Added `.\run.bat --setup-sidebar` / `./run.sh --setup-sidebar` to auto-approve pending `OpenClaw Sidebar` device pairing requests (idempotent on rerun).
- **Updated docs & regression guard**: Documented full 4-step Sidebar setup, loopback-only scope (`127.0.0.1:18789`), and official OpenClaw Browser extension boundary in `INSTALL.md`; added Scenario #10 to `REGRESSION-CHECKLIST.md` and automated manifest-key/ID checks to `scripts/regression-check.sh`.

### Round 6 Default DeepSeek Model (2026-12-30 r7)
- **Fresh DeepSeek default model → `deepseek/deepseek-flash`**: After fresh native `onboard` with `DEEPSEEK_API_KEY`, `run.ps1` and `run.sh` call native `openclaw models set deepseek/deepseek-flash` (vision-capable, ~3–4x lower cost) while keeping `deepseek/deepseek-v4-pro` selectable; existing customer primary model settings are never overwritten.
- **Updated docs & regression guard**: Documented Flash default + Pro switching in `INSTALL.md`, added default-model assertion to `REGRESSION-CHECKLIST.md` and `scripts/regression-check.sh`.

### Round 7 Running-Gateway Lock Closure (2026-12-30 r8)
- **Eliminated `gateway.state.lock` contention**: Added host-side SHA256 key-fingerprint fast-path (skips one-shot sync container when Gateway is already running and `.env` keys are unchanged, keeping `--setup-sidebar` / `--setup-ssh` / unchanged reruns zero-downtime and lock-free) and automatic `docker compose stop jimi-agent-pro` before `syncKeysScript` whenever `.env` keys actually change.
- **Hardened `syncKeysScript`**: Never silently treats a failed `models status --json` as empty; checks `openclaw.json` `plugins.entries.deepseek.enabled` to prevent false re-onboard.
- **Updated regression checklist & static gate**: Added running-gateway key-swap, running `--setup-sidebar`/`--setup-ssh`, and unchanged-rerun no-lock assertions.

### Round 8 Multi-Instance Pending Sidebar Approval Fix (2026-12-30 r9)
- **Strict Pending-First `--setup-sidebar` approval**: Matches pending Sidebar requests by both `displayName` and `browserOrigin` (`dihoglbmnfbhcdkpeldbhdaidcoigjce`), approves ALL pending Sidebar requests even when another browser instance (e.g. Chrome + Edge) with the same name is already paired, and only reports idempotent skip when zero pending Sidebar requests remain.
- **Added automated multi-instance regression check**: `scripts/regression-check.sh` & `REGRESSION-CHECKLIST.md` Scenario #10 now verify existing same-name paired + new pending instance approval.

### Round 9 Sidebar Send Closure (2026-12-30 r10)
- **Auto-enabled `gateway.http.endpoints.chatCompletions.enabled=true`**: `run.ps1` and `run.sh` idempotently enable `chatCompletions` on both fresh and existing configs (preserving all other settings), fixing HTTP 404 on Sidebar send; host fast-path checks `chatCompletions` presence for seamless r9→r10 upgrades.
- **Fixed Sidebar error-bubble wipe (`openclaw-sidebar` v6.1.3)**: `panel.js` preserves `lastSendError` across `syncHistory()` until next send or session switch, and displays an explicit missing-token hint when `OPENCLAW_GATEWAY_TOKEN` is unset.
- **Updated docs & regression guard**: Highlighted mandatory ⚙ gateway-token step + `chatCompletions` auto-enablement in `INSTALL.md`; added `node --check panel.js` and fresh+existing `chatCompletions` assertions to `scripts/regression-check.sh` and `REGRESSION-CHECKLIST.md`.

### Round 10 Clean Sidebar Messages & System-Side Browser Protocol (2026-12-31 r11)
- **Removed browser protocol injection from Sidebar messages (`openclaw-sidebar` v6.1.4)**: `background.js` `buildUserContent()` now sends only user text (plus at most one short `[当前标签页：...]` line when `操控浏览器` is checked), eliminating chat history pollution in Sidebar and OpenClaw App.
- **Checkbox defaults unchecked & persisted**: `panel/index.html` defaults `browserTaskCheck` to unchecked; `panel/panel.js` persists the user's choice in `chrome.storage.local` (`ocwsBrowserTask`).
- **Moved browser protocol to workspace `AGENTS.md`**: `run.ps1` and `run.sh` idempotently seed the browser control protocol (`BEGIN_OPENCLAW_BROWSER_PROTOCOL`) into `/root/.openclaw/workspace/AGENTS.md` (with host fast-path guard for r10→r11 upgrades, never duplicating on rerun).
- **Updated regression guard**: `scripts/regression-check.sh` verifies `node --check` on both `background.js` & `panel.js`, greps that no protocol keywords exist in Sidebar message-building code, verifies unchecked checkbox default & persistence, and checks `AGENTS.md` seeding.

### Round 11 Thinking/Reasoning Leak Fix (`openclaw-sidebar` v6.1.5, 2026-12-31 r12)
- **Filtered thinking/reasoning content in streaming & history (`openclaw-sidebar/background.js`)**: Unified `extractVisibleText()` + `stripInlineThinkingTags()` across streaming `runGatewayTurn`, `normalizeHistoryMessage`, and `messageText` — keeps only visible text-type parts (`text` / `output_text` / `input_text` with `thought !== true`), drops `thinking` / `reasoning` / `reasoning_content` / `redacted_thinking` parts and fields, and strips inline `<think>`/`<thought>`/`<reasoning>` blocks so reasoning never leaks into visible Sidebar messages or synced history.
- **Bumped Sidebar version to `6.1.5`** (fixed extension ID `dihoglbmnfbhcdkpeldbhdaidcoigjce` unchanged).
- **Added automated mixed-array unit test to `scripts/regression-check.sh`** and updated `REGRESSION-CHECKLIST.md` Scenario #10 (verifies thinking does not leak even with `操控浏览器` checked).

### Round 12 Docker Out-of-Box Browser Control Closure (2026-12-31 r13)
- **Root-cause diagnosis verified against OpenClaw `2026.12.23` source & live container**:
  1. Lean Docker image `jimi-agent:2026.12.23` bundles no Chromium binary (`openclaw` managed headless profile fails with `No supported browser found`), while missing `browser` config defaulted `defaultProfile` to `"openclaw"`.
  2. Running `openclaw browser doctor` on the Windows host CLI against Docker's forwarded `127.0.0.1:18789` fails local listener owner verification (`com.docker.backend.exe`); container-side `docker compose exec jimi-agent-pro openclaw browser doctor` reaches the browser control service cleanly (`OK gateway`).
  3. Sidebar least-privilege scope (`operator.read`, `operator.write`, NO `operator.admin`) is correct and NOT the cause (Sidebar sends turns via `POST /v1/chat/completions`, and the Gateway agent runs the `browser` tool internally).
- **Pre-seeded Docker browser defaults in `run.ps1` & `run.sh`**: Idempotently sets `browser.enabled=true`, `browser.defaultProfile="chrome"` (official OpenClaw Browser extension relay over port `18789`, never overwriting custom profiles), `browser.ssrfPolicy.allowRfc2544BenchmarkRange=true` (Clash/Stash Fake-IP safe), and `browser.extensionRelay.allowLegacyAuth=false`; guarded r8 host fast-path on `defaultProfile` for seamless r12→r13 upgrades.
- **Documented official Browser extension pairing & container-side `browser doctor`** in `INSTALL.md` Section 5 (`openclaw browser extension pair --local-gateway`) and added Scenario #11 to `REGRESSION-CHECKLIST.md` + automated checks to `scripts/regression-check.sh`.
