// ============================================================================
// background.js — OpenClaw Sidebar v6.0 (thin sidebar, official relay does
// the browser work)
//
// Architecture:
//   This extension = chat window only. It talks to the local OpenClaw
//   gateway; the gateway agent controls Chrome through the OFFICIAL
//   OpenClaw Browser extension. No duplicate relay, no debugger, no
//   in-extension model loop.
//
// Secret handling:
//   - No model API keys (Gemini/DeepSeek/...) exist in this extension.
//     They stay in the OpenClaw gateway configuration.
//   - The only credential here is the gateway token. It is kept in
//     chrome.storage.local, read only in this service worker, sent only
//     to the configured loopback gateway URL, and never returned to the
//     panel page (the panel only learns whether a token is set).
//   - Nothing in this extension is web-accessible: there is no
//     web_accessible_resources entry, so no website can read any file
//     from this extension.
// ============================================================================

const SETTINGS_KEY = "openclawSidebarV5Settings";
const LEGACY_SETTINGS_KEY = "openclawSidebarSettings";
const IDLE_TIMEOUT_MS = 5 * 60 * 1000;

const DEFAULT_SETTINGS = {
  gatewayUrl: "http://127.0.0.1:18789",
  gatewayToken: "",
  agentId: "main",
  sessionKey: "agent:main:main",
};

// ---------------------------------------------------------------------------
// Settings + one-time legacy purge
// v4 stored full settings (incl. model API keys + pairing) in
// chrome.storage.local and in files. Migrate only the gateway connection
// fields, then delete every legacy key so no model key or pairing string
// remains in this extension's storage.
// ---------------------------------------------------------------------------

async function purgeLegacyStorage() {
  const all = await chrome.storage.local.get(null);
  const current = all[SETTINGS_KEY];
  if (!current) {
    const legacy = all[LEGACY_SETTINGS_KEY] || {};
    const migrated = {
      ...DEFAULT_SETTINGS,
      gatewayUrl: legacy.gatewayHttpUrl || DEFAULT_SETTINGS.gatewayUrl,
      gatewayToken: legacy.gatewayToken || "",
      agentId: legacy.agentId || DEFAULT_SETTINGS.agentId,
      // Deliberately NOT migrating the old sessionKey (agent:main:main):
      // the sidebar gets its own session so it does not pollute or get
      // confused by the main app session. It can be changed in settings.
    };
    await chrome.storage.local.set({ [SETTINGS_KEY]: migrated });
  }
  // v5.1: sidebar and the OpenClaw app share the main session by
  // default, so a task started on either side is visible on both.
  // One-time migration only: if the user later picks a separate
  // session in settings, respect that choice.
  if (current && current.sessionKey === "agent:main:sidebar" && !current.syncMainV51) {
    await chrome.storage.local.set({
      [SETTINGS_KEY]: { ...current, sessionKey: "agent:main:main", syncMainV51: true },
    });
  }
  const staleKeys = Object.keys(all).filter(
    (k) => k !== SETTINGS_KEY && k !== "ocwsIdentityV6" && k !== "ocwsDeviceTokenV6" && k !== "ocwsBrowserTask" && /openclaw|sidebar|pairing|relay|copilot/i.test(k),
  );
  if (staleKeys.length) await chrome.storage.local.remove(staleKeys);
}

async function readSettings() {
  await purgeLegacyStorage();
  const stored = (await chrome.storage.local.get([SETTINGS_KEY]))[SETTINGS_KEY] || {};
  return { ...DEFAULT_SETTINGS, ...stored };
}

// What the panel is allowed to see: never the token itself.
function publicSettings(s) {
  return {
    gatewayUrl: s.gatewayUrl,
    agentId: s.agentId,
    sessionKey: s.sessionKey,
    hasGatewayToken: Boolean(s.gatewayToken),
  };
}

async function saveSettings(patch) {
  const current = await readSettings();
  const next = { ...current };
  if (typeof patch.gatewayUrl === "string" && patch.gatewayUrl.trim()) {
    next.gatewayUrl = patch.gatewayUrl.trim().replace(/\/+$/, "");
  }
  if (typeof patch.agentId === "string" && patch.agentId.trim()) {
    next.agentId = patch.agentId.trim();
  }
  if (typeof patch.sessionKey === "string" && patch.sessionKey.trim()) {
    next.sessionKey = patch.sessionKey.trim();
  }
  // Token: only overwrite when a new non-empty value is supplied, or when
  // the user explicitly clears it. The panel never receives the old value,
  // so an empty field must mean "keep existing".
  if (patch.clearGatewayToken) next.gatewayToken = "";
  else if (typeof patch.gatewayToken === "string" && patch.gatewayToken.trim()) {
    next.gatewayToken = patch.gatewayToken.trim();
  }
  next.syncMainV51 = true;
  await chrome.storage.local.set({ [SETTINGS_KEY]: next });
  return publicSettings(next);
}

function isLoopbackGateway(url) {
  try {
    const u = new URL(url);
    return (
      u.protocol === "http:" &&
      (u.hostname === "127.0.0.1" || u.hostname === "localhost" || u.hostname === "[::1]")
    );
  } catch {
    return false;
  }
}

// ---------------------------------------------------------------------------
// Gateway probe: distinguishes "gateway down" from "token wrong".
// ---------------------------------------------------------------------------

async function probeGateway() {
  const s = await readSettings();
  if (!isLoopbackGateway(s.gatewayUrl)) {
    return { ok: false, error: "网关地址必须是本机 http://127.0.0.1 或 http://localhost" };
  }
  const headers = s.gatewayToken ? { Authorization: `Bearer ${s.gatewayToken}` } : {};
  const seen = [];
  for (const path of ["/v1/models", "/health", "/"]) {
    try {
      const resp = await fetch(`${s.gatewayUrl}${path}`, { headers });
      seen.push(`${path}=${resp.status}`);
      if (resp.status === 401 || resp.status === 403) {
        return {
          ok: false,
          reachable: true,
          error: `网关通了，但令牌不对（${path} 返回 HTTP ${resp.status}）。侧边栏要填网关令牌 OPENCLAW_GATEWAY_TOKEN，不是官方插件的配对串。`,
        };
      }
      if (resp.ok) return { ok: true, reachable: true, via: path };
    } catch {
      return {
        ok: false,
        reachable: false,
        error: `连不上 ${s.gatewayUrl}（确认 OpenClaw 容器在运行、网关地址没填错）`,
      };
    }
  }
  return {
    ok: false,
    reachable: true,
    error: `网关有响应但接口异常（${seen.join("，")}），把这行发给 rich 看`,
  };
}

// ---------------------------------------------------------------------------
// One chat turn against the gateway. The gateway agent does the planning
// and, for browser tasks, drives Chrome via the official extension.
// Only the latest user message is sent; conversation memory lives in the
// gateway session (sessionKey), so history is not duplicated.
// ---------------------------------------------------------------------------

// Only send the user's text, plus at most one short tab-context line when
// browserTask is checked. Never prepend browser protocol text to user
// messages; the protocol lives in workspace AGENTS.md on the agent side.
function buildUserContent({ text, browserTask, tab }) {
  if (!browserTask || !tab?.url) return text;
  const title = tab.title ? `「${tab.title}」 ` : "";
  return `[当前标签页：${title}${tab.url}]\n${text}`;
}

// App model sync: the user picks the model in the OpenClaw app (main
// session). Before each sidebar turn, read that session's effective model
// (override first) via sessions.list and pass it as x-openclaw-model, so
// the sidebar always runs the model currently selected in the app, even
// when the sidebar is on a different session. Cached 5s; any failure
// falls back to the agent's configured default (no header sent).
let appModelCache = { at: 0, value: "" };
async function resolveAppModel(agentId) {
  if (Date.now() - appModelCache.at < 5000) return appModelCache.value;
  try {
    const payload = await rpcGateway("sessions.list", {}, 3000);
    const raw = payload?.sessions || payload?.items || payload?.rows || (Array.isArray(payload) ? payload : []);
    const mainKey = `agent:${agentId}:main`;
    const row = raw.find((r) => (r.key || r.sessionKey || r.id) === mainKey);
    const model = row?.modelOverride || row?.model || "";
    const provider = row?.providerOverride || row?.modelProvider || "";
    const value = model
      ? provider && !model.startsWith(`${provider}/`)
        ? `${provider}/${model}`
        : model
      : "";
    appModelCache = { at: Date.now(), value };
    return value;
  } catch {
    return appModelCache.value || "";
  }
}

const VISIBLE_TEXT_TYPES = new Set(["text", "output_text", "input_text"]);

function stripInlineThinkingTags(str) {
  if (typeof str !== "string" || !str) return "";
  return str.replace(/<(think|thought|reasoning)>[\s\S]*?<\/\1>/gi, "");
}

// Extract only user-visible text parts; drop thinking/reasoning blocks and fields.
function extractVisibleText(value) {
  if (typeof value === "string") return value;
  if (Array.isArray(value)) return value.map(extractVisibleText).join("");
  if (value && typeof value === "object") {
    if (value.thought === true) return "";
    if (typeof value.type === "string") {
      if (!VISIBLE_TEXT_TYPES.has(value.type.toLowerCase())) return "";
    } else if (
      "thinking" in value ||
      "reasoning" in value ||
      "reasoning_content" in value
    ) {
      return "";
    }
    if (typeof value.text === "string") return value.text;
    if (value.content !== undefined) return extractVisibleText(value.content);
  }
  return "";
}

async function runGatewayTurn({ text, browserTask, tab, sessionKey, signal, onDelta, onMeta }) {
  const s = await readSettings();
  if (!isLoopbackGateway(s.gatewayUrl)) {
    throw new Error("网关地址必须是本机 http://127.0.0.1 或 http://localhost，已拒绝发送。");
  }
  const appModel = await resolveAppModel(s.agentId);
  if (onMeta) onMeta({ model: appModel });
  const resp = await fetch(`${s.gatewayUrl}/v1/chat/completions`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      ...(s.gatewayToken ? { Authorization: `Bearer ${s.gatewayToken}` } : {}),
      "x-openclaw-agent-id": s.agentId,
      "x-openclaw-session-key": sessionKey || s.sessionKey,
      ...(appModel ? { "x-openclaw-model": appModel } : {}),
    },
    body: JSON.stringify({
      model: `openclaw:${s.agentId}`,
      stream: true,
      messages: [{ role: "user", content: buildUserContent({ text, browserTask, tab }) }],
    }),
    signal,
  });
  if (!resp.ok) {
    const detail = (await resp.text().catch(() => "")).slice(0, 220);
    if (resp.status === 401 || resp.status === 403) {
      throw new Error(`网关拒绝了令牌（HTTP ${resp.status}）。在侧边栏设置里重新填入网关令牌。`);
    }
    throw new Error(`网关 HTTP ${resp.status}：${detail}`);
  }
  if (!resp.body) throw new Error("网关没有返回流式响应。");

  const reader = resp.body.getReader();
  const decoder = new TextDecoder();
  let buffer = "";
  let full = "";
  let sseEvents = 0;
  let finishReason = "";
  let modelName = "";
  let idleTimer = null;
  const armIdle = () => {
    clearTimeout(idleTimer);
    idleTimer = setTimeout(() => reader.cancel().catch(() => {}), IDLE_TIMEOUT_MS);
  };
  armIdle();
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      armIdle();
      buffer += decoder.decode(value, { stream: true });
      const lines = buffer.split("\n");
      buffer = lines.pop() || "";
      for (const raw of lines) {
        const line = raw.trim();
        if (!line.startsWith("data:")) continue;
        const payload = line.slice(5).trim();
        if (!payload || payload === "[DONE]") continue;
        try {
          const parsed = JSON.parse(payload);
          sseEvents += 1;
          if (parsed.error) {
            throw new Error(parsed.error.message || JSON.stringify(parsed.error).slice(0, 220));
          }
          modelName = parsed.model || modelName;
          const choice = parsed.choices?.[0] || {};
          finishReason = choice.finish_reason || finishReason;
          const delta =
            extractVisibleText(choice.delta?.content) || extractVisibleText(choice.message?.content);
          if (delta) {
            full += delta;
            onDelta(delta);
          }
        } catch (err) {
          if (err instanceof SyntaxError) {
            // Ignore keep-alive / non-JSON SSE lines.
          } else {
            throw err;
          }
        }
      }
    }
  } finally {
    clearTimeout(idleTimer);
  }
  const finalText = stripInlineThinkingTags(full).trim();
  if (!finalText) {
    throw new Error(
      `网关已响应但没有返回正文（finish_reason=${finishReason || "未知"}，model=${modelName || "未知"}，SSE事件=${sseEvents}）。` +
        "这通常是网关模型或工具回合没有产出最终回复；请在 OpenClaw App 的同一会话里查看，或检查网关日志与模型配置。",
    );
  }
  return finalText;
}

// ---------------------------------------------------------------------------
// Session history sync: the sidebar and the app use the same sessionKey,
// and the panel polls history so messages sent from the app side appear
// here too. Endpoint availability varies by gateway version, so failures
// are reported softly and never block sending.
// ---------------------------------------------------------------------------

function normalizeHistoryMessage(msg) {
  const role = msg?.role;
  if (role !== "user" && role !== "assistant") return null;
  const text = stripInlineThinkingTags(extractVisibleText(msg.content ?? msg.text ?? "")).trim();
  if (!text) return null;
  return { role, text, ts: msg.timestamp || msg.ts || msg.createdAt || null };
}

async function fetchHistory(sessionKey, limit = 50) {
  const s = await readSettings();
  if (!isLoopbackGateway(s.gatewayUrl)) return { ok: false, error: "网关地址非本机" };
  const key = encodeURIComponent(sessionKey || s.sessionKey);
  const headers = {
    ...(s.gatewayToken ? { Authorization: `Bearer ${s.gatewayToken}` } : {}),
    "x-openclaw-agent-id": s.agentId,
  };
  let lastStatus = 0;
  for (const path of [`/sessions/${key}/history?limit=${limit}`, `/v1/sessions/${key}/history?limit=${limit}`]) {
    try {
      const resp = await fetch(`${s.gatewayUrl}${path}`, { headers });
      lastStatus = resp.status;
      if (!resp.ok) continue;
      const data = await resp.json().catch(() => null);
      const raw = data?.messages || data?.history || data?.items || (Array.isArray(data) ? data : []);
      const messages = raw.map(normalizeHistoryMessage).filter(Boolean);
      return { ok: true, messages, via: path.split("?")[0] };
    } catch {
      return { ok: false, error: "连不上网关历史接口" };
    }
  }
  return { ok: false, error: `历史接口不可用（HTTP ${lastStatus || "无响应"}）`, status: lastStatus };
}

// ---------------------------------------------------------------------------
// Panel wiring
// ---------------------------------------------------------------------------

chrome.sidePanel
  .setPanelBehavior({ openPanelOnActionClick: true })
  .catch((err) => console.warn("sidePanel.setPanelBehavior failed", err));

// ---------------------------------------------------------------------------
// v6: Gateway WebSocket RPC client (same control plane the app uses).
// Gives the sidebar sessions.list / sessions.create / chat.abort /
// sessions.messages.subscribe, i.e. two-way session parity and realtime
// events instead of HTTP polling alone. Device identity is an Ed25519
// keypair generated here; the private key never leaves extension storage,
// and pairing approval is done by the user in the OpenClaw app.
// Signature payload (protocol v4, device-auth v3):
//   v3|deviceId|clientId|clientMode|role|scopes|signedAt|token|nonce|platform|deviceFamily
// ---------------------------------------------------------------------------

const WS_IDENTITY_KEY = "ocwsIdentityV6";
const WS_DEVICE_TOKEN_KEY = "ocwsDeviceTokenV6";
const WS_CLIENT_ID = "cli";
const WS_CLIENT_MODE = "cli";
const WS_SCOPES = ["operator.read", "operator.write"];

const wsState = {
  socket: null,
  connected: false,
  connecting: null,
  pending: new Map(),
  hello: null,
  lastError: null,
  pairingRequired: false,
};
const eventPorts = new Set();

function b64url(bytes) {
  let bin = "";
  for (const b of new Uint8Array(bytes)) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function hexOf(bytes) {
  return [...new Uint8Array(bytes)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function getDeviceIdentity() {
  const stored = (await chrome.storage.local.get([WS_IDENTITY_KEY]))[WS_IDENTITY_KEY];
  if (stored?.deviceId && stored?.publicKey && stored?.privateJwk) return stored;
  const pair = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
  const rawPub = await crypto.subtle.exportKey("raw", pair.publicKey);
  const privateJwk = await crypto.subtle.exportKey("jwk", pair.privateKey);
  const deviceId = hexOf(await crypto.subtle.digest("SHA-256", rawPub));
  const identity = { deviceId, publicKey: b64url(rawPub), privateJwk };
  await chrome.storage.local.set({ [WS_IDENTITY_KEY]: identity });
  return identity;
}

async function signDevicePayload(identity, payload) {
  const key = await crypto.subtle.importKey(
    "jwk",
    identity.privateJwk,
    { name: "Ed25519" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign(
    { name: "Ed25519" },
    key,
    new TextEncoder().encode(payload),
  );
  return b64url(sig);
}

function wsStatus() {
  return {
    connected: wsState.connected,
    pairingRequired: wsState.pairingRequired,
    lastError: wsState.lastError,
    scopes: wsState.hello?.auth?.scopes || null,
    methods: wsState.hello?.features?.methods?.length || 0,
    sessionMethods: (wsState.hello?.features?.methods || []).filter((m) =>
      /^(sessions|chat)\./.test(m),
    ),
    serverVersion: wsState.hello?.server?.version || null,
  };
}

function broadcastWsStatus() {
  for (const port of eventPorts) {
    try {
      port.postMessage({ type: "wsStatus", status: wsStatus() });
    } catch {}
  }
}

async function connectGatewayWs() {
  if (wsState.connected && wsState.socket?.readyState === WebSocket.OPEN) return wsStatus();
  if (wsState.connecting) return wsState.connecting;
  wsState.connecting = (async () => {
    const s = await readSettings();
    if (!isLoopbackGateway(s.gatewayUrl)) {
      wsState.lastError = { code: "NON_LOOPBACK", message: "网关地址非本机" };
      return wsStatus();
    }
    const identity = await getDeviceIdentity();
    const deviceToken = (await chrome.storage.local.get([WS_DEVICE_TOKEN_KEY]))[WS_DEVICE_TOKEN_KEY];
    const authToken = deviceToken || s.gatewayToken || "";
    const wsUrl = s.gatewayUrl.replace(/^http:/, "ws:") + "/";
    const socket = new WebSocket(wsUrl);
    wsState.socket = socket;
    try {
      const challenge = await new Promise((resolve, reject) => {
        const timer = setTimeout(() => resolve({ nonce: "", ts: Date.now() }), 3000);
        socket.onmessage = (ev) => {
          try {
            const frame = JSON.parse(String(ev.data));
            if (frame.type === "event" && frame.event === "connect.challenge") {
              clearTimeout(timer);
              resolve({ nonce: frame.payload?.nonce || "", ts: frame.payload?.ts || Date.now() });
            }
          } catch {}
        };
        socket.onerror = () => {
          clearTimeout(timer);
          reject(new Error("WebSocket 连接失败（网关未运行或地址不对）"));
        };
        socket.onclose = () => {
          clearTimeout(timer);
          reject(new Error("WebSocket 在握手前被关闭"));
        };
      });
      const signedAt = challenge.ts || Date.now();
      const payload = [
        "v3",
        identity.deviceId,
        WS_CLIENT_ID,
        WS_CLIENT_MODE,
        "operator",
        WS_SCOPES.join(","),
        String(signedAt),
        authToken,
        challenge.nonce,
        "darwin",
        "desktop",
      ].join("|");
      const signature = await signDevicePayload(identity, payload);
      const connectId = crypto.randomUUID();
      const hello = await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error("connect 握手超时")), 15000);
        socket.onmessage = (ev) => {
          let frame;
          try {
            frame = JSON.parse(String(ev.data));
          } catch {
            return;
          }
          if (frame.type === "res" && frame.id === connectId) {
            clearTimeout(timer);
            if (frame.ok) resolve(frame.payload);
            else {
              const err = new Error(frame.error?.message || "connect 被网关拒绝");
              err.code = frame.error?.code || "";
              err.details = frame.error?.details || null;
              reject(err);
            }
            return;
          }
          handleGatewayFrame(frame);
        };
        socket.onerror = () => {
          clearTimeout(timer);
          reject(new Error("WebSocket 连接出错"));
        };
        socket.onclose = (ev) => {
          clearTimeout(timer);
          reject(new Error(`WebSocket 已关闭（code ${ev.code}）`));
        };
        socket.send(
          JSON.stringify({
            type: "req",
            id: connectId,
            method: "connect",
            params: {
              minProtocol: 4,
              maxProtocol: 4,
              client: {
                id: WS_CLIENT_ID,
                displayName: "OpenClaw Sidebar",
                version: "6.0.0",
                platform: "darwin",
                deviceFamily: "desktop",
                mode: WS_CLIENT_MODE,
              },
              role: "operator",
              scopes: WS_SCOPES,
              caps: [],
              commands: [],
              permissions: {},
              auth: authToken ? { token: authToken } : {},
              locale: "zh-CN",
              userAgent: "openclaw-sidebar/6.0.0",
              device: {
                id: identity.deviceId,
                publicKey: identity.publicKey,
                signature,
                signedAt,
                nonce: challenge.nonce,
              },
            },
          }),
        );
      });
      wsState.hello = hello;
      wsState.connected = true;
      wsState.pairingRequired = false;
      wsState.lastError = null;
      if (hello?.auth?.deviceToken) {
        await chrome.storage.local.set({ [WS_DEVICE_TOKEN_KEY]: hello.auth.deviceToken });
      }
      socket.onmessage = (ev) => {
        try {
          handleGatewayFrame(JSON.parse(String(ev.data)));
        } catch {}
      };
      socket.onclose = () => {
        wsState.connected = false;
        wsState.socket = null;
        for (const [, pending] of wsState.pending) pending.reject(new Error("WebSocket 已断开"));
        wsState.pending.clear();
        broadcastWsStatus();
      };
      socket.onerror = () => {};
      // Best-effort subscriptions: session index changes + current
      // session transcript events for realtime sync.
      void rpcGateway("sessions.subscribe", {}).catch(() => null);
      void rpcGateway("sessions.messages.subscribe", { sessionKey: s.sessionKey }).catch(() => null);
    } catch (err) {
      wsState.connected = false;
      const text = `${err?.code || ""} ${err?.message || err} ${JSON.stringify(err?.details || "")}`;
      wsState.pairingRequired = /pair/i.test(text);
      wsState.lastError = {
        code: err?.code || "",
        message: String(err?.message || err),
        details: err?.details || null,
      };
      try {
        socket.close();
      } catch {}
      if (wsState.socket === socket) wsState.socket = null;
    }
    broadcastWsStatus();
    return wsStatus();
  })();
  try {
    return await wsState.connecting;
  } finally {
    wsState.connecting = null;
  }
}

function handleGatewayFrame(frame) {
  if (frame.type === "res" && frame.id && wsState.pending.has(frame.id)) {
    const pending = wsState.pending.get(frame.id);
    wsState.pending.delete(frame.id);
    if (frame.ok) pending.resolve(frame.payload);
    else {
      const err = new Error(frame.error?.message || "网关 RPC 出错");
      err.code = frame.error?.code || "";
      err.details = frame.error?.details || null;
      pending.reject(err);
    }
    return;
  }
  if (frame.type === "event" && frame.event) {
    if (/^(chat|agent|session|sessions\.changed)/.test(frame.event)) {
      for (const port of eventPorts) {
        try {
          port.postMessage({ type: "gatewayEvent", event: frame.event, payload: frame.payload || null });
        } catch {}
      }
    }
  }
}

async function rpcGateway(method, params = {}, timeoutMs = 30000) {
  const status = await connectGatewayWs();
  if (!status.connected || !wsState.socket) {
    const err = new Error(status.lastError?.message || "WebSocket 未连接");
    err.code = status.lastError?.code || "WS_NOT_CONNECTED";
    err.pairingRequired = status.pairingRequired;
    throw err;
  }
  const id = crypto.randomUUID();
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      wsState.pending.delete(id);
      reject(new Error(`${method} 超时`));
    }, timeoutMs);
    wsState.pending.set(id, {
      resolve: (v) => {
        clearTimeout(timer);
        resolve(v);
      },
      reject: (e) => {
        clearTimeout(timer);
        reject(e);
      },
    });
    wsState.socket.send(JSON.stringify({ type: "req", id, method, params }));
  });
}

function shortSessionLabel(key) {
  const tail = String(key).split(":").pop() || key;
  return tail.length > 18 ? `App 会话 …${tail.slice(-6)}` : key;
}

function normalizeSessionRows(raw) {
  if (!Array.isArray(raw)) return [];
  return raw
    .map((row) => ({
      key: row.key || row.sessionKey || row.id || "",
      label:
        row.label ||
        row.displayName ||
        row.derivedTitle ||
        row.title ||
        row.name ||
        row.subject ||
        row.preview ||
        row.lastMessageText ||
        shortSessionLabel(row.key || row.sessionKey || ""),
      updatedAt: row.updatedAt || row.lastActivityAt || row.updated_at || null,
    }))
    .filter((row) => row.key);
}

function messageText(content) {
  return stripInlineThinkingTags(extractVisibleText(content)).trim();
}

async function enrichSessionTitles(sessions) {
  const need = sessions.filter((row) => row.label.startsWith("App 会话 …")).slice(0, 10);
  if (!need.length) return sessions;
  const cache =
    (await chrome.storage.local.get(["ocwsTitleCache"]).catch(() => ({}))).ocwsTitleCache || {};
  let dirty = false;
  await Promise.all(
    need.map(async (row) => {
      if (cache[row.key]) {
        row.label = cache[row.key];
        return;
      }
      try {
        const payload = await rpcGateway("chat.history", { sessionKey: row.key, limit: 10 }, 8000);
        const messages = payload?.messages || payload?.items || (Array.isArray(payload) ? payload : []);
        const firstUser = messages.find((m) => m?.role === "user");
        const text = messageText(firstUser?.content).replace(/\s+/g, " ").trim();
        if (text) {
          row.label = text.length > 30 ? `${text.slice(0, 30)}…` : text;
          cache[row.key] = row.label;
          dirty = true;
        }
      } catch {}
    }),
  );
  if (dirty) void chrome.storage.local.set({ ocwsTitleCache: cache }).catch(() => {});
  return sessions;
}

async function listSessionsWs() {
  const payload = await rpcGateway("sessions.list", {});
  const raw = payload?.sessions || payload?.items || payload?.rows || (Array.isArray(payload) ? payload : []);
  const sessions = await enrichSessionTitles(normalizeSessionRows(raw));
  return { ok: true, sessions, via: "ws:sessions.list" };
}

async function createSessionWs(label) {
  const s = await readSettings();
  const payload = await rpcGateway("sessions.create", { agentId: s.agentId, label });
  const key =
    payload?.key || payload?.sessionKey || payload?.session?.key || payload?.session?.sessionKey || payload?.id || "";
  if (!key) throw new Error(`sessions.create 未返回会话 Key：${JSON.stringify(payload).slice(0, 160)}`);
  void rpcGateway("sessions.messages.subscribe", { sessionKey: key }).catch(() => null);
  return { ok: true, key, via: "ws:sessions.create" };
}

async function renameSessionWs(sessionKey, label) {
  if (!sessionKey || !label.trim()) return { ok: false, error: "会话或新名称为空" };
  const shapes = [
    { sessionKey, label },
    { key: sessionKey, label },
    { sessionKey, patch: { label } },
    { key: sessionKey, patch: { label } },
  ];
  const errors = [];
  for (const params of shapes) {
    try {
      const payload = await rpcGateway("sessions.patch", params);
      const cache =
        (await chrome.storage.local.get(["ocwsTitleCache"]).catch(() => ({}))).ocwsTitleCache || {};
      cache[sessionKey] = label;
      await chrome.storage.local.set({ ocwsTitleCache: cache }).catch(() => {});
      return { ok: true, via: "ws:sessions.patch", payload };
    } catch (err) {
      errors.push(`${err?.code || ""} ${err?.message || err}`.trim().slice(0, 140));
    }
  }
  return { ok: false, error: errors.join(" | ") };
}

async function abortSession(sessionKey) {
  const s = await readSettings();
  try {
    const payload = await rpcGateway("chat.abort", { sessionKey: sessionKey || s.sessionKey });
    return { ok: true, via: "ws:chat.abort", payload };
  } catch (err) {
    // fall through to HTTP kill below
    var wsAbortError = `${err?.code || ""} ${err?.message || err}`.trim();
  }
  if (!isLoopbackGateway(s.gatewayUrl)) return { ok: false, error: "网关地址非本机" };
  const key = encodeURIComponent(sessionKey || s.sessionKey);
  const headers = {
    ...(s.gatewayToken ? { Authorization: `Bearer ${s.gatewayToken}` } : {}),
    "x-openclaw-agent-id": s.agentId,
    "x-openclaw-requester-session-key": sessionKey || s.sessionKey,
  };
  const attempts = [`ws:chat.abort=${wsAbortError || "失败"}`];
  for (const path of [`/sessions/${key}/kill`, `/api/sessions/${key}/abort`, `/sessions/${key}/abort`]) {
    try {
      const resp = await fetch(`${s.gatewayUrl}${path}`, { method: "POST", headers });
      const body = (await resp.text().catch(() => "")).slice(0, 160);
      attempts.push(`${path}=${resp.status}`);
      if (resp.ok) return { ok: true, via: path, status: resp.status, body };
    } catch (err) {
      attempts.push(`${path}=${String(err?.message || err).slice(0, 60)}`);
    }
  }
  return { ok: false, attempts };
}

async function listSessions() {
  try {
    return await listSessionsWs();
  } catch (err) {
    var wsListError = `${err?.code || ""} ${err?.message || err}`.trim();
    var wsPairing = Boolean(err?.pairingRequired);
  }
  const s = await readSettings();
  if (!isLoopbackGateway(s.gatewayUrl)) return { ok: false, error: "网关地址非本机" };
  const headers = {
    ...(s.gatewayToken ? { Authorization: `Bearer ${s.gatewayToken}` } : {}),
    "x-openclaw-agent-id": s.agentId,
  };
  const attempts = [];
  for (const path of ["/api/sessions", "/sessions", "/v1/sessions"]) {
    try {
      const resp = await fetch(`${s.gatewayUrl}${path}`, { headers });
      attempts.push(`${path}=${resp.status}`);
      if (!resp.ok) continue;
      const data = await resp.json().catch(() => null);
      const raw = data?.sessions || data?.items || (Array.isArray(data) ? data : null);
      if (!Array.isArray(raw)) continue;
      const sessions = raw
        .map((row) => ({
          key: row.key || row.sessionKey || row.id || "",
          label: row.label || row.displayName || row.title || row.key || row.sessionKey || "",
          updatedAt: row.updatedAt || row.lastActivityAt || null,
        }))
        .filter((row) => row.key);
      return { ok: true, sessions, via: path, attempts };
    } catch (err) {
      attempts.push(`${path}=${String(err?.message || err).slice(0, 60)}`);
    }
  }
  return { ok: false, attempts, wsError: wsListError, pairingRequired: wsPairing };
}

chrome.runtime.onConnect.addListener((port) => {
  if (port.name === "openclaw-sidebar-events") {
    eventPorts.add(port);
    port.onDisconnect.addListener(() => eventPorts.delete(port));
    port.onMessage.addListener((msg) => {
      if (msg?.type === "subscribe" && msg.sessionKey) {
        void rpcGateway("sessions.messages.subscribe", { sessionKey: msg.sessionKey }).catch(() => null);
      }
    });
    try {
      port.postMessage({ type: "wsStatus", status: wsStatus() });
    } catch {}
    void connectGatewayWs();
    return;
  }
  if (port.name !== "openclaw-sidebar-run") return;
  let controller = null;
  let runSessionKey = "";
  port.onDisconnect.addListener(() => controller?.abort());
  port.onMessage.addListener((msg) => {
    if (msg?.type === "ping") return; // heartbeat keeps the worker alive
    if (msg?.type === "abort") {
      controller?.abort();
      // Stopping must stop the gateway run too, not just local waiting:
      // the same session is visible in the app, so a run left alive
      // there is a product bug, not a feature.
      void abortSession(runSessionKey).then((kill) => {
        try {
          port.postMessage({ type: "killResult", kill });
        } catch {}
      });
      return;
    }
    if (msg?.type !== "run") return;
    controller = new AbortController();
    runSessionKey = typeof msg.sessionKey === "string" ? msg.sessionKey : "";
    const { signal } = controller;
    void (async () => {
      try {
        const text = await runGatewayTurn({
          text: String(msg.text || ""),
          browserTask: msg.browserTask === true,
          tab: msg.tab || null,
          sessionKey: typeof msg.sessionKey === "string" ? msg.sessionKey : "",
          signal,
          onDelta: (chunk) => {
            try {
              port.postMessage({ type: "delta", chunk });
            } catch {}
          },
          onMeta: (meta) => {
            try {
              port.postMessage({ type: "meta", model: meta?.model || "" });
            } catch {}
          },
        });
        port.postMessage({ type: "done", text });
      } catch (err) {
        const aborted = signal.aborted || err?.name === "AbortError";
        try {
          port.postMessage({
            type: "error",
            aborted,
            error: aborted ? "已停止" : String(err?.message || err),
          });
        } catch {}
      }
    })();
  });
});

chrome.runtime.onMessage.addListener((msg, _sender, reply) => {
  if (!msg || typeof msg.type !== "string" || !msg.type.startsWith("sidebar:")) return false;
  void (async () => {
    try {
      if (msg.type === "sidebar:getSettings") {
        reply({ ok: true, settings: publicSettings(await readSettings()) });
      } else if (msg.type === "sidebar:saveSettings") {
        reply({ ok: true, settings: await saveSettings(msg.settings || {}) });
      } else if (msg.type === "sidebar:probe") {
        reply({ ok: true, probe: await probeGateway() });
      } else if (msg.type === "sidebar:history") {
        reply({ ok: true, history: await fetchHistory(msg.sessionKey, msg.limit || 50) });
      } else if (msg.type === "sidebar:abort") {
        reply({ ok: true, kill: await abortSession(msg.sessionKey) });
      } else if (msg.type === "sidebar:listSessions") {
        reply({ ok: true, list: await listSessions() });
      } else if (msg.type === "sidebar:wsConnect") {
        reply({ ok: true, status: await connectGatewayWs() });
      } else if (msg.type === "sidebar:wsStatus") {
        reply({ ok: true, status: wsStatus() });
      } else if (msg.type === "sidebar:createSession") {
        try {
          reply({ ok: true, created: await createSessionWs(String(msg.label || "侧边栏新对话")) });
        } catch (err) {
          reply({
            ok: true,
            created: {
              ok: false,
              error: `${err?.code || ""} ${err?.message || err}`.trim(),
              pairingRequired: Boolean(err?.pairingRequired),
            },
          });
        }
      } else if (msg.type === "sidebar:renameSession") {
        reply({ ok: true, renamed: await renameSessionWs(String(msg.sessionKey || ""), String(msg.label || "")) });
      } else if (msg.type === "sidebar:subscribeSession") {
        await rpcGateway("sessions.messages.subscribe", { sessionKey: msg.sessionKey }).catch(() => null);
        reply({ ok: true });
      } else {
        reply({ ok: false, error: `Unknown message: ${msg.type}` });
      }
    } catch (err) {
      reply({ ok: false, error: String(err?.message || err) });
    }
  })();
  return true;
});

chrome.commands.onCommand.addListener(async (command) => {
  if (command !== "toggle-openclaw-sidebar") return;
  const [tab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  if (tab?.windowId) await chrome.sidePanel.open({ windowId: tab.windowId }).catch(() => {});
});

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => {
    chrome.contextMenus.create({
      id: "openclaw-ask-sidebar",
      title: "交给 OpenClaw 侧边栏处理",
      contexts: ["page", "selection"],
    });
  });
  void purgeLegacyStorage();
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  if (info.menuItemId !== "openclaw-ask-sidebar" || !tab?.windowId) return;
  await chrome.sidePanel.open({ windowId: tab.windowId }).catch(() => {});
  if (info.selectionText) {
    setTimeout(() => {
      chrome.runtime
        .sendMessage({
          type: "sidebar:prefillPrompt",
          text: `请处理我选中的内容：\n"${info.selectionText}"`,
        })
        .catch(() => {});
    }, 300);
  }
});

void purgeLegacyStorage();
