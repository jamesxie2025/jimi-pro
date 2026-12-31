// panel.js — OpenClaw Sidebar v5.0 UI.
// This page never sees the gateway token and holds no API keys.
// It sends prompts to background.js, which is the only place that
// reads the token (from chrome.storage.local) and calls the gateway.

const timeline = document.getElementById("timeline");
const welcome = document.getElementById("welcome");
const promptInput = document.getElementById("promptInput");
const sendBtn = document.getElementById("sendBtn");
const stopBtn = document.getElementById("stopBtn");
const browserTaskCheck = document.getElementById("browserTaskCheck");
const statusDot = document.getElementById("statusDot");
const statusText = document.getElementById("statusText");
const scopeText = document.getElementById("scopeText");
const newChatBtn = document.getElementById("newChatBtn");
const settingsBtn = document.getElementById("settingsBtn");
const settingsDrawer = document.getElementById("settingsDrawer");
const closeDrawerBtn = document.getElementById("closeDrawerBtn");
const cfgGatewayUrl = document.getElementById("cfgGatewayUrl");
const cfgGatewayToken = document.getElementById("cfgGatewayToken");
const cfgAgentId = document.getElementById("cfgAgentId");
const cfgSessionKey = document.getElementById("cfgSessionKey");
const probeBtn = document.getElementById("probeBtn");
const clearTokenBtn = document.getElementById("clearTokenBtn");
const saveSettingsBtn = document.getElementById("saveSettingsBtn");
const settingsMsg = document.getElementById("settingsMsg");
const sessionsBtn = document.getElementById("sessionsBtn");
const sessionsDrawer = document.getElementById("sessionsDrawer");
const closeSessionsBtn = document.getElementById("closeSessionsBtn");
const sessionsList = document.getElementById("sessionsList");
const refreshSessionsBtn = document.getElementById("refreshSessionsBtn");
const sessionsMsg = document.getElementById("sessionsMsg");
const wsConnectBtn = document.getElementById("wsConnectBtn");
const renameInput = document.getElementById("renameInput");
const renameBtn = document.getElementById("renameBtn");

let settings = null;
let sessionKey = "";
let activeAbort = null;
let currentTab = null;
let historySignature = "";
let lastSendError = null;
let suppressedStopSignature = "";
let suppressedStopTexts = [];
const BROWSER_TASK_KEY = "ocwsBrowserTask";
browserTaskCheck.checked = false;
chrome.storage.local.get([BROWSER_TASK_KEY]).then((v) => {
  browserTaskCheck.checked = v[BROWSER_TASK_KEY] === true;
}).catch(() => {});
browserTaskCheck.addEventListener("change", () => {
  void chrome.storage.local.set({ [BROWSER_TASK_KEY]: Boolean(browserTaskCheck.checked) }).catch(() => {});
});
const normStopText = (t) => String(t || "").replace(/\s+/g, " ").trim();
chrome.storage.local.get(["ocwsSuppressedStop"]).then((v) => {
  const raw = v.ocwsSuppressedStop;
  suppressedStopTexts = (Array.isArray(raw) ? raw : raw ? [raw] : []).map(normStopText);
  historySignature = "";
  void syncHistory();
}).catch(() => {});
function suppressStopFor(text) {
  const t = normStopText(text);
  if (!t) return;
  suppressedStopTexts = [t, ...suppressedStopTexts.filter((x) => x !== t)].slice(0, 20);
  void chrome.storage.local.set({ ocwsSuppressedStop: suppressedStopTexts }).catch(() => {});
}

function escapeHtml(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function renderMarkdown(md) {
  if (!md) return "";
  let html = escapeHtml(md);
  html = html.replace(/```([\s\S]*?)```/g, (_m, code) => `<pre><code>${code.trim()}</code></pre>`);
  html = html.replace(/`([^`\n]+)`/g, "<code>$1</code>");
  html = html.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
  return html
    .split(/\n{2,}/)
    .map((block) => `<p>${block.trim().replace(/\n/g, "<br/>")}</p>`)
    .join("");
}

function scrollBottom() {
  timeline.scrollTop = timeline.scrollHeight;
}

function appendBubble(role, text) {
  if (welcome) welcome.hidden = true;
  const div = document.createElement("div");
  div.className = `msg ${role}`;
  div.innerHTML = role === "user" ? escapeHtml(text).replace(/\n/g, "<br/>") : renderMarkdown(text);
  timeline.appendChild(div);
  scrollBottom();
  return div;
}

async function refreshCurrentTab() {
  try {
    const [tab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
    currentTab =
      tab && /^https?:\/\//i.test(tab.url || "")
        ? { title: tab.title || "", url: tab.url || "" }
        : null;
  } catch {
    currentTab = null;
  }
  scopeText.textContent = currentTab
    ? `当前标签页：${currentTab.title.slice(0, 36) || currentTab.url}`
    : "当前标签页：内部页或未共享（浏览器任务请先打开普通网页并在官方插件里共享）";
  scopeText.title = currentTab?.url || "";
}

async function syncHistory() {
  if (activeAbort || !sessionKey) return;
  const res = await chrome.runtime
    .sendMessage({ type: "sidebar:history", sessionKey, limit: 50 })
    .catch(() => null);
  const history = res?.history;
  if (!history?.ok || !Array.isArray(history.messages) || !history.messages.length) return;
  const signature = JSON.stringify(history.messages.map((m) => [m.role, m.text]));
  if (signature === historySignature) return;
  const last = history.messages[history.messages.length - 1];
  if (!activeAbort && last?.role === "user" && signature !== suppressedStopSignature && !suppressedStopTexts.includes(normStopText(last.text))) {
    // A turn started from the app side is running in this session:
    // surface the stop button here too, wired to the gateway abort.
    stopBtn.hidden = false;
    stopBtn.textContent = "■ 停止 App 侧任务";
  } else if (!activeAbort) {
    stopBtn.hidden = true;
    stopBtn.textContent = "■ 停止";
  }
  historySignature = signature;
  timeline.querySelectorAll(".msg").forEach((el) => el.remove());
  for (const m of history.messages) appendBubble(m.role, m.text);
  if (lastSendError) {
    appendBubble("user", lastSendError.userText);
    appendBubble("assistant", lastSendError.errorText);
  }
  scrollBottom();
}

let wsConnected = false;
function renderWsStatus(status) {
  wsConnected = Boolean(status?.connected);
  const dbg = document.getElementById("drawerDebug");
  if (dbg && status?.sessionMethods?.length) {
    dbg.textContent = `网关方法：${status.sessionMethods.join(" · ")}`;
  }
  if (status?.connected) {
    statusDot.dataset.state = "on";
    statusText.textContent = "网关已连接 · 实时同步 · 官方插件操控网页";
  } else if (status?.pairingRequired) {
    statusText.textContent = "待配对批准：请在 OpenClaw App 里批准 OpenClaw Sidebar，再点 ☰ 里的连接按钮";
  } else if (status?.lastError) {
    statusText.textContent = `实时通道未连上（${status.lastError.code || ""} ${status.lastError.message || ""}），历史仍每2秒同步`;
  }
}

async function refreshWsStatus() {
  const res = await chrome.runtime.sendMessage({ type: "sidebar:wsConnect" }).catch(() => null);
  if (res?.status) renderWsStatus(res.status);
  return res?.status || null;
}

async function refreshStatus() {
  statusDot.dataset.state = "connecting";
  statusText.textContent = "正在检测本机网关…";
  const res = await chrome.runtime.sendMessage({ type: "sidebar:probe" }).catch(() => null);
  const probe = res?.probe;
  if (probe?.ok) {
    statusDot.dataset.state = "on";
    statusText.textContent = settings?.hasGatewayToken
      ? "网关已连接 · 官方插件负责操控网页"
      : "网关可达 · 未设置令牌（如网关要求令牌请在设置里填）";
  } else {
    statusDot.dataset.state = "error";
    statusText.textContent = probe?.error || "网关未连接";
  }
}

async function loadSettings() {
  const res = await chrome.runtime.sendMessage({ type: "sidebar:getSettings" }).catch(() => null);
  if (!res?.ok) return;
  settings = res.settings;
  sessionKey = settings.sessionKey;
  cfgGatewayUrl.value = settings.gatewayUrl;
  cfgAgentId.value = settings.agentId;
  cfgSessionKey.value = settings.sessionKey;
  cfgGatewayToken.value = "";
  cfgGatewayToken.placeholder = settings.hasGatewayToken
    ? "已保存（留空保持不变）"
    : "未设置，从 OpenClaw 网关配置里复制";
}

function runTurn(text) {
  return new Promise((resolve) => {
    const assistantEl = appendBubble("assistant", "正在执行…");
    const port = chrome.runtime.connect({ name: "openclaw-sidebar-run" });
    let streamed = "";
    let modelLabel = "";
    const startedAt = Date.now();
    const tick = () => {
      if (streamed) return;
      const secs = Math.round((Date.now() - startedAt) / 1000);
      assistantEl.textContent = `正在执行… ${secs}s${modelLabel ? ` · 模型 ${modelLabel}` : ""}`;
    };
    const ticker = setInterval(tick, 1000);
    tick();
    const heartbeat = setInterval(() => {
      try {
        port.postMessage({ type: "ping" });
      } catch {}
    }, 20000);
    let finished = false;
    const finish = (ok = true) => {
      if (finished) return;
      finished = true;
      clearInterval(heartbeat);
      clearInterval(ticker);
      try {
        port.disconnect();
      } catch {}
      activeAbort = null;
      stopBtn.hidden = true;
      stopBtn.textContent = "■ 停止";
      sendBtn.hidden = false;
      resolve(ok);
    };
    activeAbort = () => {
      try {
        port.postMessage({ type: "abort" });
      } catch {}
    };
    port.onMessage.addListener((msg) => {
      if (msg.type === "meta") {
        modelLabel = msg.model || "";
        tick();
      } else if (msg.type === "delta" && msg.chunk) {
        streamed += msg.chunk;
        assistantEl.innerHTML = renderMarkdown(streamed);
        scrollBottom();
      } else if (msg.type === "done") {
        lastSendError = null;
        assistantEl.innerHTML = renderMarkdown(msg.text || streamed || "(网关没有返回文字)");
        scrollBottom();
        finish(true);
      } else if (msg.type === "killResult") {
        appendBubble(
          "assistant",
          msg.kill?.ok
            ? "已向网关发出停止指令，App 侧同一任务同步停止。"
            : `网关停止接口未确认（${(msg.kill?.attempts || []).join("，") || "无响应"}）。已断开本地等待并请求终止；请到 App 里确认任务状态。`,
        );
        suppressedStopSignature = historySignature;
        suppressStopFor(text);
        setTimeout(() => void syncHistory(), 1500);
        finish(true);
      } else if (msg.type === "error") {
        const tokenHint = !msg.aborted && !settings?.hasGatewayToken
          ? "\n\n（提示：尚未设置网关令牌，请点击右上角 ⚙ 粘贴 .env 中的 `OPENCLAW_GATEWAY_TOKEN` 并点击保存后重试。）"
          : "";
        const errMd = msg.aborted
          ? `${streamed}\n\n*(已停止，正在向网关确认终止…)*`
          : `**出错**：${msg.error}${tokenHint}`;
        assistantEl.innerHTML = renderMarkdown(errMd);
        scrollBottom();
        if (msg.aborted) {
          // Keep the port open until the gateway kill result arrives;
          // disconnecting here used to swallow the confirmation.
          setTimeout(() => finish(false), 8000);
        } else {
          lastSendError = { userText: text, errorText: errMd };
          finish(false);
        }
      }
    });
    port.onDisconnect.addListener(() => {
      if (activeAbort) {
        const discMd = streamed || "**连接中断**：后台被 Chrome 休眠或扩展被重载，请重试。";
        assistantEl.innerHTML = renderMarkdown(discMd);
        if (!streamed) lastSendError = { userText: text, errorText: discMd };
        finish(false);
      }
    });
    sendBtn.hidden = true;
    stopBtn.hidden = false;
    port.postMessage({
      type: "run",
      text,
      browserTask: browserTaskCheck.checked,
      tab: currentTab,
      sessionKey,
    });
  });
}

async function sendPrompt() {
  const text = promptInput.value.trim();
  if (!text || activeAbort) return;
  promptInput.value = "";
  lastSendError = null;
  await refreshCurrentTab();
  appendBubble("user", text);
  const ok = await runTurn(text);
  await refreshCurrentTab();
  if (ok) {
    historySignature = "";
    setTimeout(() => void syncHistory(), 1200);
  }
}

sendBtn.addEventListener("click", () => void sendPrompt());
stopBtn.addEventListener("click", async () => {
  if (activeAbort) {
    activeAbort();
    return;
  }
  stopBtn.disabled = true;
  const res = await chrome.runtime
    .sendMessage({ type: "sidebar:abort", sessionKey })
    .catch(() => null);
  stopBtn.disabled = false;
  appendBubble(
    "assistant",
    res?.kill?.ok
      ? "已向网关发出停止指令，App 侧同一任务同步停止。"
      : `网关停止接口未确认（${(res?.kill?.attempts || []).join("，") || "无响应"}）。请到 App 里确认并停止。`,
  );
  suppressedStopSignature = historySignature;
  const lastUser = [...timeline.querySelectorAll(".msg.user")].pop();
  suppressStopFor(lastUser?.textContent?.trim() || "");
  stopBtn.hidden = true;
  historySignature = "";
  setTimeout(() => void syncHistory(), 1500);
});
promptInput.addEventListener("keydown", (e) => {
  if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
    e.preventDefault();
    void sendPrompt();
  }
});

const LOCAL_SESSIONS_KEY = "openclawSidebarLocalSessions";

async function loadLocalSessions() {
  const data = await chrome.storage.local.get([LOCAL_SESSIONS_KEY]).catch(() => ({}));
  return Array.isArray(data[LOCAL_SESSIONS_KEY]) ? data[LOCAL_SESSIONS_KEY] : [];
}

async function rememberLocalSession(key, label) {
  const list = await loadLocalSessions();
  if (!list.some((row) => row.key === key)) {
    list.unshift({ key, label, createdAt: Date.now() });
    await chrome.storage.local.set({ [LOCAL_SESSIONS_KEY]: list.slice(0, 30) });
  }
}

async function switchSession(key, label) {
  if (activeAbort) return;
  sessionKey = key;
  historySignature = "";
  lastSendError = null;
  timeline.querySelectorAll(".msg").forEach((el) => el.remove());
  if (welcome) welcome.hidden = false;
  sessionsDrawer.hidden = true;
  // Persist as the current session so reopening the sidebar lands here,
  // exactly like reopening the app lands on its last session.
  await chrome.runtime
    .sendMessage({ type: "sidebar:saveSettings", settings: { sessionKey: key } })
    .catch(() => null);
  appendBubble("assistant", `已切换到会话「${label}」（${key}），正在同步历史…`);
  void chrome.runtime
    .sendMessage({ type: "sidebar:subscribeSession", sessionKey: key })
    .catch(() => null);
  await syncHistory();
}

async function renderSessions(gatewaySessions = null) {
  const local = await loadLocalSessions();
  const rows = [
    { key: `agent:${settings?.agentId || "main"}:main`, label: "主会话（与 App 同步）" },
    ...local,
  ];
  if (gatewaySessions) {
    for (const row of gatewaySessions) {
      if (!rows.some((r) => r.key === row.key)) rows.push(row);
    }
  }
  sessionsList.innerHTML = "";
  for (const row of rows) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = `session-row${row.key === sessionKey ? " active" : ""}`;
    btn.innerHTML = `<span class="s-label"></span><span class="s-key"></span>`;
    btn.querySelector(".s-label").textContent = row.label || row.key;
    btn.querySelector(".s-key").textContent = row.key;
    btn.addEventListener("click", () => void switchSession(row.key, row.label || row.key));
    sessionsList.appendChild(btn);
  }
}

sessionsBtn.addEventListener("click", async () => {
  sessionsDrawer.hidden = !sessionsDrawer.hidden;
  if (!sessionsDrawer.hidden) {
    await renderSessions();
    void refreshGatewaySessions();
  }
});

async function refreshGatewaySessions() {
  sessionsMsg.textContent = "正在从网关拉取会话列表…";
  const res = await chrome.runtime
    .sendMessage({ type: "sidebar:listSessions" })
    .catch(() => null);
  if (res?.list?.ok) {
    sessionsMsg.textContent = `网关返回 ${res.list.sessions.length} 个会话（${res.list.via}），与 App 同一份列表。`;
    await renderSessions(res.list.sessions);
  } else if (res?.list?.pairingRequired) {
    sessionsMsg.textContent =
      "实时通道待配对批准：请在 OpenClaw App 里批准设备「OpenClaw Sidebar」，然后点「连接 / 配对网关」再刷新。批准前主会话与侧边栏新建会话仍可切换。";
    await renderSessions();
  } else {
    sessionsMsg.textContent = `会话列表拉取失败（${res?.list?.wsError || (res?.list?.attempts || []).join("，") || "无响应"}）。主会话与侧边栏新建会话仍可切换。`;
    await renderSessions();
  }
}

wsConnectBtn.addEventListener("click", async () => {
  sessionsMsg.textContent = "正在连接网关实时通道…首次连接会在 App 里出现配对批准请求。";
  const status = await refreshWsStatus();
  if (status?.connected) {
    sessionsMsg.textContent = `实时通道已连接（权限 ${(status.scopes || []).join(", ") || "已授予"}）。正在刷新会话列表…`;
    await refreshGatewaySessions();
  } else if (status?.pairingRequired) {
    sessionsMsg.textContent =
      "已向网关发起配对。请到 OpenClaw App 里批准设备「OpenClaw Sidebar」（配对/设备页面），批准后回来再点一次本按钮。";
  } else {
    sessionsMsg.textContent = `连接失败：${status?.lastError?.code || ""} ${status?.lastError?.message || "无响应"}。确认网关在运行、设置里的令牌正确。`;
  }
});
closeSessionsBtn.addEventListener("click", () => {
  sessionsDrawer.hidden = true;
});
refreshSessionsBtn.addEventListener("click", () => void refreshGatewaySessions());
renameBtn.addEventListener("click", async () => {
  const label = renameInput.value.trim();
  if (!label || !sessionKey) {
    sessionsMsg.textContent = "先输入新名称（改的是当前打开的会话）。";
    return;
  }
  sessionsMsg.textContent = "正在重命名…";
  const res = await chrome.runtime
    .sendMessage({ type: "sidebar:renameSession", sessionKey, label })
    .catch(() => null);
  if (res?.renamed?.ok) {
    await rememberLocalSession(sessionKey, label);
    renameInput.value = "";
    sessionsMsg.textContent = `已重命名为「${label}」，App 列表同步更新。正在刷新…`;
    await refreshGatewaySessions();
  } else {
    sessionsMsg.textContent = `重命名失败：${res?.renamed?.error || "无响应"}`;
  }
});

newChatBtn.addEventListener("click", async () => {
  if (activeAbort) return;
  const label = `侧边栏新对话 ${new Date().toLocaleString("zh-CN", { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" })}`;
  const res = await chrome.runtime
    .sendMessage({ type: "sidebar:createSession", label })
    .catch(() => null);
  const created = res?.created;
  if (created?.ok && created.key) {
    await rememberLocalSession(created.key, label);
    await switchSession(created.key, label);
    appendBubble(
      "assistant",
      "已通过网关实时通道创建新会话，App 会话列表里立即可见，两边历史与消息实时互通。想回主会话点左上角 ☰ 切换。",
    );
    return;
  }
  const key = `agent:${settings?.agentId || "main"}:sidebar-${Date.now().toString(36)}`;
  await rememberLocalSession(key, label);
  await switchSession(key, label);
  appendBubble(
    "assistant",
    created?.pairingRequired
      ? "实时通道待配对批准，先用本地会话号创建：发送第一条消息后 App 里可见。批准配对后新建会话将由网关直接建档。批准入口在 ☰ 会话列表里。"
      : `实时通道未连上（${created?.error || "无响应"}），先用本地会话号创建：发送第一条消息后 App 里可见。`,
  );
});

settingsBtn.addEventListener("click", () => {
  settingsDrawer.hidden = !settingsDrawer.hidden;
  if (!settingsDrawer.hidden) void loadSettings();
});
closeDrawerBtn.addEventListener("click", () => {
  settingsDrawer.hidden = true;
});

async function saveSettingsFromForm() {
  const res = await chrome.runtime
    .sendMessage({
      type: "sidebar:saveSettings",
      settings: {
        gatewayUrl: cfgGatewayUrl.value,
        gatewayToken: cfgGatewayToken.value,
        agentId: cfgAgentId.value,
        sessionKey: cfgSessionKey.value,
      },
    })
    .catch(() => null);
  cfgGatewayToken.value = "";
  if (res?.ok) {
    settings = res.settings;
    sessionKey = settings.sessionKey;
    cfgGatewayToken.placeholder = settings.hasGatewayToken
      ? "已保存（留空保持不变）"
      : "未设置，从 OpenClaw 网关配置里复制";
    return true;
  }
  settingsMsg.textContent = res?.error || "保存失败。";
  return false;
}

saveSettingsBtn.addEventListener("click", async () => {
  if (await saveSettingsFromForm()) {
    settingsMsg.textContent = "已保存，正在测试连接…";
    await refreshStatus();
    settingsMsg.textContent = `已保存。当前状态：${statusText.textContent}`;
  }
});

clearTokenBtn.addEventListener("click", async () => {
  const res = await chrome.runtime
    .sendMessage({ type: "sidebar:saveSettings", settings: { clearGatewayToken: true } })
    .catch(() => null);
  if (res?.ok) {
    settings = res.settings;
    cfgGatewayToken.value = "";
    cfgGatewayToken.placeholder = "未设置，从 OpenClaw 网关配置里复制";
    settingsMsg.textContent = "已清除本插件保存的网关令牌。";
    await refreshStatus();
  }
});

probeBtn.addEventListener("click", async () => {
  // Save first: testing must use what is currently typed in the form,
  // not whatever was stored before.
  if (!(await saveSettingsFromForm())) return;
  settingsMsg.textContent = "已保存，正在测试…";
  const res = await chrome.runtime.sendMessage({ type: "sidebar:probe" }).catch(() => null);
  settingsMsg.textContent = res?.probe?.ok
    ? "连接正常。"
    : res?.probe?.error || "连接失败。";
  await refreshStatus();
});

chrome.runtime.onMessage.addListener((msg) => {
  if (msg?.type === "sidebar:prefillPrompt" && typeof msg.text === "string") {
    promptInput.value = msg.text;
    promptInput.focus();
  }
});

chrome.tabs.onActivated.addListener(() => void refreshCurrentTab());
chrome.tabs.onUpdated.addListener((_id, info) => {
  if (info.status === "complete" || info.url) void refreshCurrentTab();
});

function connectEventsPort() {
  const port = chrome.runtime.connect({ name: "openclaw-sidebar-events" });
  port.onMessage.addListener((msg) => {
    if (msg?.type === "wsStatus") renderWsStatus(msg.status);
    if (msg?.type === "gatewayEvent") {
      if (msg.event === "sessions.changed") {
        if (!sessionsDrawer.hidden) void refreshGatewaySessions();
      } else {
        // Realtime transcript/chat event: pull the canonical history.
        void syncHistory();
      }
    }
  });
  port.onDisconnect.addListener(() => setTimeout(connectEventsPort, 2000));
  setInterval(() => {
    try {
      port.postMessage({ type: "ping" });
    } catch {}
  }, 20000);
}

void (async () => {
  await loadSettings();
  await refreshCurrentTab();
  await refreshStatus();
  connectEventsPort();
  await refreshWsStatus();
  await syncHistory();
  // Polling stays as a safety net under the realtime channel.
  setInterval(() => void syncHistory(), 2000);
})();
