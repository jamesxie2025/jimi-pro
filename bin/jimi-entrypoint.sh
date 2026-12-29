#!/usr/bin/env bash
# ==============================================================================
# jimi-entrypoint.sh — minimal, idempotent pre-flight wrapper for OpenClaw
#
# Design principles:
#   1. NEVER overwrite or mutate an existing /root/.openclaw/openclaw.json.
#   2. On a brand-new host (e.g. fresh Windows/Mac/Linux pull with empty .openclaw),
#      auto-bootstrap openclaw.json via `openclaw setup --baseline` so the gateway
#      never crash-loops with exit code 78 ("Missing config").
#   3. Honor NODE_MEM_LIMIT by synthesizing --max-old-space-size into NODE_OPTIONS.
#   4. Clean up stale agy self-updater backup binaries (*.old) to prevent bloat.
#   5. Exec directly into upstream /app/docker-entrypoint.mjs (keeping tini PID 1).
# ==============================================================================
set -euo pipefail

OPENCLAW_DIR="${OPENCLAW_HOME:-${HOME:-/root}/.openclaw}"
OPENCLAW_CONFIG="${OPENCLAW_DIR}/openclaw.json"

mkdir -p "${OPENCLAW_DIR}"

# 1. First-run bootstrap: generate baseline openclaw.json only if missing/empty
if [ ! -s "${OPENCLAW_CONFIG}" ]; then
  echo "[jimi-entrypoint] ${OPENCLAW_CONFIG} not found — bootstrapping baseline config..."
  node /app/openclaw.mjs setup --baseline
fi

# 2. Synthesize NODE_OPTIONS from NODE_MEM_LIMIT if not already specified
if [ -n "${NODE_MEM_LIMIT:-}" ] && [[ "${NODE_OPTIONS:-}" != *"--max-old-space-size"* ]]; then
  export NODE_OPTIONS="${NODE_OPTIONS:+${NODE_OPTIONS} }--max-old-space-size=${NODE_MEM_LIMIT}"
fi
if [[ "${NODE_OPTIONS:-}" != *"--max-http-header-size"* ]]; then
  export NODE_OPTIONS="${NODE_OPTIONS:+${NODE_OPTIONS} }--max-http-header-size=102400"
fi

# 3. Clean up stale agy auto-updater .old files (354MB each) if present
rm -f /usr/local/bin/agy.*.old /root/.local/bin/agy.*.old 2>/dev/null || true

# 4. Hand off to upstream OpenClaw entrypoint untouched
exec node /app/docker-entrypoint.mjs "$@"
