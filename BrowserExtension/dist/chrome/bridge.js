(() => {
  "use strict";

  // Top-level frame only — never bridge inside subframes or ad iframes.
  if (window !== window.top) return;

  const api = globalThis.browser ?? globalThis.chrome;
  if (!api?.runtime) return;

  const pageOrigin = window.location.origin;
  if (!pageOrigin || pageOrigin === "null") return;

  const extOrigin = (() => {
    try {
      return new URL(api.runtime.getURL("")).origin;
    } catch {
      return null;
    }
  })();

  // Refuse plain HTTP web pages completely — only HTTPS pages or extension's own test page may connect.
  if (window.location.protocol !== "https:" && (!extOrigin || pageOrigin !== extOrigin)) {
    return;
  }

  const isBrowserNamespace = Boolean(globalThis.browser?.storage?.local);
  const STORAGE_KEY = "prismcamSettings";

  const DEFAULT_CONFIG = Object.freeze({
    enabled: false,
    forceDefault: false,
    port: 8900,
    fps: 30,
    hasToken: false,
    siteAllowed: false,
  });

  let currentConfig = { ...DEFAULT_CONFIG };
  let pagePort = null;
  let streamPort = null;
  let streamingRequested = false;
  let reconnectTimer = null;
  let reconnectAttempts = 0;

  function isOriginAllowed(origin, rawOrigins) {
    const extOrigin = (() => {
      try {
        return new URL(api.runtime.getURL("")).origin;
      } catch {
        return null;
      }
    })();
    if (extOrigin && origin === extOrigin) return true;
    return Array.isArray(rawOrigins) && rawOrigins.includes(origin);
  }

  function sanitizePublicConfig(raw) {
    const src = raw && typeof raw === "object" ? raw : {};
    const parsedPort = Number(src.port);
    const parsedFps = Number(src.fps);
    const hasToken =
      typeof src.hasToken === "boolean"
        ? src.hasToken
        : typeof src.token === "string" && src.token.trim().length > 0;
    const siteAllowed =
      typeof src.siteAllowed === "boolean"
        ? src.siteAllowed
        : isOriginAllowed(pageOrigin, src.allowedOrigins);

    return {
      enabled: typeof src.enabled === "boolean" ? src.enabled : DEFAULT_CONFIG.enabled,
      forceDefault:
        typeof src.forceDefault === "boolean" ? src.forceDefault : DEFAULT_CONFIG.forceDefault,
      port:
        Number.isFinite(parsedPort) && parsedPort >= 1024 && parsedPort <= 65535
          ? Math.round(parsedPort)
          : DEFAULT_CONFIG.port,
      fps:
        Number.isFinite(parsedFps) && parsedFps >= 5 && parsedFps <= 60
          ? Math.round(parsedFps)
          : DEFAULT_CONFIG.fps,
      hasToken,
      siteAllowed,
    };
  }

  function isBridgeActiveForPage() {
    return Boolean(currentConfig.enabled && currentConfig.siteAllowed && currentConfig.hasToken);
  }

  function postToPage(payload) {
    if (!pagePort) return;
    try {
      pagePort.postMessage(payload);
    } catch {
      // Ignore port failures during page teardown.
    }
  }

  async function storageGet(keys) {
    if (!api.storage?.local) return {};
    try {
      if (isBrowserNamespace) {
        return (await api.storage.local.get(keys)) || {};
      }
      return await new Promise((resolve) => {
        try {
          const maybePromise = api.storage.local.get(keys, (items) => {
            if (api.runtime?.lastError) {
              resolve({});
            } else {
              resolve(items || {});
            }
          });
          if (maybePromise && typeof maybePromise.then === "function") {
            maybePromise.then((items) => resolve(items || {})).catch(() => resolve({}));
          }
        } catch {
          resolve({});
        }
      });
    } catch {
      return {};
    }
  }

  async function loadAndPushConfig() {
    const stored = await storageGet([STORAGE_KEY]);
    if (stored && stored[STORAGE_KEY] && typeof stored[STORAGE_KEY] === "object") {
      currentConfig = sanitizePublicConfig(stored[STORAGE_KEY]);
    } else {
      currentConfig = { ...DEFAULT_CONFIG };
    }
    if (!isBridgeActiveForPage()) {
      streamingRequested = false;
      disconnectStreamPort();
    }
    // Only push config over the private MessagePort when this site is explicitly allowed or toggled.
    if (pagePort) {
      postToPage({ type: "config", config: currentConfig });
    }
  }

  function clearReconnectTimer() {
    if (reconnectTimer !== null) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
  }

  function disconnectStreamPort() {
    clearReconnectTimer();
    reconnectAttempts = 0;
    if (streamPort) {
      const oldPort = streamPort;
      streamPort = null;
      try {
        oldPort.disconnect();
      } catch {
        // Ignore already-disconnected port errors.
      }
    }
  }

  function ensureStreamPortConnected() {
    if (!streamingRequested) return;
    if (!isBridgeActiveForPage()) {
      streamingRequested = false;
      disconnectStreamPort();
      return;
    }
    if (streamPort) return;
    if (!api.runtime?.id) {
      streamingRequested = false;
      return;
    }

    clearReconnectTimer();

    try {
      const port = api.runtime.connect({ name: "prismcam-stream" });
      streamPort = port;
      reconnectAttempts = 0;

      port.onMessage.addListener((msg) => {
        if (!msg || typeof msg !== "object") return;

        if (msg.type === "frame" && typeof msg.b64 === "string") {
          if (!isBridgeActiveForPage()) return;
          postToPage({
            type: "frame",
            b64: msg.b64,
            seq: msg.seq ?? null,
          });
        } else if (msg.type === "config" && msg.config) {
          currentConfig = sanitizePublicConfig(msg.config);
          postToPage({ type: "config", config: currentConfig });
          if (!isBridgeActiveForPage()) {
            streamingRequested = false;
            disconnectStreamPort();
          }
        } else if (msg.type === "status") {
          postToPage({
            type: "status",
            online: Boolean(msg.online),
            port: msg.port ?? currentConfig.port,
            reason: msg.reason ?? null,
          });
        }
      });

      port.onDisconnect.addListener(() => {
        if (streamPort === port) {
          streamPort = null;
        }
        if (streamingRequested && isBridgeActiveForPage() && api.runtime?.id) {
          reconnectAttempts = Math.min(reconnectAttempts + 1, 6);
          const backoffMs = Math.min(2000, 250 * reconnectAttempts);
          clearReconnectTimer();
          reconnectTimer = setTimeout(() => {
            reconnectTimer = null;
            if (streamingRequested && isBridgeActiveForPage()) {
              ensureStreamPortConnected();
            }
          }, backoffMs);
        }
      });
    } catch {
      streamPort = null;
    }
  }

  /**
   * Verifies real browser camera permission from the isolated content-script world,
   * where page JavaScript cannot tamper with `Array.prototype` or `MediaDeviceInfo` getters.
   */
  async function hasIsolatedCameraPermission() {
    if (extOrigin && pageOrigin === extOrigin) return true;
    try {
      if (!navigator.mediaDevices || typeof navigator.mediaDevices.enumerateDevices !== "function") {
        return false;
      }
      const devices = await navigator.mediaDevices.enumerateDevices();
      if (!Array.isArray(devices)) return false;
      for (let i = 0; i < devices.length; i += 1) {
        const d = devices[i];
        if (d && d.kind === "videoinput" && typeof d.label === "string" && d.label.trim().length > 0) {
          return true;
        }
      }
      return false;
    } catch {
      return false;
    }
  }

  // One-time document_start private MessageChannel handshake with inject.js.
  // Once bound, the window message listener is removed immediately so page scripts
  // can never spoof commands or intercept video frames via window.postMessage.
  function handleHandshake(event) {
    if (pagePort) return;
    if (document.readyState !== "loading") {
      window.removeEventListener("message", handleHandshake);
      return;
    }
    if (event.source !== window || event.origin !== pageOrigin) return;
    const data = event.data;
    if (!data || typeof data !== "object" || data.__prismcamHandshake !== true) return;
    const transferredPort = event.ports && event.ports[0];
    if (!transferredPort) return;

    pagePort = transferredPort;
    window.removeEventListener("message", handleHandshake);

    pagePort.onmessage = (portEvent) => {
      const msg = portEvent.data;
      if (!msg || typeof msg !== "object") return;

      if (msg.type === "getConfig") {
        postToPage({ type: "config", config: currentConfig });
      } else if (msg.type === "startStream") {
        if (!isBridgeActiveForPage()) {
          postToPage({ type: "status", online: false, reason: "disabled_or_not_allowed" });
          return;
        }
        hasIsolatedCameraPermission().then((granted) => {
          if (!granted || !isBridgeActiveForPage()) {
            streamingRequested = false;
            disconnectStreamPort();
            postToPage({ type: "status", online: false, reason: "camera_permission_required" });
            return;
          }
          streamingRequested = true;
          ensureStreamPortConnected();
        });
      } else if (msg.type === "stopStream") {
        streamingRequested = false;
        disconnectStreamPort();
      }
    };

    postToPage({ type: "config", config: currentConfig });
  }

  window.addEventListener("message", handleHandshake);

  if (api.storage?.onChanged) {
    api.storage.onChanged.addListener((changes, areaName) => {
      if (areaName !== "local") return;
      if (changes[STORAGE_KEY]?.newValue) {
        currentConfig = sanitizePublicConfig(changes[STORAGE_KEY].newValue);
        if (!isBridgeActiveForPage()) {
          streamingRequested = false;
          disconnectStreamPort();
        }
        postToPage({ type: "config", config: currentConfig });
      }
    });
  }

  window.addEventListener("pagehide", () => {
    streamingRequested = false;
    disconnectStreamPort();
    if (pagePort) {
      try {
        pagePort.close();
      } catch {
        // Ignore
      }
      pagePort = null;
    }
  });

  loadAndPushConfig();
})();
