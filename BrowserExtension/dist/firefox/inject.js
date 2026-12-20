(() => {
  "use strict";

  // Top-level frame only — never inject into subframes or ad iframes.
  if (window !== window.top) return;

  const mediaDevices = navigator?.mediaDevices;
  if (!mediaDevices) return;

  const pageOrigin = window.location.origin;
  if (!pageOrigin || pageOrigin === "null") return;

  const isExtensionTestPage =
    window.location.protocol === "chrome-extension:" ||
    window.location.protocol === "moz-extension:";

  const VIRTUAL_DEVICE_ID = "prismcam-studio-virtual-camera";
  const VIRTUAL_GROUP_ID = "prismcam-studio-group";
  const VIRTUAL_LABEL = "PrismCam Studio Virtual Camera";

  const MIN_WIDTH = 320;
  const MAX_WIDTH = 3840;
  const MIN_HEIGHT = 180;
  const MAX_HEIGHT = 2160;
  const DEFAULT_WIDTH = 1280;
  const DEFAULT_HEIGHT = 720;

  // Defaults OFF until bridge.js confirms enabled + siteAllowed + valid token configured.
  let config = {
    enabled: false,
    forceDefault: false,
    port: 8900,
    fps: 30,
    hasToken: false,
    siteAllowed: false,
  };

  let cameraPermissionGranted = isExtensionTestPage;

  const activeSessions = new Set();
  let totalActiveTracks = 0;
  let lastFrameReceivedAt = 0;
  let standbyTimer = null;

  let pendingFrameB64 = null;
  let isDecodingFrame = false;

  // Establish a private MessageChannel to bridge.js at document_start before page scripts run.
  // No frames or commands ever use window.postMessage("*", ...).
  let bridgePort = null;
  try {
    const channel = new MessageChannel();
    bridgePort = channel.port1;
    bridgePort.onmessage = (event) => handleBridgeMessage(event.data);
    window.postMessage({ __prismcamHandshake: true }, pageOrigin, [channel.port2]);
  } catch {
    return;
  }

  function isActiveForPage() {
    return Boolean(config.enabled && config.siteAllowed && config.hasToken);
  }

  function postToBridge(payload) {
    if (!bridgePort) return;
    try {
      bridgePort.postMessage(payload);
    } catch {
      // Ignore port errors during teardown.
    }
  }

  function sanitizeConfig(raw) {
    const src = raw && typeof raw === "object" ? raw : {};
    const parsedPort = Number(src.port);
    const parsedFps = Number(src.fps);
    return {
      enabled: typeof src.enabled === "boolean" ? src.enabled : false,
      forceDefault: typeof src.forceDefault === "boolean" ? src.forceDefault : false,
      port:
        Number.isFinite(parsedPort) && parsedPort >= 1024 && parsedPort <= 65535
          ? Math.round(parsedPort)
          : 8900,
      fps:
        Number.isFinite(parsedFps) && parsedFps >= 5 && parsedFps <= 60
          ? Math.round(parsedFps)
          : 30,
      hasToken: Boolean(src.hasToken),
      siteAllowed: Boolean(src.siteAllowed),
    };
  }

  function dispatchDeviceChange() {
    try {
      if (typeof mediaDevices.dispatchEvent === "function") {
        mediaDevices.dispatchEvent(new Event("devicechange"));
      }
    } catch {
      // Ignore if browser restricts synthetic devicechange events.
    }
  }

  // MARK: - Standby Card Renderer

  function drawStandbyCard(session) {
    const { ctx, width, height } = session;
    if (!ctx) return;

    const scale = Math.min(width / 1280, height / 720);
    const cx = width / 2;
    const cy = height / 2;

    const bgGrad = ctx.createLinearGradient(0, 0, width, height);
    bgGrad.addColorStop(0, "#0b0e17");
    bgGrad.addColorStop(0.5, "#111626");
    bgGrad.addColorStop(1, "#090c14");
    ctx.fillStyle = bgGrad;
    ctx.fillRect(0, 0, width, height);

    const glow = ctx.createRadialGradient(cx, cy - 28 * scale, 10 * scale, cx, cy, 420 * scale);
    glow.addColorStop(0, "rgba(99, 102, 241, 0.22)");
    glow.addColorStop(0.45, "rgba(56, 189, 248, 0.09)");
    glow.addColorStop(1, "rgba(0, 0, 0, 0)");
    ctx.fillStyle = glow;
    ctx.fillRect(0, 0, width, height);

    const pad = Math.max(12, Math.round(28 * scale));
    ctx.strokeStyle = "rgba(148, 163, 184, 0.14)";
    ctx.lineWidth = Math.max(1, 2 * scale);
    ctx.strokeRect(pad, pad, width - pad * 2, height - pad * 2);

    const prismSize = Math.max(24, 52 * scale);
    const prismCy = cy - 72 * scale;
    ctx.save();
    ctx.beginPath();
    ctx.moveTo(cx, prismCy - prismSize);
    ctx.lineTo(cx + prismSize * 0.92, prismCy + prismSize * 0.62);
    ctx.lineTo(cx - prismSize * 0.92, prismCy + prismSize * 0.62);
    ctx.closePath();
    const prismGrad = ctx.createLinearGradient(
      cx - prismSize,
      prismCy - prismSize,
      cx + prismSize,
      prismCy + prismSize
    );
    prismGrad.addColorStop(0, "#818cf8");
    prismGrad.addColorStop(0.5, "#38bdf8");
    prismGrad.addColorStop(1, "#34d399");
    ctx.strokeStyle = prismGrad;
    ctx.lineWidth = Math.max(2, 4 * scale);
    ctx.lineJoin = "round";
    ctx.stroke();
    ctx.restore();

    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillStyle = "#f8fafc";
    ctx.font = `600 ${Math.max(18, Math.round(40 * scale))}px -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif`;
    ctx.fillText("PrismCam Studio", cx, cy + 16 * scale);

    const dots = ".".repeat((session.standbyPhase % 3) + 1);
    ctx.fillStyle = "#94a3b8";
    ctx.font = `500 ${Math.max(12, Math.round(22 * scale))}px -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif`;
    ctx.fillText(`Waiting for Authenticated Feed on Port ${config.port}${dots}`, cx, cy + 62 * scale);

    session.standbyPhase = (session.standbyPhase + 1) % 3;
  }

  function ensureStandbyHeartbeat() {
    if (standbyTimer !== null) return;
    standbyTimer = setInterval(() => {
      if (activeSessions.size === 0) {
        clearInterval(standbyTimer);
        standbyTimer = null;
        return;
      }
      if (Date.now() - lastFrameReceivedAt > 2500) {
        for (const session of activeSessions) {
          drawStandbyCard(session);
        }
      }
    }, 1000);
  }

  function stopStandbyHeartbeatIfIdle() {
    if (activeSessions.size === 0 && standbyTimer !== null) {
      clearInterval(standbyTimer);
      standbyTimer = null;
    }
  }

  // MARK: - Frame Decoding

  function base64ToUint8Array(b64) {
    const binary = atob(b64);
    const length = binary.length;
    const bytes = new Uint8Array(length);
    for (let i = 0; i < length; i++) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  }

  function drawBitmapToSession(bitmap, session) {
    const { ctx, canvas } = session;
    if (!ctx || !canvas) return;
    const dstW = canvas.width;
    const dstH = canvas.height;
    const srcW = bitmap.width;
    const srcH = bitmap.height;
    if (!srcW || !srcH || !dstW || !dstH) return;

    const srcAspect = srcW / srcH;
    const dstAspect = dstW / dstH;

    if (Math.abs(srcAspect - dstAspect) < 0.02) {
      ctx.drawImage(bitmap, 0, 0, dstW, dstH);
    } else if (srcAspect > dstAspect) {
      const cropW = srcH * dstAspect;
      const sx = (srcW - cropW) / 2;
      ctx.drawImage(bitmap, sx, 0, cropW, srcH, 0, 0, dstW, dstH);
    } else {
      const cropH = srcW / dstAspect;
      const sy = (srcH - cropH) / 2;
      ctx.drawImage(bitmap, 0, sy, srcW, cropH, 0, 0, dstW, dstH);
    }
  }

  async function processPendingFrames() {
    if (isDecodingFrame) return;
    isDecodingFrame = true;

    try {
      while (pendingFrameB64 !== null && activeSessions.size > 0) {
        const b64 = pendingFrameB64;
        pendingFrameB64 = null;

        let bitmap = null;
        try {
          const bytes = base64ToUint8Array(b64);
          const blob = new Blob([bytes], { type: "image/jpeg" });
          bitmap = await createImageBitmap(blob);

          lastFrameReceivedAt = Date.now();
          for (const session of activeSessions) {
            drawBitmapToSession(bitmap, session);
          }
        } catch {
          // Ignore malformed or interrupted frames gracefully.
        } finally {
          if (bitmap && typeof bitmap.close === "function") {
            try {
              bitmap.close();
            } catch {
              // Ignore
            }
          }
        }
      }
    } finally {
      isDecodingFrame = false;
      if (pendingFrameB64 !== null && activeSessions.size > 0) {
        processPendingFrames();
      }
    }
  }

  function handleBridgeMessage(data) {
    if (!data || typeof data !== "object") return;

    if (data.type === "config" && data.config) {
      const prevActive = isActiveForPage();
      const prevPort = config.port;
      config = sanitizeConfig(data.config);
      if (prevActive !== isActiveForPage()) {
        dispatchDeviceChange();
      }
      if (prevPort !== config.port && Date.now() - lastFrameReceivedAt > 2000) {
        for (const session of activeSessions) {
          drawStandbyCard(session);
        }
      }
    } else if (data.type === "frame" && typeof data.b64 === "string") {
      if (activeSessions.size === 0 || !isActiveForPage()) return;
      pendingFrameB64 = data.b64;
      processPendingFrames();
    } else if (data.type === "status" && data.online === false) {
      if (Date.now() - lastFrameReceivedAt > 1500) {
        for (const session of activeSessions) {
          drawStandbyCard(session);
        }
      }
    }
  }

  postToBridge({ type: "getConfig" });

  // MARK: - MediaDeviceInfo & Constraint Helpers

  function createVirtualDeviceInfo() {
    let info;
    try {
      info =
        typeof MediaDeviceInfo !== "undefined" && MediaDeviceInfo.prototype
          ? Object.create(MediaDeviceInfo.prototype)
          : {};
    } catch {
      info = {};
    }

    Object.defineProperties(info, {
      deviceId: { value: VIRTUAL_DEVICE_ID, enumerable: true, configurable: true },
      groupId: { value: VIRTUAL_GROUP_ID, enumerable: true, configurable: true },
      kind: { value: "videoinput", enumerable: true, configurable: true },
      label: { value: VIRTUAL_LABEL, enumerable: true, configurable: true },
      toJSON: {
        value: function toJSON() {
          return {
            deviceId: VIRTUAL_DEVICE_ID,
            groupId: VIRTUAL_GROUP_ID,
            kind: "videoinput",
            label: VIRTUAL_LABEL,
          };
        },
        enumerable: true,
        configurable: true,
      },
    });
    return info;
  }

  function matchesVirtualId(value) {
    if (!value) return false;
    if (typeof value === "string") return value === VIRTUAL_DEVICE_ID;
    if (Array.isArray(value)) return value.some((item) => matchesVirtualId(item));
    if (typeof value === "object") {
      if ("exact" in value && matchesVirtualId(value.exact)) return true;
      if ("ideal" in value && matchesVirtualId(value.ideal)) return true;
    }
    return false;
  }

  function isVirtualDeviceRequested(videoConstraint) {
    if (!videoConstraint || typeof videoConstraint !== "object") return false;
    if (matchesVirtualId(videoConstraint.deviceId)) return true;
    if (matchesVirtualId(videoConstraint.mandatory?.sourceId)) return true;
    if (Array.isArray(videoConstraint.optional)) {
      for (const entry of videoConstraint.optional) {
        if (entry && matchesVirtualId(entry.sourceId ?? entry.deviceId)) return true;
      }
    }
    if (Array.isArray(videoConstraint.advanced)) {
      for (const entry of videoConstraint.advanced) {
        if (entry && matchesVirtualId(entry.deviceId)) return true;
      }
    }
    return false;
  }

  function shouldInterceptVideo(constraints) {
    if (!constraints || !constraints.video) return false;
    if (!isActiveForPage()) return false;
    if (isVirtualDeviceRequested(constraints.video)) return true;
    if (config.forceDefault === true && Boolean(constraints.video)) return true;
    return false;
  }

  function extractNumericConstraint(val) {
    if (typeof val === "number" && Number.isFinite(val)) return val;
    if (val && typeof val === "object") {
      if (typeof val.exact === "number" && Number.isFinite(val.exact)) return val.exact;
      if (typeof val.ideal === "number" && Number.isFinite(val.ideal)) return val.ideal;
      if (typeof val.max === "number" && Number.isFinite(val.max)) return val.max;
      if (typeof val.min === "number" && Number.isFinite(val.min)) return val.min;
    }
    return null;
  }

  function clampEven(value, min, max) {
    const clamped = Math.max(min, Math.min(max, Math.round(value)));
    return clamped % 2 === 0 ? clamped : Math.min(max, clamped + 1);
  }

  function resolveDimensions(videoConstraint) {
    const vc = videoConstraint && typeof videoConstraint === "object" ? videoConstraint : {};
    const rawW = extractNumericConstraint(vc.width);
    const rawH = extractNumericConstraint(vc.height);
    const rawFps = extractNumericConstraint(vc.frameRate);

    let width = DEFAULT_WIDTH;
    let height = DEFAULT_HEIGHT;

    if (rawW !== null && rawH !== null) {
      width = clampEven(rawW, MIN_WIDTH, MAX_WIDTH);
      height = clampEven(rawH, MIN_HEIGHT, MAX_HEIGHT);
    } else if (rawW !== null) {
      width = clampEven(rawW, MIN_WIDTH, MAX_WIDTH);
      height = clampEven((width * 9) / 16, MIN_HEIGHT, MAX_HEIGHT);
    } else if (rawH !== null) {
      height = clampEven(rawH, MIN_HEIGHT, MAX_HEIGHT);
      width = clampEven((height * 16) / 9, MIN_WIDTH, MAX_WIDTH);
    }

    const defaultFps = config.fps || 30;
    const fps = rawFps !== null ? Math.max(5, Math.min(60, Math.round(rawFps))) : defaultFps;
    return { width, height, fps };
  }

  // MARK: - Virtual Video Track Lifecycle

  function registerTrackStart() {
    totalActiveTracks += 1;
    postToBridge({ type: "startStream" });
    ensureStandbyHeartbeat();
  }

  function registerTrackStop(session) {
    session.refCount = Math.max(0, session.refCount - 1);
    if (session.refCount === 0) {
      activeSessions.delete(session);
    }

    totalActiveTracks = Math.max(0, totalActiveTracks - 1);
    if (totalActiveTracks === 0) {
      pendingFrameB64 = null;
      postToBridge({ type: "stopStream" });
      stopStandbyHeartbeatIfIdle();
    }
  }

  function patchVirtualVideoTrack(track, session) {
    let stopped = false;

    const origStop = track.stop.bind(track);
    const origGetSettings =
      typeof track.getSettings === "function" ? track.getSettings.bind(track) : null;
    const origGetCapabilities =
      typeof track.getCapabilities === "function" ? track.getCapabilities.bind(track) : null;
    const origClone = typeof track.clone === "function" ? track.clone.bind(track) : null;

    try {
      Object.defineProperty(track, "label", {
        get() {
          return VIRTUAL_LABEL;
        },
        enumerable: true,
        configurable: true,
      });
    } catch {
      // Continue cleanly if track.label is non-configurable.
    }

    track.getSettings = function getSettings() {
      const base = origGetSettings ? origGetSettings() : {};
      return {
        ...base,
        deviceId: VIRTUAL_DEVICE_ID,
        groupId: VIRTUAL_GROUP_ID,
        width: session.width,
        height: session.height,
        aspectRatio: session.width / session.height,
        frameRate: session.fps,
        facingMode: "user",
        resizeMode: "none",
      };
    };

    if (origGetCapabilities) {
      track.getCapabilities = function getCapabilities() {
        const base = origGetCapabilities() || {};
        return {
          ...base,
          deviceId: VIRTUAL_DEVICE_ID,
          groupId: VIRTUAL_GROUP_ID,
          width: { min: MIN_WIDTH, max: MAX_WIDTH },
          height: { min: MIN_HEIGHT, max: MAX_HEIGHT },
          aspectRatio: { min: 0.5, max: 3.0 },
          frameRate: { min: 5, max: 60 },
          facingMode: ["user"],
          resizeMode: ["none", "crop-and-scale"],
        };
      };
    }

    track.getConstraints = function getConstraints() {
      return { ...session.appliedConstraints };
    };

    track.applyConstraints = async function applyConstraints(nextConstraints) {
      if (nextConstraints && typeof nextConstraints === "object") {
        const { width, height, fps } = resolveDimensions({
          width: nextConstraints.width ?? session.width,
          height: nextConstraints.height ?? session.height,
          frameRate: nextConstraints.frameRate ?? session.fps,
        });
        const resized = width !== session.width || height !== session.height;
        session.width = width;
        session.height = height;
        session.fps = fps;
        session.appliedConstraints = {
          ...session.appliedConstraints,
          ...nextConstraints,
          deviceId: VIRTUAL_DEVICE_ID,
        };
        if (resized) {
          session.canvas.width = width;
          session.canvas.height = height;
          if (Date.now() - lastFrameReceivedAt > 2000) {
            drawStandbyCard(session);
          }
        }
      }
    };

    track.stop = function stop() {
      if (!stopped) {
        stopped = true;
        registerTrackStop(session);
      }
      return origStop();
    };

    if (origClone) {
      track.clone = function clone() {
        const clonedTrack = origClone();
        session.refCount += 1;
        registerTrackStart();
        patchVirtualVideoTrack(clonedTrack, session);
        return clonedTrack;
      };
    }

    track.addEventListener("ended", () => {
      if (!stopped) {
        stopped = true;
        registerTrackStop(session);
      }
    });

    return track;
  }

  function createVirtualVideoStream(videoConstraint) {
    const { width, height, fps } = resolveDimensions(videoConstraint);
    const canvas = document.createElement("canvas");
    canvas.width = width;
    canvas.height = height;

    const ctx = canvas.getContext("2d", { alpha: false }) || canvas.getContext("2d");

    const session = {
      canvas,
      ctx,
      width,
      height,
      fps,
      appliedConstraints: {
        deviceId: VIRTUAL_DEVICE_ID,
        width,
        height,
        frameRate: fps,
      },
      refCount: 1,
      standbyPhase: 0,
    };

    drawStandbyCard(session);

    activeSessions.add(session);
    registerTrackStart();

    const captureFn =
      typeof canvas.captureStream === "function"
        ? canvas.captureStream.bind(canvas)
        : typeof canvas.mozCaptureStream === "function"
          ? canvas.mozCaptureStream.bind(canvas)
          : null;

    if (!captureFn) {
      registerTrackStop(session);
      throw new DOMException("Canvas captureStream is not supported in this browser.", "NotSupportedError");
    }

    const stream = captureFn(fps);
    const videoTrack = stream.getVideoTracks()[0];
    if (videoTrack) {
      patchVirtualVideoTrack(videoTrack, session);
    }

    return { stream, videoTrack };
  }

  // MARK: - Wrap MediaDevices API (Zero Fingerprint When Inactive or Before Permission)

  const proto =
    typeof MediaDevices !== "undefined" && MediaDevices.prototype
      ? MediaDevices.prototype
      : null;

  const targetObj =
    proto && typeof proto.enumerateDevices === "function" && typeof proto.getUserMedia === "function"
      ? proto
      : mediaDevices;

  const origEnumerateDevices = targetObj.enumerateDevices;
  const origGetUserMedia = targetObj.getUserMedia;

  if (typeof origEnumerateDevices === "function") {
    const wrappedEnumerateDevices = async function enumerateDevices() {
      const devices = await origEnumerateDevices.call(this);
      const list = Array.isArray(devices) ? devices.slice() : Array.from(devices || []);

      if (!isActiveForPage()) {
        return list;
      }

      // Only reveal PrismCam Virtual Camera after real camera permission has been granted on this origin
      // (or on the extension's own test page), matching W3C MediaDevices privacy behavior.
      const hasRealCameraLabels = list.some(
        (d) => d && d.kind === "videoinput" && typeof d.label === "string" && d.label.length > 0
      );
      if (hasRealCameraLabels) {
        cameraPermissionGranted = true;
      }

      if (cameraPermissionGranted) {
        const exists = list.some((d) => d && d.deviceId === VIRTUAL_DEVICE_ID);
        if (!exists) {
          list.push(createVirtualDeviceInfo());
        }
      }
      return list;
    };

    try {
      Object.defineProperty(targetObj, "enumerateDevices", {
        value: wrappedEnumerateDevices,
        writable: true,
        enumerable: true,
        configurable: true,
      });
    } catch {
      mediaDevices.enumerateDevices = wrappedEnumerateDevices;
    }
  }

  if (typeof origGetUserMedia === "function") {
    const wrappedGetUserMedia = async function getUserMedia(constraints) {
      if (!shouldInterceptVideo(constraints)) {
        const realStream = await origGetUserMedia.call(this, constraints);
        if (constraints?.video) {
          cameraPermissionGranted = true;
        }
        return realStream;
      }

      // Enforce the browser's genuine camera permission prompt before exposing the virtual camera feed.
      if (!cameraPermissionGranted) {
        const probeStream = await origGetUserMedia.call(this, { video: true, audio: false });
        for (const t of probeStream.getTracks()) {
          try {
            t.stop();
          } catch {
            // Ignore
          }
        }
        cameraPermissionGranted = true;
      }

      const { stream, videoTrack } = createVirtualVideoStream(constraints.video);

      if (constraints && constraints.audio) {
        try {
          const audioStream = await origGetUserMedia.call(this, {
            audio: constraints.audio,
            video: false,
          });
          for (const audioTrack of audioStream.getAudioTracks()) {
            stream.addTrack(audioTrack);
          }
        } catch (audioErr) {
          if (videoTrack) {
            try {
              videoTrack.stop();
            } catch {
              // Ignore
            }
          }
          throw audioErr;
        }
      }

      return stream;
    };

    try {
      Object.defineProperty(targetObj, "getUserMedia", {
        value: wrappedGetUserMedia,
        writable: true,
        enumerable: true,
        configurable: true,
      });
    } catch {
      mediaDevices.getUserMedia = wrappedGetUserMedia;
    }
  }

  window.addEventListener("pagehide", () => {
    if (totalActiveTracks > 0) {
      totalActiveTracks = 0;
      activeSessions.clear();
      pendingFrameB64 = null;
      stopStandbyHeartbeatIfIdle();
      postToBridge({ type: "stopStream" });
    }
    if (bridgePort) {
      try {
        bridgePort.close();
      } catch {
        // Ignore
      }
      bridgePort = null;
    }
  });
})();
