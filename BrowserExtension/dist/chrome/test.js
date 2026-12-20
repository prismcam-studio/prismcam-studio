(() => {
  "use strict";

  const VIRTUAL_DEVICE_ID = "prismcam-studio-virtual-camera";
  const api = globalThis.browser ?? globalThis.chrome;
  const isBrowserNamespace = Boolean(globalThis.browser?.runtime?.sendMessage);

  const previewVideo = document.getElementById("previewVideo");
  const videoPlaceholder = document.getElementById("videoPlaceholder");
  const startBtn = document.getElementById("startBtn");
  const stopBtn = document.getElementById("stopBtn");
  const refreshDevicesBtn = document.getElementById("refreshDevicesBtn");
  const resolutionSelect = document.getElementById("resolutionSelect");
  const deviceList = document.getElementById("deviceList");
  const cameraCount = document.getElementById("cameraCount");
  const errorBanner = document.getElementById("errorBanner");

  const metricResolution = document.getElementById("metricResolution");
  const metricFps = document.getElementById("metricFps");
  const metricLabel = document.getElementById("metricLabel");
  const metricState = document.getElementById("metricState");

  const serverBadge = document.getElementById("serverBadge");
  const serverBadgeText = document.getElementById("serverBadgeText");

  let activeStream = null;
  let frameTimestamps = [];
  let vfcHandle = null;
  let metricsTimer = null;
  let lastTotalVideoFrames = 0;
  let lastQualityTimestamp = 0;
  let statusTimer = null;

  // MARK: - Helpers

  function sendRuntimeMessage(message) {
    if (!api?.runtime?.sendMessage) {
      return Promise.resolve({ ok: false });
    }
    if (isBrowserNamespace) {
      return api.runtime.sendMessage(message).catch(() => ({ ok: false }));
    }
    return new Promise((resolve) => {
      try {
        const res = api.runtime.sendMessage(message, (response) => {
          if (api.runtime?.lastError) {
            resolve({ ok: false });
          } else {
            resolve(response || { ok: false });
          }
        });
        if (res && typeof res.then === "function") {
          res.then(resolve).catch(() => resolve({ ok: false }));
        }
      } catch {
        resolve({ ok: false });
      }
    });
  }

  function showError(msg) {
    if (!msg) {
      errorBanner.textContent = "";
      errorBanner.classList.add("hidden");
      return;
    }
    errorBanner.textContent = msg;
    errorBanner.classList.remove("hidden");
  }

  function parseSelectedResolution() {
    const [w, h] = String(resolutionSelect.value || "1280x720")
      .split("x")
      .map((n) => Number(n));
    return {
      width: Number.isFinite(w) ? w : 1280,
      height: Number.isFinite(h) ? h : 720,
    };
  }

  // MARK: - Server Status Poll

  async function refreshServerStatus() {
    const resp = await sendRuntimeMessage({ type: "getStatus" });
    const port = resp?.settings?.port ?? 8900;
    serverBadge.classList.remove("online", "offline");

    if (resp?.online) {
      serverBadge.classList.add("online");
      serverBadgeText.textContent = `Connected · Port ${port}`;
    } else {
      serverBadge.classList.add("offline");
      serverBadgeText.textContent = `PrismCam Offline (Port ${port})`;
    }
  }

  // MARK: - Camera Enumeration

  async function refreshDevices() {
    deviceList.textContent = "";

    if (!navigator.mediaDevices?.enumerateDevices) {
      const li = document.createElement("li");
      li.className = "empty-state";
      li.textContent = "navigator.mediaDevices.enumerateDevices() is unavailable.";
      deviceList.appendChild(li);
      cameraCount.textContent = "0";
      return;
    }

    try {
      const devices = await navigator.mediaDevices.enumerateDevices();
      const cameras = devices.filter((d) => d.kind === "videoinput");
      cameraCount.textContent = String(cameras.length);

      if (cameras.length === 0) {
        const li = document.createElement("li");
        li.className = "empty-state";
        li.textContent = "No cameras found. Check that PrismCam Virtual Camera is enabled in the extension popup.";
        deviceList.appendChild(li);
        return;
      }

      // Display PrismCam Virtual Camera first for clarity while preserving all real cameras.
      cameras.sort((a, b) => {
        if (a.deviceId === VIRTUAL_DEVICE_ID) return -1;
        if (b.deviceId === VIRTUAL_DEVICE_ID) return 1;
        return 0;
      });

      for (const cam of cameras) {
        const isVirtual = cam.deviceId === VIRTUAL_DEVICE_ID;
        const li = document.createElement("li");
        li.className = isVirtual ? "device-item virtual-highlight" : "device-item";

        const nameRow = document.createElement("div");
        nameRow.className = "device-name-row";

        const nameSpan = document.createElement("span");
        nameSpan.className = "device-name";
        nameSpan.textContent = cam.label || "Camera (label hidden until permission granted)";
        nameRow.appendChild(nameSpan);

        if (isVirtual) {
          const pill = document.createElement("span");
          pill.className = "pill-virtual";
          pill.textContent = "Virtual";
          nameRow.appendChild(pill);
        }

        const idSpan = document.createElement("span");
        idSpan.className = "device-id";
        idSpan.textContent = `deviceId: ${cam.deviceId || "(empty)"}`;

        li.appendChild(nameRow);
        li.appendChild(idSpan);
        deviceList.appendChild(li);
      }
    } catch (err) {
      const li = document.createElement("li");
      li.className = "empty-state";
      li.textContent = `Failed to enumerate devices: ${err?.message || err}`;
      deviceList.appendChild(li);
    }
  }

  // MARK: - Live FPS & Resolution Telemetry

  function stopTelemetry() {
    if (vfcHandle !== null && typeof previewVideo.cancelVideoFrameCallback === "function") {
      try {
        previewVideo.cancelVideoFrameCallback(vfcHandle);
      } catch {
        // Ignore
      }
      vfcHandle = null;
    }
    if (metricsTimer !== null) {
      clearInterval(metricsTimer);
      metricsTimer = null;
    }
    frameTimestamps = [];
    lastTotalVideoFrames = 0;
    lastQualityTimestamp = 0;
  }

  function startTelemetry() {
    stopTelemetry();
    const hasVFC = typeof previewVideo.requestVideoFrameCallback === "function";

    if (hasVFC) {
      const onVideoFrame = (now) => {
        if (!activeStream) return;
        frameTimestamps.push(now);
        const cutoff = now - 1000;
        while (frameTimestamps.length > 0 && frameTimestamps[0] < cutoff) {
          frameTimestamps.shift();
        }
        vfcHandle = previewVideo.requestVideoFrameCallback(onVideoFrame);
      };
      vfcHandle = previewVideo.requestVideoFrameCallback(onVideoFrame);
    } else {
      lastQualityTimestamp = performance.now();
      lastTotalVideoFrames = previewVideo.getVideoPlaybackQuality?.().totalVideoFrames ?? 0;
    }

    metricsTimer = setInterval(() => {
      if (!activeStream) return;

      const track = activeStream.getVideoTracks()[0];
      const settings = track?.getSettings?.() || {};
      const w = previewVideo.videoWidth || settings.width || 0;
      const h = previewVideo.videoHeight || settings.height || 0;

      metricResolution.textContent = w && h ? `${w} × ${h}` : "Waiting…";
      metricLabel.textContent = track?.label || "—";
      metricState.textContent = track?.readyState === "live" ? "Live" : track?.readyState || "—";

      if (hasVFC) {
        const now = performance.now();
        const cutoff = now - 1000;
        while (frameTimestamps.length > 0 && frameTimestamps[0] < cutoff) {
          frameTimestamps.shift();
        }
        metricFps.textContent = `${frameTimestamps.length} fps`;
      } else {
        const now = performance.now();
        const total = previewVideo.getVideoPlaybackQuality?.().totalVideoFrames ?? 0;
        const dt = (now - lastQualityTimestamp) / 1000;
        if (dt > 0.2) {
          const fps = Math.max(0, Math.round((total - lastTotalVideoFrames) / dt));
          metricFps.textContent = `${fps} fps`;
          lastTotalVideoFrames = total;
          lastQualityTimestamp = now;
        }
      }
    }, 350);
  }

  // MARK: - Stream Start / Stop

  function stopFeed() {
    stopTelemetry();

    if (activeStream) {
      for (const track of activeStream.getTracks()) {
        try {
          track.stop();
        } catch {
          // Ignore
        }
      }
      activeStream = null;
    }

    previewVideo.srcObject = null;
    videoPlaceholder.classList.remove("hidden");
    startBtn.disabled = false;
    stopBtn.disabled = true;

    metricResolution.textContent = "—";
    metricFps.textContent = "—";
    metricLabel.textContent = "—";
    metricState.textContent = "Stopped";
  }

  async function startFeed() {
    showError("");
    stopFeed();

    startBtn.disabled = true;
    metricState.textContent = "Starting…";

    const { width, height } = parseSelectedResolution();

    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        video: {
          deviceId: { exact: VIRTUAL_DEVICE_ID },
          width: { ideal: width },
          height: { ideal: height },
        },
        audio: false,
      });

      activeStream = stream;
      previewVideo.srcObject = stream;
      videoPlaceholder.classList.add("hidden");

      try {
        await previewVideo.play();
      } catch {
        // Autoplay may already be playing; ignore AbortError.
      }

      const track = stream.getVideoTracks()[0];
      const settings = track?.getSettings?.() || {};
      metricResolution.textContent =
        settings.width && settings.height ? `${settings.width} × ${settings.height}` : `${width} × ${height}`;
      metricLabel.textContent = track?.label || "PrismCam Studio Virtual Camera";
      metricState.textContent = "Live";

      stopBtn.disabled = false;
      startTelemetry();
      await refreshDevices();
    } catch (err) {
      startBtn.disabled = false;
      stopBtn.disabled = true;
      metricState.textContent = "Error";
      showError(
        `getUserMedia() failed: ${err?.name || "Error"} — ${err?.message || String(err)}. Ensure "Expose PrismCam Studio Virtual Camera" is enabled in the extension popup.`
      );
    }
  }

  // MARK: - Event Listeners

  startBtn.addEventListener("click", startFeed);
  stopBtn.addEventListener("click", stopFeed);
  refreshDevicesBtn.addEventListener("click", refreshDevices);

  resolutionSelect.addEventListener("change", async () => {
    if (!activeStream) return;
    const track = activeStream.getVideoTracks()[0];
    if (!track || typeof track.applyConstraints !== "function") return;
    const { width, height } = parseSelectedResolution();
    try {
      await track.applyConstraints({
        width: { ideal: width },
        height: { ideal: height },
      });
    } catch (err) {
      showError(`Failed to apply resolution constraint: ${err?.message || err}`);
    }
  });

  if (navigator.mediaDevices?.addEventListener) {
    navigator.mediaDevices.addEventListener("devicechange", () => {
      refreshDevices();
    });
  }

  window.addEventListener("pagehide", stopFeed);

  // Initial load
  refreshDevices();
  refreshServerStatus();
  statusTimer = setInterval(refreshServerStatus, 2000);
  window.addEventListener("unload", () => {
    if (statusTimer !== null) clearInterval(statusTimer);
  });
})();
