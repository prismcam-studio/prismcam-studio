import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import CryptoKit
import ImageIO
import QuartzCore
import MediaToolbox
import os
import PrismCamCore

public final class MediaAndPlaylistProvider: VideoFrameProvider, @unchecked Sendable {
    public struct PresentationExtractionResult: Sendable {
        public let slidePaths: [String]
        public let isApproximation: Bool
        public let warningMessage: String?

        public init(slidePaths: [String], isApproximation: Bool = false, warningMessage: String? = nil) {
            self.slidePaths = slidePaths
            self.isApproximation = isApproximation
            self.warningMessage = warningMessage
        }
    }

    public let sourceID: UUID

    private let stateLock = NSLock()
    private let controlQueue = DispatchQueue(label: "com.prismcam.sources.media.control", qos: .userInitiated)
    private let pdfPrefetchQueue = DispatchQueue(label: "com.prismcam.sources.media.pdfprefetch", qos: .utility)

    private var _config: VideoSourceConfig
    private var _isRunning: Bool = false
    private var _statusText: String = "Idle"
    private var _latestImage: CIImage?
    private var _frameSequence: UInt64 = 0
    private var _onNewFrame: (() -> Void)?
    private var _onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?

    /// Thread-safe callback fired when a slide/image switches or a new video frame arrives.
    public var onNewFrame: (() -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onNewFrame
        }
        set {
            stateLock.lock()
            _onNewFrame = newValue
            stateLock.unlock()
        }
    }

    /// Thread-safe callback invoked with decoded PCM audio `CMSampleBuffer`s from playing video files.
    public var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onAudioSampleBuffer
        }
        set {
            stateLock.lock()
            _onAudioSampleBuffer = newValue
            stateLock.unlock()
        }
    }

    // Playback state (guarded by stateLock)
    private var _items: [PlaylistItem] = []
    private var _currentIndex: Int = 0
    private var _loopMode: PlaylistLoopMode = .loopAll
    private var _shuffle: Bool = false
    private var _isPlaying: Bool = false
    private var _isCuePaused: Bool = false
    private var _userPausedManually: Bool = false
    private var _activeItemIsImage: Bool = false
    private var _activeFilePath: String?
    private var _configuredMediaFilePath: String?
    private var _imageDurationSeconds: Double = 6.0
    private var _imageElapsedSeconds: Double = 0.0
    private var _imageLastTickHostTime: CFTimeInterval = 0.0
    private var _stillImage: CIImage?
    private var _animatedFrames: [(image: CIImage, delay: Double)] = []
    private var _animatedTotalDuration: Double = 0.0
    private var _volume: Float = 1.0
    private var _isMuted: Bool = false
    private var _isPresentationApproximation: Bool = false
    private var _presentationWarningMessage: String?
    private var _pdfPageCache: [String: CIImage] = [:]
    private var _pdfPageCacheOrder: [String] = []
    private let maxCachedPDFPages: Int = 12
    private var _slideThumbCache: [String: CGImage] = [:]
    private var _slideThumbCacheOrder: [String] = []
    private let maxCachedSlideThumbs: Int = 80
    private var _cachedThumbPDFPath: String?
    private var _cachedThumbPDFDoc: CGPDFDocument?

    // Shuffle state (used on controlQueue)
    private var shuffleOrder: [Int] = []
    private var shufflePosition: Int = 0
    private var playbackHistory: [Int] = []

    // AVFoundation playback (mutated on controlQueue; read safely via stateLock for latestImage/progress)
    private var _player: AVPlayer?
    private var _playerItem: AVPlayerItem?
    private var _videoOutput: AVPlayerItemVideoOutput?
    private var _audioTapContext: MediaAudioTapContext?
    private var endObserver: NSObjectProtocol?
    private var slideTimer: DispatchSourceTimer?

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

    public var isPlaying: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isPlaying
    }

    public var currentIndex: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentIndex
    }

    public var itemCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _items.count
    }

    public var resolvedItemTitles: [String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _items.map { item in
            let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? URL(fileURLWithPath: item.filePath).lastPathComponent : t
        }
    }

    public var isSlideDeck: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _items.count > 1 && _items.allSatisfy(\.isImage)
    }

    /// True when the active presentation deck (e.g. text-only PPTX or thumbnail fallback)
    /// is an approximate rendering rather than pixel-exact slides.
    public var isPresentationApproximation: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isPresentationApproximation
    }

    /// User-facing explanation when `isPresentationApproximation` is true.
    public var presentationWarningMessage: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _presentationWarningMessage
    }

    /// Returns a cached slide thumbnail if already rasterized, without touching disk or CoreGraphics (`FIX-06`).
    public func cachedSlideThumbnail(at index: Int, maxDimension: CGFloat = 120) -> CGImage? {
        stateLock.withLock {
            guard index >= 0 && index < _items.count else { return nil }
            let key = "\(_items[index].filePath)#\(Int(maxDimension.rounded()))"
            return _slideThumbCache[key]
        }
    }

    /// Renders and caches a lightweight thumbnail for pre-flight slide deck inspection (`FIX-06`).
    /// Reuses an open `CGPDFDocument` handle and a bounded 80-item LRU cache so SwiftUI redraws stay O(1).
    public func slideThumbnail(at index: Int, maxDimension: CGFloat = 280) -> CGImage? {
        let lookup: (path: String, key: String, cached: CGImage?)? = stateLock.withLock {
            guard index >= 0 && index < _items.count else { return nil }
            let path = _items[index].filePath
            let key = "\(path)#\(Int(maxDimension.rounded()))"
            return (path, key, _slideThumbCache[key])
        }
        guard let lookup else { return nil }
        if let hit = lookup.cached {
            return hit
        }

        let rendered: CGImage?
        if let pdfRef = Self.parsePDFPageReference(lookup.path) {
            let doc: CGPDFDocument? = stateLock.withLock {
                if _cachedThumbPDFPath == pdfRef.pdfPath, let existing = _cachedThumbPDFDoc {
                    return existing
                }
                let opened = CGPDFDocument(URL(fileURLWithPath: pdfRef.pdfPath) as CFURL)
                _cachedThumbPDFPath = pdfRef.pdfPath
                _cachedThumbPDFDoc = opened
                return opened
            }
            rendered = doc.flatMap { Self.renderPDFPageCGImage(doc: $0, pageNumber: pdfRef.pageNumber, targetMaxDimension: maxDimension) }
        } else {
            let url = URL(fileURLWithPath: lookup.path)
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: Int(maxDimension),
                    kCGImageSourceCreateThumbnailWithTransform: true
                ]
                rendered = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
            } else {
                rendered = nil
            }
        }

        if let rendered {
            stateLock.withLock {
                _slideThumbCache[lookup.key] = rendered
                _slideThumbCacheOrder.removeAll { $0 == lookup.key }
                _slideThumbCacheOrder.append(lookup.key)
                while _slideThumbCacheOrder.count > maxCachedSlideThumbs {
                    let evicted = _slideThumbCacheOrder.removeFirst()
                    _slideThumbCache.removeValue(forKey: evicted)
                }
            }
        }
        return rendered
    }

    /// Asynchronously renders a cached slide thumbnail off `@MainActor` so SwiftUI filmstrips never hitch (`FIX-06`).
    public func slideThumbnailAsync(at index: Int, maxDimension: CGFloat = 120) async -> CGImage? {
        if let hit = cachedSlideThumbnail(at: index, maxDimension: maxDimension) {
            return hit
        }
        return await withCheckedContinuation { continuation in
            pdfPrefetchQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                let img = self.slideThumbnail(at: index, maxDimension: maxDimension)
                continuation.resume(returning: img)
            }
        }
    }

    public var latestFrameSequence: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _frameSequence
    }

    public var volume: Float {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _volume
        }
        set {
            let clamped = max(0.0, min(2.0, newValue))
            stateLock.lock()
            _volume = clamped
            let player = _player
            stateLock.unlock()
            player?.volume = clamped
        }
    }

    public var isMuted: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isMuted
        }
        set {
            stateLock.lock()
            _isMuted = newValue
            let player = _player
            stateLock.unlock()
            player?.isMuted = newValue
        }
    }

    public var currentItemTitle: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        if _currentIndex >= 0 && _currentIndex < _items.count {
            let title = _items[_currentIndex].title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return title }
            return URL(fileURLWithPath: _items[_currentIndex].filePath).lastPathComponent
        }
        if let path = _config.filePath, !path.isEmpty {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        return _config.name
    }

    public var currentProgress: Double {
        stateLock.lock()
        let isImage = _activeItemIsImage
        let imageElapsed = _imageElapsedSeconds
        let imageDur = max(0.1, _imageDurationSeconds)
        let playing = _isPlaying
        let lastTick = _imageLastTickHostTime
        let player = _player
        let item = _playerItem
        stateLock.unlock()

        if isImage {
            var elapsed = imageElapsed
            if playing && lastTick > 0 {
                elapsed += max(0, CACurrentMediaTime() - lastTick)
            }
            return max(0.0, min(1.0, elapsed / imageDur))
        }

        guard let player, let item else { return 0.0 }
        let duration = CMTimeGetSeconds(item.duration)
        guard duration.isFinite && duration > 0.0 else { return 0.0 }
        let current = CMTimeGetSeconds(player.currentTime())
        guard current.isFinite else { return 0.0 }
        return max(0.0, min(1.0, current / duration))
    }

    public init(config: VideoSourceConfig) {
        self.sourceID = config.id
        self._config = config
        applyConfigFieldsToState(config, preserveCurrentIndex: false)
    }

    deinit {
        _audioTapContext?.invalidate()
        _playerItem?.audioMix = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        slideTimer?.cancel()
        _player?.pause()
    }

    // MARK: - VideoFrameProvider

    public func start() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.startOnControlQueue()
        }
    }

    public func stop() {
        stateLock.withLock {
            _slideThumbCache.removeAll()
            _slideThumbCacheOrder.removeAll()
            _cachedThumbPDFPath = nil
            _cachedThumbPDFDoc = nil
        }
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stopOnControlQueue()
        }
    }

    public func updateConfig(_ newConfig: VideoSourceConfig) {
        stateLock.withLock {
            if newConfig.filePath != _config.filePath || newConfig.playlist.items != _config.playlist.items {
                _slideThumbCache.removeAll()
                _slideThumbCacheOrder.removeAll()
                _cachedThumbPDFPath = nil
                _cachedThumbPDFDoc = nil
            }
        }
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.updateConfigOnControlQueue(newConfig)
        }
    }

    public func latestImage() -> CIImage? {
        stateLock.lock()
        let isImage = _activeItemIsImage
        let still = _stillImage
        let animated = _animatedFrames
        let animTotal = _animatedTotalDuration
        let playing = _isPlaying
        let imageElapsed = _imageElapsedSeconds
        let lastTick = _imageLastTickHostTime
        let videoOutput = _videoOutput
        let player = _player
        let cached = _latestImage
        stateLock.unlock()

        if isImage {
            if !animated.isEmpty && animTotal > 0.0 {
                var elapsed = imageElapsed
                if playing && lastTick > 0 {
                    elapsed += max(0, CACurrentMediaTime() - lastTick)
                }
                let timeInCycle = elapsed.truncatingRemainder(dividingBy: animTotal)
                var accum = 0.0
                for frame in animated {
                    accum += frame.delay
                    if timeInCycle <= accum {
                        return frame.image
                    }
                }
                return animated.last?.image ?? still ?? cached
            }
            return still ?? cached
        }

        guard let videoOutput, let player else {
            return cached
        }

        let hostTime = CACurrentMediaTime()
        let hostItemTime = videoOutput.itemTime(forHostTime: hostTime)
        let currentItemTime = player.currentTime()

        var candidateTime: CMTime?
        if hostItemTime.isValid && !hostItemTime.isIndefinite && videoOutput.hasNewPixelBuffer(forItemTime: hostItemTime) {
            candidateTime = hostItemTime
        } else if currentItemTime.isValid && !currentItemTime.isIndefinite && videoOutput.hasNewPixelBuffer(forItemTime: currentItemTime) {
            candidateTime = currentItemTime
        }

        if let time = candidateTime,
           let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
            let image = CIImage(cvPixelBuffer: pixelBuffer)
            stateLock.lock()
            _latestImage = image
            _frameSequence &+= 1
            stateLock.unlock()
            return image
        }

        return cached
    }

    // MARK: - Playlist & Transport Controls

    /// Current media playback time in seconds (0 when stopped or image).
    public var currentPlaybackSeconds: Double {
        stateLock.lock()
        let isImage = _activeItemIsImage
        let imageElapsed = _imageElapsedSeconds
        let playing = _isPlaying
        let lastTick = _imageLastTickHostTime
        let player = _player
        stateLock.unlock()
        if isImage {
            var elapsed = imageElapsed
            if playing && lastTick > 0 {
                elapsed += max(0, CACurrentMediaTime() - lastTick)
            }
            return max(0.0, elapsed)
        }
        guard let player else { return 0.0 }
        let secs = CMTimeGetSeconds(player.currentTime())
        return secs.isFinite ? max(0.0, secs) : 0.0
    }

    public var isCuePaused: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isCuePaused
    }

    /// Separates offstage preload/cueing (hover, Studio Preview, warm grace) from live Program playback (`OPT-01`).
    /// When `cuePaused == true`, the provider loads and decodes frame 0 while holding the playhead paused;
    /// when transitioning to `cuePaused == false` on Program cut, playback begins cleanly from the cue point
    /// unless the user manually paused the clip or the item is a manual slide deck.
    public func setCuePaused(_ cuePaused: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.setCuePausedOnControlQueue(cuePaused)
        }
    }

    private func setCuePausedOnControlQueue(_ cuePaused: Bool) {
        stateLock.lock()
        let changed = (_isCuePaused != cuePaused)
        _isCuePaused = cuePaused
        let running = _isRunning
        let playing = _isPlaying
        let userPaused = _userPausedManually
        let isDeck = _items.count > 1 && _items.allSatisfy(\.isImage)
        let playlistAllowsPlay = (_config.kind != .mediaPlaylist) || _config.playlist.isPlaying
        stateLock.unlock()

        guard changed && running else { return }
        if cuePaused {
            if playing {
                pauseOnControlQueue(userInitiated: false)
            }
        } else {
            if !playing && !userPaused && !isDeck && playlistAllowsPlay {
                playOnControlQueue()
            }
        }
    }

    public func play() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.withLock { self._userPausedManually = false }
            self.playOnControlQueue()
        }
    }

    public func pause() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.pauseOnControlQueue(userInitiated: true)
        }
    }

    public func nextItem() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.advanceItemOnControlQueue(userInitiated: true)
        }
    }

    public func previousItem() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.previousItemOnControlQueue()
        }
    }

    public func selectItem(at index: Int) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.selectItemOnControlQueue(at: index, recordHistory: true)
        }
    }

    public func seek(toNormalized progress: Double) {
        let clamped = max(0.0, min(1.0, progress))
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.seekOnControlQueue(toNormalized: clamped)
        }
    }

    // MARK: - Internal Control Queue Logic

    private func startOnControlQueue() {
        stateLock.lock()
        _isRunning = true
        let items = _items
        let idx = _currentIndex
        let isDeck = items.count > 1 && items.allSatisfy(\.isImage)
        // Pause single-file slide decks on Slide 1 by default AND hold offstage preloaded clips paused
        // at their cue point (`_isCuePaused`) until cut live to Program (`OPT-01`).
        let baseShouldPlay = _config.kind == .mediaPlaylist
            ? _config.playlist.isPlaying
            : !isDeck
        let shouldPlay = baseShouldPlay && !_isCuePaused && !_userPausedManually
        stateLock.unlock()

        rebuildShuffleOrder(anchorIndex: idx)

        guard !items.isEmpty else {
            setStatus("No media file selected")
            return
        }

        loadItemOnControlQueue(at: max(0, min(idx, items.count - 1)), autoPlay: shouldPlay)
        ensureSlideTimerRunning()
    }

    private func stopOnControlQueue() {
        slideTimer?.cancel()
        slideTimer = nil
        teardownPlayerOnControlQueue()

        stateLock.lock()
        _isRunning = false
        _isPlaying = false
        _userPausedManually = false
        _statusText = "Stopped"
        _activeFilePath = nil
        _latestImage = nil
        _stillImage = nil
        _animatedFrames = []
        _animatedTotalDuration = 0
        _pdfPageCache.removeAll()
        _pdfPageCacheOrder.removeAll()
        stateLock.unlock()
    }

    private func updateConfigOnControlQueue(_ newConfig: VideoSourceConfig) {
        stateLock.lock()
        let oldConfig = _config
        let wasRunning = _isRunning
        let previousActivePath = _activeFilePath
        let previousIndex = _currentIndex
        _config = newConfig
        stateLock.unlock()

        let explicitIndexChanged =
            newConfig.kind == .mediaPlaylist &&
            oldConfig.playlist.currentIndex != newConfig.playlist.currentIndex

        applyConfigFieldsToState(newConfig, preserveCurrentIndex: !explicitIndexChanged)

        stateLock.lock()
        let items = _items
        let idx = _currentIndex
        let shuffleChanged = oldConfig.playlist.shuffle != newConfig.playlist.shuffle
        let playingFlagChanged =
            newConfig.kind == .mediaPlaylist &&
            oldConfig.playlist.isPlaying != newConfig.playlist.isPlaying
        let newDesiredPath: String? = (idx >= 0 && idx < items.count) ? items[idx].filePath : nil
        let newDuration: Double = (idx >= 0 && idx < items.count) ? max(0.25, items[idx].durationSeconds) : 6.0
        _imageDurationSeconds = newDuration
        stateLock.unlock()

        if shuffleChanged {
            rebuildShuffleOrder(anchorIndex: idx)
        }

        guard wasRunning else { return }

        if items.isEmpty {
            teardownPlayerOnControlQueue()
            stateLock.lock()
            _activeFilePath = nil
            _stillImage = nil
            _animatedFrames = []
            _latestImage = nil
            _isPlaying = false
            _statusText = "No media file selected"
            stateLock.unlock()
            return
        }

        let needsReload =
            previousActivePath != newDesiredPath ||
            explicitIndexChanged ||
            (previousIndex != idx)

        if needsReload {
            let isDeck = items.count > 1 && items.allSatisfy(\.isImage)
            let cuePaused = stateLock.withLock { _isCuePaused }
            let autoPlay = !cuePaused && (newConfig.kind == .mediaPlaylist
                ? newConfig.playlist.isPlaying
                : !isDeck)
            loadItemOnControlQueue(at: idx, autoPlay: autoPlay)
        } else if playingFlagChanged {
            let cuePaused = stateLock.withLock { _isCuePaused }
            if newConfig.playlist.isPlaying && !cuePaused {
                stateLock.withLock { _userPausedManually = false }
                playOnControlQueue()
            } else {
                pauseOnControlQueue(userInitiated: !newConfig.playlist.isPlaying)
            }
        }
    }

    private func applyConfigFieldsToState(_ cfg: VideoSourceConfig, preserveCurrentIndex: Bool) {
        // Expand presentation decks (.pptx / .key / .odp / multi-page .pdf) outside stateLock
        let expandedResult: (items: [PlaylistItem], isApprox: Bool, warning: String?)
        let resolvedLoopMode: PlaylistLoopMode
        let resolvedShuffle: Bool
        var mediaFilePath: String? = nil

        switch cfg.kind {
        case .mediaPlaylist:
            expandedResult = Self.expandPresentationItemsDetailed(cfg.playlist.items)
            resolvedLoopMode = cfg.playlist.loopMode
            resolvedShuffle = cfg.playlist.shuffle

        case .mediaFile:
            if let rawPath = cfg.filePath, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
                mediaFilePath = path
                let url = URL(fileURLWithPath: path)
                let baseItem = PlaylistItem(
                    title: url.lastPathComponent,
                    filePath: path,
                    isImage: Self.isImagePath(path),
                    durationSeconds: 10.0
                )
                expandedResult = Self.expandPresentationItemsDetailed([baseItem])
            } else {
                expandedResult = ([], false, nil)
            }
            if expandedResult.items.count > 1 {
                resolvedLoopMode = cfg.loopMedia ? .loopAll : .off
            } else {
                resolvedLoopMode = cfg.loopMedia ? .loopOne : .off
            }
            resolvedShuffle = false

        default:
            expandedResult = ([], false, nil)
            resolvedLoopMode = .off
            resolvedShuffle = false
        }

        let resolvedItems = expandedResult.items

        stateLock.lock()
        defer { stateLock.unlock() }

        let previousMediaPath = _configuredMediaFilePath
        _configuredMediaFilePath = mediaFilePath
        _items = resolvedItems
        _isPresentationApproximation = expandedResult.isApprox
        _presentationWarningMessage = expandedResult.warning
        _loopMode = resolvedLoopMode
        _shuffle = resolvedShuffle

        switch cfg.kind {
        case .mediaPlaylist:
            if _items.isEmpty {
                _currentIndex = 0
            } else if preserveCurrentIndex {
                _currentIndex = max(0, min(_currentIndex, _items.count - 1))
            } else {
                _currentIndex = max(0, min(cfg.playlist.currentIndex, _items.count - 1))
            }

        case .mediaFile:
            if _items.isEmpty {
                _currentIndex = 0
            } else if preserveCurrentIndex && previousMediaPath == mediaFilePath {
                _currentIndex = max(0, min(_currentIndex, _items.count - 1))
            } else {
                _currentIndex = 0
            }

        default:
            _currentIndex = 0
        }
    }

    private func playOnControlQueue() {
        stateLock.lock()
        if !_isRunning {
            stateLock.unlock()
            startOnControlQueue()
            return
        }
        guard !_items.isEmpty else {
            stateLock.unlock()
            return
        }
        let isImage = _activeItemIsImage
        let player = _player
        let item = _playerItem
        _isPlaying = true
        if isImage {
            _imageLastTickHostTime = CACurrentMediaTime()
            if _imageElapsedSeconds >= max(0.1, _imageDurationSeconds) {
                _imageElapsedSeconds = 0
            }
        }
        stateLock.unlock()

        if !isImage, let player {
            if let item {
                let dur = CMTimeGetSeconds(item.duration)
                let cur = CMTimeGetSeconds(player.currentTime())
                if dur.isFinite && cur.isFinite && dur > 0 && cur >= dur - 0.05 {
                    player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
            player.play()
        }
        updateStatusForCurrentItem()
    }

    private func pauseOnControlQueue(userInitiated: Bool = false) {
        stateLock.lock()
        if userInitiated {
            _userPausedManually = true
        }
        if _activeItemIsImage && _isPlaying && _imageLastTickHostTime > 0 {
            _imageElapsedSeconds += max(0, CACurrentMediaTime() - _imageLastTickHostTime)
        }
        _imageLastTickHostTime = 0
        _isPlaying = false
        let player = _player
        stateLock.unlock()

        player?.pause()
        updateStatusForCurrentItem()
    }

    private func selectItemOnControlQueue(at index: Int, recordHistory: Bool) {
        stateLock.lock()
        let count = _items.count
        let oldIndex = _currentIndex
        let isDeck = _items.count > 1 && _items.allSatisfy(\.isImage)
        let keepPlaying = isDeck ? _isPlaying : (_isPlaying || !_isRunning)
        stateLock.unlock()

        guard count > 0 else { return }
        let clamped = max(0, min(index, count - 1))
        if recordHistory && oldIndex != clamped {
            playbackHistory.append(oldIndex)
            if playbackHistory.count > 100 {
                playbackHistory.removeFirst()
            }
        }

        if let pos = shuffleOrder.firstIndex(of: clamped) {
            shufflePosition = pos
        }

        loadItemOnControlQueue(at: clamped, autoPlay: keepPlaying)
    }

    private func advanceItemOnControlQueue(userInitiated: Bool) {
        stateLock.lock()
        let count = _items.count
        let current = _currentIndex
        let loopMode = _loopMode
        let shuffle = _shuffle
        let isImage = _activeItemIsImage
        stateLock.unlock()

        guard count > 0 else { return }

        if !userInitiated && loopMode == .loopOne {
            if isImage {
                stateLock.lock()
                _imageElapsedSeconds = 0
                _imageLastTickHostTime = CACurrentMediaTime()
                stateLock.unlock()
            } else {
                stateLock.lock()
                let player = _player
                let shouldLoopPlay = _isRunning && _isPlaying && !_isCuePaused
                stateLock.unlock()
                player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] _ in
                    guard let self, let player else { return }
                    let stillPlayable: Bool = self.stateLock.withLock {
                        self._isRunning && self._isPlaying && !self._isCuePaused && self._player === player
                    }
                    if stillPlayable {
                        player.play()
                    }
                }
                if !shouldLoopPlay {
                    player?.pause()
                }
            }
            return
        }

        if count == 1 {
            stateLock.lock()
            let cuePaused = _isCuePaused
            stateLock.unlock()
            if loopMode == .loopAll || loopMode == .loopOne || userInitiated {
                seekOnControlQueue(toNormalized: 0.0)
                if (userInitiated || loopMode != .off) && !cuePaused {
                    playOnControlQueue()
                }
            } else {
                pauseOnControlQueue()
            }
            return
        }

        let nextIndex: Int?
        if shuffle {
            if shuffleOrder.count != count {
                rebuildShuffleOrder(anchorIndex: current)
            }
            if shufflePosition + 1 < shuffleOrder.count {
                shufflePosition += 1
                nextIndex = shuffleOrder[shufflePosition]
            } else if loopMode == .loopAll || userInitiated {
                rebuildShuffleOrder(anchorIndex: nil, avoidFirst: current)
                shufflePosition = 0
                nextIndex = shuffleOrder.first
            } else {
                nextIndex = nil
            }
        } else {
            if current + 1 < count {
                nextIndex = current + 1
            } else if loopMode == .loopAll || userInitiated {
                nextIndex = 0
            } else {
                nextIndex = nil
            }
        }

        if let target = nextIndex {
            playbackHistory.append(current)
            if playbackHistory.count > 100 {
                playbackHistory.removeFirst()
            }
            stateLock.lock()
            let wasPlaying = _isPlaying
            let cuePaused = _isCuePaused
            let isDeck = _items.count > 1 && _items.allSatisfy(\.isImage)
            stateLock.unlock()
            let nextAutoPlay = !cuePaused && ((userInitiated && isDeck) ? wasPlaying : true)
            loadItemOnControlQueue(at: target, autoPlay: nextAutoPlay)
        } else {
            pauseOnControlQueue()
            setStatus("Finished · \(currentItemTitle)")
        }
    }

    private func previousItemOnControlQueue() {
        stateLock.lock()
        let count = _items.count
        let current = _currentIndex
        let wasPlaying = _isPlaying
        let cuePaused = _isCuePaused
        let isDeck = _items.count > 1 && _items.allSatisfy(\.isImage)
        stateLock.unlock()

        guard count > 0 else { return }
        let prevAutoPlay = !cuePaused && (isDeck ? wasPlaying : true)

        if let prev = playbackHistory.popLast(), prev >= 0 && prev < count {
            if let pos = shuffleOrder.firstIndex(of: prev) {
                shufflePosition = pos
            }
            loadItemOnControlQueue(at: prev, autoPlay: prevAutoPlay)
            return
        }

        let target = (current - 1 + count) % count
        if let pos = shuffleOrder.firstIndex(of: target) {
            shufflePosition = pos
        }
        loadItemOnControlQueue(at: target, autoPlay: prevAutoPlay)
    }

    private func seekOnControlQueue(toNormalized progress: Double) {
        stateLock.lock()
        let isImage = _activeItemIsImage
        let duration = max(0.1, _imageDurationSeconds)
        let player = _player
        let item = _playerItem
        if isImage {
            _imageElapsedSeconds = progress * duration
            if _isPlaying {
                _imageLastTickHostTime = CACurrentMediaTime()
            }
        }
        stateLock.unlock()

        if !isImage, let player, let item {
            let durSeconds = CMTimeGetSeconds(item.duration)
            guard durSeconds.isFinite && durSeconds > 0 else { return }
            let target = CMTime(seconds: progress * durSeconds, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    private func loadItemOnControlQueue(at index: Int, autoPlay: Bool) {
        teardownPlayerOnControlQueue()

        stateLock.lock()
        guard index >= 0 && index < _items.count else {
            stateLock.unlock()
            return
        }
        let item = _items[index]
        _currentIndex = index
        _activeFilePath = item.filePath
        _imageDurationSeconds = max(0.25, item.durationSeconds)
        _imageElapsedSeconds = 0.0
        _imageLastTickHostTime = autoPlay ? CACurrentMediaTime() : 0.0
        _isPlaying = autoPlay
        _stillImage = nil
        _animatedFrames = []
        _animatedTotalDuration = 0
        _latestImage = nil
        _frameSequence &+= 1
        let currentVol = _volume
        let currentMuted = _isMuted
        stateLock.unlock()

        // Lazy on-demand PDF page reference (FIX-06: zero upfront 250-page render stall or silent truncation!)
        if let pdfRef = Self.parsePDFPageReference(item.filePath) {
            let pdfURL = URL(fileURLWithPath: pdfRef.pdfPath)
            guard FileManager.default.fileExists(atPath: pdfURL.path) else {
                stateLock.lock()
                _activeItemIsImage = true
                _statusText = "File not found: \(pdfURL.lastPathComponent)"
                stateLock.unlock()
                return
            }
            let cacheKey = Self.pdfPageCacheKey(pdfPath: pdfRef.pdfPath, pageNumber: pdfRef.pageNumber)
            let cachedPage: CIImage? = stateLock.withLock { _pdfPageCache[cacheKey] }
            let rendered: CIImage?
            if let cachedPage {
                rendered = cachedPage
            } else if let doc = CGPDFDocument(pdfURL as CFURL),
                      let cg = Self.renderPDFPageCGImage(doc: doc, pageNumber: pdfRef.pageNumber) {
                let ci = CIImage(cgImage: cg)
                storePDFPageInCache(key: cacheKey, image: ci)
                rendered = ci
            } else {
                rendered = nil
            }
            stateLock.lock()
            _activeItemIsImage = true
            _stillImage = rendered
            _animatedFrames = []
            _animatedTotalDuration = 0
            _latestImage = rendered
            _frameSequence &+= 1
            let runningNow = _isRunning
            if rendered == nil {
                _statusText = "Could not render PDF page \(pdfRef.pageNumber): \(pdfURL.lastPathComponent)"
            }
            stateLock.unlock()
            if rendered != nil {
                updateStatusForCurrentItem()
                onNewFrame?()
                prefetchAdjacentPDFPages(aroundIndex: index)
            }
            if runningNow {
                ensureSlideTimerRunning()
            }
            return
        }

        let fileURL = URL(fileURLWithPath: item.filePath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            stateLock.lock()
            _activeItemIsImage = true
            _stillImage = nil
            _animatedFrames = []
            _latestImage = nil
            _statusText = "File not found: \(fileURL.lastPathComponent)"
            stateLock.unlock()
            return
        }

        if Self.isPresentationPath(item.filePath) {
            stateLock.lock()
            _activeItemIsImage = true
            _stillImage = nil
            _animatedFrames = []
            _animatedTotalDuration = 0
            _latestImage = nil
            _statusText = "No slides extracted from \(fileURL.lastPathComponent)"
            stateLock.unlock()
            return
        }

        let treatAsImage = item.isImage || Self.isImagePath(item.filePath)

        if treatAsImage {
            let loaded = Self.loadImageOrPDF(from: fileURL)
            stateLock.lock()
            _activeItemIsImage = true
            _stillImage = loaded.still
            _animatedFrames = loaded.animatedFrames
            _animatedTotalDuration = loaded.totalDuration
            _latestImage = loaded.animatedFrames.first?.image ?? loaded.still
            _frameSequence &+= 1
            let decodedOK = loaded.still != nil || !loaded.animatedFrames.isEmpty
            let runningNow = _isRunning
            if !decodedOK {
                _statusText = "Could not decode image: \(fileURL.lastPathComponent)"
            }
            stateLock.unlock()
            if decodedOK {
                updateStatusForCurrentItem()
                onNewFrame?()
            }
            if runningNow {
                ensureSlideTimerRunning()
            }
        } else {
            let asset = AVURLAsset(url: fileURL)
            let playerItem = AVPlayerItem(asset: asset)
            let outputAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ]
            let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttrs)
            playerItem.add(videoOutput)

            let player = AVPlayer(playerItem: playerItem)
            player.actionAtItemEnd = .none
            player.volume = currentVol
            player.isMuted = currentMuted

            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: playerItem,
                queue: nil
            ) { [weak self] _ in
                self?.controlQueue.async {
                    self?.advanceItemOnControlQueue(userInitiated: false)
                }
            }

            stateLock.lock()
            _activeItemIsImage = false
            _stillImage = nil
            _animatedFrames = []
            _animatedTotalDuration = 0
            _player = player
            _playerItem = playerItem
            _videoOutput = videoOutput
            stateLock.unlock()

            // Attach non-destructive MTAudioProcessingTap on the first audio track (if any)
            // so video file audio mixes into recordings and RTMP streams.
            Task { [weak self, weak playerItem] in
                guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
                      let audioTrack = tracks.first else {
                    return
                }
                self?.controlQueue.async { [weak self, weak playerItem] in
                    guard let self, let playerItem else { return }
                    let isStillActive: Bool = self.stateLock.withLock { self._playerItem === playerItem }
                    guard isStillActive else { return }
                    self.attachAudioTapOnControlQueue(to: playerItem, audioTrack: audioTrack)
                }
            }

            if autoPlay {
                player.play()
            } else {
                // Prime frame 0 synchronously/quickly while holding the AVPlayer playhead strictly at 0.0 s
                // so hover preloads and Studio Mode Preview display a crisp cue frame without advancing time (`OPT-01`).
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                Task.detached(priority: .utility) { [weak self, weak playerItem] in
                    let generator = AVAssetImageGenerator(asset: asset)
                    generator.appliesPreferredTrackTransform = true
                    generator.requestedTimeToleranceBefore = .zero
                    generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
                    guard let cg = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return }
                    let ci = CIImage(cgImage: cg)
                    self?.controlQueue.async { [weak self, weak playerItem] in
                        guard let self, let playerItem else { return }
                        var updated = false
                        self.stateLock.lock()
                        if self._playerItem === playerItem && self._latestImage == nil {
                            self._latestImage = ci
                            self._frameSequence &+= 1
                            updated = true
                        }
                        self.stateLock.unlock()
                        if updated {
                            self.onNewFrame?()
                        }
                    }
                }
            }
            updateStatusForCurrentItem()
        }
    }

    private func teardownPlayerOnControlQueue() {
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
        stateLock.lock()
        let oldPlayer = _player
        let oldItem = _playerItem
        let oldOutput = _videoOutput
        let oldTapContext = _audioTapContext
        _player = nil
        _playerItem = nil
        _videoOutput = nil
        _audioTapContext = nil
        stateLock.unlock()

        oldTapContext?.invalidate()
        oldItem?.audioMix = nil
        oldPlayer?.pause()
        if let oldItem, let oldOutput {
            oldItem.remove(oldOutput)
        }
    }

    // MARK: - Non-Destructive Audio Tap (Media Audio -> AudioMixerEngine)

    private final class MediaAudioTapContext: @unchecked Sendable {
        private struct State {
            weak var provider: MediaAndPlaylistProvider?
            var processingFormat: AudioStreamBasicDescription?
            var invalidated: Bool = false
        }
        private let state: OSAllocatedUnfairLock<State>

        init(provider: MediaAndPlaylistProvider) {
            self.state = OSAllocatedUnfairLock(initialState: State(provider: provider))
        }

        func invalidate() {
            state.withLock {
                $0.invalidated = true
                $0.provider = nil
            }
        }

        func setProcessingFormat(_ format: AudioStreamBasicDescription?) {
            state.withLock {
                $0.processingFormat = format
            }
        }

        func snapshot() -> (provider: MediaAndPlaylistProvider?, format: AudioStreamBasicDescription?) {
            state.withLock {
                $0.invalidated ? (nil, nil) : ($0.provider, $0.processingFormat)
            }
        }
    }

    private func attachAudioTapOnControlQueue(to playerItem: AVPlayerItem, audioTrack: AVAssetTrack) {
        let context = MediaAudioTapContext(provider: self)
        let unmanagedContext = Unmanaged.passRetained(context)

        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: unmanagedContext.toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<MediaAudioTapContext>.fromOpaque(storage).release()
            },
            prepare: { tap, _, processingFormat in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<MediaAudioTapContext>.fromOpaque(storage).takeUnretainedValue()
                ctx.setProcessingFormat(processingFormat.pointee)
            },
            unprepare: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<MediaAudioTapContext>.fromOpaque(storage).takeUnretainedValue()
                ctx.setProcessingFormat(nil)
            },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap,
                    numberFrames,
                    bufferListInOut,
                    flagsOut,
                    nil,
                    numberFramesOut
                )
                guard status == noErr else { return }

                let actualFrames = Int(numberFramesOut.pointee)
                guard actualFrames > 0 else { return }

                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<MediaAudioTapContext>.fromOpaque(storage).takeUnretainedValue()
                let (provider, asbdOpt) = ctx.snapshot()
                guard let provider,
                      let callback = provider.onAudioSampleBuffer,
                      let asbd = asbdOpt else {
                    return
                }

                if let sampleBuffer = MediaAndPlaylistProvider.makeAudioSampleBuffer(
                    from: bufferListInOut,
                    frameCount: actualFrames,
                    asbd: asbd
                ) {
                    callback(sampleBuffer)
                }
            }
        )

        let (status, tapOut) = Self.invokeAudioTapCreate(
            MTAudioProcessingTapCreate,
            callbacks: &callbacks,
            flags: kMTAudioProcessingTapCreationFlag_PostEffects
        )
        guard status == noErr, let tap = tapOut else {
            unmanagedContext.release()
            return
        }

        let inputParams = AVMutableAudioMixInputParameters(track: audioTrack)
        inputParams.audioTapProcessor = tap
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = [inputParams]

        stateLock.lock()
        let stillSameItem = (_playerItem === playerItem)
        if stillSameItem {
            _audioTapContext = context
        }
        stateLock.unlock()

        if stillSameItem {
            playerItem.audioMix = audioMix
        } else {
            context.invalidate()
        }
    }

    /// SDK-portable overload for `MTAudioProcessingTapCreate` on macOS 14/15 SDKs (Xcode 16)
    /// where the out-parameter is `Unmanaged<MTAudioProcessingTap>?`.
    private static func invokeAudioTapCreate(
        _ createFn: (
            CFAllocator?,
            UnsafePointer<MTAudioProcessingTapCallbacks>,
            MTAudioProcessingTapCreationFlags,
            UnsafeMutablePointer<Unmanaged<MTAudioProcessingTap>?>
        ) -> OSStatus,
        callbacks: UnsafePointer<MTAudioProcessingTapCallbacks>,
        flags: MTAudioProcessingTapCreationFlags
    ) -> (OSStatus, MTAudioProcessingTap?) {
        var unmanagedTap: Unmanaged<MTAudioProcessingTap>?
        let status = createFn(kCFAllocatorDefault, callbacks, flags, &unmanagedTap)
        return (status, unmanagedTap?.takeRetainedValue())
    }

    /// SDK-portable overload for `MTAudioProcessingTapCreate` on macOS 26+ SDKs (Xcode 26)
    /// where Apple's CF overlay imports the out-parameter as ARC-managed `MTAudioProcessingTap?`.
    private static func invokeAudioTapCreate(
        _ createFn: (
            CFAllocator?,
            UnsafePointer<MTAudioProcessingTapCallbacks>,
            MTAudioProcessingTapCreationFlags,
            UnsafeMutablePointer<MTAudioProcessingTap?>
        ) -> OSStatus,
        callbacks: UnsafePointer<MTAudioProcessingTapCallbacks>,
        flags: MTAudioProcessingTapCreationFlags
    ) -> (OSStatus, MTAudioProcessingTap?) {
        var tap: MTAudioProcessingTap?
        let status = createFn(kCFAllocatorDefault, callbacks, flags, &tap)
        return (status, tap)
    }

    private static func makeAudioSampleBuffer(
        from bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int,
        asbd: AudioStreamBasicDescription
    ) -> CMSampleBuffer? {
        var mutableASBD = asbd
        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &mutableASBD,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(asbd.mSampleRate)))),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: CMItemCount(frameCount),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr, let sampleBuffer else { return nil }

        let setStatus = CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            bufferList: bufferList
        )
        guard setStatus == noErr else { return nil }
        return sampleBuffer
    }

    private func ensureSlideTimerRunning() {
        if slideTimer != nil { return }
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.handleSlideTickOnControlQueue()
        }
        timer.resume()
        slideTimer = timer
    }

    private func handleSlideTickOnControlQueue() {
        stateLock.lock()
        guard _isRunning && _isPlaying && _activeItemIsImage && !_items.isEmpty else {
            stateLock.unlock()
            return
        }
        let now = CACurrentMediaTime()
        if _imageLastTickHostTime > 0 {
            _imageElapsedSeconds += max(0, now - _imageLastTickHostTime)
        }
        _imageLastTickHostTime = now
        let elapsed = _imageElapsedSeconds
        let duration = max(0.25, _imageDurationSeconds)
        stateLock.unlock()

        if elapsed >= duration {
            advanceItemOnControlQueue(userInitiated: false)
        }
    }

    private func rebuildShuffleOrder(anchorIndex: Int?, avoidFirst: Int? = nil) {
        stateLock.lock()
        let count = _items.count
        stateLock.unlock()

        guard count > 0 else {
            shuffleOrder = []
            shufflePosition = 0
            return
        }

        var indices = Array(0..<count)
        indices.shuffle()

        if let anchorIndex, anchorIndex >= 0 && anchorIndex < count {
            if let existingPos = indices.firstIndex(of: anchorIndex) {
                indices.swapAt(0, existingPos)
            }
            shufflePosition = 0
        } else {
            if let avoidFirst, count > 1, indices.first == avoidFirst {
                indices.swapAt(0, 1)
            }
            shufflePosition = 0
        }
        shuffleOrder = indices
    }

    private func updateStatusForCurrentItem() {
        stateLock.lock()
        let playing = _isPlaying
        let isImage = _activeItemIsImage
        let idx = _currentIndex
        let count = _items.count
        stateLock.unlock()

        let title = currentItemTitle
        let prefix = playing ? (isImage ? "Slide" : "Playing") : "Paused"
        let counter = count > 1 ? " (\(idx + 1)/\(count))" : ""
        setStatus("\(prefix)\(counter) · \(title)")
    }

    private func setStatus(_ status: String) {
        stateLock.lock()
        _statusText = status
        stateLock.unlock()
    }

    // MARK: - Image / Animated / PDF / Presentation Slide Deck Helpers

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "bmp", "gif", "webp", "pdf", "icns"
    ]

    private static let rasterSlideExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "bmp", "gif", "webp"
    ]

    private static let presentationExtensions: Set<String> = [
        "pptx", "key", "odp"
    ]

    private static let presentationCacheLock = NSLock()
    private static var presentationSlidesCache: [String: PresentationExtractionResult] = [:]

    private static let pdfPageRefPrefix = "prismcam-pdf-page://"

    /// Creates a lazy virtual page reference for a multi-page PDF without eagerly rasterizing pages.
    public static func makePDFPageReference(pdfPath: String, pageNumber: Int) -> String {
        "\(pdfPageRefPrefix)\(max(1, pageNumber))|\(pdfPath)"
    }

    /// Parses a lazy PDF page reference created by `makePDFPageReference(pdfPath:pageNumber:)`.
    public static func parsePDFPageReference(_ reference: String) -> (pdfPath: String, pageNumber: Int)? {
        guard reference.hasPrefix(pdfPageRefPrefix) else { return nil }
        let remainder = reference.dropFirst(pdfPageRefPrefix.count)
        guard let sepIdx = remainder.firstIndex(of: "|") else { return nil }
        let pageStr = String(remainder[..<sepIdx])
        let pathStr = String(remainder[remainder.index(after: sepIdx)...])
        guard let pageNum = Int(pageStr), pageNum >= 1, !pathStr.isEmpty else { return nil }
        return (pathStr, pageNum)
    }

    private static func pdfPageCacheKey(pdfPath: String, pageNumber: Int) -> String {
        "\(pdfPath)#\(pageNumber)"
    }

    private func storePDFPageInCache(key: String, image: CIImage) {
        stateLock.lock()
        _pdfPageCache[key] = image
        _pdfPageCacheOrder.removeAll { $0 == key }
        _pdfPageCacheOrder.append(key)
        while _pdfPageCacheOrder.count > maxCachedPDFPages {
            let evicted = _pdfPageCacheOrder.removeFirst()
            _pdfPageCache.removeValue(forKey: evicted)
        }
        stateLock.unlock()
    }

    private func prefetchAdjacentPDFPages(aroundIndex center: Int) {
        let candidates: [(pdfPath: String, pageNumber: Int)] = stateLock.withLock {
            guard !_items.isEmpty else { return [] }
            let offsets = [1, -1, 2, -2]
            var result: [(String, Int)] = []
            for offset in offsets {
                let idx = center + offset
                guard idx >= 0 && idx < _items.count else { continue }
                if let ref = Self.parsePDFPageReference(_items[idx].filePath) {
                    let key = Self.pdfPageCacheKey(pdfPath: ref.pdfPath, pageNumber: ref.pageNumber)
                    if _pdfPageCache[key] == nil {
                        result.append(ref)
                    }
                }
            }
            return result
        }
        guard !candidates.isEmpty else { return }
        pdfPrefetchQueue.async { [weak self] in
            guard let self else { return }
            var openedPath: String?
            var openedDoc: CGPDFDocument?
            for cand in candidates {
                let key = Self.pdfPageCacheKey(pdfPath: cand.pdfPath, pageNumber: cand.pageNumber)
                let alreadyCached = self.stateLock.withLock { self._pdfPageCache[key] != nil || !self._isRunning }
                if alreadyCached { continue }
                if openedPath != cand.pdfPath {
                    openedPath = cand.pdfPath
                    openedDoc = CGPDFDocument(URL(fileURLWithPath: cand.pdfPath) as CFURL)
                }
                if let doc = openedDoc,
                   let cg = Self.renderPDFPageCGImage(doc: doc, pageNumber: cand.pageNumber) {
                    self.storePDFPageInCache(key: key, image: CIImage(cgImage: cg))
                }
            }
        }
    }

    public static func isImagePath(_ path: String) -> Bool {
        if parsePDFPageReference(path) != nil { return true }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    public static func isPresentationPath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return presentationExtensions.contains(ext)
    }

    /// Private per-user slide extraction cache directory (`0700` inside `FileManager.default.temporaryDirectory`).
    public static var slidesCacheRootDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("prismcam_slides", isDirectory: true)
    }

    /// Extracts slide preview images from `.pptx`, `.key`, or `.odp` presentation decks
    /// into a deterministic per-user cache directory and returns sorted image paths.
    public static func extractPresentationSlides(from path: String) -> [String] {
        extractPresentationResult(from: path).slidePaths
    }

    /// Extracts slides from `.pptx`, `.key`, or `.odp` along with fidelity metadata (`FIX-06`).
    public static func extractPresentationResult(from path: String) -> PresentationExtractionResult {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isPresentationPath(trimmed) else {
            return PresentationExtractionResult(slidePaths: [])
        }

        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: trimmed, isDirectory: &isDirectory) else {
            return PresentationExtractionResult(slidePaths: [])
        }

        let cacheHash = presentationCacheKey(forPath: trimmed)
        presentationCacheLock.lock()
        if let cached = presentationSlidesCache[cacheHash],
           !cached.slidePaths.isEmpty,
           cached.slidePaths.allSatisfy({ fm.fileExists(atPath: $0) }) {
            presentationCacheLock.unlock()
            return cached
        }
        presentationCacheLock.unlock()

        let rootCacheDir = slidesCacheRootDirectory
        let cacheDir = rootCacheDir.appendingPathComponent(cacheHash, isDirectory: true)

        do {
            try fm.createDirectory(at: rootCacheDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return PresentationExtractionResult(slidePaths: [])
        }

        let stagingDir = cacheDir.appendingPathComponent("_staging_\(UUID().uuidString)", isDirectory: true)
        let qlDir = cacheDir.appendingPathComponent("_ql_\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fm.removeItem(at: stagingDir)
            try? fm.removeItem(at: qlDir)
        }

        let sourceURL = URL(fileURLWithPath: trimmed)
        let ext = sourceURL.pathExtension.lowercased()

        let inspectRoot: URL?
        if isDirectory.boolValue {
            inspectRoot = sourceURL
        } else {
            try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let unzipStatus = runProcessWithTimeout(
                executablePath: "/usr/bin/unzip",
                arguments: ["-qq", "-o", trimmed, "-d", stagingDir.path],
                timeoutSeconds: 10.0
            )
            inspectRoot = (unzipStatus == 0) ? stagingDir : nil
        }

        var extraction = PresentationExtractionResult(slidePaths: [])

        if let root = inspectRoot {
            switch ext {
            case "pptx":
                extraction = extractPPTXSlidesDetailed(fromUnzippedRoot: root, into: cacheDir)
            case "key":
                extraction = extractKeynoteSlidesDetailed(fromRoot: root, into: cacheDir)
            case "odp":
                extraction = extractODPSlidesDetailed(fromUnzippedRoot: root, into: cacheDir)
            default:
                break
            }
        }

        // QuickLook fallback via `/usr/bin/qlmanage -t -s 1920 -o <tempDir>` if archive yielded no slide images
        if extraction.slidePaths.isEmpty {
            try? fm.createDirectory(at: qlDir, withIntermediateDirectories: true)
            let qlStatus = runProcessWithTimeout(
                executablePath: "/usr/bin/qlmanage",
                arguments: ["-t", "-s", "1920", "-o", qlDir.path, trimmed],
                timeoutSeconds: 8.0
            )
            if qlStatus == 0 {
                let qlImages = findRasterImages(in: qlDir)
                let copied = copySlideImages(qlImages, into: cacheDir)
                if !copied.isEmpty {
                    extraction = PresentationExtractionResult(
                        slidePaths: copied,
                        isApproximation: true,
                        warningMessage: "Only a single QuickLook preview thumbnail was available. Export to PDF for full multi-slide playback."
                    )
                }
            }
        }

        let finalPaths = extraction.slidePaths.isEmpty ? sortedSlideImagePaths(in: cacheDir) : extraction.slidePaths.sorted()
        let finalResult = PresentationExtractionResult(
            slidePaths: finalPaths,
            isApproximation: extraction.isApproximation,
            warningMessage: extraction.warningMessage
        )
        if !finalResult.slidePaths.isEmpty {
            presentationCacheLock.lock()
            presentationSlidesCache[cacheHash] = finalResult
            presentationCacheLock.unlock()
        }
        return finalResult
    }

    private static func expandPresentationItemsDetailed(_ items: [PlaylistItem]) -> (items: [PlaylistItem], isApprox: Bool, warning: String?) {
        var expanded: [PlaylistItem] = []
        expanded.reserveCapacity(items.count)
        var anyApprox = false
        var firstWarning: String? = nil

        for item in items {
            let ext = URL(fileURLWithPath: item.filePath).pathExtension.lowercased()
            if ext == "pdf" {
                let pageRefs = lazyPDFSlideReferences(from: item.filePath)
                if pageRefs.count > 1 {
                    let baseTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? URL(fileURLWithPath: item.filePath).deletingPathExtension().lastPathComponent
                        : URL(fileURLWithPath: item.title).deletingPathExtension().lastPathComponent
                    let displayBase = baseTitle.isEmpty ? item.title : baseTitle
                    for (slideIdx, pageRef) in pageRefs.enumerated() {
                        expanded.append(
                            PlaylistItem(
                                title: "\(displayBase) · Slide \(slideIdx + 1)/\(pageRefs.count)",
                                filePath: pageRef,
                                isImage: true,
                                durationSeconds: max(0.5, item.durationSeconds)
                            )
                        )
                    }
                    continue
                }
            } else if isPresentationPath(item.filePath) {
                let result = extractPresentationResult(from: item.filePath)
                if result.isApproximation {
                    anyApprox = true
                    if firstWarning == nil { firstWarning = result.warningMessage }
                }
                if !result.slidePaths.isEmpty {
                    let baseTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? URL(fileURLWithPath: item.filePath).deletingPathExtension().lastPathComponent
                        : URL(fileURLWithPath: item.title).deletingPathExtension().lastPathComponent
                    let displayBase = baseTitle.isEmpty ? item.title : baseTitle
                    for (slideIdx, slidePath) in result.slidePaths.enumerated() {
                        expanded.append(
                            PlaylistItem(
                                title: "\(displayBase) · Slide \(slideIdx + 1)/\(result.slidePaths.count)",
                                filePath: slidePath,
                                isImage: true,
                                durationSeconds: max(0.5, item.durationSeconds)
                            )
                        )
                    }
                    continue
                }
            }
            expanded.append(item)
        }

        return (expanded, anyApprox, firstWarning)
    }

    /// Returns lazy page references for ALL pages of a multi-page PDF without eagerly rasterizing or truncating at 250 (`FIX-06`).
    public static func lazyPDFSlideReferences(from path: String) -> [String] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed) else { return [] }
        let url = URL(fileURLWithPath: trimmed)
        guard let doc = CGPDFDocument(url as CFURL), doc.numberOfPages > 1 else { return [] }
        return (1...doc.numberOfPages).map { makePDFPageReference(pdfPath: trimmed, pageNumber: $0) }
    }

    private static func presentationCacheKey(forPath path: String) -> String {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        var size: UInt64 = 0
        var modTimeMicros: Int64 = 0
        if let attrs = try? FileManager.default.attributesOfItem(atPath: canonical) {
            if let fileSize = attrs[.size] as? NSNumber {
                size = fileSize.uint64Value
            }
            if let modDate = attrs[.modificationDate] as? Date {
                modTimeMicros = Int64((modDate.timeIntervalSince1970 * 1_000_000.0).rounded())
            }
        }
        let seed = "\(canonical)|\(size)|\(modTimeMicros)"
        let digest = SHA256.hash(data: Data(seed.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func sortedSlideImagePaths(in directory: URL) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return entries
            .filter { url in
                let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                return isRegular && rasterSlideExtensions.contains(url.pathExtension.lowercased())
            }
            .map { $0.path }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Fast header-only dimension probe so small icons/logos in `ppt/media/*` are never misclassified as slides (`FIX-06`).
    private static func imagePixelSize(at url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    private static func isFullSlideRasterImage(_ url: URL) -> Bool {
        guard let dims = imagePixelSize(at: url) else { return false }
        let ratio = Double(dims.width) / Double(max(1, dims.height))
        return dims.width >= 960 && dims.height >= 540 && ratio >= 1.2 && ratio <= 2.5
    }

    private static func extractPPTXSlidesDetailed(fromUnzippedRoot root: URL, into cacheDir: URL) -> PresentationExtractionResult {
        let fm = FileManager.default

        let slidesDir = root.appendingPathComponent("ppt/slides", isDirectory: true)
        let orderedXML: [URL] = (try? fm.contentsOfDirectory(
            at: slidesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ))?
            .filter { $0.pathExtension.lowercased() == "xml" && $0.lastPathComponent.lowercased().hasPrefix("slide") }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending } ?? []

        // 1. Only treat `ppt/media/*` as full-slide raster slides when every image passes full-slide dimensions
        // (>= 960x540, slide aspect ratio 1.2...2.5) AND matches the slide count without independent slide body text.
        // This prevents icons, logos, and background swatches from being shown as slides (FIX-06).
        let mediaDir = root.appendingPathComponent("ppt/media", isDirectory: true)
        let allMediaImages = findRasterImages(in: mediaDir)
        let fullSlideMedia = allMediaImages.filter { isFullSlideRasterImage($0) }
        if !fullSlideMedia.isEmpty {
            if orderedXML.isEmpty {
                let ordered = orderPPTXMediaImages(fullSlideMedia, root: root)
                let copied = copySlideImages(ordered, into: cacheDir)
                if !copied.isEmpty {
                    return PresentationExtractionResult(slidePaths: copied, isApproximation: false, warningMessage: nil)
                }
            } else if fullSlideMedia.count == orderedXML.count {
                let extractedTextCounts = orderedXML.map { extractTextRunsFromSlideXML(at: $0).count }
                let isImageOnlyDeck = extractedTextCounts.allSatisfy { $0 <= 1 }
                if isImageOnlyDeck {
                    let ordered = orderPPTXMediaImages(fullSlideMedia, root: root)
                    let copied = copySlideImages(ordered, into: cacheDir)
                    if copied.count == orderedXML.count {
                        return PresentationExtractionResult(slidePaths: copied, isApproximation: false, warningMessage: nil)
                    }
                }
            }
        }

        // 2. Text / vector `.pptx` slides (`ppt/slides/slide*.xml`) rendered to crisp 1920x1080 PNGs
        // Explicitly labeled as approximate text preview so users know charts/animations aren't rendered.
        if !orderedXML.isEmpty {
            var renderedPaths: [String] = []
            for (idx, xmlURL) in orderedXML.enumerated() {
                let textLines = extractTextRunsFromSlideXML(at: xmlURL)
                let outURL = cacheDir.appendingPathComponent(String(format: "slide_%03d.png", idx + 1))
                if renderSlideTextCard(
                    slideNumber: idx + 1,
                    totalSlides: orderedXML.count,
                    lines: textLines,
                    to: outURL
                ) {
                    renderedPaths.append(outURL.path)
                }
            }
            if !renderedPaths.isEmpty {
                return PresentationExtractionResult(
                    slidePaths: renderedPaths,
                    isApproximation: true,
                    warningMessage: "PPTX text preview — charts, images, layouts, and animations are approximate. Export to PDF for exact slides."
                )
            }
        }

        if !fullSlideMedia.isEmpty {
            let ordered = orderPPTXMediaImages(fullSlideMedia, root: root)
            let copied = copySlideImages(ordered, into: cacheDir)
            if !copied.isEmpty {
                return PresentationExtractionResult(
                    slidePaths: copied,
                    isApproximation: true,
                    warningMessage: "Showing full-size embedded PPTX images. Export to PDF for exact slides."
                )
            }
        }

        // 3. Embedded OOXML thumbnail (`docProps/thumbnail.jpeg` or `docProps/thumbnail.png`)
        let thumbnailCandidates = [
            root.appendingPathComponent("docProps/thumbnail.jpeg"),
            root.appendingPathComponent("docProps/thumbnail.jpg"),
            root.appendingPathComponent("docProps/thumbnail.png")
        ].filter { fm.fileExists(atPath: $0.path) }

        if !thumbnailCandidates.isEmpty {
            let copied = copySlideImages([thumbnailCandidates[0]], into: cacheDir)
            if !copied.isEmpty {
                return PresentationExtractionResult(
                    slidePaths: copied,
                    isApproximation: true,
                    warningMessage: "Only a single deck thumbnail was found in this PPTX. Export to PDF for full slides."
                )
            }
        }

        return PresentationExtractionResult(slidePaths: [])
    }

    private static func orderPPTXMediaImages(_ mediaImages: [URL], root: URL) -> [URL] {
        let fm = FileManager.default
        let relsDir = root.appendingPathComponent("ppt/slides/_rels", isDirectory: true)
        let mediaByName = Dictionary(uniqueKeysWithValues: mediaImages.map { ($0.lastPathComponent.lowercased(), $0) })

        var ordered: [URL] = []
        var seen = Set<String>()

        if let relFiles = try? fm.contentsOfDirectory(
            at: relsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            let sortedRels = relFiles
                .filter { $0.lastPathComponent.lowercased().hasSuffix(".rels") }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

            let regex = try? NSRegularExpression(pattern: #"Target="([^"]*media/[^"]+)""#, options: [.caseInsensitive])
            for relURL in sortedRels {
                guard let xmlText = try? String(contentsOf: relURL, encoding: .utf8),
                      let regex else { continue }
                let nsRange = NSRange(xmlText.startIndex..<xmlText.endIndex, in: xmlText)
                for match in regex.matches(in: xmlText, options: [], range: nsRange) {
                    guard match.numberOfRanges >= 2,
                          let targetRange = Range(match.range(at: 1), in: xmlText) else { continue }
                    let target = String(xmlText[targetRange])
                    let fileName = URL(fileURLWithPath: target).lastPathComponent.lowercased()
                    if let resolved = mediaByName[fileName], !seen.contains(fileName) {
                        seen.insert(fileName)
                        ordered.append(resolved)
                    }
                }
            }
        }

        for url in mediaImages {
            let key = url.lastPathComponent.lowercased()
            if !seen.contains(key) {
                seen.insert(key)
                ordered.append(url)
            }
        }

        return ordered
    }

    private static func extractKeynoteSlidesDetailed(fromRoot root: URL, into cacheDir: URL) -> PresentationExtractionResult {
        let fm = FileManager.default

        // 1. Multi-page `QuickLook/Preview.pdf` embedded in Apple Keynote files
        let previewPDF = root.appendingPathComponent("QuickLook/Preview.pdf")
        if fm.fileExists(atPath: previewPDF.path) {
            let pdfSlides = renderAllPDFPages(from: previewPDF, into: cacheDir)
            if !pdfSlides.isEmpty {
                return PresentationExtractionResult(slidePaths: pdfSlides, isApproximation: false, warningMessage: nil)
            }
        }

        // 2. Embedded full-slide assets in `Data/`
        let dataDir = root.appendingPathComponent("Data", isDirectory: true)
        let dataImages = findRasterImages(in: dataDir).filter { isFullSlideRasterImage($0) }
        if !dataImages.isEmpty {
            return PresentationExtractionResult(
                slidePaths: copySlideImages(dataImages, into: cacheDir),
                isApproximation: true,
                warningMessage: "Keynote deck had no embedded PDF preview; showing full-size media assets. Export to PDF for exact slides."
            )
        }

        // 3. Embedded preview thumbnails (`preview.jpg`, `preview-web.jpg`, `QuickLook/Thumbnail.jpg`)
        let previewCandidates = [
            root.appendingPathComponent("preview.jpg"),
            root.appendingPathComponent("preview.png"),
            root.appendingPathComponent("preview-web.jpg"),
            root.appendingPathComponent("QuickLook/Thumbnail.jpg"),
            root.appendingPathComponent("QuickLook/Thumbnail.png")
        ].filter { fm.fileExists(atPath: $0.path) }

        if !previewCandidates.isEmpty {
            return PresentationExtractionResult(
                slidePaths: copySlideImages([previewCandidates[0]], into: cacheDir),
                isApproximation: true,
                warningMessage: "Only a Keynote cover thumbnail was found. Save with QuickLook preview enabled or export to PDF."
            )
        }

        return PresentationExtractionResult(slidePaths: [])
    }

    private static func extractODPSlidesDetailed(fromUnzippedRoot root: URL, into cacheDir: URL) -> PresentationExtractionResult {
        let fm = FileManager.default

        let picturesDir = root.appendingPathComponent("Pictures", isDirectory: true)
        let pictureImages = findRasterImages(in: picturesDir).filter { isFullSlideRasterImage($0) }
        if !pictureImages.isEmpty {
            return PresentationExtractionResult(
                slidePaths: copySlideImages(pictureImages, into: cacheDir),
                isApproximation: true,
                warningMessage: "ODP preview shows embedded full-size images only. Export to PDF for exact slides."
            )
        }

        let thumbCandidates = [
            root.appendingPathComponent("Thumbnails/thumbnail.png"),
            root.appendingPathComponent("Thumbnails/thumbnail.jpg")
        ].filter { fm.fileExists(atPath: $0.path) }

        if !thumbCandidates.isEmpty {
            return PresentationExtractionResult(
                slidePaths: copySlideImages([thumbCandidates[0]], into: cacheDir),
                isApproximation: true,
                warningMessage: "Only a single ODP cover thumbnail was found. Export to PDF for full slides."
            )
        }

        return PresentationExtractionResult(slidePaths: [])
    }

    private static func findRasterImages(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
              let entries = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        return entries
            .filter { url in
                let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                return isRegular && rasterSlideExtensions.contains(url.pathExtension.lowercased())
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func copySlideImages(_ sources: [URL], into cacheDir: URL) -> [String] {
        let fm = FileManager.default
        var copied: [String] = []
        var slideIndex = 1

        for src in sources {
            // Verify image is actually decodable by ImageIO before including in slide deck
            guard let imgSource = CGImageSourceCreateWithURL(src as CFURL, nil),
                  CGImageSourceGetCount(imgSource) > 0 else {
                continue
            }
            let ext = src.pathExtension.lowercased().isEmpty ? "png" : src.pathExtension.lowercased()
            let destURL = cacheDir.appendingPathComponent(String(format: "slide_%03d.%@", slideIndex, ext))
            try? fm.removeItem(at: destURL)
            do {
                try fm.copyItem(at: src, to: destURL)
                copied.append(destURL.path)
                slideIndex += 1
            } catch {
                continue
            }
        }

        return copied
    }

    private static func renderAllPDFPages(from pdfURL: URL, into cacheDir: URL) -> [String] {
        guard let doc = CGPDFDocument(pdfURL as CFURL), doc.numberOfPages > 0 else {
            return []
        }

        var outputPaths: [String] = []
        for pageNum in 1...doc.numberOfPages {
            guard let cgImage = renderPDFPageCGImage(doc: doc, pageNumber: pageNum) else { continue }
            let outURL = cacheDir.appendingPathComponent(String(format: "slide_%04d.png", pageNum))
            if writePNG(cgImage: cgImage, to: outURL) {
                outputPaths.append(outURL.path)
            }
        }
        return outputPaths
    }

    private static func extractTextRunsFromSlideXML(at xmlURL: URL) -> [String] {
        guard let xml = try? String(contentsOf: xmlURL, encoding: .utf8) else { return [] }

        // Group DrawingML paragraphs (<a:p>...</a:p>) and concatenate <a:t> text runs within each paragraph
        guard let paraRegex = try? NSRegularExpression(pattern: #"<a:p\b[^>]*>(.*?)</a:p>"#, options: [.dotMatchesLineSeparators]),
              let textRegex = try? NSRegularExpression(pattern: #"<a:t\b[^>]*>(.*?)</a:t>"#, options: [.dotMatchesLineSeparators]) else {
            return []
        }

        let fullRange = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        var paragraphs: [String] = []

        for pMatch in paraRegex.matches(in: xml, options: [], range: fullRange) {
            guard pMatch.numberOfRanges >= 2,
                  let pRange = Range(pMatch.range(at: 1), in: xml) else { continue }
            let pBody = String(xml[pRange])
            let tMatches = textRegex.matches(in: pBody, options: [], range: NSRange(pBody.startIndex..<pBody.endIndex, in: pBody))
            let pieces: [String] = tMatches.compactMap { m in
                guard m.numberOfRanges >= 2, let r = Range(m.range(at: 1), in: pBody) else { return nil }
                return decodeXMLEntities(String(pBody[r]))
            }
            let joined = pieces.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                paragraphs.append(joined)
            }
        }

        return paragraphs
    }

    private static func decodeXMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }

    private static func renderSlideTextCard(
        slideNumber: Int,
        totalSlides: Int,
        lines: [String],
        to destinationURL: URL
    ) -> Bool {
        let width = 1920
        let height = 1080
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return false
        }

        // Dark studio slide backdrop
        ctx.setFillColor(CGColor(red: 0.08, green: 0.10, blue: 0.15, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Subtle accent header bar
        ctx.setFillColor(CGColor(red: 0.25, green: 0.56, blue: 0.98, alpha: 1.0))
        ctx.fill(CGRect(x: 96, y: height - 124, width: 140, height: 8))

        let title = lines.first ?? "Slide \(slideNumber)"
        let bodyLines = lines.count > 1 ? Array(lines.dropFirst()) : []

        drawCoreText(
            title,
            in: CGRect(x: 96, y: height - 290, width: width - 192, height: 150),
            fontName: "HelveticaNeue-Bold",
            fontSize: 64,
            color: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            context: ctx
        )

        if !bodyLines.isEmpty {
            let formattedBody = bodyLines.map { "• \($0)" }.joined(separator: "\n\n")
            drawCoreText(
                formattedBody,
                in: CGRect(x: 112, y: 120, width: width - 224, height: height - 440),
                fontName: "HelveticaNeue",
                fontSize: 38,
                color: CGColor(red: 0.88, green: 0.91, blue: 0.96, alpha: 1),
                context: ctx
            )
        }

        drawCoreText(
            "Slide \(slideNumber) / \(totalSlides)",
            in: CGRect(x: width - 340, y: 36, width: 244, height: 48),
            fontName: "HelveticaNeue-Medium",
            fontSize: 26,
            color: CGColor(red: 0.62, green: 0.68, blue: 0.78, alpha: 1),
            context: ctx
        )

        guard let cgImage = ctx.makeImage() else { return false }
        return writePNG(cgImage: cgImage, to: destinationURL)
    }

    private static func drawCoreText(
        _ text: String,
        in rect: CGRect,
        fontName: String,
        fontSize: CGFloat,
        color: CGColor,
        context: CGContext
    ) {
        let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let attrString = NSAttributedString(string: text, attributes: attrs)
        let framesetter = CTFramesetterCreateWithAttributedString(attrString as CFAttributedString)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        context.saveGState()
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func writePNG(cgImage: CGImage, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    private static func runProcessWithTimeout(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) -> Int32? {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        let result = exitSemaphore.wait(timeout: .now() + timeoutSeconds)
        if result == .timedOut {
            process.terminate()
            _ = exitSemaphore.wait(timeout: .now() + 1.0)
            return nil
        }
        return process.terminationStatus
    }

    private static func loadImageOrPDF(from url: URL) -> (still: CIImage?, animatedFrames: [(image: CIImage, delay: Double)], totalDuration: Double) {
        let ext = url.pathExtension.lowercased()

        if ext == "pdf" {
            if let pdfImage = renderFirstPDFPage(from: url) {
                return (pdfImage, [], 0.0)
            }
            return (nil, [], 0.0)
        }

        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let count = CGImageSourceGetCount(source)
            if count > 1 {
                var frames: [(image: CIImage, delay: Double)] = []
                var total = 0.0
                let maxFrames = min(count, 240)
                for idx in 0..<maxFrames {
                    if let cgImage = CGImageSourceCreateImageAtIndex(source, idx, nil) {
                        let delay = frameDelaySeconds(source: source, index: idx)
                        frames.append((CIImage(cgImage: cgImage), delay))
                        total += delay
                    }
                }
                if !frames.isEmpty {
                    return (frames[0].image, frames, total)
                }
            }
        }

        if let ciImage = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
            return (ciImage, [], 0.0)
        }

        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return (CIImage(cgImage: cgImage), [], 0.0)
        }

        return (nil, [], 0.0)
    }

    private static func frameDelaySeconds(source: CGImageSource, index: Int) -> Double {
        let fallback = 0.1
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return fallback
        }
        if let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            if let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped >= 0.02 {
                return unclamped
            }
            if let delay = gif[kCGImagePropertyGIFDelayTime] as? Double, delay >= 0.02 {
                return delay
            }
        }
        if let png = props[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
            if let delay = png[kCGImagePropertyAPNGDelayTime] as? Double, delay >= 0.02 {
                return delay
            }
        }
        if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            if let delay = webp[kCGImagePropertyWebPDelayTime] as? Double, delay >= 0.02 {
                return delay
            }
        }
        return fallback
    }

    private static func renderFirstPDFPage(from url: URL) -> CIImage? {
        guard let doc = CGPDFDocument(url as CFURL),
              let cgImage = renderPDFPageCGImage(doc: doc, pageNumber: 1) else {
            return nil
        }
        return CIImage(cgImage: cgImage)
    }

    /// Renders a PDF page cleanly into a bitmap scaled BOTH up and down to fit `targetMaxDimension`,
    /// honoring `cropBox` origin and clockwise `rotationAngle` (FIX-06: avoids `CGPDFPage.getDrawingTransform`'s
    /// no-upscale behavior that left 960x540 slides centered inside white borders).
    public static func renderPDFPageCGImage(
        doc: CGPDFDocument,
        pageNumber: Int,
        targetMaxDimension: CGFloat = 1920.0
    ) -> CGImage? {
        guard let page = doc.page(at: pageNumber) else {
            return nil
        }
        let cropBox = page.getBoxRect(.cropBox)
        let baseBox = (cropBox.width > 0 && cropBox.height > 0) ? cropBox : page.getBoxRect(.mediaBox)
        guard baseBox.width > 0, baseBox.height > 0 else { return nil }

        let rotation = ((page.rotationAngle % 360) + 360) % 360
        let rotatedSize = (rotation == 90 || rotation == 270)
            ? CGSize(width: baseBox.height, height: baseBox.width)
            : baseBox.size

        let maxDim = max(64.0, targetMaxDimension)
        let scale = min(maxDim / rotatedSize.width, maxDim / rotatedSize.height)
        let pixelWidth = max(64, Int((rotatedSize.width * scale).rounded()))
        let pixelHeight = max(64, Int((rotatedSize.height * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let targetRect = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(targetRect)
        ctx.interpolationQuality = .high

        ctx.saveGState()
        ctx.translateBy(x: targetRect.midX, y: targetRect.midY)
        ctx.scaleBy(x: scale, y: scale)
        if rotation != 0 {
            ctx.rotate(by: -CGFloat(rotation) * .pi / 180.0)
        }
        ctx.translateBy(x: -baseBox.midX, y: -baseBox.midY)
        ctx.clip(to: baseBox)
        ctx.drawPDFPage(page)
        ctx.restoreGState()

        return ctx.makeImage()
    }
}
