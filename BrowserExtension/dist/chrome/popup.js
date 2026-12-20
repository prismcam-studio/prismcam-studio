(() => {
  "use strict";

  const api = globalThis.browser ?? globalThis.chrome;
  const isBrowserNamespace = Boolean(globalThis.browser?.runtime?.sendMessage);

  const statusPill = document.getElementById("statusPill");
  const statusText = document.getElementById("statusText");
  const previewCanvas = document.getElementById("previewCanvas");
  const previewCtx = previewCanvas.getContext("2d");
  const previewBadge = document.getElementById("previewBadge");
  const previewMeta = document.getElementById("previewMeta");

  const enabledToggle = document.getElementById("enabledToggle");
  const siteAllowRow = document.getElementById("siteAllowRow");
  const siteAllowTitle = document.getElementById("siteAllowTitle");
  const siteAllowDesc = document.getElementById("siteAllowDesc");
  const siteAllowToggle = document.getElementById("siteAllowToggle");
  const forceDefaultToggle = document.getElementById("forceDefaultToggle");
  const tokenInput = document.getElementById("tokenInput");
  const applyTokenBtn = document.getElementById("applyTokenBtn");
  const portInput = document.getElementById("portInput");
  const applyPortBtn = document.getElementById("applyPortBtn");
  const saveFeedback = document.getElementById("saveFeedback");
  const openTestBtn = document.getElementById("openTestBtn");

  let currentSettings = {
    enabled: false,
    forceDefault: false,
    port: 8900,
    fps: 30,
    token: "",
    allowedOrigins: [],
  };

  let activeTabOrigin = null;
  let portDirty = false;
  let tokenDirty = false;
  let lastPreviewSeq = null;
  let hasDrawnFrame = false;
  let pollTimer = null;
  let isPolling = false;
  let feedbackTimer = null;

  // MARK: - Cross-Browser Helpers

  function sendRuntimeMessage(message) {
    if (!api?.runtime?.sendMessage) {
      return Promise.resolve({ ok: false, error: "Runtime unavailable" });
    }
    if (isBrowserNamespace) {
      return api.runtime.sendMessage(message).catch((err) => ({
        ok: false,
        error: err?.message || "Message failed",
      }));
    }
    return new Promise((resolve) => {
      try {
        const result = api.runtime.sendMessage(message, (response) => {
          if (api.runtime?.lastError) {
            resolve({ ok: false, error: api.runtime.lastError.message });
          } else {
            resolve(response || { ok: false });
          }
        });
        if (result && typeof result.then === "function") {
          result.then(resolve).catch((err) => resolve({ ok: false, error: err?.message }));
        }
      } catch (err) {
        resolve({ ok: false, error: err?.message || "Message failed" });
      }
    });
  }

  async function detectActiveTabOrigin() {
    if (!api?.tabs?.query) return null;
    try {
      const tabs = isBrowserNamespace
        ? await api.tabs.query({ active: true, currentWindow: true })
        : await new Promise((resolve) => {
            api.tabs.query({ active: true, currentWindow: true }, (res) => resolve(res || []));
          });
      const url = tabs?.[0]?.url;
      if (!url) return null;
      const parsed = new URL(url);
      if (parsed.protocol === "http:" || parsed.protocol === "https:") {
        return parsed.origin;
      }
      return null;
    } catch {
      return null;
    }
  }

  // MARK: - Preview Canvas Rendering

  function drawStandbyPreview(title, subtitle) {
    const w = previewCanvas.width;
    const h = previewCanvas.height;

    const grad = previewCtx.createLinearGradient(0, 0, w, h);
    grad.addColorStop(0, "#0b0f19");
    grad.addColorStop(1, "#111827");
    previewCtx.fillStyle = grad;
    previewCtx.fillRect(0, 0, w, h);

    const cx = w / 2;
    const cy = h / 2 - 22;
    previewCtx.save();
    previewCtx.beginPath();
    previewCtx.moveTo(cx, cy - 26);
    previewCtx.lineTo(cx + 24, cy + 16);
    previewCtx.lineTo(cx - 24, cy + 16);
    previewCtx.closePath();
    previewCtx.strokeStyle = "rgba(129, 140, 248, 0.7)";
    previewCtx.lineWidth = 3;
    previewCtx.lineJoin = "round";
    previewCtx.stroke();
    previewCtx.restore();

    previewCtx.textAlign = "center";
    previewCtx.textBaseline = "middle";
    previewCtx.fillStyle = "#e2e8f0";
    previewCtx.font = "600 18px -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif";
    previewCtx.fillText(title, cx, cy + 44);

    previewCtx.fillStyle = "#64748b";
    previewCtx.font = "500 13px -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif";
    previewCtx.fillText(subtitle, cx, cy + 68);
  }

  function base64ToUint8Array(b64) {
    const bin = atob(b64);
    const len = bin.length;
    const bytes = new Uint8Array(len);
    for (let i = 0; i < len; i++) {
      bytes[i] = bin.charCodeAt(i);
    }
    return bytes;
  }

  async function renderPreviewBase64(b64) {
    let bitmap = null;
    try {
      const bytes = base64ToUint8Array(b64);
      const blob = new Blob([bytes], { type: "image/jpeg" });
      bitmap = await createImageBitmap(blob);

      const dstW = previewCanvas.width;
      const dstH = previewCanvas.height;
      const srcW = bitmap.width;
      const srcH = bitmap.height;

      previewCtx.fillStyle = "#07090f";
      previewCtx.fillRect(0, 0, dstW, dstH);

      const scale = Math.min(dstW / srcW, dstH / srcH);
      const drawW = srcW * scale;
      const drawH = srcH * scale;
      const dx = (dstW - drawW) / 2;
      const dy = (dstH - drawH) / 2;
      previewCtx.drawImage(bitmap, dx, dy, drawW, drawH);
      hasDrawnFrame = true;
    } catch {
      // Keep last good preview if single frame decode fails
    } finally {
      if (bitmap && typeof bitmap.close === "function") {
        bitmap.close();
      }
    }
  }

  // MARK: - UI State Updates

  function showFeedback(text, isError = false) {
    saveFeedback.textContent = text;
    saveFeedback.classList.toggle("error", isError);
    if (feedbackTimer) clearTimeout(feedbackTimer);
    feedbackTimer = setTimeout(() => {
      saveFeedback.textContent = "";
      saveFeedback.classList.remove("error");
    }, 2600);
  }

  function updateSiteAllowUI() {
    if (!activeTabOrigin) {
      siteAllowToggle.disabled = true;
      siteAllowToggle.checked = false;
      siteAllowTitle.textContent = "Allow on This Website";
      siteAllowDesc.textContent = "Open an http/https site to manage per-site access";
      siteAllowRow.style.opacity = "0.55";
      return;
    }
    siteAllowToggle.disabled = false;
    siteAllowRow.style.opacity = "1";
    const host = new URL(activeTabOrigin).host;
    const allowed = Array.isArray(currentSettings.allowedOrigins) &&
      currentSettings.allowedOrigins.includes(activeTabOrigin);
    siteAllowToggle.checked = allowed;
    siteAllowTitle.textContent = `Allow on ${host}`;
    siteAllowDesc.textContent = allowed
      ? "PrismCam is permitted on this origin (requires camera prompt)"
      : "Blocked on this site — toggle on to allow";
  }

  function applySettingsToControls(settings) {
    if (!settings) return;
    currentSettings = { ...currentSettings, ...settings };
    enabledToggle.checked = Boolean(currentSettings.enabled);
    forceDefaultToggle.checked = Boolean(currentSettings.forceDefault);
    if (!portDirty && document.activeElement !== portInput) {
      portInput.value = String(currentSettings.port);
    }
    if (!tokenDirty && document.activeElement !== tokenInput) {
      tokenInput.value = currentSettings.token || "";
    }
    updateSiteAllowUI();
  }

  function updateStatusUI(resp) {
    const port = resp?.settings?.port ?? currentSettings.port;
    const online = Boolean(resp?.online);
    const activeStreams = Number(resp?.activeStreams || 0);

    statusPill.classList.remove("status-checking", "status-online", "status-offline");

    if (online) {
      statusPill.classList.add("status-online");
      statusText.textContent = `Connected · Port ${port}`;
      const streamTag = activeStreams > 0 ? ` · ${activeStreams} active` : "";
      previewMeta.textContent = `127.0.0.1:${port}${streamTag}`;
    } else if (resp?.authRequired) {
      statusPill.classList.add("status-offline");
      statusText.textContent = currentSettings.token
        ? "Invalid Token — Copy From PrismCam Studio"
        : "Paste Access Token Below to Connect";
      previewMeta.textContent = `127.0.0.1:${port} · locked`;
      previewBadge.classList.add("hidden");
      lastPreviewSeq = null;
      hasDrawnFrame = false;
      drawStandbyPreview("Access Token Required", "Copy token from PrismCam Studio → Output");
    } else {
      statusPill.classList.add("status-offline");
      statusText.textContent = "Local Feed Off — Enable in PrismCam Studio";
      previewMeta.textContent = `127.0.0.1:${port} · offline`;
      previewBadge.classList.add("hidden");
      lastPreviewSeq = null;
      hasDrawnFrame = false;
      drawStandbyPreview("Local Feed Offline", `Enable Local Feed in PrismCam on port ${port}`);
    }
  }

  async function refreshStatus() {
    if (isPolling) return;
    isPolling = true;

    try {
      const resp = await sendRuntimeMessage({ type: "getStatus" });
      if (resp?.settings) {
        applySettingsToControls(resp.settings);
      }
      updateStatusUI(resp);

      if (resp?.online) {
        if (resp.previewB64) {
          previewBadge.classList.remove("hidden");
          if (resp.previewSeq === null || resp.previewSeq !== lastPreviewSeq || !hasDrawnFrame) {
            lastPreviewSeq = resp.previewSeq;
            await renderPreviewBase64(resp.previewB64);
          }
        } else if (!hasDrawnFrame) {
          previewBadge.classList.add("hidden");
          drawStandbyPreview("Connected to PrismCam Studio", "Waiting for first video frame…");
        }
      }
    } finally {
      isPolling = false;
    }
  }

  async function savePartialSettings(partial, feedbackMessage) {
    const resp = await sendRuntimeMessage({
      type: "updateSettings",
      settings: partial,
    });
    if (resp?.ok && resp.settings) {
      applySettingsToControls(resp.settings);
      if (feedbackMessage) {
        showFeedback(feedbackMessage, false);
      }
      await refreshStatus();
    } else {
      showFeedback(resp?.error || "Failed to save settings", true);
    }
  }

  // MARK: - Event Listeners

  enabledToggle.addEventListener("change", () => {
    savePartialSettings(
      { enabled: enabledToggle.checked },
      enabledToggle.checked ? "Virtual camera bridge enabled" : "Virtual camera bridge disabled"
    );
  });

  siteAllowToggle.addEventListener("change", () => {
    if (!activeTabOrigin) return;
    const existing = Array.isArray(currentSettings.allowedOrigins)
      ? currentSettings.allowedOrigins.slice()
      : [];
    const nextOrigins = siteAllowToggle.checked
      ? Array.from(new Set([...existing, activeTabOrigin]))
      : existing.filter((o) => o !== activeTabOrigin);
    const host = new URL(activeTabOrigin).host;
    savePartialSettings(
      { allowedOrigins: nextOrigins },
      siteAllowToggle.checked ? `Allowed on ${host}` : `Removed ${host}`
    );
  });

  forceDefaultToggle.addEventListener("change", () => {
    savePartialSettings(
      { forceDefault: forceDefaultToggle.checked },
      forceDefaultToggle.checked ? "Default camera on allowed sites" : "Default camera override off"
    );
  });

  tokenInput.addEventListener("input", () => {
    tokenDirty = true;
  });

  async function handleApplyToken() {
    const cleaned = tokenInput.value.trim();
    tokenDirty = false;
    lastPreviewSeq = null;
    hasDrawnFrame = false;
    await savePartialSettings(
      { token: cleaned },
      cleaned ? "Access token saved" : "Access token cleared"
    );
  }

  applyTokenBtn.addEventListener("click", handleApplyToken);
  tokenInput.addEventListener("keydown", (event) => {
    if (event.key === "Enter") {
      event.preventDefault();
      handleApplyToken();
    }
  });

  portInput.addEventListener("input", () => {
    portDirty = true;
  });

  async function handleApplyPort() {
    const raw = Number(portInput.value);
    if (!Number.isInteger(raw) || raw < 1024 || raw > 65535) {
      showFeedback("Port must be between 1024 and 65535", true);
      portInput.focus();
      return;
    }
    portDirty = false;
    lastPreviewSeq = null;
    hasDrawnFrame = false;
    await savePartialSettings({ port: raw }, `Saved · Listening on port ${raw}`);
  }

  applyPortBtn.addEventListener("click", handleApplyPort);
  portInput.addEventListener("keydown", (event) => {
    if (event.key === "Enter") {
      event.preventDefault();
      handleApplyPort();
    }
  });

  openTestBtn.addEventListener("click", () => {
    const testUrl = api.runtime.getURL("test.html");
    if (api.tabs?.create) {
      try {
        const res = api.tabs.create({ url: testUrl });
        if (res && typeof res.catch === "function") {
          res.catch(() => window.open(testUrl, "_blank"));
        }
      } catch {
        window.open(testUrl, "_blank");
      }
    } else {
      window.open(testUrl, "_blank");
    }
  });

  // MARK: - Startup

  drawStandbyPreview("Checking PrismCam…", `127.0.0.1:${currentSettings.port}`);

  async function init() {
    activeTabOrigin = await detectActiveTabOrigin();
    updateSiteAllowUI();
    async function schedulePollLoop() {
      await refreshStatus();
      pollTimer = setTimeout(schedulePollLoop, 600);
    }
    schedulePollLoop();
  }

  init();

  window.addEventListener("unload", () => {
    if (pollTimer !== null) {
      clearTimeout(pollTimer);
      pollTimer = null;
    }
  });
})();
