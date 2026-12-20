import SwiftUI
import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import os

public enum VideoSurfaceChannel: Hashable {
    case program
    case preview
}

/// Thread-safe, zero-copy hardware video surface bus routing Metal-rendered IOSurface
/// `CVPixelBuffer`s directly to `AVSampleBufferDisplayLayer` viewports without
/// GPU->CPU `CGImage` readback, SwiftUI `objectWillChange` churn, or CPU color conversion.
public final class VideoSurfaceBus: @unchecked Sendable {
    private final class LayerEntry {
        weak var layer: AVSampleBufferDisplayLayer?
        init(_ layer: AVSampleBufferDisplayLayer) {
            self.layer = layer
        }
    }

    private struct BusState {
        var subscribers: [VideoSurfaceChannel: [ObjectIdentifier: LayerEntry]] = [
            .program: [:],
            .preview: [:]
        ]
        var latestBuffers: [VideoSurfaceChannel: CVPixelBuffer] = [:]
        var cachedFormatDesc: [VideoSurfaceChannel: (desc: CMFormatDescription, w: Int, h: Int, fmt: OSType)] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: BusState())
    /// Serializes all `AVSampleBufferVideoRenderer` enqueue/flush calls so `renderQueue`,
    /// Metal completion callbacks, and main-thread wake/visibility events never race.
    private let enqueueQueue = DispatchQueue(
        label: "com.prismcam.video.surface.enqueue",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )
    /// Accessed exclusively on `enqueueQueue` to detect & auto-recover stalled layers.
    private var notReadyDropCounts: [ObjectIdentifier: Int] = [:]

    public init() {}

    /// Registers an `AVSampleBufferDisplayLayer` to receive zero-copy hardware video frames.
    /// Immediately presents the most recent cached frame if one is already available.
    public func register(_ layer: AVSampleBufferDisplayLayer, for channel: VideoSurfaceChannel) {
        let key = ObjectIdentifier(layer)
        let (latest, existingDesc): (CVPixelBuffer?, CMFormatDescription?) = state.withLockUnchecked { s in
            s.subscribers[channel, default: [:]][key] = LayerEntry(layer)
            return (s.latestBuffers[channel], s.cachedFormatDesc[channel]?.desc)
        }

        if let pb = latest,
           let sb = Self.makeDisplaySampleBuffer(pixelBuffer: pb, cachedDesc: existingDesc, presentationTime: CMClockGetTime(CMClockGetHostTimeClock())) {
            enqueueQueue.async { [weak self, weak layer] in
                guard let self, let layer else { return }
                self.enqueueSampleBufferOnQueue(sb, on: layer, forceFlush: true)
            }
        }
    }

    /// Flushes a layer after macOS sleep/wake or window un-occlusion and immediately re-presents the latest frame.
    public func recoverLayer(_ layer: AVSampleBufferDisplayLayer, for channel: VideoSurfaceChannel) {
        let (latest, existingDesc): (CVPixelBuffer?, CMFormatDescription?) = state.withLockUnchecked { s in
            (s.latestBuffers[channel], s.cachedFormatDesc[channel]?.desc)
        }
        let sb: CMSampleBuffer? = latest.flatMap { pb in
            Self.makeDisplaySampleBuffer(
                pixelBuffer: pb,
                cachedDesc: existingDesc,
                presentationTime: CMClockGetTime(CMClockGetHostTimeClock())
            )
        }
        enqueueQueue.async { [weak self, weak layer] in
            guard let self, let layer else { return }
            let key = ObjectIdentifier(layer)
            self.notReadyDropCounts[key] = 0
            layer.sampleBufferRenderer.flush()
            if let sb, layer.sampleBufferRenderer.isReadyForMoreMediaData {
                layer.sampleBufferRenderer.enqueue(sb)
            }
        }
    }

    /// Unregisters a previously registered `AVSampleBufferDisplayLayer`.
    public func unregister(_ layer: AVSampleBufferDisplayLayer, for channel: VideoSurfaceChannel) {
        let key = ObjectIdentifier(layer)
        state.withLockUnchecked { s in
            _ = s.subscribers[channel]?.removeValue(forKey: key)
        }
        enqueueQueue.async { [weak self] in
            self?.notReadyDropCounts.removeValue(forKey: key)
        }
    }

    /// Returns the most recently rendered `CVPixelBuffer` for on-demand snapshots or motion alerts.
    public func latestPixelBuffer(for channel: VideoSurfaceChannel = .program) -> CVPixelBuffer? {
        state.withLockUnchecked { $0.latestBuffers[channel] }
    }

    /// Releases retained `CVPixelBuffer`s and flushes WindowServer's displayed IOSurface when all viewports are hidden.
    public func releaseHiddenBuffers() {
        let activeLayers: [AVSampleBufferDisplayLayer] = state.withLockUnchecked { s in
            s.latestBuffers.removeAll()
            var layers: [AVSampleBufferDisplayLayer] = []
            for (channel, map) in s.subscribers {
                var deadKeys: [ObjectIdentifier] = []
                for (id, entry) in map {
                    if let layer = entry.layer {
                        layers.append(layer)
                    } else {
                        deadKeys.append(id)
                    }
                }
                if !deadKeys.isEmpty {
                    var mutableMap = map
                    for id in deadKeys { mutableMap.removeValue(forKey: id) }
                    s.subscribers[channel] = mutableMap
                }
            }
            return layers
        }

        enqueueQueue.async { [weak self] in
            for layer in activeLayers {
                let key = ObjectIdentifier(layer)
                self?.notReadyDropCounts[key] = 0
                layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
            }
        }
    }

    /// Zero-copy pushes a Metal-rendered `CVPixelBuffer` to all viewports subscribed to `channel`.
    /// Safe to invoke directly from the off-main `.userInteractive` render queue.
    public func enqueue(
        pixelBuffer: CVPixelBuffer,
        channel: VideoSurfaceChannel,
        presentationTime: CMTime
    ) {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)

        let (desc, formatChanged, activeLayers): (CMFormatDescription?, Bool, [AVSampleBufferDisplayLayer]) = state.withLockUnchecked { s in
            s.latestBuffers[channel] = pixelBuffer

            var resolvedDesc: CMFormatDescription?
            var didChangeFormat = false
            if let cached = s.cachedFormatDesc[channel], cached.w == w, cached.h == h, cached.fmt == fmt {
                resolvedDesc = cached.desc
            } else {
                didChangeFormat = (s.cachedFormatDesc[channel] != nil)
                var created: CMFormatDescription?
                if CMVideoFormatDescriptionCreateForImageBuffer(
                    allocator: kCFAllocatorDefault,
                    imageBuffer: pixelBuffer,
                    formatDescriptionOut: &created
                ) == noErr, let valid = created {
                    s.cachedFormatDesc[channel] = (desc: valid, w: w, h: h, fmt: fmt)
                    resolvedDesc = valid
                }
            }

            var layers: [AVSampleBufferDisplayLayer] = []
            if var map = s.subscribers[channel], !map.isEmpty {
                var deadKeys: [ObjectIdentifier] = []
                layers.reserveCapacity(map.count)
                for (id, entry) in map {
                    if let layer = entry.layer {
                        layers.append(layer)
                    } else {
                        deadKeys.append(id)
                    }
                }
                if !deadKeys.isEmpty {
                    for id in deadKeys { map.removeValue(forKey: id) }
                    s.subscribers[channel] = map
                }
            }
            return (resolvedDesc, didChangeFormat, layers)
        }

        guard !activeLayers.isEmpty,
              let sampleBuffer = Self.makeDisplaySampleBuffer(
                pixelBuffer: pixelBuffer,
                cachedDesc: desc,
                presentationTime: presentationTime
              ) else {
            return
        }

        enqueueQueue.async { [weak self] in
            guard let self else { return }
            for layer in activeLayers {
                self.enqueueSampleBufferOnQueue(sampleBuffer, on: layer, forceFlush: formatChanged)
            }
        }
    }

    private static func makeDisplaySampleBuffer(
        pixelBuffer: CVPixelBuffer,
        cachedDesc: CMFormatDescription?,
        presentationTime: CMTime
    ) -> CMSampleBuffer? {
        let formatDesc: CMFormatDescription
        if let cachedDesc {
            formatDesc = cachedDesc
        } else {
            var created: CMFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            ) == noErr, let valid = created else {
                return nil
            }
            formatDesc = valid
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let validSB = sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(validSB, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        return validSB
    }

    private func enqueueSampleBufferOnQueue(
        _ sampleBuffer: CMSampleBuffer,
        on layer: AVSampleBufferDisplayLayer,
        forceFlush: Bool
    ) {
        let renderer = layer.sampleBufferRenderer
        let key = ObjectIdentifier(layer)
        if forceFlush || renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            notReadyDropCounts[key] = 0
        }
        if renderer.isReadyForMoreMediaData {
            notReadyDropCounts[key] = 0
            renderer.enqueue(sampleBuffer)
        } else {
            let drops = (notReadyDropCounts[key] ?? 0) + 1
            if drops >= 3 {
                // Auto-recover stalled FigVideoQueue / CAImageQueue backpressure (e.g. after sleep/wake)
                renderer.flush()
                notReadyDropCounts[key] = 0
                if renderer.isReadyForMoreMediaData {
                    renderer.enqueue(sampleBuffer)
                }
            } else {
                notReadyDropCounts[key] = drops
            }
        }
    }
}

// MARK: - Zero-Copy Hardware NSViewRepresentable

/// Native AppKit view backed directly by `AVSampleBufferDisplayLayer` for zero-copy
/// IOSurface presentation via WindowServer at native Retina sharpness and ~0% CPU.
public struct LiveVideoSurfaceView: NSViewRepresentable {
    public let bus: VideoSurfaceBus
    public let channel: VideoSurfaceChannel
    public let videoGravity: AVLayerVideoGravity
    public let passThroughClicks: Bool

    public init(
        bus: VideoSurfaceBus,
        channel: VideoSurfaceChannel,
        videoGravity: AVLayerVideoGravity = .resizeAspect,
        passThroughClicks: Bool = false
    ) {
        self.bus = bus
        self.channel = channel
        self.videoGravity = videoGravity
        self.passThroughClicks = passThroughClicks
    }

    public func makeNSView(context: Context) -> VideoSurfaceNSView {
        let view = VideoSurfaceNSView()
        view.passThroughClicks = passThroughClicks
        view.videoGravity = videoGravity
        view.attach(to: bus, channel: channel)
        return view
    }

    public func updateNSView(_ nsView: VideoSurfaceNSView, context: Context) {
        nsView.passThroughClicks = passThroughClicks
        nsView.videoGravity = videoGravity
        nsView.attach(to: bus, channel: channel)
    }

    public static func dismantleNSView(_ nsView: VideoSurfaceNSView, coordinator: ()) {
        nsView.detach()
    }
}

public final class VideoSurfaceNSView: NSView {
    private var displayLayer: AVSampleBufferDisplayLayer!
    private weak var attachedBus: VideoSurfaceBus?
    private var attachedChannel: VideoSurfaceChannel?
    private var wakeObserver: NSObjectProtocol?
    private var occlusionObserver: NSObjectProtocol?
    public var passThroughClicks: Bool = false
    public var videoGravity: AVLayerVideoGravity = .resizeAspect {
        didSet {
            displayLayer?.videoGravity = videoGravity
        }
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        installWakeObserver()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        installWakeObserver()
    }

    private func installWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.triggerDisplayRecovery()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        guard let win = window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: win,
            queue: .main
        ) { [weak self] note in
            guard let self, let observedWin = note.object as? NSWindow else { return }
            if observedWin.occlusionState.contains(.visible) {
                self.triggerDisplayRecovery()
            }
        }
        if win.occlusionState.contains(.visible) {
            triggerDisplayRecovery()
        }
    }

    private func triggerDisplayRecovery() {
        guard let bus = attachedBus, let channel = attachedChannel, let displayLayer else { return }
        bus.recoverLayer(displayLayer, for: channel)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        passThroughClicks ? nil : super.hitTest(point)
    }

    public override func makeBackingLayer() -> CALayer {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = videoGravity
        layer.backgroundColor = nil
        layer.preventsCapture = false
        self.displayLayer = layer
        return layer
    }

    public func attach(to bus: VideoSurfaceBus, channel: VideoSurfaceChannel) {
        if attachedBus === bus && attachedChannel == channel {
            return
        }
        detach()
        // Ensure backing layer is instantiated before registering
        _ = self.layer
        guard let displayLayer else { return }
        attachedBus = bus
        attachedChannel = channel
        bus.register(displayLayer, for: channel)
    }

    public func detach() {
        if let bus = attachedBus, let channel = attachedChannel, let displayLayer {
            bus.unregister(displayLayer, for: channel)
        }
        attachedBus = nil
        attachedChannel = nil
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
        }
        detach()
    }
}
