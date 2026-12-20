import Foundation
import AppKit
import WebKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import QuartzCore
import PrismCamCore

// MARK: - 1. WebPageSourceProvider

public final class WebPageSourceProvider: NSObject, VideoFrameProvider, WKNavigationDelegate {
    public let sourceID: UUID

    private static let viewportSize = CGSize(width: 1280, height: 720)
    private static let snapshotIntervalSeconds: TimeInterval = 0.25

    private let stateLock = NSLock()
    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String = "Idle"
    private var _latestImage: CIImage?

    // MainActor-owned WebKit objects
    private var webView: WKWebView?
    private var snapshotTimer: Timer?
    private var isCapturingSnapshot: Bool = false
    private var activeURLString: String?
    private var activeCustomCSS: String?

    public var config: VideoSourceConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _config
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    public var statusText: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _statusText
    }

    public init(config: VideoSourceConfig) {
        self.sourceID = config.id
        self._config = config
        super.init()
    }

    deinit {
        let timer = snapshotTimer
        let wv = webView
        if Thread.isMainThread {
            timer?.invalidate()
            wv?.stopLoading()
            wv?.navigationDelegate = nil
        } else {
            DispatchQueue.main.async {
                timer?.invalidate()
                wv?.stopLoading()
                wv?.navigationDelegate = nil
            }
        }
    }

    // MARK: - VideoFrameProvider

    public func start() {
        let currentConfig = config
        setState(running: true, status: "Loading web page...")

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.setupAndStartOnMainActor(config: currentConfig)
        }
    }

    public func stop() {
        setState(running: false, status: "Stopped")

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.teardownOnMainActor()
        }
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        let oldConfig: VideoSourceConfig
        let runningNow: Bool

        stateLock.lock()
        oldConfig = _config
        _config = newConfig
        runningNow = _isRunning
        stateLock.unlock()

        guard runningNow else { return }

        let urlChanged = oldConfig.webURL != newConfig.webURL
        let cssChanged = oldConfig.webCustomCSS != newConfig.webCustomCSS

        if cssChanged {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reconfigureCSSOnMainActor(css: newConfig.webCustomCSS, reloadAfter: !urlChanged)
                if urlChanged, let newURL = newConfig.webURL {
                    self.loadURLOnMainActor(newURL)
                }
            }
        } else if urlChanged, let newURL = newConfig.webURL {
            loadURL(newURL)
        }
    }

    public func latestImage() -> CIImage? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _latestImage
    }

    // MARK: - Public Web Controls

    public func reload() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let wv = self.webView {
                self.setStatus("Reloading web page...")
                wv.reload()
            } else if self.isRunning {
                self.setupAndStartOnMainActor(config: self.config)
            }
        }
    }

    public func loadURL(_ urlString: String) {
        stateLock.lock()
        _config.webURL = urlString
        stateLock.unlock()

        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.webView == nil {
                self.setupAndStartOnMainActor(config: self.config)
            } else {
                self.loadURLOnMainActor(urlString)
            }
        }
    }

    // MARK: - MainActor WebKit Lifecycle

    @MainActor
    private func setupAndStartOnMainActor(config: VideoSourceConfig) {
        if webView == nil {
            let webConfig = WKWebViewConfiguration()
            let contentController = WKUserContentController()
            if let script = Self.makeCSSUserScript(css: config.webCustomCSS) {
                contentController.addUserScript(script)
            }
            webConfig.userContentController = contentController
            webConfig.mediaTypesRequiringUserActionForPlayback = []

            let wv = WKWebView(frame: CGRect(origin: .zero, size: Self.viewportSize), configuration: webConfig)
            wv.setValue(false, forKey: "drawsBackground")
            wv.navigationDelegate = self
            wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
            self.webView = wv
            self.activeCustomCSS = config.webCustomCSS
        }

        if let urlStr = config.webURL, !urlStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            loadURLOnMainActor(urlStr)
        } else {
            setStatus("No web URL configured")
        }

        startSnapshotTimerOnMainActor()
    }

    @MainActor
    private func teardownOnMainActor() {
        snapshotTimer?.invalidate()
        snapshotTimer = nil
        isCapturingSnapshot = false
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        activeURLString = nil

        stateLock.lock()
        _latestImage = nil
        stateLock.unlock()
    }

    @MainActor
    private func loadURLOnMainActor(_ rawString: String) {
        guard let wv = webView else { return }
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setStatus("No web URL configured")
            return
        }

        let normalized: String
        if trimmed.contains("://") {
            normalized = trimmed
        } else {
            normalized = "https://\(trimmed)"
        }

        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            setStatus("Blocked unsupported URL scheme (only http/https allowed)")
            return
        }

        activeURLString = url.absoluteString
        setStatus("Loading \(host)...")
        wv.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
    }

    @MainActor
    private func reconfigureCSSOnMainActor(css: String?, reloadAfter: Bool) {
        guard let wv = webView else { return }
        activeCustomCSS = css
        let controller = wv.configuration.userContentController
        controller.removeAllUserScripts()
        if let script = Self.makeCSSUserScript(css: css) {
            controller.addUserScript(script)
        }

        // Inject immediately into live DOM as well
        let js = Self.makeCSSInjectionJavaScript(css: css ?? "")
        wv.evaluateJavaScript(js, completionHandler: nil)

        if reloadAfter {
            captureSnapshotOnMainActor()
        }
    }

    @MainActor
    private func startSnapshotTimerOnMainActor() {
        snapshotTimer?.invalidate()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.snapshotIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.captureSnapshotOnMainActor()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        snapshotTimer = timer
    }

    @MainActor
    private func captureSnapshotOnMainActor() {
        guard isRunning, let wv = webView, !isCapturingSnapshot else { return }
        isCapturingSnapshot = true

        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = CGRect(origin: .zero, size: Self.viewportSize)
        snapConfig.snapshotWidth = NSNumber(value: Int(Self.viewportSize.width))

        wv.takeSnapshot(with: snapConfig) { [weak self] nsImage, _ in
            guard let self else { return }
            self.isCapturingSnapshot = false
            guard self.isRunning, let nsImage else { return }

            var proposedRect = CGRect(origin: .zero, size: Self.viewportSize)
            if let cgImage = nsImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
                let ciImage = CIImage(cgImage: cgImage)
                self.stateLock.lock()
                self._latestImage = ciImage
                self.stateLock.unlock()
            }
        }
    }

    private static func makeCSSUserScript(css: String?) -> WKUserScript? {
        guard let css, !css.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let js = makeCSSInjectionJavaScript(css: css)
        return WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
    }

    private static func makeCSSInjectionJavaScript(css: String) -> String {
        let escaped: String
        if let data = try? JSONSerialization.data(withJSONObject: [css], options: []),
           let arr = String(data: data, encoding: .utf8),
           arr.count >= 2 {
            escaped = String(arr.dropFirst().dropLast())
        } else {
            escaped = "\"\""
        }

        return """
        (function() {
          var id = 'prismcam-custom-css';
          var el = document.getElementById(id);
          if (!el) {
            el = document.createElement('style');
            el.id = id;
            (document.head || document.documentElement).appendChild(el);
          }
          el.textContent = \(escaped);
        })();
        """
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let host = webView.url?.host ?? webView.url?.absoluteString ?? "Web Page"
        setStatus("Web Live · \(host)")
        Task { @MainActor [weak self] in
            self?.captureSnapshotOnMainActor()
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        setStatus("Web error: \(error.localizedDescription)")
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        setStatus("Web load failed: \(error.localizedDescription)")
    }

    private func setState(running: Bool, status: String) {
        stateLock.lock()
        _isRunning = running
        _statusText = status
        stateLock.unlock()
    }

    private func setStatus(_ status: String) {
        stateLock.lock()
        _statusText = status
        stateLock.unlock()
    }
}

// MARK: - 2. SolidAndTestPatternProvider

public final class SolidAndTestPatternProvider: VideoFrameProvider {
    public let sourceID: UUID

    private static let canvasSize = CGSize(width: 1920, height: 1080)
    private static let canvasRect = CGRect(origin: .zero, size: canvasSize)

    private let stateLock = NSLock()
    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String = "Idle"
    private var _cachedBaseImage: CIImage?
    private var _startTime: CFTimeInterval = CACurrentMediaTime()

    private static let sharedSMPTEBase: CIImage? = buildSMPTEColorBarsBase(size: canvasSize)

    public var config: VideoSourceConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _config
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    public var statusText: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _statusText
    }

    public init(config: VideoSourceConfig) {
        self.sourceID = config.id
        self._config = config
    }

    public func start() {
        stateLock.lock()
        _isRunning = true
        _startTime = CACurrentMediaTime()
        _cachedBaseImage = nil
        _statusText = _config.kind == .testPattern
            ? "SMPTE HD 1080p Test Pattern"
            : (_config.useGradient ? "Gradient Backdrop (1080p)" : "Solid Color (1080p)")
        stateLock.unlock()
    }

    public func stop() {
        stateLock.lock()
        _isRunning = false
        _statusText = "Stopped"
        stateLock.unlock()
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        stateLock.lock()
        let old = _config
        _config = newConfig
        if old.kind != newConfig.kind ||
            old.primaryColor != newConfig.primaryColor ||
            old.secondaryColor != newConfig.secondaryColor ||
            old.useGradient != newConfig.useGradient {
            _cachedBaseImage = nil
            if _isRunning {
                _statusText = newConfig.kind == .testPattern
                    ? "SMPTE HD 1080p Test Pattern"
                    : (newConfig.useGradient ? "Gradient Backdrop (1080p)" : "Solid Color (1080p)")
            }
        }
        stateLock.unlock()
    }

    public func latestImage() -> CIImage? {
        stateLock.lock()
        let cfg = _config
        let startTime = _startTime
        var base = _cachedBaseImage
        if base == nil {
            base = buildBaseImage(for: cfg)
            _cachedBaseImage = base
        }
        stateLock.unlock()

        guard let baseImage = base else { return nil }

        if cfg.kind == .testPattern {
            return overlayAnimatedSweep(on: baseImage, elapsed: CACurrentMediaTime() - startTime)
        }
        return baseImage
    }

    // MARK: - Generators

    private func buildBaseImage(for cfg: VideoSourceConfig) -> CIImage {
        if cfg.kind == .testPattern {
            if let smpte = Self.sharedSMPTEBase {
                return smpte
            }
        }

        if cfg.useGradient {
            let gradient = CIFilter.linearGradient()
            gradient.point0 = CGPoint(x: 0, y: Self.canvasSize.height)
            gradient.color0 = cfg.primaryColor.ciColor
            gradient.point1 = CGPoint(x: Self.canvasSize.width, y: 0)
            gradient.color1 = cfg.secondaryColor.ciColor
            if let output = gradient.outputImage?.cropped(to: Self.canvasRect) {
                return output
            }
        }

        return CIImage(color: cfg.primaryColor.ciColor).cropped(to: Self.canvasRect)
    }

    private func overlayAnimatedSweep(on base: CIImage, elapsed: CFTimeInterval) -> CIImage {
        let width = Self.canvasSize.width
        let trackMarginX: CGFloat = 140
        let trackWidth = width - trackMarginX * 2
        let trackY: CGFloat = 46
        let trackHeight: CGFloat = 14

        // Smooth sinusoidal horizontal sweep (period ~2.8 seconds)
        let phase = (1.0 - cos(elapsed * 2.25)) * 0.5
        let pipWidth: CGFloat = 160
        let pipX = trackMarginX + CGFloat(phase) * (trackWidth - pipWidth)

        // Subtle dark track
        let trackRect = CGRect(x: trackMarginX, y: trackY, width: trackWidth, height: trackHeight)
        let track = CIImage(color: CIColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 0.85))
            .cropped(to: trackRect)

        // Accent moving bar
        let barRect = CGRect(x: pipX, y: trackY + 2, width: pipWidth, height: trackHeight - 4)
        let bar = CIImage(color: CIColor(red: 0.25, green: 0.78, blue: 1.0, alpha: 0.95))
            .cropped(to: barRect)

        // Crisp center white beacon inside the moving bar for instant motion verification
        let coreRect = CGRect(x: pipX + pipWidth * 0.42, y: trackY + 1, width: pipWidth * 0.16, height: trackHeight - 2)
        let core = CIImage(color: CIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            .cropped(to: coreRect)

        // Pulsing top-right sync indicator dot (blinks smoothly at 2 Hz)
        let pulse = CGFloat(0.45 + 0.55 * (0.5 + 0.5 * sin(elapsed * .pi * 2.0)))
        let beaconRect = CGRect(x: width - 84, y: Self.canvasSize.height - 84, width: 28, height: 28)
        let beacon = CIImage(color: CIColor(red: 0.18, green: 0.95, blue: 0.45, alpha: pulse))
            .cropped(to: beaconRect)

        return beacon
            .composited(over: core)
            .composited(over: bar)
            .composited(over: track)
            .composited(over: base)
            .cropped(to: Self.canvasRect)
    }

    private static func buildSMPTEColorBarsBase(size: CGSize) -> CIImage? {
        let w = Int(size.width)
        let h = Int(size.height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let wf = CGFloat(w)
        let hf = CGFloat(h)
        let bottomH = round(hf * 0.25)      // 270
        let midH = round(hf * 0.08)         // 86
        let topH = hf - bottomH - midH      // 724
        let topY = bottomH + midH

        // 1. Top 67%: 7 broadcast 75% SMPTE bars
        let topColors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.75, 0.75, 0.75), // 75% White
            (0.75, 0.75, 0.00), // Yellow
            (0.00, 0.75, 0.75), // Cyan
            (0.00, 0.75, 0.00), // Green
            (0.75, 0.00, 0.75), // Magenta
            (0.75, 0.00, 0.00), // Red
            (0.00, 0.00, 0.75)  // Blue
        ]

        let barW = wf / 7.0
        for (i, c) in topColors.enumerated() {
            let x0 = floor(CGFloat(i) * barW)
            let x1 = (i == 6) ? wf : floor(CGFloat(i + 1) * barW)
            ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1.0)
            ctx.fill(CGRect(x: x0, y: topY, width: x1 - x0, height: topH))
        }

        // 2. Middle 8%: Castellated reverse bars
        let midColors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.00, 0.00, 0.75), // Blue
            (0.075, 0.075, 0.075),
            (0.75, 0.00, 0.75), // Magenta
            (0.075, 0.075, 0.075),
            (0.00, 0.75, 0.75), // Cyan
            (0.075, 0.075, 0.075),
            (0.75, 0.75, 0.75)  // 75% White
        ]

        for (i, c) in midColors.enumerated() {
            let x0 = floor(CGFloat(i) * barW)
            let x1 = (i == 6) ? wf : floor(CGFloat(i + 1) * barW)
            ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1.0)
            ctx.fill(CGRect(x: x0, y: bottomH, width: x1 - x0, height: midH))
        }

        // 3. Bottom 25%: PLUGE reference strip (-I, 100% White, +Q, Black, PLUGE triad, Black)
        let qW = (barW * 5.0) / 4.0
        let bottomSegments: [(CGFloat, CGFloat, (CGFloat, CGFloat, CGFloat))] = [
            (0, qW, (0.00, 0.13, 0.30)),               // -I
            (qW, qW, (1.00, 1.00, 1.00)),              // 100% White
            (qW * 2, qW, (0.20, 0.00, 0.42)),          // +Q
            (qW * 3, qW, (0.075, 0.075, 0.075)),       // 7.5% Black
            (barW * 5.0, barW / 3.0, (0.035, 0.035, 0.035)), // Sub-black (-4%)
            (barW * 5.0 + barW / 3.0, barW / 3.0, (0.075, 0.075, 0.075)), // Reference black
            (barW * 5.0 + (2.0 * barW / 3.0), barW / 3.0, (0.115, 0.115, 0.115)), // +4% Black
            (barW * 6.0, wf - barW * 6.0, (0.075, 0.075, 0.075)) // 7.5% Black
        ]

        for seg in bottomSegments {
            ctx.setFillColor(red: seg.2.0, green: seg.2.1, blue: seg.2.2, alpha: 1.0)
            ctx.fill(CGRect(x: floor(seg.0), y: 0, width: ceil(seg.1), height: bottomH))
        }

        // 4. Center calibration crosshair & dark slate badge
        let cx = wf * 0.5
        let cy = topY + topH * 0.5
        let badgeRect = CGRect(x: cx - 220, y: cy - 48, width: 440, height: 96)
        ctx.setFillColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 0.86)
        ctx.fill(badgeRect)
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.35)
        ctx.setLineWidth(2.0)
        ctx.stroke(badgeRect)

        // Crosshair ticks around center badge
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.5)
        ctx.setLineWidth(2.0)
        ctx.move(to: CGPoint(x: cx - 260, y: cy))
        ctx.addLine(to: CGPoint(x: cx - 228, y: cy))
        ctx.move(to: CGPoint(x: cx + 228, y: cy))
        ctx.addLine(to: CGPoint(x: cx + 260, y: cy))
        ctx.move(to: CGPoint(x: cx, y: cy - 82))
        ctx.addLine(to: CGPoint(x: cx, y: cy - 54))
        ctx.move(to: CGPoint(x: cx, y: cy + 54))
        ctx.addLine(to: CGPoint(x: cx, y: cy + 82))
        ctx.strokePath()

        // Safe-area subtle frame guide (90% action-safe)
        let safeRect = CGRect(x: wf * 0.05, y: hf * 0.05, width: wf * 0.90, height: hf * 0.90)
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16)
        ctx.setLineWidth(1.5)
        ctx.stroke(safeRect)

        // Render clean centered SMPTE label using CoreText / NSAttributedString
        let graphicsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 28, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 16, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.78, alpha: 1.0)
        ]

        let title = NSAttributedString(string: "PRISMCAM STUDIO", attributes: titleAttrs)
        let sub = NSAttributedString(string: "SMPTE HD 1920×1080 · COLOR BARS", attributes: subAttrs)
        let tSize = title.size()
        let sSize = sub.size()
        title.draw(at: CGPoint(x: cx - tSize.width * 0.5, y: cy + 4))
        sub.draw(at: CGPoint(x: cx - sSize.width * 0.5, y: cy - 28))

        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }
}

// MARK: - 3. WhiteboardPlaceholderProvider

public final class WhiteboardPlaceholderProvider: VideoFrameProvider {
    public let sourceID: UUID
    public let isWhiteboardSource: Bool = true

    private static let canvasSize = CGSize(width: 1920, height: 1080)
    private static let canvasRect = CGRect(origin: .zero, size: canvasSize)

    private let stateLock = NSLock()
    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String = "Idle"
    private var _cachedBaseImage: CIImage?

    public var config: VideoSourceConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _config
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    public var statusText: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _statusText
    }

    public var whiteboardStyle: WhiteboardBackgroundStyle {
        config.whiteboardStyle
    }

    public init(config: VideoSourceConfig) {
        self.sourceID = config.id
        self._config = config
    }

    public func start() {
        stateLock.lock()
        _isRunning = true
        _statusText = "Whiteboard · \(_config.whiteboardStyle.rawValue)"
        stateLock.unlock()
    }

    public func stop() {
        stateLock.lock()
        _isRunning = false
        _statusText = "Stopped"
        stateLock.unlock()
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        stateLock.lock()
        let styleChanged = _config.whiteboardStyle != newConfig.whiteboardStyle
        _config = newConfig
        if styleChanged {
            _cachedBaseImage = nil
            if _isRunning {
                _statusText = "Whiteboard · \(newConfig.whiteboardStyle.rawValue)"
            }
        }
        stateLock.unlock()
    }

    public func latestImage() -> CIImage? {
        stateLock.lock()
        let style = _config.whiteboardStyle
        if let cached = _cachedBaseImage {
            stateLock.unlock()
            return cached
        }
        stateLock.unlock()

        let rendered = Self.renderWhiteboardBackground(style: style)

        stateLock.lock()
        if _config.whiteboardStyle == style {
            _cachedBaseImage = rendered
        }
        stateLock.unlock()

        return rendered
    }

    private static func renderWhiteboardBackground(style: WhiteboardBackgroundStyle) -> CIImage {
        switch style {
        case .transparent:
            return CIImage(color: CIColor.clear).cropped(to: canvasRect)

        case .cleanWhite:
            return CIImage(color: CIColor(red: 0.985, green: 0.987, blue: 0.992, alpha: 1.0))
                .cropped(to: canvasRect)

        case .darkChalk:
            return CIImage(color: CIColor(red: 0.11, green: 0.13, blue: 0.16, alpha: 1.0))
                .cropped(to: canvasRect)

        case .gridPaper, .dotGrid:
            let w = Int(canvasSize.width)
            let h = Int(canvasSize.height)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return CIImage(color: CIColor(red: 0.98, green: 0.98, blue: 0.99, alpha: 1.0)).cropped(to: canvasRect)
            }

            ctx.setFillColor(red: 0.985, green: 0.988, blue: 0.994, alpha: 1.0)
            ctx.fill(canvasRect)

            if style == .gridPaper {
                let minorStep: CGFloat = 40
                ctx.setStrokeColor(red: 0.78, green: 0.85, blue: 0.94, alpha: 0.55)
                ctx.setLineWidth(1.0)
                var x: CGFloat = 0
                while x <= canvasSize.width {
                    ctx.move(to: CGPoint(x: x, y: 0))
                    ctx.addLine(to: CGPoint(x: x, y: canvasSize.height))
                    x += minorStep
                }
                var y: CGFloat = 0
                while y <= canvasSize.height {
                    ctx.move(to: CGPoint(x: 0, y: y))
                    ctx.addLine(to: CGPoint(x: canvasSize.width, y: y))
                    y += minorStep
                }
                ctx.strokePath()

                let majorStep: CGFloat = 200
                ctx.setStrokeColor(red: 0.62, green: 0.74, blue: 0.90, alpha: 0.75)
                ctx.setLineWidth(1.5)
                x = 0
                while x <= canvasSize.width {
                    ctx.move(to: CGPoint(x: x, y: 0))
                    ctx.addLine(to: CGPoint(x: x, y: canvasSize.height))
                    x += majorStep
                }
                y = 0
                while y <= canvasSize.height {
                    ctx.move(to: CGPoint(x: 0, y: y))
                    ctx.addLine(to: CGPoint(x: canvasSize.width, y: y))
                    y += majorStep
                }
                ctx.strokePath()
            } else {
                let step: CGFloat = 40
                let radius: CGFloat = 2.2
                ctx.setFillColor(red: 0.68, green: 0.72, blue: 0.78, alpha: 0.85)
                var y: CGFloat = step * 0.5
                while y < canvasSize.height {
                    var x: CGFloat = step * 0.5
                    while x < canvasSize.width {
                        ctx.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
                        x += step
                    }
                    y += step
                }
            }

            if let cgImage = ctx.makeImage() {
                return CIImage(cgImage: cgImage)
            }
            return CIImage(color: CIColor(red: 0.985, green: 0.988, blue: 0.994, alpha: 1.0)).cropped(to: canvasRect)
        }
    }
}
