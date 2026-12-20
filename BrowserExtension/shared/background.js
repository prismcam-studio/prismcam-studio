(() => {
  "use strict";

  const api = globalThis.browser ?? globalThis.chrome;
  const isBrowserNamespace = Boolean(globalThis.browser?.storage?.local);

  const DEFAULT_SETTINGS = Object.freeze({
    enabled: false,
    forceDefault: false,
    port: 8900,
    fps: 30,
    token: "",
    allowedOrigins: [],
  });

  const STORAGE_KEY = "prismcamSettings";

  /** @type {{ enabled: boolean, forceDefault: boolean, port: number, fps: number, token: string, allowedOrigins: string[] }} */
  let settings = { ...DEFAULT_SETTINGS, allowedOrigins: [] };
  let settingsLoaded = false;

  /**
   * Active content-script stream ports mapped to the last frame sequence sent to each port.
   * @type {Map<chrome.runtime.Port, { lastSeq: string | null, origin: string }>}
   */
  const activePorts = new Map();

  let pollLoopRunning = false;
  let pollGeneration = 0;

  let lastFrameSeq = null;
  let lastFrameB64 = null;
  let lastFrameTimestamp = 0;
  let serverOnline = false;

  // MARK: - Helpers

  function normalizeOrigin(raw) {
    if (typeof raw !== "string") return null;
    try {
      const parsed = new URL(raw);
      // Only allow HTTPS web origins (never plain HTTP, where active MITM or missing mediaDevices breaks isolation)
      if (parsed.protocol === "https:") {
        return parsed.origin;
      }
      return null;
    } catch {
      return null;
    }
  }

  function isOriginAllowed(origin, cfg) {
    if (!origin || typeof origin !== "string") return false;
    const extOrigin = (() => {
      try {
        return new URL(api.runtime.getURL("")).origin;
      } catch {
        return null;
      }
    })();
    if (extOrigin && origin === extOrigin) return true;
    return Array.isArray(cfg.allowedOrigins) && cfg.allowedOrigins.includes(origin);
  }

  function sanitizeSettings(raw) {
    const src = raw && typeof raw === "object" ? raw : {};
    const parsedPort = Number(src.port);
    const parsedFps = Number(src.fps);
    const cleanToken = typeof src.token === "string" ? src.token.trim().slice(0, 128) : "";
    const rawOrigins = Array.isArray(src.allowedOrigins) ? src.allowedOrigins : [];
    const uniqueOrigins = Array.from(
      new Set(rawOrigins.map(normalizeOrigin).filter(Boolean))
    ).slice(0, 100);

    return {
      enabled: typeof src.enabled === "boolean" ? src.enabled : DEFAULT_SETTINGS.enabled,
      forceDefault:
        typeof src.forceDefault === "boolean" ? src.forceDefault : DEFAULT_SETTINGS.forceDefault,
      port:
        Number.isFinite(parsedPort) && parsedPort >= 1024 && parsedPort <= 65535
          ? Math.round(parsedPort)
          : DEFAULT_SETTINGS.port,
      fps:
        Number.isFinite(parsedFps) && parsedFps >= 5 && parsedFps <= 60
          ? Math.round(parsedFps)
          : DEFAULT_SETTINGS.fps,
      token: cleanToken,
      allowedOrigins: uniqueOrigins,
    };
  }

  function publicConfigForOrigin(cfg, origin) {
    return {
      enabled: Boolean(cfg.enabled),
      forceDefault: Boolean(cfg.forceDefault),
      port: cfg.port,
      fps: cfg.fps,
      hasToken: cfg.token.length > 0,
      siteAllowed: isOriginAllowed(origin, cfg),
    };
  }

  // MARK: - Cross-Browser Storage Helpers

  async function storageGet(key) {
    try {
      if (isBrowserNamespace) {
        return (await api.storage.local.get(key)) || {};
      }
      return await new Promise((resolve) => {
        try {
          const result = api.storage.local.get(key, (items) => {
            if (api.runtime?.lastError) {
              resolve({});
            } else {
              resolve(items || {});
            }
          });
          if (result && typeof result.then === "function") {
            result.then((items) => resolve(items || {})).catch(() => resolve({}));
          }
        } catch {
          resolve({});
        }
      });
    } catch {
      return {};
    }
  }

  async function storageSet(data) {
    try {
      if (isBrowserNamespace) {
        await api.storage.local.set(data);
        return;
      }
      await new Promise((resolve) => {
        try {
          const result = api.storage.local.set(data, () => resolve());
          if (result && typeof result.then === "function") {
            result.then(() => resolve()).catch(() => resolve());
          }
        } catch {
          resolve();
        }
      });
    } catch {
      // Ignore storage write errors when browser storage is temporarily unavailable.
    }
  }

  async function ensureSettingsLoaded() {
    if (settingsLoaded) return settings;
    const stored = await storageGet([STORAGE_KEY]);
    if (stored && stored[STORAGE_KEY] && typeof stored[STORAGE_KEY] === "object") {
      settings = sanitizeSettings(stored[STORAGE_KEY]);
    } else {
      settings = sanitizeSettings(DEFAULT_SETTINGS);
      await storageSet({ [STORAGE_KEY]: settings });
    }
    settingsLoaded = true;
    return settings;
  }

  const settingsReady = ensureSettingsLoaded();

  // MARK: - Chunked Base64 Encoding

  function arrayBufferToBase64(buffer) {
    const bytes = new Uint8Array(buffer);
    const chunkSize = 0x4000;
    const chunks = [];
    for (let offset = 0; offset < bytes.length; offset += chunkSize) {
      const slice = bytes.subarray(offset, offset + chunkSize);
      chunks.push(String.fromCharCode.apply(null, slice));
    }
    return btoa(chunks.join(""));
  }

  // MARK: - Authenticated Localhost Fetch Helpers

  async function fetchWithTimeout(url, token, timeoutMs = 1500) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const headers = {};
      if (token) {
        headers["X-PrismCam-Token"] = token;
      }
      return await fetch(url, {
        method: "GET",
        cache: "no-store",
        headers,
        signal: controller.signal,
      });
    } finally {
      clearTimeout(timer);
    }
  }

  function delay(ms) {
    return new Promise((resolve) => setTimeout(resolve, ms));
  }

  function safePostMessage(port, message) {
    try {
      port.postMessage(message);
      return true;
    } catch {
      activePorts.delete(port);
      return false;
    }
  }

  function broadcastToActivePorts(message) {
    for (const port of Array.from(activePorts.keys())) {
      safePostMessage(port, message);
    }
  }

  function pruneDisallowedPorts() {
    for (const [port, info] of Array.from(activePorts.entries())) {
      if (!settings.enabled || !settings.token || !isOriginAllowed(info.origin, settings)) {
        activePorts.delete(port);
        try {
          port.disconnect();
        } catch {
          // Ignore disconnect errors.
        }
      } else {
        safePostMessage(port, {
          type: "config",
          config: publicConfigForOrigin(settings, info.origin),
        });
      }
    }
    stopPollingIfIdle();
  }

  // MARK: - Non-Overlapping Frame Polling Loop

  function startPollingIfNeeded() {
    if (pollLoopRunning || activePorts.size === 0) return;
    pollLoopRunning = true;
    const myGeneration = ++pollGeneration;
    runPollLoop(myGeneration);
  }

  function stopPollingIfIdle() {
    if (activePorts.size === 0) {
      pollGeneration += 1;
      pollLoopRunning = false;
    }
  }

  async function runPollLoop(generation) {
    await settingsReady;

    try {
      while (generation === pollGeneration && activePorts.size > 0) {
        const tickStart = performance.now();
        const currentPort = settings.port;
        const currentToken = settings.token;
        const targetFps = Math.max(5, Math.min(60, settings.fps || 30));
        const frameIntervalMs = 1000 / targetFps;

        if (!settings.enabled || !currentToken) {
          await delay(300);
          continue;
        }

        const frameUrl = `http://127.0.0.1:${currentPort}/frame.jpg`;

        try {
          const response = await fetchWithTimeout(frameUrl, currentToken, 1500);
          if (generation !== pollGeneration || activePorts.size === 0) break;

          if (response.ok) {
            const seqHeader = response.headers.get("X-Frame-Seq");
            const seq = seqHeader !== null && seqHeader !== "" ? String(seqHeader) : null;

            if (!serverOnline) {
              serverOnline = true;
              broadcastToActivePorts({ type: "status", online: true, port: currentPort });
            }

            const isDuplicate = seq !== null && seq === lastFrameSeq && lastFrameB64 !== null;

            if (isDuplicate) {
              try {
                await response.body?.cancel();
              } catch {
                // Ignore stream cancel errors.
              }
              for (const [port, info] of Array.from(activePorts.entries())) {
                if (info.lastSeq !== seq) {
                  if (safePostMessage(port, { type: "frame", b64: lastFrameB64, seq })) {
                    info.lastSeq = seq;
                  }
                }
              }
            } else {
              const buffer = await response.arrayBuffer();
              if (generation !== pollGeneration || activePorts.size === 0) break;

              if (buffer.byteLength > 0) {
                const b64 = arrayBufferToBase64(buffer);
                const effectiveSeq = seq ?? String(Date.now());
                lastFrameSeq = seq;
                lastFrameB64 = b64;
                lastFrameTimestamp = Date.now();

                const payload = { type: "frame", b64, seq: effectiveSeq };
                for (const [port, info] of Array.from(activePorts.entries())) {
                  if (safePostMessage(port, payload)) {
                    info.lastSeq = seq;
                  }
                }
              }
            }

            const elapsed = performance.now() - tickStart;
            const sleepMs = Math.max(1, Math.round(frameIntervalMs - elapsed));
            await delay(sleepMs);
          } else {
            try {
              await response.body?.cancel();
            } catch {
              // Ignore
            }
            if (serverOnline) {
              serverOnline = false;
              broadcastToActivePorts({
                type: "status",
                online: false,
                port: currentPort,
                reason: `HTTP ${response.status}`,
              });
            }
            await delay(response.status === 401 ? 1000 : 300);
          }
        } catch {
          if (generation !== pollGeneration || activePorts.size === 0) break;
          if (serverOnline) {
            serverOnline = false;
            broadcastToActivePorts({
              type: "status",
              online: false,
              port: currentPort,
              reason: "offline",
            });
          }
          await delay(500);
        }
      }
    } finally {
      if (generation === pollGeneration) {
        pollLoopRunning = false;
        if (activePorts.size > 0) {
          startPollingIfNeeded();
        }
      }
    }
  }

  // MARK: - Port Lifecycle (Top-Level Allowed Frames Only)

  api.runtime.onConnect.addListener((port) => {
    if (port.name !== "prismcam-stream") return;
    if (port.sender?.id && api.runtime?.id && port.sender.id !== api.runtime.id) {
      try { port.disconnect(); } catch { /* ignore */ }
      return;
    }

    // Never allow subframes / ad iframes to open stream ports.
    if (typeof port.sender?.frameId === "number" && port.sender.frameId !== 0) {
      try {
        port.disconnect();
      } catch {
        // Ignore
      }
      return;
    }

    const senderUrl = port.sender?.url || "";
    const senderOrigin = (() => {
      try {
        return new URL(senderUrl).origin;
      } catch {
        return "";
      }
    })();

    settingsReady.then(() => {
      const cfg = settings;
      if (!cfg.enabled || !cfg.token || !isOriginAllowed(senderOrigin, cfg)) {
        try {
          port.disconnect();
        } catch {
          // Ignore
        }
        return;
      }

      activePorts.set(port, { lastSeq: null, origin: senderOrigin });

      port.onDisconnect.addListener(() => {
        activePorts.delete(port);
        stopPollingIfIdle();
      });

      port.onMessage.addListener((msg) => {
        if (msg && msg.type === "ping") {
          safePostMessage(port, { type: "pong" });
        }
      });

      safePostMessage(port, {
        type: "config",
        config: publicConfigForOrigin(cfg, senderOrigin),
      });

      if (lastFrameB64 && Date.now() - lastFrameTimestamp < 1500) {
        if (
          safePostMessage(port, {
            type: "frame",
            b64: lastFrameB64,
            seq: lastFrameSeq ?? String(lastFrameTimestamp),
          })
        ) {
          const info = activePorts.get(port);
          if (info) info.lastSeq = lastFrameSeq;
        }
      }
      startPollingIfNeeded();
    });
  });

  // MARK: - Popup & Control Messages

  async function handleGetStatus() {
    await settingsReady;
    const cfg = { ...settings, allowedOrigins: settings.allowedOrigins.slice() };
    const baseUrl = `http://127.0.0.1:${cfg.port}`;

    if (!cfg.token) {
      return {
        ok: true,
        online: false,
        authRequired: true,
        status: null,
        previewB64: null,
        previewSeq: null,
        settings: cfg,
        activeStreams: activePorts.size,
        error: "Access token required",
      };
    }

    try {
      const statusResp = await fetchWithTimeout(`${baseUrl}/status`, cfg.token, 1200);
      if (statusResp.status === 401) {
        return {
          ok: true,
          online: false,
          authRequired: true,
          status: null,
          previewB64: null,
          previewSeq: null,
          settings: cfg,
          activeStreams: activePorts.size,
          error: "Invalid access token",
        };
      }
      if (!statusResp.ok) {
        return {
          ok: true,
          online: false,
          authRequired: false,
          status: null,
          previewB64: null,
          previewSeq: null,
          settings: cfg,
          activeStreams: activePorts.size,
          error: `HTTP ${statusResp.status}`,
        };
      }

      const statusData = await statusResp.json();
      const isRunning = statusData?.running !== false;

      let previewB64 = null;
      let previewSeq = null;

      if (isRunning) {
        if (lastFrameB64 && Date.now() - lastFrameTimestamp < 150 && activePorts.size > 0) {
          previewB64 = lastFrameB64;
          previewSeq = lastFrameSeq;
        } else {
          try {
            const frameResp = await fetchWithTimeout(`${baseUrl}/frame.jpg`, cfg.token, 1200);
            if (frameResp.ok) {
              const buf = await frameResp.arrayBuffer();
              if (buf.byteLength > 0) {
                previewB64 = arrayBufferToBase64(buf);
                previewSeq = frameResp.headers.get("X-Frame-Seq");
              }
            }
          } catch {
            // Preview frame unavailable while camera warms up.
          }
        }
      }

      return {
        ok: true,
        online: isRunning,
        authRequired: false,
        status: statusData,
        previewB64,
        previewSeq,
        settings: cfg,
        activeStreams: activePorts.size,
      };
    } catch (err) {
      return {
        ok: true,
        online: false,
        authRequired: false,
        status: null,
        previewB64: null,
        previewSeq: null,
        settings: cfg,
        activeStreams: activePorts.size,
        error: err?.message || "Connection refused",
      };
    }
  }

  async function handleUpdateSettings(partial) {
    await settingsReady;
    const prev = settings;
    const next = sanitizeSettings({ ...prev, ...(partial || {}) });
    const connectionChanged = next.port !== prev.port || next.token !== prev.token;

    settings = next;
    if (connectionChanged) {
      lastFrameSeq = null;
      lastFrameB64 = null;
      lastFrameTimestamp = 0;
      serverOnline = false;
    }

    await storageSet({ [STORAGE_KEY]: next });
    pruneDisallowedPorts();

    return { ok: true, settings: next };
  }

  function isTrustedExtensionPage(sender) {
    if (!sender || (api.runtime?.id && sender.id !== api.runtime.id)) return false;
    if (sender.tab) return false;
    const url = sender.url || "";
    try {
      const extPrefix = api.runtime.getURL("");
      return url.startsWith(extPrefix);
    } catch {
      return false;
    }
  }

  api.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (!message || typeof message !== "object") return false;
    if (api.runtime?.id && sender?.id !== api.runtime.id) return false;

    const fromExtensionUI = isTrustedExtensionPage(sender);

    if (message.type === "getStatus") {
      if (!fromExtensionUI) {
        sendResponse({ ok: false, error: "Unauthorized caller" });
        return false;
      }
      handleGetStatus()
        .then((res) => sendResponse(res))
        .catch((err) =>
          sendResponse({
            ok: false,
            online: false,
            error: err?.message || "Failed to fetch status",
            settings,
          })
        );
      return true;
    }

    if (message.type === "updateSettings") {
      if (!fromExtensionUI) {
        sendResponse({ ok: false, error: "Unauthorized caller" });
        return false;
      }
      handleUpdateSettings(message.settings)
        .then((res) => sendResponse(res))
        .catch((err) =>
          sendResponse({
            ok: false,
            error: err?.message || "Failed to update settings",
            settings,
          })
        );
      return true;
    }

    if (message.type === "getSettings") {
      settingsReady
        .then(() => {
          if (fromExtensionUI) {
            sendResponse({ ok: true, settings: { ...settings, allowedOrigins: settings.allowedOrigins.slice() } });
          } else {
            const origin = (() => {
              try { return new URL(sender?.url || "").origin; } catch { return ""; }
            })();
            sendResponse({ ok: true, settings: publicConfigForOrigin(settings, origin) });
          }
        })
        .catch(() => sendResponse({ ok: true, settings: publicConfigForOrigin(DEFAULT_SETTINGS, "") }));
      return true;
    }

    return false;
  });

  if (api.storage?.onChanged) {
    api.storage.onChanged.addListener((changes, areaName) => {
      if (areaName !== "local") return;
      if (changes[STORAGE_KEY]?.newValue) {
        const next = sanitizeSettings(changes[STORAGE_KEY].newValue);
        if (next.port !== settings.port || next.token !== settings.token) {
          lastFrameSeq = null;
          lastFrameB64 = null;
          lastFrameTimestamp = 0;
        }
        settings = next;
        settingsLoaded = true;
        pruneDisallowedPorts();
      }
    });
  }
})();
