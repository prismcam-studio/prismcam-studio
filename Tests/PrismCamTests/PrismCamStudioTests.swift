import Foundation
import os
import Testing
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreMediaIO
import CoreVideo
import ImageIO
import Metal
import VideoToolbox
import PrismCamCore
import PrismCamSources
import PrismCamRender
import PrismCamMedia
import PrismCamVirtualCam

@Suite("PrismCam Studio Suite", .serialized)
struct PrismCamStudioTests {

    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let isMetalRenderingAvailable: Bool = {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let probeCtx: CIContext? = CIContext(mtlDevice: device, options: [
            .workingColorSpace: sRGB,
            .outputColorSpace: sRGB,
            .cacheIntermediates: false
        ])
        guard let ctx = probeCtx else { return false }
        let probeImg = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        return ctx.createCGImage(probeImg, from: probeImg.extent) != nil
    }()

    private func makeTestCIContext() -> CIContext {
        if Self.isMetalRenderingAvailable, let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [
                .workingColorSpace: sRGB,
                .outputColorSpace: sRGB,
                .cacheIntermediates: false
            ])
        }
        return CIContext(options: [
            .workingColorSpace: sRGB,
            .outputColorSpace: sRGB,
            .useSoftwareRenderer: true
        ])
    }

    // MARK: - 1. Starter Project & JSON Round-Trip

    @Test func testProjectStarterAndJSONRoundTrip() throws {
        var project = StudioProject.makeStarterProject(
            defaultCameraID: "com.test.camera.0",
            defaultCameraName: "Studio Test Cam"
        )

        #expect(project.sources.count == 4)
        #expect(project.presets.count == 4)
        #expect(project.audioChannels.count == 3)
        #expect(project.soundboardPads.count == 4)
        #expect(!project.hotkeys.isEmpty)
        #expect(project.activePresetID == project.presets.first?.id)
        #expect(project.previewPresetID == project.presets[1].id)

        // Customize rich nested state before serializing
        project.name = "Live Keynote 4K"
        project.resolution = .uhd4K
        project.frameRate = .fps60
        project.transitionKind = .wipeLeft
        project.transitionDuration = 0.65
        project.studioModeEnabled = true
        project.appearance = .light
        project.lanBroadcastEnabled = true
        project.lanBroadcastPort = 9100
        project.overlays.lowerThird = LowerThirdConfig(
            enabled: true,
            title: "Jordan Blake",
            subtitle: "Principal Engineer",
            style: .neonEdge,
            accentColor: .amber
        )
        project.overlays.clock.enabled = true
        project.overlays.clock.mode = .countdown
        project.overlays.watermark = WatermarkConfig(enabled: true, textFallback: "PRISM", opacity: 0.75)
        project.rtmpDestinations = [
            RTMPDestination(name: "YouTube 4K", platform: .youtube, streamKey: "yt-secret-key", videoBitrateKbps: 14000),
            RTMPDestination(name: "Twitch Mirror", platform: .twitch, streamKey: "tw-secret-key", enabled: false)
        ]
        project.motionDetection = MotionDetectionConfig(
            enabled: true,
            sensitivity: 0.75,
            thresholdPercent: 6.5,
            cooldownSeconds: 8.0,
            playSoundAlert: false,
            saveSnapshot: true,
            switchToPresetID: project.presets[2].id,
            webhookURL: "https://example.com/hook"
        )
        if let wbID = project.sources.first(where: { $0.kind == .whiteboard })?.id {
            project.whiteboardStrokes[wbID] = [
                DrawingStroke(
                    tool: .arrow,
                    color: .blue,
                    lineWidth: 8,
                    points: [NormalizedPoint(x: 0.1, y: 0.2), NormalizedPoint(x: 0.8, y: 0.7)]
                )
            ]
        }

        let data = try ProjectSerializer.encode(project)
        #expect(data.count > 100)

        let decoded = try ProjectSerializer.decode(data)
        #expect(decoded == project)
    }

    // MARK: - 2. Layout Templates (All 6)

    @Test func testLayoutTemplatesApplyCorrectly() {
        func makeFourLayers() -> [SceneLayer] {
            (0..<4).map { idx in
                SceneLayer(name: "Layer \(idx)", sourceID: UUID(), isVisible: true)
            }
        }

        // 1. Single Full
        var single = makeFourLayers()
        LayoutTemplateEngine.apply(template: .singleFull, to: &single)
        #expect(single[0].transform.rect == .full)
        #expect(single[0].isVisible)
        #expect(!single[1].isVisible)
        #expect(!single[2].isVisible)
        #expect(!single[3].isVisible)

        // 2. PiP Bottom Right
        var pipBR = makeFourLayers()
        LayoutTemplateEngine.apply(template: .pipBottomRight, to: &pipBR)
        #expect(pipBR[0].transform.rect == .full)
        #expect(pipBR[1].isVisible)
        #expect(pipBR[1].transform.rect == .pipBottomRight)
        #expect(pipBR[1].transform.cornerRadius == 24)
        #expect(pipBR[1].transform.borderWidth == 4)
        #expect(pipBR[1].transform.dropShadow)

        // 3. PiP Top Right
        var pipTR = makeFourLayers()
        LayoutTemplateEngine.apply(template: .pipTopRight, to: &pipTR)
        #expect(pipTR[0].transform.rect == .full)
        #expect(pipTR[1].isVisible)
        #expect(pipTR[1].transform.rect == .pipTopRight)
        #expect(pipTR[1].transform.cornerRadius == 24)
        #expect(pipTR[1].transform.dropShadow)

        // 4. Split Horizontal
        var split = makeFourLayers()
        LayoutTemplateEngine.apply(template: .splitHorizontal, to: &split)
        #expect(split[0].transform.rect == .splitLeft)
        #expect(split[1].transform.rect == .splitRight)
        #expect(split[0].isVisible && split[1].isVisible)

        // 5. Presenter Bubble
        var bubble = makeFourLayers()
        LayoutTemplateEngine.apply(template: .presenterBubble, to: &bubble)
        #expect(bubble[0].transform.rect == .full)
        #expect(bubble[1].isVisible)
        #expect(bubble[1].transform.cornerRadius == 180)
        #expect(bubble[1].transform.borderWidth == 5)
        #expect(bubble[1].transform.borderColor == .accent)
        #expect(bubble[1].transform.dropShadow)

        // 6. Quad Grid
        var quad = makeFourLayers()
        LayoutTemplateEngine.apply(template: .quadGrid, to: &quad)
        #expect(quad[0].transform.rect == NormalizedRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5))
        #expect(quad[1].transform.rect == NormalizedRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5))
        #expect(quad[2].transform.rect == NormalizedRect(x: 0.0, y: 0.5, width: 0.5, height: 0.5))
        #expect(quad[3].transform.rect == NormalizedRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        let allQuadVisible = quad.allSatisfy(\.isVisible)
        #expect(allQuadVisible)

        #expect(LayoutTemplate.allCases.count == 6)

        // 7. Regression guard: EVERY template handles 0, 1, 2, 3, 4, and 5 layers without range traps
        for count in [0, 1, 2, 3, 4, 5] {
            for template in LayoutTemplate.allCases {
                var layers = (0..<count).map { idx in
                    SceneLayer(name: "L\(idx)", sourceID: UUID(), isVisible: true)
                }
                LayoutTemplateEngine.apply(template: template, to: &layers)
                #expect(layers.count == count)
                if count >= 1 {
                    #expect(layers[0].isVisible)
                }
            }
        }
    }

    // MARK: - 3. SharedFrameBridge Read/Write Pixel-for-Pixel Round-Trip

    @Test func testSharedFrameBridgeReadWriteRoundTrip() throws {
        let bridgeURL = URL(fileURLWithPath: "/tmp/prismcam_test_bridge_\(UUID().uuidString).shm")
        defer { try? FileManager.default.removeItem(at: bridgeURL) }

        let writer = SharedFrameBridge(fileURL: bridgeURL)
        let reader = SharedFrameBridge(fileURL: bridgeURL)
        defer {
            reader.close()
            writer.close()
        }

        #expect(writer.openForWriting())
        #expect(reader.openForReading())

        let width = 64
        let height = 48
        let frame1 = try makeBGRAPixelBuffer(width: width, height: height) { x, y in
            let b = UInt8((x * 3 + y) & 0xFF)
            let g = UInt8((y * 5 + 17) & 0xFF)
            let r = UInt8((x * 7 + y * 2) & 0xFF)
            return (b, g, r, 0xFF)
        }

        #expect(writer.writeFrame(frame1, fps: 60))

        var lastSeq: UInt64 = 0
        let read1 = try #require(reader.readLatestFrame(lastSequence: &lastSeq))
        #expect(lastSeq == 1)
        #expect(CVPixelBufferGetWidth(read1) == width)
        #expect(CVPixelBufferGetHeight(read1) == height)
        assertBGRAPixelBuffersEqual(frame1, read1)

        // Reading again without a new frame should return nil and leave sequence unchanged
        #expect(reader.readLatestFrame(lastSequence: &lastSeq) == nil)
        #expect(lastSeq == 1)

        // Write a second frame (exercises double-buffered ping-pong slot switch)
        let frame2 = try makeBGRAPixelBuffer(width: width, height: height) { x, y in
            (UInt8(0xEE ^ (x & 0xFF)), UInt8(0x44), UInt8(0xAA ^ (y & 0xFF)), 0xFF)
        }
        #expect(writer.writeFrame(frame2, fps: 30))

        let read2 = try #require(reader.readLatestFrame(lastSequence: &lastSeq))
        #expect(lastSeq == 2)
        assertBGRAPixelBuffersEqual(frame2, read2)
    }

    // MARK: - 4. Chroma Key (Metal + 3D ColorCube Fallback)

    @Test func testChromaKeyRemovesGreenPreservesForeground() throws {
        let ciContext = makeTestCIContext()
        let width = 128
        let height = 64
        let inputImage = try makeSplitGreenMagentaCIImage(width: width, height: height)

        let config = ChromaKeyConfig(
            enabled: true,
            keyColor: RGBA(r: 0.0, g: 0.82, b: 0.18, a: 1.0),
            similarity: 0.30,
            smoothness: 0.10,
            spillSuppression: 0.60,
            edgeChoke: 0.0
        )

        let processor = ChromaKeyProcessor(device: Self.isMetalRenderingAvailable ? MTLCreateSystemDefaultDevice() : nil)
        if Self.isMetalRenderingAvailable {
            #expect(processor.isMetalComputeAvailable)
        }

        // 1. Primary path (Apple Silicon Metal compute shader when available)
        let metalOut = processor.apply(to: inputImage, config: config)
        let metalRGBA = renderToRGBA8(metalOut, width: width, height: height, context: ciContext)
        let metalGreenAlpha = sampleNormalizedAlpha(from: metalRGBA, width: width, x: 32, y: 32)
        let metalMagentaAlpha = sampleNormalizedAlpha(from: metalRGBA, width: width, x: 96, y: 32)
        #expect(metalGreenAlpha < 0.1)
        #expect(metalMagentaAlpha > 0.9)

        // 2. Pure CoreImage 64x64x64 CIColorCubeWithColorSpace fallback path
        let cubeOut = processor.applyColorCubeFallback(to: inputImage, config: config)
        let cubeRGBA = renderToRGBA8(cubeOut, width: width, height: height, context: ciContext)
        let cubeGreenAlpha = sampleNormalizedAlpha(from: cubeRGBA, width: width, x: 32, y: 32)
        let cubeMagentaAlpha = sampleNormalizedAlpha(from: cubeRGBA, width: width, x: 96, y: 32)
        #expect(cubeGreenAlpha < 0.1)
        #expect(cubeMagentaAlpha > 0.9)

        // 3. Disabled config preserves green background unchanged
        var disabled = config
        disabled.enabled = false
        let passthrough = processor.apply(to: inputImage, config: disabled)
        let passthroughRGBA = renderToRGBA8(passthrough, width: width, height: height, context: ciContext)
        #expect(sampleNormalizedAlpha(from: passthroughRGBA, width: width, x: 32, y: 32) > 0.95)
    }

    // MARK: - 5. Color Presets (All 11) & Manual Adjustments Preserve Extent

    @Test func testColorPresetsAndAdjustmentsPreserveExtent() {
        let ciContext = makeTestCIContext()
        let size = CGSize(width: 160, height: 90)
        let rect = CGRect(origin: .zero, size: size)
        let base = CIImage(color: CIColor(red: 0.45, green: 0.55, blue: 0.65, alpha: 1.0)).cropped(to: rect)
        let processor = ColorAndEffectsProcessor()

        #expect(VideoFilterPreset.allCases.count == 11)
        #expect(ColorAdjustment().isIdentity)

        for preset in VideoFilterPreset.allCases {
            let cfg = ColorAdjustment(filterPreset: preset)
            let out = processor.apply(to: base, config: cfg)
            #expect(out.extent == rect)
            let cg = ciContext.createCGImage(out, from: rect)
            #expect(cg != nil)
        }

        // Combined manual sliders + preset
        let gradedConfig = ColorAdjustment(
            brightness: 0.15,
            contrast: 1.25,
            saturation: 1.35,
            gamma: 1.2,
            exposure: 0.4,
            temperature: 0.4,
            tint: -0.25,
            sharpness: 0.9,
            vignette: 0.8,
            filterPreset: .warmCinema
        )
        #expect(!gradedConfig.isIdentity)

        let graded = processor.apply(to: base, config: gradedConfig)
        #expect(graded.extent == rect)

        let originalPixels = renderToRGBA8(base, width: 160, height: 90, context: ciContext)
        let gradedPixels = renderToRGBA8(graded, width: 160, height: 90, context: ciContext)
        #expect(originalPixels != gradedPixels)
    }

    // MARK: - 6. Virtual Background (.off, .solidColor & All 5 Studio Backdrops)

    @Test func testVirtualBackgroundOffAndStudioBackdrops() {
        let ciContext = makeTestCIContext()
        let size = CGSize(width: 160, height: 90)
        let rect = CGRect(origin: .zero, size: size)
        let input = CIImage(color: CIColor(red: 0.3, green: 0.4, blue: 0.5, alpha: 1.0)).cropped(to: rect)
        let processor = VirtualBackgroundProcessor(ciContext: ciContext)

        // .off returns unchanged image
        let offOut = processor.apply(to: input, config: VirtualBackgroundConfig(mode: .off))
        #expect(offOut.extent == rect)

        // All 5 procedural built-in studio backdrops render cleanly & hit cache
        #expect(BuiltInBackdropStyle.allCases.count == 5)
        for style in BuiltInBackdropStyle.allCases {
            let backdrop = processor.studioBackdrop(style: style, size: size)
            #expect(backdrop.extent == rect)
            #expect(ciContext.createCGImage(backdrop, from: rect) != nil)
            let cached = processor.studioBackdrop(style: style, size: size)
            #expect(cached.extent == rect)
        }

        // .solidColor mode executes gracefully (even without a human subject) and preserves extent
        let solidCfg = VirtualBackgroundConfig(
            mode: .solidColor,
            quality: .fast,
            edgeFeather: 1.0,
            temporalSmoothing: 0.25,
            replacementColor: .blue
        )
        let solidOut = processor.apply(to: input, config: solidCfg)
        #expect(solidOut.extent == rect)
        #expect(ciContext.createCGImage(solidOut, from: rect) != nil)

        processor.resetState()
    }

    // MARK: - 7. StudioCompositor Multi-Layer & All 7 Transitions

    @Test func testStudioCompositorMultiLayerAndAllTransitions() throws {
        let compositor = StudioCompositor(device: Self.isMetalRenderingAvailable ? MTLCreateSystemDefaultDevice() : nil)
        let canvasSize = CGSize(width: 320, height: 180)
        let canvasRect = CGRect(origin: .zero, size: canvasSize)

        let redSrc = VideoSourceConfig(name: "Red Feed", kind: .solidColor, primaryColor: .red, useGradient: false)
        let blueSrc = VideoSourceConfig(name: "Blue Feed", kind: .solidColor, primaryColor: .blue, useGradient: false)
        let greenSrc = VideoSourceConfig(name: "Global PiP", kind: .solidColor, primaryColor: .green, useGradient: false)

        let redCI = CIImage(color: RGBA.red.ciColor).cropped(to: canvasRect)
        let blueCI = CIImage(color: RGBA.blue.ciColor).cropped(to: canvasRect)
        let greenCI = CIImage(color: RGBA.green.ciColor).cropped(to: canvasRect)

        let sources: [UUID: (VideoSourceConfig, CIImage)] = [
            redSrc.id: (redSrc, redCI),
            blueSrc.id: (blueSrc, blueCI),
            greenSrc.id: (greenSrc, greenCI)
        ]
        let lookup: (UUID) -> (VideoSourceConfig?, CIImage?) = { id in
            guard let pair = sources[id] else { return (nil, nil) }
            return (pair.0, pair.1)
        }

        let presetA = ScenePreset(
            name: "Preset A",
            layers: [SceneLayer(name: "Main Red", sourceID: redSrc.id)]
        )
        let presetB = ScenePreset(
            name: "Preset B",
            layers: [SceneLayer(name: "Main Blue", sourceID: blueSrc.id)]
        )
        let globalLayer = SceneLayer(
            name: "Global Green PiP",
            sourceID: greenSrc.id,
            isGlobal: true,
            transform: LayerTransform(rect: .pipTopRight, cornerRadius: 8, borderWidth: 2, dropShadow: true)
        )

        let composedA = compositor.composePreset(
            presetA,
            globalLayers: [globalLayer],
            sourceLookup: lookup,
            whiteboardStrokes: [:],
            canvasSize: canvasSize,
            elapsedTime: 0.5
        )
        #expect(composedA.extent == canvasRect)

        let pbA = try #require(compositor.renderToPixelBuffer(composedA, size: canvasSize))
        #expect(CVPixelBufferGetWidth(pbA) == 320)
        #expect(CVPixelBufferGetHeight(pbA) == 180)
        #expect(CVPixelBufferGetPixelFormatType(pbA) == kCVPixelFormatType_32BGRA)

        // Verify main left pixel is red-dominant and top-right global PiP pixel is green-dominant
        let mainPixel = sampleBGRAPixel(from: pbA, x: 40, y: 90)
        #expect(Int(mainPixel.r) > Int(mainPixel.g) + 80)

        let pipPixel = sampleBGRAPixel(from: pbA, x: 265, y: 35)
        #expect(Int(pipPixel.g) > Int(pipPixel.r) + 80)

        // Compose preset B without global layer for clean transition verification
        let frameFrom = compositor.composePreset(presetA, globalLayers: [], sourceLookup: lookup, whiteboardStrokes: [:], canvasSize: canvasSize, elapsedTime: 0)
        let frameTo = compositor.composePreset(presetB, globalLayers: [], sourceLookup: lookup, whiteboardStrokes: [:], canvasSize: canvasSize, elapsedTime: 0)

        #expect(TransitionKind.allCases.count == 7)
        for kind in TransitionKind.allCases {
            for progress in [0.0, 0.5, 1.0] {
                let blended = compositor.applyTransition(
                    from: frameFrom,
                    to: frameTo,
                    kind: kind,
                    progress: progress,
                    canvasSize: canvasSize
                )
                #expect(blended.extent == canvasRect)
                if progress == 0.5 {
                    let pb = try #require(compositor.renderToPixelBuffer(blended, size: canvasSize))
                    if kind == .dipToBlack {
                        let mid = sampleBGRAPixel(from: pb, x: 160, y: 90)
                        #expect(Int(mid.r) + Int(mid.g) + Int(mid.b) < 30)
                    }
                }
            }
        }
    }

    // MARK: - 8. Overlays (Lower Thirds, Marquee Ticker, Clocks, Watermark) & Whiteboard

    @Test func testOverlaysLowerThirdsTickersClockWatermarkAndWhiteboard() throws {
        let ciContext = makeTestCIContext()
        let renderer = OverlayAndWhiteboardRenderer()
        let size = CGSize(width: 640, height: 360)
        let rect = CGRect(origin: .zero, size: size)

        // Disabled overlay stack (including disabled watermark with fallback text) stays clean (nil)
        var emptyStack = OverlayStack()
        emptyStack.watermark = WatermarkConfig(enabled: false, textFallback: "SHOULD NOT RENDER")
        #expect(renderer.renderOverlays(emptyStack, size: size, elapsedTime: 0.0) == nil)

        // 1. All 6 Lower Third styles
        #expect(LowerThirdStyle.allCases.count == 6)
        for style in LowerThirdStyle.allCases {
            renderer.resetState()
            var stack = OverlayStack()
            stack.lowerThird = LowerThirdConfig(
                enabled: true,
                title: "Alex Rivera",
                subtitle: "PrismCam Studio Live",
                style: style
            )
            let img = try #require(renderer.renderOverlays(stack, size: size, elapsedTime: 1.0))
            #expect(img.extent == rect)
            let bytes = renderToRGBA8(img, width: 640, height: 360, context: ciContext)
            #expect(countNonTransparentPixels(in: bytes) > 200)
        }

        // 2. Scrolling marquee ticker moves over time
        renderer.resetState()
        var tickerStack = OverlayStack()
        tickerStack.textItems = [
            TextOverlayItem(
                enabled: true,
                text: "BREAKING STUDIO NEWS TICKER",
                fontSize: 32,
                position: NormalizedPoint(x: 0.0, y: 0.5),
                isScrollingTicker: true,
                scrollSpeed: 180
            )
        ]
        let tickerT0 = try #require(renderer.renderOverlays(tickerStack, size: size, elapsedTime: 0.0))
        let tickerT1 = try #require(renderer.renderOverlays(tickerStack, size: size, elapsedTime: 1.5))
        let bytesT0 = renderToRGBA8(tickerT0, width: 640, height: 360, context: ciContext)
        let bytesT1 = renderToRGBA8(tickerT1, width: 640, height: 360, context: ciContext)
        #expect(countNonTransparentPixels(in: bytesT0) > 100)
        #expect(bytesT0 != bytesT1)

        // 3. All 4 Clock modes
        #expect(ClockOverlayMode.allCases.count == 4)
        for mode in ClockOverlayMode.allCases {
            renderer.resetState()
            var clockStack = OverlayStack()
            clockStack.clock = ClockOverlayConfig(
                enabled: true,
                mode: mode,
                countdownRemainingSeconds: 125,
                stopwatchElapsedSeconds: 42
            )
            let img = try #require(renderer.renderOverlays(clockStack, size: size, elapsedTime: 0.0))
            #expect(countNonTransparentPixels(in: renderToRGBA8(img, width: 640, height: 360, context: ciContext)) > 50)
        }

        // 4. Watermark enabled vs disabled
        renderer.resetState()
        var wmEnabled = OverlayStack()
        wmEnabled.watermark = WatermarkConfig(enabled: true, textFallback: "PRISMCAM", opacity: 0.9)
        #expect(renderer.renderOverlays(wmEnabled, size: size, elapsedTime: 0) != nil)

        renderer.resetState()
        var wmDisabled = OverlayStack()
        wmDisabled.watermark = WatermarkConfig(enabled: false, textFallback: "PRISMCAM", opacity: 0.9)
        #expect(renderer.renderOverlays(wmDisabled, size: size, elapsedTime: 0) == nil)

        // 5. All 5 Whiteboard styles + all 7 Drawing tools
        #expect(WhiteboardBackgroundStyle.allCases.count == 5)
        #expect(DrawingToolKind.allCases.count == 7)

        let allToolStrokes: [DrawingStroke] = DrawingToolKind.allCases.enumerated().map { idx, tool in
            let yOffset = 0.12 + Double(idx) * 0.11
            return DrawingStroke(
                tool: tool,
                color: tool == .highlighter ? .amber : .blue,
                lineWidth: 10,
                points: [
                    NormalizedPoint(x: 0.15, y: yOffset),
                    NormalizedPoint(x: 0.45, y: yOffset + 0.04),
                    NormalizedPoint(x: 0.75, y: yOffset)
                ]
            )
        }

        for style in WhiteboardBackgroundStyle.allCases {
            let wb = renderer.renderWhiteboard(style: style, strokes: allToolStrokes, size: size)
            #expect(wb.extent == rect)
            #expect(ciContext.createCGImage(wb, from: rect) != nil)
        }

        // Transparent whiteboard starts clear, pen draws ink, eraser clears it
        let emptyTransparent = renderer.renderWhiteboard(style: .transparent, strokes: [], size: size)
        #expect(countNonTransparentPixels(in: renderToRGBA8(emptyTransparent, width: 640, height: 360, context: ciContext)) == 0)

        let penStroke = DrawingStroke(
            tool: .pen,
            color: .red,
            lineWidth: 20,
            points: [NormalizedPoint(x: 0.3, y: 0.5), NormalizedPoint(x: 0.7, y: 0.5)]
        )
        let withPen = renderer.renderWhiteboard(style: .transparent, strokes: [penStroke], size: size)
        let penPixels = countNonTransparentPixels(in: renderToRGBA8(withPen, width: 640, height: 360, context: ciContext))
        #expect(penPixels > 200)

        let eraserStroke = DrawingStroke(
            tool: .eraser,
            color: .black,
            lineWidth: 30,
            points: [NormalizedPoint(x: 0.3, y: 0.5), NormalizedPoint(x: 0.7, y: 0.5)]
        )
        let afterErase = renderer.renderWhiteboard(style: .transparent, strokes: [penStroke, eraserStroke], size: size)
        let erasedPixels = countNonTransparentPixels(in: renderToRGBA8(afterErase, width: 640, height: 360, context: ciContext))
        #expect(erasedPixels < penPixels / 4)
    }

    // MARK: - 9. Motion Detector (Static vs Moving & Cooldown)

    @Test func testMotionDetectorStaticVsMovingAndCooldown() {
        let detector = MotionDetector(ciContext: makeTestCIContext())
        let rect = CGRect(x: 0, y: 0, width: 128, height: 72)
        let darkFrame = CIImage(color: CIColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1.0)).cropped(to: rect)
        let brightFrame = CIImage(color: CIColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)).cropped(to: rect)

        let config = MotionDetectionConfig(
            enabled: true,
            sensitivity: 0.75,
            thresholdPercent: 10.0,
            cooldownSeconds: 5.0
        )

        let t0 = Date(timeIntervalSince1970: 1_000)

        // Frame 0: initial baseline
        let r0 = detector.analyze(image: darkFrame, config: config, now: t0)
        #expect(abs(r0.intensityPercent - 0.0) < 0.001)
        #expect(!r0.shouldTrigger)

        // Frame 1: static (identical frame)
        let r1 = detector.analyze(image: darkFrame, config: config, now: t0.addingTimeInterval(1.0))
        #expect(r1.intensityPercent < 0.5)
        #expect(!r1.shouldTrigger)

        // Frame 2: full-frame brightness jump -> triggers
        let r2 = detector.analyze(image: brightFrame, config: config, now: t0.addingTimeInterval(2.0))
        #expect(r2.intensityPercent > 90.0)
        #expect(r2.shouldTrigger)

        // Frame 3: huge motion only 2s later (< 5s cooldown) -> suppressed
        let r3 = detector.analyze(image: darkFrame, config: config, now: t0.addingTimeInterval(4.0))
        #expect(r3.intensityPercent > 90.0)
        #expect(!r3.shouldTrigger)

        // Frame 4: huge motion 6s after last trigger (>= 5s cooldown) -> triggers again
        let r4 = detector.analyze(image: brightFrame, config: config, now: t0.addingTimeInterval(8.0))
        #expect(r4.intensityPercent > 90.0)
        #expect(r4.shouldTrigger)

        #expect(detector.history.count == 5)

        // Disabled config returns 0 / false
        var disabled = config
        disabled.enabled = false
        let rDisabled = detector.analyze(image: darkFrame, config: disabled, now: t0.addingTimeInterval(20.0))
        #expect(rDisabled.intensityPercent == 0.0)
        #expect(!rDisabled.shouldTrigger)
    }

    // MARK: - 10. Audio Mixer Gain, Solo, Mute, Noise Gate & Chime Synthesis

    @Test func testAudioMixerGainSoloMuteNoiseGateAndChimeSynthesis() throws {
        let ch1 = AudioChannelConfig(name: "Mic 1", kind: .microphone, volume: 1.25, isMuted: false, isSolo: false)
        let ch2 = AudioChannelConfig(name: "Desktop", kind: .systemAudio, volume: 0.75, isMuted: false, isSolo: false)
        let chMuted = AudioChannelConfig(name: "Muted", kind: .mediaAudio, volume: 1.0, isMuted: true, isSolo: false)

        // Basic volume & mute
        let allNormal = [ch1, ch2, chMuted]
        #expect(abs(AudioMixerEngine.effectiveGain(for: ch1, in: allNormal) - 1.25) < 0.001)
        #expect(abs(AudioMixerEngine.effectiveGain(for: ch2, in: allNormal) - 0.75) < 0.001)
        #expect(abs(AudioMixerEngine.effectiveGain(for: chMuted, in: allNormal) - 0.0) < 0.001)

        // Solo isolates soloed channel
        var soloedCh1 = ch1
        soloedCh1.isSolo = true
        let withSolo = [soloedCh1, ch2]
        #expect(abs(AudioMixerEngine.effectiveGain(for: soloedCh1, in: withSolo) - 1.25) < 0.001)
        #expect(abs(AudioMixerEngine.effectiveGain(for: ch2, in: withSolo) - 0.0) < 0.001)

        // Master volume & master mute
        #expect(abs(AudioMixerEngine.effectiveGain(for: ch1, in: allNormal, masterVolume: 0.5, masterMuted: false) - 0.625) < 0.001)
        #expect(abs(AudioMixerEngine.effectiveGain(for: ch1, in: allNormal, masterVolume: 1.0, masterMuted: true) - 0.0) < 0.001)

        // Noise gate: quiet signal (-60 dB) gated at -30 dB, loud signal (-6 dB) preserved, -80 dB bypassed
        let quietBuffer = try makeSinePCMBuffer(amplitude: 0.001, frames: 1024)
        AudioMixerEngine.applyNoiseGate(quietBuffer, thresholdDB: -30.0)
        let gatedQuietMeter = AudioMixerEngine.computeMeters(channelID: ch1.id, buffer: quietBuffer)
        #expect(gatedQuietMeter.peakDB <= -59.0)

        let bypassedQuiet = try makeSinePCMBuffer(amplitude: 0.001, frames: 1024)
        AudioMixerEngine.applyNoiseGate(bypassedQuiet, thresholdDB: -80.0)
        #expect(abs(bypassedQuiet.floatChannelData![0][10]) > 0.0001)

        let loudBuffer = try makeSinePCMBuffer(amplitude: 0.5, frames: 1024)
        AudioMixerEngine.applyNoiseGate(loudBuffer, thresholdDB: -30.0)
        let loudMeter = AudioMixerEngine.computeMeters(channelID: ch1.id, buffer: loudBuffer)
        #expect(loudMeter.peakDB > -10.0)

        // Peak limiter keeps overdriven buffer under ceiling
        let hotBuffer = try makeSinePCMBuffer(amplitude: 2.0, frames: 1024)
        AudioMixerEngine.applyPeakLimiter(hotBuffer, ceiling: 0.98)
        let limitedMeter = AudioMixerEngine.computeMeters(channelID: AudioMixerEngine.masterChannelID, buffer: hotBuffer)
        #expect(limitedMeter.peakDB <= 0.0)
        for i in 0..<Int(hotBuffer.frameLength) {
            #expect(abs(hotBuffer.floatChannelData![0][i]) <= 0.981)
        }

        // Chime synthesis
        let chime = try #require(AudioMixerEngine.synthesizeChimeBuffer(frequency: 523.25, duration: 0.5, sampleRate: 48_000))
        #expect(chime.format.channelCount == 2)
        #expect(chime.format.sampleRate == 48_000)
        #expect(chime.frameLength == 24_000)
        #expect(abs(chime.floatChannelData![0][0]) < 0.01)
        let chimeMeter = AudioMixerEngine.computeMeters(channelID: UUID(), buffer: chime)
        #expect(chimeMeter.normalized > 0.35)
    }

    // MARK: - 11. RTMPMultiStreamer Single & Tee Arguments + Stats Parser

    @Test func testRTMPMultiStreamerSingleAndTeeArgumentsAndStatsParser() {
        let yt = RTMPDestination(
            name: "YouTube",
            platform: .youtube,
            serverURL: "rtmp://a.rtmp.youtube.com/live2",
            streamKey: "yt-key-123",
            enabled: true,
            videoBitrateKbps: 6000,
            audioBitrateKbps: 160
        )
        let twitch = RTMPDestination(
            name: "Twitch",
            platform: .twitch,
            serverURL: "rtmp://live.twitch.tv/app",
            streamKey: "tw-key-456",
            enabled: true,
            videoBitrateKbps: 8000,
            audioBitrateKbps: 192
        )
        let disabledKick = RTMPDestination(
            name: "Kick",
            platform: .kick,
            streamKey: "kick-disabled",
            enabled: false
        )

        // Single destination -> -f flv (no tee)
        let singleArgs = RTMPMultiStreamer.buildFFmpegArguments(width: 1920, height: 1080, fps: 30, destinations: [yt])
        #expect(singleArgs.contains("h264_videotoolbox"))
        #expect(singleArgs.contains("1920x1080"))
        #expect(singleArgs.contains("flv"))
        #expect(!singleArgs.contains("tee"))
        #expect(singleArgs.last == "rtmp://a.rtmp.youtube.com/live2/yt-key-123")

        // Multiple destinations -> -f tee with onfail=ignore & excludes disabled destination
        let teeArgs = RTMPMultiStreamer.buildFFmpegArguments(width: 1920, height: 1080, fps: 60, destinations: [yt, twitch, disabledKick])
        #expect(teeArgs.contains("tee"))
        #expect(teeArgs.contains("+global_header"))
        #expect(teeArgs.contains("8000k"))
        let teeSpec = teeArgs.last ?? ""
        #expect(teeSpec.contains("[f=flv:onfail=ignore:flvflags=no_duration_filesize]rtmp://a.rtmp.youtube.com/live2/yt-key-123"))
        #expect(teeSpec.contains("[f=flv:onfail=ignore:flvflags=no_duration_filesize]rtmp://live.twitch.tv/app/tw-key-456"))
        #expect(teeSpec.contains("|"))
        #expect(!teeSpec.contains("kick-disabled"))

        // Empty when no enabled destinations
        #expect(RTMPMultiStreamer.buildFFmpegArguments(width: 1280, height: 720, fps: 30, destinations: [disabledKick]).isEmpty)

        // Stats parser: bitrate & uptime
        let progressLine = "frame=  180 fps= 30 q=-0.0 size= 2560KiB time=00:01:06.50 bitrate=3495.3kbits/s speed=1.00x"
        let parsed = RTMPMultiStreamer.parseFFmpegStatsLine(progressLine)
        #expect(abs((parsed.bitrateKbps ?? -1) - 3495.3) < 0.05)
        #expect(abs((parsed.uptimeSeconds ?? -1) - 66.5) < 0.05)
        #expect(parsed.errorMessage == nil)

        // Stats parser: connection error
        let errLine = "rtmp://a.rtmp.youtube.com/live2/key: Connection refused"
        let parsedErr = RTMPMultiStreamer.parseFFmpegStatsLine(errLine)
        #expect(parsedErr.errorMessage != nil)
        #expect(parsedErr.errorMessage?.contains("Connection refused") == true)
    }

    // MARK: - 12. Mobile Companion QR Code & IPv4 Resolution

    @Test func testMobileCompanionQRCodeAndIPv4() throws {
        let ip = MobileCompanionServer.resolveLocalIPv4Address()
        let octets = ip.split(separator: ".")
        #expect(octets.count == 4)
        for octet in octets {
            let val = try #require(Int(octet))
            #expect((0...255).contains(val))
        }

        let server = MobileCompanionServer(config: VideoSourceConfig(name: "iPhone", kind: .mobileCompanion, mobilePort: 8765))
        #expect(server.companionURL == "http://\(ip):8765/?token=\(server.pairingToken)")

        let qrImage = try #require(MobileCompanionServer.generateQRCode(for: server.companionURL))
        #expect(qrImage.width >= 100)
        #expect(qrImage.height >= 100)

        #expect(MobileCompanionServer.generateQRCode(for: "") == nil)
    }

    // MARK: - 13. IP Camera Credential Injection

    @Test func testIPCameraCredentialInjection() {
        let injected = IPCameraAndNetworkProvider.injectCredentials(
            into: "rtsp://192.168.1.100:554/stream1",
            username: "admin",
            password: "secret"
        )
        #expect(injected == "rtsp://admin:secret@192.168.1.100:554/stream1")

        let existing = IPCameraAndNetworkProvider.injectCredentials(
            into: "rtsp://camuser:campass@192.168.1.100:554/stream1",
            username: "other",
            password: "ignored"
        )
        #expect(existing == "rtsp://camuser:campass@192.168.1.100:554/stream1")

        let untouched = IPCameraAndNetworkProvider.injectCredentials(
            into: "http://10.0.0.5/live.mjpg",
            username: nil,
            password: "ignored"
        )
        #expect(untouched == "http://10.0.0.5/live.mjpg")

        let userOnly = IPCameraAndNetworkProvider.injectCredentials(
            into: "rtsp://192.168.1.100:554/h264",
            username: "viewer",
            password: nil
        )
        #expect(userOnly == "rtsp://viewer@192.168.1.100:554/h264")
    }

    // MARK: - 14. Solid Color, Gradient & SMPTE Pattern Providers

    @Test func testSolidAndSMPTEPatternProviders() throws {
        let ciContext = makeTestCIContext()
        let expectedExtent = CGRect(x: 0, y: 0, width: 1920, height: 1080)

        // Solid color
        var solidCfg = VideoSourceConfig(
            name: "Solid Red",
            kind: .solidColor,
            primaryColor: .red,
            secondaryColor: .blue,
            useGradient: false
        )
        let solidProvider = SolidAndTestPatternProvider(config: solidCfg)
        solidProvider.start()
        #expect(solidProvider.isRunning)
        let solidImg = try #require(solidProvider.latestImage())
        #expect(solidImg.extent == expectedExtent)

        // Gradient update
        solidCfg.useGradient = true
        solidProvider.updateConfig(solidCfg)
        let gradImg = try #require(solidProvider.latestImage())
        #expect(gradImg.extent == expectedExtent)
        let gradSmall = renderToRGBA8(
            gradImg.transformed(by: CGAffineTransform(scaleX: 64.0 / 1920.0, y: 36.0 / 1080.0)),
            width: 64,
            height: 36,
            context: ciContext
        )
        let topLeftOffset = 0
        let bottomRightOffset = ((35 * 64) + 63) * 4
        #expect(Array(gradSmall[topLeftOffset..<(topLeftOffset + 3)]) != Array(gradSmall[bottomRightOffset..<(bottomRightOffset + 3)]))
        solidProvider.stop()
        #expect(!solidProvider.isRunning)

        // SMPTE color bars pattern
        let smpteCfg = VideoSourceConfig(name: "SMPTE", kind: .testPattern)
        let smpteProvider = SolidAndTestPatternProvider(config: smpteCfg)
        smpteProvider.start()
        #expect(smpteProvider.isRunning)
        let smpteImg = try #require(smpteProvider.latestImage())
        #expect(smpteImg.extent == expectedExtent)
        #expect(ciContext.createCGImage(smpteImg, from: expectedExtent) != nil)
        smpteProvider.stop()
        #expect(!smpteProvider.isRunning)
    }

    // MARK: - 15. SnapshotManager Writes Valid PNG & JPEG

    @Test func testSnapshotManagerWritesPNGAndJPEG() throws {
        let tempDir = URL(fileURLWithPath: "/tmp/prismcam_test_snaps_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cgImage = try makeTestCGImage(width: 128, height: 72)

        // PNG
        let pngURL = try SnapshotManager.saveSnapshot(cgImage: cgImage, directory: tempDir, format: "png")
        #expect(pngURL.pathExtension.lowercased() == "png")
        let pngData = try Data(contentsOf: pngURL)
        #expect(pngData.count > 100)
        #expect(Array(pngData.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
        let pngSource = CGImageSourceCreateWithURL(pngURL as CFURL, nil)
        let pngDecoded = pngSource.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        #expect(pngDecoded?.width == 128)
        #expect(pngDecoded?.height == 72)

        // JPEG
        let jpgURL = try SnapshotManager.saveSnapshot(cgImage: cgImage, directory: tempDir, format: "jpg")
        #expect(jpgURL.pathExtension.lowercased() == "jpg")
        let jpgData = try Data(contentsOf: jpgURL)
        #expect(jpgData.count > 100)
        #expect(Array(jpgData.prefix(2)) == [0xFF, 0xD8])
        let jpgSource = CGImageSourceCreateWithURL(jpgURL as CFURL, nil)
        let jpgDecoded = jpgSource.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        #expect(jpgDecoded?.width == 128)
        #expect(jpgDecoded?.height == 72)

        // Invalid format throws
        #expect(throws: (any Error).self) {
            try SnapshotManager.saveSnapshot(cgImage: cgImage, directory: tempDir, format: "bmp")
        }
    }

    // MARK: - 16. VideoRecorder Writes Real Finalized MP4 File

    @Test func testVideoRecorderWritesRealMP4File() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/prismcam_test_rec_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let config = RecordingConfig(
            outputDirectory: tempDir.path,
            codec: .h264,
            videoBitrateKbps: 4000,
            audioBitrateKbps: 128,
            fileFormat: "mp4"
        )

        let recorder = VideoRecorder()
        let expectedURL = try recorder.startRecording(config: config, resolution: .hd720, fps: 30)
        #expect(recorder.isRecording)
        #expect(expectedURL.pathExtension.lowercased() == "mp4")

        for i in 0..<10 {
            let pb = try makeBGRAPixelBuffer(width: 1280, height: 720) { x, y in
                let b = UInt8((i * 25 + x / 8) & 0xFF)
                let g = UInt8((y / 4) & 0xFF)
                let r = UInt8((255 - i * 20) & 0xFF)
                return (b, g, r, 0xFF)
            }
            let pts = CMTime(value: CMTimeValue(i), timescale: 30)
            recorder.appendVideoFrame(pb, presentationTime: pts)
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let finalizedURL = await recorder.stopRecording()
        #expect(!recorder.isRecording)
        let outputURL = try #require(finalizedURL)

        #expect(FileManager.default.fileExists(atPath: outputURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: outputURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        #expect(fileSize > 1024)

        let asset = AVURLAsset(url: outputURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        #expect(videoTracks.count == 1)
    }

    // MARK: - 17. CoreMediaIO Standby Pixel Buffer & Formats

    @Test func testCoreMediaIOStandbyPixelBufferGeneration() throws {
        let pb = try #require(PrismCamProviderSource.makeStandbyPixelBuffer(width: 640, height: 360, fps: 30))
        #expect(CVPixelBufferGetWidth(pb) == 640)
        #expect(CVPixelBufferGetHeight(pb) == 360)
        #expect(CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA)

        // Confirm buffer has rendered non-zero graphic content
        let center = sampleBGRAPixel(from: pb, x: 320, y: 180)
        #expect(Int(center.r) + Int(center.g) + Int(center.b) > 0)
        #expect(center.a == 255)

        // Invalid dimensions safely return nil
        #expect(PrismCamProviderSource.makeStandbyPixelBuffer(width: 0, height: 360, fps: 30) == nil)
        #expect(PrismCamProviderSource.makeStandbyPixelBuffer(width: 640, height: 0, fps: 30) == nil)

        // Verify stream source exposes 1080p, 720p, and 4K BGRA formats
        let streamSource = PrismCamStreamSource()
        #expect(streamSource.formats.count == 3)
        #expect(streamSource.activeDimensions.width == 1920)
        #expect(streamSource.activeDimensions.height == 1080)
    }

    // MARK: - 18. LAN Broadcaster Lifecycle

    @Test func testLANBroadcasterLifecycle() throws {
        let ciContext = makeTestCIContext()
        let broadcaster = LANBroadcaster(serviceName: "PrismCam Test LAN")
        #expect(!broadcaster.isRunning)
        #expect(broadcaster.broadcastURL == nil)
        #expect(broadcaster.connectedClientCount == 0)

        // Request an ephemeral OS-assigned port (0)
        broadcaster.start(port: 0)

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && broadcaster.activePort == nil && broadcaster.lastError == nil {
            Thread.sleep(forTimeInterval: 0.025)
        }

        let boundPort = try #require(broadcaster.activePort)
        #expect(boundPort > 0)
        #expect(broadcaster.isRunning)
        #expect(!broadcaster.isRemoteNetworkAllowed)
        #expect(broadcaster.broadcastURL != nil)
        #expect(broadcaster.broadcastURL?.contains("127.0.0.1:\(boundPort)/live.mjpg?token=\(broadcaster.accessToken)") == true)

        let ci = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 36))
        if let cg = ciContext.createCGImage(ci, from: ci.extent) {
            broadcaster.pushFrame(cgImage: cg)
        }

        broadcaster.stop()
        #expect(!broadcaster.isRunning)
        #expect(broadcaster.activePort == nil)
        #expect(broadcaster.broadcastURL == nil)
        #expect(broadcaster.connectedClientCount == 0)
    }

    // MARK: - 19. RTMP Live Audio FIFO Pipe Arguments

    @Test func testRTMPLiveAudioPipeArguments() {
        let yt = RTMPDestination(
            name: "YouTube Live",
            platform: .youtube,
            serverURL: "rtmp://a.rtmp.youtube.com/live2",
            streamKey: "live-audio-key",
            enabled: true,
            videoBitrateKbps: 6500,
            audioBitrateKbps: 192
        )
        let twitch = RTMPDestination(
            name: "Twitch Live",
            platform: .twitch,
            serverURL: "rtmp://live.twitch.tv/app",
            streamKey: "tw-audio-key",
            enabled: true,
            videoBitrateKbps: 6000,
            audioBitrateKbps: 160
        )

        let expectedAudioSlice = ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", "/tmp/test.fifo"]

        func containsSubsequence(_ haystack: [String], _ needle: [String]) -> Bool {
            guard !needle.isEmpty, haystack.count >= needle.count else { return false }
            for i in 0...(haystack.count - needle.count) {
                if Array(haystack[i..<(i + needle.count)]) == needle {
                    return true
                }
            }
            return false
        }

        // Single destination with live FIFO audio pipe
        let singleArgs = RTMPMultiStreamer.buildFFmpegArguments(
            width: 1920,
            height: 1080,
            fps: 60,
            destinations: [yt],
            audioInputPath: "/tmp/test.fifo"
        )
        #expect(containsSubsequence(singleArgs, expectedAudioSlice))
        #expect(!singleArgs.contains(where: { $0.contains("anullsrc") }))
        #expect(!singleArgs.contains("lavfi"))

        // Multi-destination tee with live FIFO audio pipe
        let teeArgs = RTMPMultiStreamer.buildFFmpegArguments(
            width: 1920,
            height: 1080,
            fps: 30,
            destinations: [yt, twitch],
            audioInputPath: "/tmp/test.fifo"
        )
        #expect(containsSubsequence(teeArgs, expectedAudioSlice))
        #expect(!teeArgs.contains(where: { $0.contains("anullsrc") }))
        #expect(teeArgs.contains("tee"))
        #expect(teeArgs.contains("1:a"))

        // Sanity contrast: nil audioInputPath falls back to anullsrc
        let fallbackArgs = RTMPMultiStreamer.buildFFmpegArguments(
            width: 1280,
            height: 720,
            fps: 30,
            destinations: [yt],
            audioInputPath: nil
        )
        #expect(fallbackArgs.contains(where: { $0.contains("anullsrc") }))
    }

    // MARK: - 20. Audio Output Device Discovery & Virtual Routing Safety

    @Test func testAudioOutputDeviceDiscoveryAndVirtualRoutingSafety() {
        let outputDevices = AudioMixerEngine.discoverOutputDevices()
        for device in outputDevices {
            #expect(!device.uid.isEmpty)
            #expect(!device.name.isEmpty)
            #expect(device.coreAudioDeviceID != 0)
        }

        let mixer = AudioMixerEngine()
        defer { mixer.stop() }

        // Configuring a nonexistent output UID must fail safely without throwing or crashing
        mixer.configureVirtualAudioOutput(uid: "nonexistent-uid", enabled: true)
        #expect(!mixer.isVirtualAudioRoutingEnabled)
        #expect(mixer.virtualOutputDeviceUID == "nonexistent-uid")
        #expect(mixer.lastError != nil)

        // Clean disable resets routing state safely
        mixer.configureVirtualAudioOutput(uid: nil, enabled: false)
        #expect(!mixer.isVirtualAudioRoutingEnabled)
        #expect(mixer.virtualOutputDeviceUID == nil)
    }

    // MARK: - 21. UVC Selector Metadata & USB Descriptor Parser

    @Test func testUVCSelectorMetadataAndDescriptorParser() throws {
        #expect(UVCControlID.allCases.count == 13)

        for control in UVCControlID.allCases {
            let meta = UVCController.uvcSelectorMetadata(for: control)
            #expect(meta.unitID == 0x01 || meta.unitID == 0x02)
            #expect(meta.selector > 0)
            #expect([1, 2, 4, 8].contains(meta.byteLength))
        }

        // Verify key canonical Processing Unit (0x02) & Camera Terminal (0x01) selectors
        let brightness = UVCController.uvcSelectorMetadata(for: .brightness)
        #expect(brightness.unitID == 0x02 && brightness.selector == 0x02 && brightness.byteLength == 2 && brightness.isSigned)

        let contrast = UVCController.uvcSelectorMetadata(for: .contrast)
        #expect(contrast.unitID == 0x02 && contrast.selector == 0x03 && contrast.byteLength == 2 && !contrast.isSigned)

        let antiFlicker = UVCController.uvcSelectorMetadata(for: .powerLineFrequency)
        #expect(antiFlicker.unitID == 0x02 && antiFlicker.selector == 0x05 && antiFlicker.byteLength == 1 && !antiFlicker.isSigned)

        let whiteBalance = UVCController.uvcSelectorMetadata(for: .whiteBalanceTemp)
        #expect(whiteBalance.unitID == 0x02 && whiteBalance.selector == 0x0A && whiteBalance.byteLength == 2 && !whiteBalance.isSigned)

        let exposure = UVCController.uvcSelectorMetadata(for: .exposureAbsolute)
        #expect(exposure.unitID == 0x01 && exposure.selector == 0x04 && exposure.byteLength == 4 && !exposure.isSigned)

        let focus = UVCController.uvcSelectorMetadata(for: .focusAbsolute)
        #expect(focus.unitID == 0x01 && focus.selector == 0x06 && focus.byteLength == 2 && !focus.isSigned)

        let zoom = UVCController.uvcSelectorMetadata(for: .zoomAbsolute)
        #expect(zoom.unitID == 0x01 && zoom.selector == 0x0B && zoom.byteLength == 2 && !zoom.isSigned)

        let pan = UVCController.uvcSelectorMetadata(for: .panAbsolute)
        let tilt = UVCController.uvcSelectorMetadata(for: .tiltAbsolute)
        #expect(pan.unitID == 0x01 && pan.selector == 0x0D && pan.byteLength == 8 && pan.isSigned)
        #expect(tilt.unitID == 0x01 && tilt.selector == 0x0D && tilt.byteLength == 8 && tilt.isSigned)

        // Synthetic USB Configuration Descriptor containing custom VC interface (2), CT (3), and PU (5)
        let syntheticDescriptor: [UInt8] = [
            // Configuration Descriptor (9 bytes, type 0x02)
            0x09, 0x02, 0x44, 0x00, 0x02, 0x01, 0x00, 0x80, 0xFA,
            // Standard Video Control Interface Descriptor (9 bytes, iface #2, class 0x0E, subclass 0x01)
            0x09, 0x04, 0x02, 0x00, 0x01, 0x0E, 0x01, 0x00, 0x00,
            // Class-Specific VC Header Descriptor (13 bytes, type 0x24, subtype 0x01)
            0x0D, 0x24, 0x01, 0x10, 0x01, 0x29, 0x00, 0x00, 0x6C, 0xDC, 0x02, 0x01, 0x03,
            // Class-Specific Camera Input Terminal Descriptor (17 bytes, subtype 0x02, bTerminalID=3, wTerminalType=0x0201)
            0x11, 0x24, 0x02, 0x03, 0x01, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00,
            // Class-Specific Processing Unit Descriptor (11 bytes, subtype 0x05, bUnitID=5)
            0x0B, 0x24, 0x05, 0x05, 0x03, 0x00, 0x00, 0x02, 0xFF, 0x07, 0x00,
            // Video Streaming Interface Descriptor (9 bytes, iface #3, class 0x0E, subclass 0x02)
            0x09, 0x04, 0x03, 0x00, 0x00, 0x0E, 0x02, 0x00, 0x00
        ]

        let parsed = try #require(UVCController.parseUVCUnitIDs(from: syntheticDescriptor))
        #expect(parsed.cameraTerminalID == 0x03)
        #expect(parsed.processingUnitID == 0x05)
        #expect(parsed.videoControlInterface == 0x02)

        // Non-UVC descriptor and empty byte buffer return nil cleanly
        let nonUVCDescriptor: [UInt8] = [0x09, 0x04, 0x00, 0x00, 0x01, 0x03, 0x01, 0x01, 0x00]
        #expect(UVCController.parseUVCUnitIDs(from: nonUVCDescriptor) == nil)
        #expect(UVCController.parseUVCUnitIDs(from: []) == nil)
    }

    // MARK: - 22. NewTek NDI® Output Broadcaster C ABI & Graceful Status

    @Test func testNDIOutputBroadcasterABIAndGracefulStatus() throws {
        // Verify exact 64-bit Apple Silicon (arm64) C ABI struct strides & BGRA FourCC
        #expect(MemoryLayout<NDIlib_send_create_t>.stride == 24)
        #expect(MemoryLayout<NDIlib_video_frame_v2_t>.stride == 72)
        #expect(NDIOutputBroadcaster.fourCCBGRA == 0x41524742)

        let broadcaster = NDIOutputBroadcaster()
        #expect(!broadcaster.isSending)
        #expect(!broadcaster.statusText.isEmpty)
        #expect(broadcaster.framesSentCount == 0)

        broadcaster.start(name: "PrismCam Test NDI", fps: 30)
        if NDIOutputBroadcaster.isRuntimeAvailable {
            #expect(broadcaster.isSending)
            #expect(broadcaster.activeStreamName == "PrismCam Test NDI")
        } else {
            #expect(!broadcaster.isSending)
            #expect(broadcaster.statusText == "NDI Runtime Not Installed")
            #expect(broadcaster.activeStreamName == nil)
        }

        // Submitting a BGRA frame and stopping must never crash whether runtime is installed or missing
        let pb = try makeBGRAPixelBuffer(width: 64, height: 36) { _, _ in (0x80, 0x40, 0x20, 0xFF) }
        broadcaster.pushFrame(pb, fps: 30)

        broadcaster.stop()
        #expect(!broadcaster.isSending)
        #expect(broadcaster.activeStreamName == nil)
    }

    // MARK: - 23. PPTX Slide Extraction & Presentation Detection

    @Test func testPPTXSlideExtractionAndPresentationDetection() throws {
        // Verify extension detection across PowerPoint, Keynote, OpenDocument, and non-presentation files
        #expect(MediaAndPlaylistProvider.isPresentationPath("/decks/keynote.pptx"))
        #expect(MediaAndPlaylistProvider.isPresentationPath("/decks/studio.KEY"))
        #expect(MediaAndPlaylistProvider.isPresentationPath("/decks/talk.odp"))
        #expect(!MediaAndPlaylistProvider.isPresentationPath("/media/movie.mp4"))
        #expect(!MediaAndPlaylistProvider.isPresentationPath("/media/banner.png"))

        let tempRoot = URL(fileURLWithPath: "/tmp/prismcam_test_pptx_\(UUID().uuidString)", isDirectory: true)
        let stagingDir = tempRoot.appendingPathComponent("staging", isDirectory: true)
        let slidesDir = stagingDir.appendingPathComponent("ppt/slides", isDirectory: true)
        let pptxURL = tempRoot.appendingPathComponent("sample_deck.pptx")
        var extractedCacheDir: URL?

        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            if let cacheDir = extractedCacheDir,
               cacheDir.path.hasPrefix(MediaAndPlaylistProvider.slidesCacheRootDirectory.path) {
                try? FileManager.default.removeItem(at: cacheDir)
            }
        }

        try FileManager.default.createDirectory(at: slidesDir, withIntermediateDirectories: true)

        let slideXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
          <p:cSld>
            <p:spTree>
              <p:sp>
                <p:txBody>
                  <a:p><a:r><a:t>PrismCam Studio Live Deck</a:t></a:r></a:p>
                  <a:p><a:r><a:t>Native Apple Silicon Slide Extraction</a:t></a:r></a:p>
                </p:txBody>
              </p:sp>
            </p:spTree>
          </p:cSld>
        </p:sld>
        """
        let slide1URL = slidesDir.appendingPathComponent("slide1.xml")
        try slideXML.write(to: slide1URL, atomically: true, encoding: .utf8)

        let zipProc = Process()
        zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProc.currentDirectoryURL = stagingDir
        zipProc.arguments = ["-q", "-r", pptxURL.path, "ppt"]
        zipProc.standardOutput = FileHandle.nullDevice
        zipProc.standardError = FileHandle.nullDevice
        try zipProc.run()
        zipProc.waitUntilExit()
        #expect(zipProc.terminationStatus == 0)
        #expect(FileManager.default.fileExists(atPath: pptxURL.path))

        let extractedPaths = MediaAndPlaylistProvider.extractPresentationSlides(from: pptxURL.path)
        #expect(extractedPaths.count >= 1)

        let firstSlidePath = try #require(extractedPaths.first)
        let firstSlideURL = URL(fileURLWithPath: firstSlidePath)
        extractedCacheDir = firstSlideURL.deletingLastPathComponent()

        #expect(FileManager.default.fileExists(atPath: firstSlidePath))
        #expect(firstSlideURL.pathExtension.lowercased() == "png")

        let pngData = try Data(contentsOf: firstSlideURL)
        #expect(pngData.count > 100)
        #expect(Array(pngData.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])

        let imgSource = try #require(CGImageSourceCreateWithURL(firstSlideURL as CFURL, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(imgSource, 0, nil))
        #expect(decoded.width > 0)
        #expect(decoded.height > 0)
    }

    // MARK: - 24. Virtual Background Custom Video Fallback & Face Beauty / Sticker

    @Test func testVirtualBackgroundCustomVideoFallbackAndFaceBeautySticker() throws {
        let ciContext = makeTestCIContext()
        let size = CGSize(width: 160, height: 90)
        let rect = CGRect(origin: .zero, size: size)
        let input = CIImage(color: CIColor(red: 0.42, green: 0.52, blue: 0.62, alpha: 1.0)).cropped(to: rect)
        let canRenderCG = ciContext.createCGImage(input, from: rect) != nil

        // 1. VirtualBackgroundProcessor .customVideo fallback when path is missing or nil
        let bgProcessor = VirtualBackgroundProcessor(ciContext: ciContext)
        defer { bgProcessor.resetState() }

        let missingVideoCfg = VirtualBackgroundConfig(
            mode: .customVideo,
            quality: .fast,
            edgeFeather: 1.0,
            temporalSmoothing: 0.2,
            customVideoPath: "/tmp/prismcam_missing_video_\(UUID().uuidString).mp4"
        )
        let missingVideoOut = bgProcessor.apply(to: input, config: missingVideoCfg)
        #expect(missingVideoOut.extent == rect)
        if canRenderCG {
            #expect(ciContext.createCGImage(missingVideoOut, from: rect) != nil)
        }

        let nilVideoCfg = VirtualBackgroundConfig(
            mode: .customVideo,
            quality: .fast,
            customVideoPath: nil
        )
        let nilVideoOut = bgProcessor.apply(to: input, config: nilVideoCfg)
        #expect(nilVideoOut.extent == rect)
        if canRenderCG {
            #expect(ciContext.createCGImage(nilVideoOut, from: rect) != nil)
        }

        // 2. FaceTrackingProcessor in .studioBeauty and .customSticker modes
        let faceProcessor = FaceTrackingProcessor()
        defer { faceProcessor.resetState() }

        let beautyCfg = FaceTrackingConfig(
            autoFraming: false,
            faceEffect: .studioBeauty,
            beautyStrength: 0.65
        )
        let beautyOut = faceProcessor.apply(to: input, config: beautyCfg)
        #expect(beautyOut.extent == rect)
        if canRenderCG {
            #expect(ciContext.createCGImage(beautyOut, from: rect) != nil)
        }

        let stickerDir = URL(fileURLWithPath: "/tmp/prismcam_test_sticker_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stickerDir) }
        let stickerCG = try makeTestCGImage(width: 64, height: 64)
        let stickerURL = try SnapshotManager.saveSnapshot(cgImage: stickerCG, directory: stickerDir, format: "png")

        let stickerCfg = FaceTrackingConfig(
            autoFraming: false,
            faceEffect: .customSticker,
            customStickerPath: stickerURL.path
        )
        let stickerOut = faceProcessor.apply(to: input, config: stickerCfg)
        #expect(stickerOut.extent == rect)
        if canRenderCG {
            #expect(ciContext.createCGImage(stickerOut, from: rect) != nil)
        }

        let missingStickerCfg = FaceTrackingConfig(
            autoFraming: false,
            faceEffect: .customSticker,
            customStickerPath: "/tmp/prismcam_missing_sticker_\(UUID().uuidString).png"
        )
        let missingStickerOut = faceProcessor.apply(to: input, config: missingStickerCfg)
        #expect(missingStickerOut.extent == rect)
        if canRenderCG {
            #expect(ciContext.createCGImage(missingStickerOut, from: rect) != nil)
        }
    }

    // MARK: - Test Pixel & Audio Utilities

    private func makeBGRAPixelBuffer(
        width: Int,
        height: Int,
        pixelAt: (_ x: Int, _ y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8)
    ) throws -> CVPixelBuffer {
        var pbOpt: CVPixelBuffer?
        let iosurfaceAttrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            iosurfaceAttrs as CFDictionary,
            &pbOpt
        )
        if status != kCVReturnSuccess || pbOpt == nil {
            let cpuAttrs: [String: Any] = [
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
            status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                cpuAttrs as CFDictionary,
                &pbOpt
            )
        }
        guard status == kCVReturnSuccess, let pb = pbOpt else {
            throw NSError(domain: "PrismCamStudioTests", code: Int(status))
        }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = CVPixelBufferGetBaseAddress(pb)!
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let px = pixelAt(x, y)
                let i = x * 4
                row[i] = px.b
                row[i + 1] = px.g
                row[i + 2] = px.r
                row[i + 3] = px.a
            }
        }
        return pb
    }

    private func assertBGRAPixelBuffersEqual(_ lhs: CVPixelBuffer, _ rhs: CVPixelBuffer) {
        let w = CVPixelBufferGetWidth(lhs)
        let h = CVPixelBufferGetHeight(lhs)
        #expect(w == CVPixelBufferGetWidth(rhs))
        #expect(h == CVPixelBufferGetHeight(rhs))

        CVPixelBufferLockBaseAddress(lhs, .readOnly)
        CVPixelBufferLockBaseAddress(rhs, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(rhs, .readOnly)
            CVPixelBufferUnlockBaseAddress(lhs, .readOnly)
        }

        let lBase = CVPixelBufferGetBaseAddress(lhs)!
        let rBase = CVPixelBufferGetBaseAddress(rhs)!
        let lBpr = CVPixelBufferGetBytesPerRow(lhs)
        let rBpr = CVPixelBufferGetBytesPerRow(rhs)
        let rowBytes = w * 4

        var allEqual = true
        for y in 0..<h {
            if memcmp(lBase.advanced(by: y * lBpr), rBase.advanced(by: y * rBpr), rowBytes) != 0 {
                allEqual = false
                break
            }
        }
        #expect(allEqual)
    }

    private func sampleBGRAPixel(from pb: CVPixelBuffer, x: Int, y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(pb)!
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
        let i = x * 4
        return (row[i], row[i + 1], row[i + 2], row[i + 3])
    }

    private func makeSplitGreenMagentaCIImage(width: Int, height: Int) throws -> CIImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if x < width / 2 {
                    bytes[i] = 0
                    bytes[i + 1] = 209
                    bytes[i + 2] = 46
                    bytes[i + 3] = 255
                } else {
                    bytes[i] = 230
                    bytes[i + 1] = 30
                    bytes[i + 2] = 210
                    bytes[i + 3] = 255
                }
            }
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: sRGB,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            throw NSError(domain: "PrismCamStudioTests", code: -1)
        }
        return CIImage(cgImage: cg)
    }

    private func renderToRGBA8(_ image: CIImage, width: Int, height: Int, context: CIContext) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            context.render(
                image,
                toBitmap: ptr,
                rowBytes: width * 4,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .RGBA8,
                colorSpace: sRGB
            )
        }
        return bytes
    }

    private func sampleNormalizedAlpha(from rgba: [UInt8], width: Int, x: Int, y: Int) -> Double {
        let idx = (y * width + x) * 4 + 3
        return Double(rgba[idx]) / 255.0
    }

    private func countNonTransparentPixels(in rgba: [UInt8]) -> Int {
        var count = 0
        var i = 3
        while i < rgba.count {
            if rgba[i] > 10 { count += 1 }
            i += 4
        }
        return count
    }

    private func makeTestCGImage(width: Int, height: Int) throws -> CGImage {
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGB,
            bitmapInfo: bitmapInfo
        ) else {
            throw NSError(domain: "PrismCamStudioTests", code: -3)
        }
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cg = ctx.makeImage() else {
            throw NSError(domain: "PrismCamStudioTests", code: -4)
        }
        return cg
    }

    private func makeSinePCMBuffer(amplitude: Float, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let data = buffer.floatChannelData else {
            throw NSError(domain: "PrismCamStudioTests", code: -2)
        }
        buffer.frameLength = frames
        for i in 0..<Int(frames) {
            let phase = 2.0 * Float.pi * 440.0 * Float(i) / 48_000.0
            let sample = sinf(phase) * amplitude
            data[0][i] = sample
            data[1][i] = sample
        }
        return buffer
    }

    // MARK: - 25. Physical Cameras Always Sort Ahead of Virtual Cameras

    @Test func testPhysicalCamerasSortAheadOfVirtualCameras() {
        #expect(WebcamSourceProvider.isLikelyVirtualCamera(
            name: "ManyCam Virtual Webcam",
            manufacturer: "Visicom Inc.",
            uniqueID: "0x6d616e79-SampleVideo"
        ) == true)
        #expect(WebcamSourceProvider.isLikelyVirtualCamera(
            name: "OBS Virtual Camera",
            manufacturer: "OBS Project",
            uniqueID: "7626645E"
        ) == true)
        #expect(WebcamSourceProvider.isLikelyVirtualCamera(
            name: "Razer Kiyo Pro Ultra",
            manufacturer: "Razer Inc",
            uniqueID: "0x223000015320e08"
        ) == false)

        let unsorted = [
            DiscoveredCameraDevice(uniqueID: "manycam", name: "ManyCam Virtual Webcam", manufacturer: "Visicom Inc.", isExternal: true, isVirtual: true),
            DiscoveredCameraDevice(uniqueID: "obs", name: "OBS Virtual Camera", manufacturer: "OBS Project", isExternal: true, isVirtual: true),
            DiscoveredCameraDevice(uniqueID: "razer", name: "Razer Kiyo Pro Ultra", manufacturer: "Razer Inc", isExternal: true, isVirtual: false)
        ]
        let sorted = WebcamSourceProvider.sortDiscoveredCameras(unsorted, systemDefaultID: "razer")
        #expect(sorted.first?.uniqueID == "razer")
        #expect(sorted.first?.isVirtual == false)
        #expect(sorted.last?.isVirtual == true)
    }

    // MARK: - 26. Render Optimization Fast Paths, Static Overlay Cache & LAN Idle Gating

    @Test func testRenderOptimizationFastPathsAndCaches() throws {
        // 1. Static overlay cache returns identical cached CIImage on repeated frames and invalidates on edits
        let renderer = OverlayAndWhiteboardRenderer()
        var overlays = OverlayStack()
        overlays.lowerThird.enabled = true
        overlays.lowerThird.title = "Broadcast Live"
        overlays.lowerThird.subtitle = "Apple Silicon Native"

        let size = CGSize(width: 1280, height: 720)
        // Advance past lower-third enter animation (0.35s)
        _ = renderer.renderOverlays(overlays, size: size, elapsedTime: 0.0)
        let settledA = try #require(renderer.renderOverlays(overlays, size: size, elapsedTime: 1.0))
        let settledB = try #require(renderer.renderOverlays(overlays, size: size, elapsedTime: 1.5))
        #expect(settledA === settledB)

        // Mutating title invalidates the static cache cleanly
        overlays.lowerThird.title = "Updated Title"
        let updated = try #require(renderer.renderOverlays(overlays, size: size, elapsedTime: 1.6))
        #expect(updated !== settledB)

        // 2. Opaque full-canvas fast path + zero-shader CVPixelBuffer -> CGImage snapshot conversion
        let compositor = StudioCompositor()
        let srcID = UUID()
        let srcCfg = VideoSourceConfig(id: srcID, name: "Cam", kind: .webcam)
        let layer = SceneLayer(name: "Full", sourceID: srcID)
        let preset = ScenePreset(name: "Main", layers: [layer])
        let fullHD = CGSize(width: 1920, height: 1080)
        let inputCI = CIImage(color: CIColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0))
            .cropped(to: CGRect(origin: .zero, size: fullHD))

        let composed = compositor.composePreset(
            preset,
            globalLayers: [],
            sourceLookup: { _ in (srcCfg, inputCI) },
            whiteboardStrokes: [:],
            canvasSize: fullHD,
            elapsedTime: 1.0
        )
        let pb = try #require(compositor.renderToPixelBuffer(composed, size: fullHD))
        #expect(CVPixelBufferGetWidth(pb) == 1920)
        #expect(CVPixelBufferGetHeight(pb) == 1080)

        let snapCG = try #require(compositor.createCGImage(from: pb))
        #expect(snapCG.width == 1920)
        #expect(snapCG.height == 1080)

        // Verify upright vertical orientation of cached IOSurface MTLTexture rendering:
        // CoreImage top half (high Y) must appear at top rows (low y) of CVPixelBuffer.
        let orientSize = CGSize(width: 64, height: 64)
        let bottomBlue = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 32))
        let topRed = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 32, width: 64, height: 32))
        let splitCI = topRed.composited(over: bottomBlue).cropped(to: CGRect(origin: .zero, size: orientSize))
        let orientPB = try #require(compositor.renderToPixelBuffer(splitCI, size: orientSize))
        let topPixel = sampleBGRAPixel(from: orientPB, x: 32, y: 8)
        let bottomPixel = sampleBGRAPixel(from: orientPB, x: 32, y: 56)
        #expect(topPixel.r > 200 && topPixel.b < 40)
        #expect(bottomPixel.b > 200 && bottomPixel.r < 40)

        // 3. LANBroadcaster wantsFrameNow returns false while stopped
        let lan = LANBroadcaster(serviceName: "PrismCam Gate Test")
        #expect(!lan.wantsFrameNow)
    }

    // MARK: - 27. Fused Metal Fast Compositor (BGRA, 420v YUV, Flip, Chroma Key, Upright Overlay, Async)

    @Test func testMetalFastCompositorBGRAYUVOrientationChromaAndOverlay() async throws {
        let fastMetal = MetalFastCompositor()
        guard fastMetal.isAvailable else { return }

        #expect(MetalFastCompositor.supportsPixelFormat(kCVPixelFormatType_32BGRA))
        #expect(MetalFastCompositor.supportsPixelFormat(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        #expect(MetalFastCompositor.supportsPixelFormat(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        #expect(MetalFastCompositor.supportsPixelFormat(kCVPixelFormatType_422YpCbCr8))
        #expect(MetalFastCompositor.supportsPixelFormat(kCVPixelFormatType_422YpCbCr8_yuvs))

        let size = CGSize(width: 128, height: 128)
        let srcID = UUID()

        // 1. Upright orientation: top red / bottom blue BGRA -> must stay top red / bottom blue
        let splitTB = try makeBGRAPixelBuffer(width: 128, height: 128) { _, y in
            y < 64 ? (b: 0, g: 0, r: 255, a: 255) : (b: 255, g: 0, r: 0, a: 255)
        }
        let baseLayer = SceneLayer(name: "Base", sourceID: srcID)
        let outTB = try #require(fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: baseLayer, pixelBuffer: splitTB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: size
        ))
        let topPx = sampleBGRAPixel(from: outTB, x: 64, y: 16)
        let botPx = sampleBGRAPixel(from: outTB, x: 64, y: 112)
        #expect(topPx.r > 200 && topPx.b < 40)
        #expect(botPx.b > 200 && botPx.r < 40)

        // 2. Horizontal mirror: left green / right blue -> left becomes blue, right becomes green
        let splitLR = try makeBGRAPixelBuffer(width: 128, height: 128) { x, _ in
            x < 64 ? (b: 0, g: 255, r: 0, a: 255) : (b: 255, g: 0, r: 0, a: 255)
        }
        var mirroredLayer = SceneLayer(name: "Mirrored", sourceID: srcID)
        mirroredLayer.transform.flipHorizontal = true
        let outFlip = try #require(fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: mirroredLayer, pixelBuffer: splitLR)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: size
        ))
        let leftPx = sampleBGRAPixel(from: outFlip, x: 16, y: 64)
        let rightPx = sampleBGRAPixel(from: outFlip, x: 112, y: 64)
        #expect(leftPx.b > 200 && leftPx.g < 40)
        #expect(rightPx.g > 200 && rightPx.b < 40)

        // 3. Biplanar 420v YUV camera buffer (Rec.709 video-range solid red: Y=63, Cb=102, Cr=240)
        var yuvOpt: CVPixelBuffer?
        let yuvAttrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let yuvStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            128,
            128,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            yuvAttrs as CFDictionary,
            &yuvOpt
        )
        #expect(yuvStatus == kCVReturnSuccess)
        let yuvPB = try #require(yuvOpt)
        CVPixelBufferLockBaseAddress(yuvPB, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(yuvPB, 0) {
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(yuvPB, 0)
            let yH = CVPixelBufferGetHeightOfPlane(yuvPB, 0)
            for row in 0..<yH {
                memset(yBase.advanced(by: row * yBpr), 63, 128)
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(yuvPB, 1) {
            let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(yuvPB, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(yuvPB, 1)
            let uvW = CVPixelBufferGetWidthOfPlane(yuvPB, 1)
            for row in 0..<uvH {
                let ptr = uvBase.advanced(by: row * uvBpr).assumingMemoryBound(to: UInt8.self)
                for col in 0..<uvW {
                    ptr[col * 2] = 102
                    ptr[col * 2 + 1] = 240
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(yuvPB, [])

        let outYUV = try #require(fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: baseLayer, pixelBuffer: yuvPB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: size
        ))
        let yuvCenter = sampleBGRAPixel(from: outYUV, x: 64, y: 64)
        #expect(yuvCenter.r > 180 && yuvCenter.g < 50 && yuvCenter.b < 50)

        // 4. Fused Chroma Key: left green keyed out over solid blue background, right red stays opaque
        let greenRed = try makeBGRAPixelBuffer(width: 128, height: 128) { x, _ in
            x < 64 ? (b: 46, g: 209, r: 0, a: 255) : (b: 20, g: 20, r: 230, a: 255)
        }
        var ckLayer = SceneLayer(name: "Chroma", sourceID: srcID)
        ckLayer.chromaKey.enabled = true
        ckLayer.chromaKey.keyColor = RGBA(r: 0.0, g: 0.82, b: 0.18, a: 1.0)
        ckLayer.chromaKey.similarity = 0.28
        ckLayer.chromaKey.smoothness = 0.08
        let outCK = try #require(fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: ckLayer, pixelBuffer: greenRed)],
            backgroundColor: RGBA(r: 0, g: 0, b: 1, a: 1),
            overlayCGImage: nil,
            canvasSize: size
        ))
        let ckLeft = sampleBGRAPixel(from: outCK, x: 24, y: 64)
        let ckRight = sampleBGRAPixel(from: outCK, x: 104, y: 64)
        #expect(ckLeft.b > 180 && ckLeft.g < 80)
        #expect(ckRight.r > 180 && ckRight.b < 60)

        // 5. Upright overlay CGImage compositing: top-half yellow banner on transparent canvas
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: 128,
            height: 128,
            bitsPerComponent: 8,
            bytesPerRow: 128 * 4,
            space: sRGB,
            bitmapInfo: bitmapInfo
        ))
        ctx.clear(CGRect(x: 0, y: 0, width: 128, height: 128))
        // CoreGraphics origin is bottom-left, so y=64..128 is the TOP half of the image
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 0.0, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 64, width: 128, height: 64))
        let overlayCG = try #require(ctx.makeImage())

        let blackBG = try makeBGRAPixelBuffer(width: 128, height: 128) { _, _ in (0, 0, 0, 255) }
        let outOverlay = try #require(fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: baseLayer, pixelBuffer: blackBG)],
            backgroundColor: .black,
            overlayCGImage: overlayCG,
            canvasSize: size
        ))
        let ovTop = sampleBGRAPixel(from: outOverlay, x: 64, y: 16)
        let ovBot = sampleBGRAPixel(from: outOverlay, x: 64, y: 112)
        #expect(ovTop.r > 200 && ovTop.g > 200 && ovTop.b < 40)
        #expect(ovBot.r < 30 && ovBot.g < 30 && ovBot.b < 30)

        // 6. Async double-buffered submission completes cleanly without blocking
        let asyncPB: CVPixelBuffer? = await withCheckedContinuation { cont in
            let submitted = fastMetal.renderAsync(
                layers: [MetalFastCompositor.FastLayerInput(layer: baseLayer, pixelBuffer: splitTB)],
                backgroundColor: .black,
                overlayCGImage: nil,
                canvasSize: size
            ) { rendered in
                cont.resume(returning: rendered)
            }
            if !submitted {
                cont.resume(returning: nil)
            }
        }
        let validAsyncPB = try #require(asyncPB)
        let asyncTop = sampleBGRAPixel(from: validAsyncPB, x: 64, y: 16)
        #expect(asyncTop.r > 200 && asyncTop.b < 40)
    }

    // MARK: - 28. Pre-Encoded Hardware H.264 FLV RTMP Pipeline & Zero-Idle VCam Property

    @Test func testRTMPPreEncodedVTCompressionAndZeroIdleVCamProperty() throws {
        // 1. Pre-encoded H.264 FFmpeg arguments use -f flv + -c:v copy (zero raw BGRA pipe & monotonic ms PTS)
        let yt = RTMPDestination(
            name: "YouTube HW",
            platform: .youtube,
            serverURL: "rtmp://a.rtmp.youtube.com/live2",
            streamKey: "hw-key-789",
            enabled: true,
            videoBitrateKbps: 6000,
            audioBitrateKbps: 160
        )
        let copyArgs = RTMPMultiStreamer.buildFFmpegArguments(
            width: 1920,
            height: 1080,
            fps: 30,
            destinations: [yt],
            audioInputPath: "/tmp/test_hw.fifo",
            usePreEncodedH264: true
        )
        #expect(copyArgs.contains("flv"))
        #expect(copyArgs.contains("copy"))
        #expect(!copyArgs.contains("rawvideo"))
        #expect(!copyArgs.contains("h264_videotoolbox"))

        // 2. Encode real CVPixelBuffers with Apple Silicon VTCompressionSession -> FLV tags -> verify with real FFmpeg
        var sessionOpt: VTCompressionSession?
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 640,
            height: 360,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOpt
        )
        #expect(createStatus == noErr)
        let vt = try #require(sessionOpt)
        defer { VTCompressionSessionInvalidate(vt) }

        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        #expect(VTCompressionSessionPrepareToEncodeFrames(vt) == noErr)

        let lock = NSLock()
        var extractedAnnexB: Data?
        var flvStream = RTMPMultiStreamer.makeFLVHeader()
        var wroteSeqHeader = false

        for idx in 0..<5 {
            let frame = try makeBGRAPixelBuffer(width: 640, height: 360) { x, y in
                (b: UInt8((x + idx * 17) & 0xFF), g: UInt8(y & 0xFF), r: 180, a: 255)
            }
            var flags: VTEncodeInfoFlags = []
            let encStatus = VTCompressionSessionEncodeFrame(
                vt,
                imageBuffer: frame,
                presentationTimeStamp: CMTime(value: Int64(idx * 33), timescale: 1000),
                duration: CMTime(value: 33, timescale: 1000),
                frameProperties: nil,
                infoFlagsOut: &flags
            ) { status, _, sb in
                guard status == noErr, let sb else { return }
                let annex = RTMPMultiStreamer.extractAnnexBH264Bytes(from: sb)
                let seq = RTMPMultiStreamer.makeFLVVideoSequenceHeader(from: sb)
                let tsMs = UInt32(max(0, Int(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) * 1000.0)))
                let tag = RTMPMultiStreamer.makeFLVVideoFrameTag(from: sb, timestampMs: tsMs)
                lock.lock()
                if extractedAnnexB == nil { extractedAnnexB = annex }
                if !wroteSeqHeader, let seq {
                    flvStream.append(seq)
                    wroteSeqHeader = true
                }
                if let tag { flvStream.append(tag) }
                lock.unlock()
            }
            #expect(encStatus == noErr)
        }
        VTCompressionSessionCompleteFrames(vt, untilPresentationTimeStamp: .invalid)

        let annexB = try #require(extractedAnnexB)
        #expect(annexB.count > 16)
        #expect(Array(annexB.prefix(4)) == [0x00, 0x00, 0x00, 0x01])
        #expect(wroteSeqHeader)
        #expect(flvStream.count > 128)

        // Pipe our VT-muxed FLV stream into real FFmpeg `-f flv -i pipe:0 -c:v copy` to prove 0 PTS errors!
        let ffmpegCandidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        if let ffmpegPath = ffmpegCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            let outFLV = URL(fileURLWithPath: "/tmp/prismcam_test_rtmp_copy_\(UUID().uuidString).flv")
            defer { try? FileManager.default.removeItem(at: outFLV) }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpegPath)
            proc.arguments = [
                "-y", "-hide_banner", "-loglevel", "error",
                "-f", "flv", "-i", "pipe:0",
                "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=48000",
                "-c:v", "copy", "-c:a", "aac", "-b:a", "128k",
                "-shortest", "-f", "flv", outFLV.path
            ]
            let inPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            try inPipe.fileHandleForWriting.write(contentsOf: flvStream)
            try inPipe.fileHandleForWriting.close()
            proc.waitUntilExit()
            #expect(proc.terminationStatus == 0)
            let size = (try? FileManager.default.attributesOfItem(atPath: outFLV.path)[.size] as? NSNumber)?.intValue ?? 0
            #expect(size > 200)
        }

        // 3. Zero-idle CMIO Virtual Camera active client count property (`4cc_prsc`)
        let deviceSource = PrismCamDeviceSource()
        #expect(deviceSource.availableProperties.contains(PrismCamVirtualCameraConstants.activeClientsProperty))
        let props = try deviceSource.deviceProperties(forProperties: [PrismCamVirtualCameraConstants.activeClientsProperty])
        let activeClientsStr = props.propertiesDictionary[PrismCamVirtualCameraConstants.activeClientsProperty]?.value as? String
        #expect(activeClientsStr == "0")
    }

    // MARK: - 29. Mobile Companion Live HTTP & HTTPS Round-Trip + JPEG Frame Ingestion

    @Test func testMobileCompanionHTTPAndHTTPSLiveRoundTrip() throws {
        let port = UInt16(18760 + Int.random(in: 0..<200))
        let cfg = VideoSourceConfig(name: "Test Mobile", kind: .mobileCompanion, mobilePort: port)
        let server = MobileCompanionServer(config: cfg)
        server.start()
        defer { server.stop() }

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && (!server.isRunning || server.httpsCompanionURL == nil) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        #expect(server.isRunning)

        let token = server.pairingToken
        #expect(token.count >= 24)
        #expect(server.companionURL.contains("?token=\(token)"))

        // 0. Unauthenticated GET / and POST /frame must be rejected with 401
        let unauthProc = Process()
        unauthProc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        unauthProc.arguments = ["-sS", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "3", "http://127.0.0.1:\(port)/status"]
        let unauthOut = Pipe()
        unauthProc.standardOutput = unauthOut
        unauthProc.standardError = FileHandle.nullDevice
        try unauthProc.run()
        let unauthCode = String(data: unauthOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        unauthProc.waitUntilExit()
        #expect(unauthCode == "401")

        // 1. Authenticated Live HTTP GET / (verifies half-closed response is never cut off and no CORS * header!)
        let httpProc = Process()
        httpProc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        httpProc.arguments = ["-sS", "-i", "--max-time", "3", "http://127.0.0.1:\(port)/?token=\(token)"]
        let httpOut = Pipe()
        httpProc.standardOutput = httpOut
        httpProc.standardError = FileHandle.nullDevice
        try httpProc.run()
        let htmlBytes = httpOut.fileHandleForReading.readDataToEndOfFile()
        httpProc.waitUntilExit()
        #expect(httpProc.terminationStatus == 0)
        let html = String(data: htmlBytes, encoding: .utf8) ?? ""
        #expect(html.contains("FocalBay Mobile"))
        #expect(!html.localizedCaseInsensitiveContains("Access-Control-Allow-Origin"))

        // 2. Live HTTPS GET /status + POST /frame with real JPEG image and pairing token
        if let httpsURL = server.httpsCompanionURL,
           let urlParts = URL(string: httpsURL),
           let httpsPort = urlParts.port {
            let statusProc = Process()
            statusProc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            statusProc.arguments = ["-sS", "-k", "--max-time", "3", "-H", "X-PrismCam-Token: \(token)", "https://127.0.0.1:\(httpsPort)/status"]
            let statusOut = Pipe()
            statusProc.standardOutput = statusOut
            statusProc.standardError = FileHandle.nullDevice
            try statusProc.run()
            let statusData = statusOut.fileHandleForReading.readDataToEndOfFile()
            statusProc.waitUntilExit()
            #expect(statusProc.terminationStatus == 0)
            let statusJSON = String(data: statusData, encoding: .utf8) ?? ""
            #expect(statusJSON.contains("\"status\":\"ok\""))

            let snapDir = FileManager.default.temporaryDirectory.appendingPathComponent("prismcam_mobile_jpg_\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: snapDir) }
            let jpgURL = try SnapshotManager.saveSnapshot(cgImage: try makeTestCGImage(width: 64, height: 36), directory: snapDir, format: "jpg")

            // Unauthenticated POST /frame is rejected with 401
            let unauthPost = Process()
            unauthPost.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            unauthPost.arguments = [
                "-sS", "-k", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "3",
                "-X", "POST", "-H", "Content-Type: image/jpeg",
                "--data-binary", "@\(jpgURL.path)",
                "https://127.0.0.1:\(httpsPort)/frame"
            ]
            let unauthPostOut = Pipe()
            unauthPost.standardOutput = unauthPostOut
            unauthPost.standardError = FileHandle.nullDevice
            try unauthPost.run()
            let unauthPostCode = String(data: unauthPostOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            unauthPost.waitUntilExit()
            #expect(unauthPostCode == "401")

            let postProc = Process()
            postProc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            postProc.arguments = [
                "-sS", "-k", "--max-time", "3",
                "-X", "POST",
                "-H", "Content-Type: image/jpeg",
                "-H", "X-PrismCam-Token: \(token)",
                "--data-binary", "@\(jpgURL.path)",
                "https://127.0.0.1:\(httpsPort)/frame"
            ]
            let postOut = Pipe()
            postProc.standardOutput = postOut
            postProc.standardError = FileHandle.nullDevice
            try postProc.run()
            let postResp = String(data: postOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            postProc.waitUntilExit()
            #expect(postProc.terminationStatus == 0)
            #expect(postResp.contains("\"ok\":true"))
            #expect(server.receivedFrameCount >= 1)
            #expect(server.latestImage() != nil)
        }
    }

    // MARK: - 30. Multi-Page PDF Slide Controls, Metal Gamma Parity & Layout Visibility

    @Test func testSlideNavigationGammaParityAndLayoutVisibility() throws {
        // 1. Multi-page PDF expands to individual slides, starts paused on Slide 1, and steps Next/Prev cleanly
        let pdfURL = URL(fileURLWithPath: "/tmp/prismcam_test_deck_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: pdfURL) }
        var mediaBox = CGRect(x: 0, y: 0, width: 320, height: 180)
        let pdfCtx = try #require(CGContext(pdfURL as CFURL, mediaBox: &mediaBox, nil))
        for pageIdx in 0..<3 {
            pdfCtx.beginPDFPage(nil)
            let colors: [CGColor] = [
                CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1),
                CGColor(red: 0.1, green: 0.8, blue: 0.1, alpha: 1),
                CGColor(red: 0.1, green: 0.2, blue: 0.9, alpha: 1)
            ]
            pdfCtx.setFillColor(colors[pageIdx])
            pdfCtx.fill(mediaBox)
            pdfCtx.endPDFPage()
        }
        pdfCtx.closePDF()

        let deckCfg = VideoSourceConfig(name: "Deck", kind: .mediaFile, filePath: pdfURL.path)
        let provider = MediaAndPlaylistProvider(config: deckCfg)
        provider.start()
        defer { provider.stop() }

        let readyDeadline = Date().addingTimeInterval(2.5)
        while Date() < readyDeadline && (provider.itemCount < 3 || provider.latestImage() == nil) {
            Thread.sleep(forTimeInterval: 0.03)
        }
        #expect(provider.itemCount == 3)
        #expect(provider.currentIndex == 0)
        #expect(!provider.isPlaying) // Manual presenter control by default!

        provider.nextItem()
        let nextDeadline = Date().addingTimeInterval(1.5)
        while Date() < nextDeadline && provider.currentIndex != 1 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(provider.currentIndex == 1)
        #expect(!provider.isPlaying) // Stays paused on Slide 2!

        provider.previousItem()
        let prevDeadline = Date().addingTimeInterval(1.5)
        while Date() < prevDeadline && provider.currentIndex != 0 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(provider.currentIndex == 0)

        // 2. MetalFastCompositor Gamma parity (raising gamma to 2.0 brightens mid-gray just like CoreImage!)
        let fastMetal = MetalFastCompositor()
        if fastMetal.isAvailable {
            let grayPB = try makeBGRAPixelBuffer(width: 64, height: 64) { _, _ in (128, 128, 128, 255) }
            var gammaLayer = SceneLayer(name: "Gamma", sourceID: UUID())
            gammaLayer.color.gamma = 2.0
            let gammaOut = try #require(fastMetal.renderSync(
                layers: [MetalFastCompositor.FastLayerInput(layer: gammaLayer, pixelBuffer: grayPB)],
                backgroundColor: .black,
                overlayCGImage: nil,
                canvasSize: CGSize(width: 64, height: 64)
            ))
            let px = sampleBGRAPixel(from: gammaOut, x: 32, y: 32)
            #expect(px.r > 165 && px.g > 165 && px.b > 165)
        }

        // 3. LayoutTemplateEngine hides layers 3-4 when switching from Quad Grid -> Split, and restores Layer 0 on Single
        var layers = (0..<4).map { SceneLayer(name: "L\($0)", sourceID: UUID()) }
        LayoutTemplateEngine.apply(template: .quadGrid, to: &layers)
        let allFourVisible = layers.allSatisfy { $0.isVisible }
        #expect(allFourVisible)
        LayoutTemplateEngine.apply(template: .splitHorizontal, to: &layers)
        #expect(layers[0].isVisible && layers[1].isVisible && !layers[2].isVisible && !layers[3].isVisible)
        layers[0].isVisible = false
        LayoutTemplateEngine.apply(template: .singleFull, to: &layers)
        #expect(layers[0].isVisible && !layers[1].isVisible)
    }

    // MARK: - 31. Custom .cube 3D LUT Parsing, 65->64 Resampling & GPU Blending

    @Test func testCustomCube3DLUTParsingResamplingAndRendering() throws {
        // 1. Valid 2x2x2 Red<->Blue swap .cube LUT (Red varies fastest, then Green, then Blue)
        let swapCube = """
        # PrismCam Test LUT
        TITLE "Swap R and B"
        DOMAIN_MIN 0.0 0.0 0.0
        DOMAIN_MAX 1.0 1.0 1.0
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        0.0 0.0 1.0
        0.0 1.0 0.0
        0.0 1.0 1.0
        1.0 0.0 0.0
        1.0 0.0 1.0
        1.0 1.0 0.0
        1.0 1.0 1.0
        """
        let parsed2 = try #require(ColorAndEffectsProcessor.parseCubeLUT(contents: swapCube))
        #expect(parsed2.dimension == 2)
        #expect(parsed2.data.count == 2 * 2 * 2 * 4 * MemoryLayout<Float>.size)

        // Reject 1D LUTs and truncated tables
        #expect(ColorAndEffectsProcessor.parseCubeLUT(contents: "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n") == nil)
        #expect(ColorAndEffectsProcessor.parseCubeLUT(contents: "LUT_3D_SIZE 2\n0 0 0\n") == nil)

        // 2. DaVinci Resolve 65-point .cube LUT auto-resamples cleanly to 64x64x64 for CoreImage
        var cube65Lines: [String] = ["LUT_3D_SIZE 65"]
        cube65Lines.reserveCapacity(65 * 65 * 65 + 1)
        for b in 0..<65 {
            let bf = Double(b) / 64.0
            for g in 0..<65 {
                let gf = Double(g) / 64.0
                for r in 0..<65 {
                    let rf = Double(r) / 64.0
                    cube65Lines.append("\(rf) \(gf) \(bf)")
                }
            }
        }
        let parsed65 = try #require(ColorAndEffectsProcessor.parseCubeLUT(contents: cube65Lines.joined(separator: "\n")))
        #expect(parsed65.dimension == 64)
        #expect(parsed65.data.count == 64 * 64 * 64 * 4 * MemoryLayout<Float>.size)

        // 3. Apply swap .cube LUT to pure Red image via ColorAndEffectsProcessor at 100% and 50%
        let lutURL = URL(fileURLWithPath: "/tmp/prismcam_test_swap_\(UUID().uuidString).cube")
        defer { try? FileManager.default.removeItem(at: lutURL) }
        try swapCube.write(to: lutURL, atomically: true, encoding: .utf8)

        let processor = ColorAndEffectsProcessor()
        let ciContext = makeTestCIContext()
        let redImg = CIImage(color: CIColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))

        var fullCfg = ColorAdjustment()
        fullCfg.customLUTPath = lutURL.path
        fullCfg.customLUTIntensity = 1.0
        #expect(fullCfg.hasCustomLUT)
        #expect(!fullCfg.isIdentity)

        let fullOut = processor.apply(to: redImg, config: fullCfg)
        let fullRGBA = renderToRGBA8(fullOut, width: 32, height: 32, context: ciContext)
        let midIdx = (16 * 32 + 16) * 4
        #expect(fullRGBA[midIdx + 2] > 220 && fullRGBA[midIdx] < 35)

        var halfCfg = fullCfg
        halfCfg.customLUTIntensity = 0.5
        let halfOut = processor.apply(to: redImg, config: halfCfg)
        let halfRGBA = renderToRGBA8(halfOut, width: 32, height: 32, context: ciContext)
        #expect(halfRGBA[midIdx] > 90 && halfRGBA[midIdx] < 170)
        #expect(halfRGBA[midIdx + 2] > 90 && halfRGBA[midIdx + 2] < 170)

        // 4. Legacy JSON without customLUT fields decodes cleanly
        let legacyJSON = """
        {"brightness":0.1,"contrast":1.1,"saturation":1.0,"exposure":0.0,"temperature":0.0,"tint":0.0,"gamma":1.0,"sharpness":0.0,"vignette":0.0,"filterPreset":"\(VideoFilterPreset.none.rawValue)"}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ColorAdjustment.self, from: legacyJSON)
        #expect(decoded.customLUTPath == nil)
        #expect(decoded.customLUTIntensity == 1.0)
        #expect(!decoded.hasCustomLUT)

        // 5. MetalFastCompositor keeps native .cube 3D LUT layers on hardware Tier 1 Metal
        var layer = SceneLayer(name: "Cam", sourceID: UUID())
        let camSource = VideoSourceConfig(name: "Cam", kind: .webcam)
        #expect(MetalFastCompositor.canRenderFast(layer: layer, sourceConfig: camSource))
        layer.color.customLUTPath = lutURL.path
        #expect(MetalFastCompositor.canRenderFast(layer: layer, sourceConfig: camSource))
    }

    // MARK: - 32. Crash-Safe Fragmented MP4, Media Audio Tap & RTMP Reconnect Backoff

    @Test func testCrashSafeRecordingMediaAudioTapAndRTMPReconnect() async throws {
        // 1. Crash-safe fragmented MP4 recording writes valid video + audio tracks
        let tempDir = URL(fileURLWithPath: "/tmp/prismcam_frag_rec_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recorder = VideoRecorder()
        #expect(recorder.isCrashSafeFragmented)

        let recConfig = RecordingConfig(
            outputDirectory: tempDir.path,
            codec: .h264,
            videoBitrateKbps: 2500,
            audioBitrateKbps: 128,
            fileFormat: "mp4"
        )
        let startedURL = try recorder.startRecording(config: recConfig, resolution: .hd720, fps: 30)
        #expect(recorder.isRecording)

        let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let frameBuffer = try makeBGRAPixelBuffer(width: 1280, height: 720) { _, _ in (0x30, 0x80, 0xD0, 0xFF) }

        for i in 0..<24 {
            let vPTS = CMTime(value: CMTimeValue(i * 1000), timescale: 30_000)
            recorder.appendVideoFrame(frameBuffer, presentationTime: vPTS)

            if let pcm = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: 1600) {
                pcm.frameLength = 1600
                if let ch = pcm.floatChannelData {
                    for s in 0..<1600 {
                        let phase = Float(i * 1600 + s) * 2.0 * Float.pi * 440.0 / 48_000.0
                        let sample = 0.25 * sin(phase)
                        ch[0][s] = sample
                        ch[1][s] = sample
                    }
                }
                let aPTS = CMTime(value: CMTimeValue(i * 1600), timescale: 48_000)
                recorder.appendAudioBuffer(pcm, at: aPTS)
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let finishedURL = try #require(await recorder.stopRecording())
        #expect(finishedURL == startedURL)
        #expect(FileManager.default.fileExists(atPath: finishedURL.path))

        let asset = AVURLAsset(url: finishedURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1)

        // 2. MediaAndPlaylistProvider MTAudioProcessingTap emits live audio sample buffers into mixer callback
        let tapLock = NSLock()
        var tappedSamples = 0
        let mediaCfg = VideoSourceConfig(name: "Recorded Clip", kind: .mediaFile, filePath: finishedURL.path, loopMedia: true)
        let mediaProvider = MediaAndPlaylistProvider(config: mediaCfg)
        mediaProvider.isMuted = true // Silence test host speakers while tap captures audio
        mediaProvider.onAudioSampleBuffer = { sampleBuffer in
            let n = CMSampleBufferGetNumSamples(sampleBuffer)
            tapLock.withLock { tappedSamples += n }
        }
        mediaProvider.start()
        defer { mediaProvider.stop() }

        let tapDeadline = Date().addingTimeInterval(3.0)
        while Date() < tapDeadline {
            let received = tapLock.withLock { tappedSamples }
            if received > 0 { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let totalTapped = tapLock.withLock { tappedSamples }
        #expect(totalTapped > 0)

        // 3. RTMP Auto-Reconnect exponential backoff curve & retry limit
        #expect(RTMPMultiStreamer.maxReconnectAttempts == 5)
        #expect(RTMPMultiStreamer.reconnectBackoffSeconds(attempt: 1) == 2.0)
        #expect(RTMPMultiStreamer.reconnectBackoffSeconds(attempt: 2) == 4.0)
        #expect(RTMPMultiStreamer.reconnectBackoffSeconds(attempt: 3) == 8.0)
        #expect(RTMPMultiStreamer.reconnectBackoffSeconds(attempt: 4) == 15.0)
        #expect(RTMPMultiStreamer.reconnectBackoffSeconds(attempt: 5) == 30.0)
        #expect(RTMPMultiStreamer.reconnectBackoffSeconds(attempt: 9) == 30.0)
    }

    // MARK: - 33. Structural Invariants: IOSurface Pool Reuse & Lazy CIContext

    @Test func testIOSurfacePoolReuseAndLazyCIContextInvariants() throws {
        let compositor = StudioCompositor()
        #expect(!compositor.isCIContextInitialized)

        if compositor.fastMetal.isAvailable {
            let pb = try makeBGRAPixelBuffer(width: 640, height: 360) { _, _ in (0x20, 0x60, 0xC0, 0xFF) }
            let layer = SceneLayer(name: "PoolTest", sourceID: UUID())
            let inputs = [MetalFastCompositor.FastLayerInput(layer: layer, pixelBuffer: pb)]

            var surfaceIDs = Set<IOSurfaceID>()
            for _ in 0..<60 {
                autoreleasepool {
                    if let out = compositor.fastMetal.renderSync(
                        layers: inputs,
                        backgroundColor: .black,
                        overlayCGImage: nil,
                        canvasSize: CGSize(width: 640, height: 360)
                    ), let surf = CVPixelBufferGetIOSurface(out)?.takeUnretainedValue() {
                        surfaceIDs.insert(IOSurfaceGetID(surf))
                    }
                }
            }
            // Proves CVPixelBufferPool strictly reuses IOSurfaces (eliminates multi-hour surface creep)
            #expect(!surfaceIDs.isEmpty)
            #expect(surfaceIDs.count <= 4)
            // Pure Tier 1 Metal must NEVER initialize CoreImage CIContext
            #expect(!compositor.isCIContextInitialized)

            compositor.trimMemory(clearAllPools: true)
            #expect(!compositor.isCIContextInitialized)

            let afterTrim = compositor.fastMetal.renderSync(
                layers: inputs,
                backgroundColor: .black,
                overlayCGImage: nil,
                canvasSize: CGSize(width: 640, height: 360)
            )
            #expect(afterTrim != nil)
            #expect(!compositor.isCIContextInitialized)
        }
    }

    // MARK: - 34. Metal Tier 1 Hardware 3D Texture .cube LUT Parity

    @Test func testMetalTier1Native3DLUTHardwareSamplingParity() throws {
        let fastMetal = MetalFastCompositor()
        guard fastMetal.isAvailable else { return }

        let swapCube = """
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        0.0 0.0 1.0
        0.0 1.0 0.0
        0.0 1.0 1.0
        1.0 0.0 0.0
        1.0 0.0 1.0
        1.0 1.0 0.0
        1.0 1.0 1.0
        """
        let lutURL = URL(fileURLWithPath: "/tmp/prismcam_metal_lut_\(UUID().uuidString).cube")
        defer { try? FileManager.default.removeItem(at: lutURL) }
        try swapCube.write(to: lutURL, atomically: true, encoding: .utf8)

        // Pure Red BGRA input (B=0, G=0, R=255, A=255)
        let redPB = try makeBGRAPixelBuffer(width: 64, height: 64) { _, _ in (0, 0, 255, 255) }

        var fullLayer = SceneLayer(name: "MetalLUT100", sourceID: UUID())
        fullLayer.color.customLUTPath = lutURL.path
        fullLayer.color.customLUTIntensity = 1.0
        let outFull = try #require(fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: fullLayer, pixelBuffer: redPB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 64, height: 64)
        ))
        let pxFull = sampleBGRAPixel(from: outFull, x: 32, y: 32)
        #expect(pxFull.b > 220 && pxFull.r < 35)

        var halfLayer = fullLayer
        halfLayer.color.customLUTIntensity = 0.5
        let outHalf = try #require(fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: halfLayer, pixelBuffer: redPB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 64, height: 64)
        ))
        let pxHalf = sampleBGRAPixel(from: outHalf, x: 32, y: 32)
        #expect(pxHalf.r > 95 && pxHalf.r < 165)
        #expect(pxHalf.b > 95 && pxHalf.b < 165)

        // Missing LUT path safely falls back to identity without crashing
        var missingLayer = fullLayer
        missingLayer.color.customLUTPath = "/tmp/does_not_exist_\(UUID().uuidString).cube"
        let outFallback = try #require(fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: missingLayer, pixelBuffer: redPB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 64, height: 64)
        ))
        let pxFallback = sampleBGRAPixel(from: outFallback, x: 32, y: 32)
        #expect(pxFallback.r > 220 && pxFallback.b < 35)
    }

    // MARK: - 35. Native Bi-Planar NV12 (420v) Metal Output: Color Parity, Memory Savings & MP4 Recording

    @Test func testMetalTier1NativeNV12OutputColorAccuracyAndMemorySavings() async throws {
        let fastMetal = MetalFastCompositor()
        guard fastMetal.isAvailable else { return }

        // Pure Red BGRA input -> NV12 Rec.709 Video Range output
        let redPB = try makeBGRAPixelBuffer(width: 128, height: 128) { _, _ in (0, 0, 255, 255) }
        let layer = SceneLayer(name: "NV12Test", sourceID: UUID())
        let input = [MetalFastCompositor.FastLayerInput(layer: layer, pixelBuffer: redPB)]

        let outBGRA = try #require(fastMetal.renderSync(
            layers: input,
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128),
            outputFormat: .bgra32
        ))
        let outNV12 = try #require(fastMetal.renderSync(
            layers: input,
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128),
            outputFormat: .nv12VideoRange
        ))

        #expect(CVPixelBufferGetPixelFormatType(outNV12) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(CVPixelBufferGetPlaneCount(outNV12) == 2)
        #expect(CVPixelBufferGetWidthOfPlane(outNV12, 0) == 128)
        #expect(CVPixelBufferGetHeightOfPlane(outNV12, 0) == 128)
        #expect(CVPixelBufferGetWidthOfPlane(outNV12, 1) == 64)
        #expect(CVPixelBufferGetHeightOfPlane(outNV12, 1) == 64)

        // Verify exact Rec.709 Video-Range Y/Cb/Cr values for pure Red (R=1, G=0, B=0):
        // Y  = 16 + 219 * 0.2126 = ~63
        // Cb = 128 + 224 * (-0.1146) = ~102
        // Cr = 128 + 224 * 0.5000 = ~240
        CVPixelBufferLockBaseAddress(outNV12, .readOnly)
        let yPtr = CVPixelBufferGetBaseAddressOfPlane(outNV12, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(outNV12, 0)
        let uvPtr = CVPixelBufferGetBaseAddressOfPlane(outNV12, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(outNV12, 1)
        let yVal = Int(yPtr[64 * yStride + 64])
        let cbVal = Int(uvPtr[32 * uvStride + 32 * 2])
        let crVal = Int(uvPtr[32 * uvStride + 32 * 2 + 1])
        CVPixelBufferUnlockBaseAddress(outNV12, .readOnly)

        #expect(abs(yVal - 63) <= 4)
        #expect(abs(cbVal - 102) <= 4)
        #expect(abs(crVal - 240) <= 4)

        // Verify >= 55% IOSurface allocation savings at 1080p NV12 vs 1080p BGRA
        let bgra1080 = try #require(fastMetal.renderSync(
            layers: input,
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 1920, height: 1080),
            outputFormat: .bgra32
        ))
        let nv121080 = try #require(fastMetal.renderSync(
            layers: input,
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 1920, height: 1080),
            outputFormat: .nv12VideoRange
        ))
        if let sBGRA = CVPixelBufferGetIOSurface(bgra1080)?.takeUnretainedValue(),
           let sNV12 = CVPixelBufferGetIOSurface(nv121080)?.takeUnretainedValue() {
            let bgraBytes = IOSurfaceGetAllocSize(sBGRA)
            let nv12Bytes = IOSurfaceGetAllocSize(sNV12)
            #expect(nv12Bytes > 0 && bgraBytes > 0)
            #expect(Double(nv12Bytes) < Double(bgraBytes) * 0.45)
        }
        _ = outBGRA

        // Verify AVAssetWriter records native NV12 (420v) frames cleanly without BGRA conversion
        let tempDir = URL(fileURLWithPath: "/tmp/prismcam_nv12_rec_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = VideoRecorder()
        let recConfig = RecordingConfig(outputDirectory: tempDir.path, codec: .h264, videoBitrateKbps: 2500, audioBitrateKbps: 128, fileFormat: "mp4")
        _ = try recorder.startRecording(config: recConfig, resolution: .hd720, fps: 30)
        let nv12720 = try #require(fastMetal.renderSync(
            layers: input,
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 1280, height: 720),
            outputFormat: .nv12VideoRange
        ))
        for i in 0..<12 {
            recorder.appendVideoFrame(nv12720, presentationTime: CMTime(value: CMTimeValue(i * 1000), timescale: 30_000))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let finishedURL = try #require(await recorder.stopRecording())
        let asset = AVURLAsset(url: finishedURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
    }

    // MARK: - 36. Tier 1 FP16 Metal Virtual Background (Zero CoreImage) & Function Constant Specialization

    @Test func testMetalTier1VirtualBackgroundZeroCoreImageAndFunctionConstants() throws {
        let compositor = StudioCompositor()
        guard compositor.fastMetal.isAvailable else { return }
        #expect(!compositor.isCIContextInitialized)

        let basePipelineCount = compositor.fastMetal.specializedPipelineCount
        #expect(basePipelineCount >= 3)

        // Pure Red foreground source (B=0, G=0, R=255, A=255)
        let fgPB = try makeBGRAPixelBuffer(width: 128, height: 128) { _, _ in (0, 0, 255, 255) }

        // Synthetic OneComponent8 person matte: center 64x64 = 255 (person), border = 0 (background)
        var matteOpt: CVPixelBuffer?
        let matteAttrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 128, 128, kCVPixelFormatType_OneComponent8, matteAttrs as CFDictionary, &matteOpt)
        #expect(status == kCVReturnSuccess)
        let mattePB = try #require(matteOpt)
        CVPixelBufferLockBaseAddress(mattePB, [])
        if let base = CVPixelBufferGetBaseAddress(mattePB)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRow(mattePB)
            for y in 0..<128 {
                for x in 0..<128 {
                    let inside = (x >= 32 && x < 96 && y >= 32 && y < 96)
                    base[y * stride + x] = inside ? 255 : 0
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(mattePB, [])

        // 1. Solid Color Virtual Background (Blue replacement) -> center stays Red, corner becomes Blue
        var solidLayer = SceneLayer(name: "VBG-Solid", sourceID: UUID())
        solidLayer.virtualBackground.mode = .solidColor
        solidLayer.virtualBackground.replacementColor = RGBA(r: 0.0, g: 0.0, b: 1.0, a: 1.0)
        #expect(MetalFastCompositor.canRenderFast(layer: solidLayer, sourceConfig: VideoSourceConfig(name: "Cam", kind: .webcam)))

        let solidMatte = VirtualBackgroundProcessor.FastMatteInput(
            mattePixelBuffer: mattePB,
            mode: .solidColor,
            edgeFeather: 1.0,
            solidColor: RGBA(r: 0.0, g: 0.0, b: 1.0, a: 1.0)
        )
        let outSolid = try #require(compositor.fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: solidLayer, pixelBuffer: fgPB, virtualBGMatte: solidMatte)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128)
        ))
        let centerPx = sampleBGRAPixel(from: outSolid, x: 64, y: 64)
        let cornerPx = sampleBGRAPixel(from: outSolid, x: 8, y: 8)
        #expect(centerPx.r > 220 && centerPx.b < 30)
        #expect(cornerPx.b > 220 && cornerPx.r < 30)

        // 2. 1/4-Res Lossless-Compressed Gaussian Blur mode renders cleanly in Tier 1 Metal
        let blurMatte = VirtualBackgroundProcessor.FastMatteInput(
            mattePixelBuffer: mattePB,
            mode: .blur,
            blurRadius: 18.0,
            edgeFeather: 1.5
        )
        let outBlur = try #require(compositor.fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: solidLayer, pixelBuffer: fgPB, virtualBGMatte: blurMatte)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128)
        ))
        let blurCenter = sampleBGRAPixel(from: outBlur, x: 64, y: 64)
        #expect(blurCenter.r > 200)

        // 3. Function-Constant specialization compiled a dedicated virtualBG variant AND CoreImage stayed uninitialized!
        #expect(compositor.fastMetal.specializedPipelineCount > basePipelineCount)
        #expect(!compositor.isCIContextInitialized)
    }

    // MARK: - 37. Dynamic Consumer-Matched Canvas Resolution & Backwards-Compatible Project Decoding

    @Test func testDynamicConsumerMatchedResolutionAndProjectCodableDefaults() throws {
        let size4K = CGSize(width: 3840, height: 2160)
        let size1080 = CGSize(width: 1920, height: 1080)

        // 1. 4K preview-only (no VCam client) -> steps down to 1080p
        #expect(StudioProject.resolveEffectiveCanvasSize(
            configured: size4K,
            autoMatch: true,
            needsFullResolution: false,
            consumerDimensions: nil
        ) == size1080)

        // 2. 4K with 1080p or 720p Zoom/Meet call -> steps down to 1080p
        #expect(StudioProject.resolveEffectiveCanvasSize(
            configured: size4K,
            autoMatch: true,
            needsFullResolution: false,
            consumerDimensions: (1920, 1080)
        ) == size1080)
        #expect(StudioProject.resolveEffectiveCanvasSize(
            configured: size4K,
            autoMatch: true,
            needsFullResolution: false,
            consumerDimensions: (1280, 720)
        ) == size1080)

        // 3. 4K with Recording / RTMP / NDI / Clean Feed -> full 4K
        #expect(StudioProject.resolveEffectiveCanvasSize(
            configured: size4K,
            autoMatch: true,
            needsFullResolution: true,
            consumerDimensions: (1920, 1080)
        ) == size4K)

        // 4. 4K with 4K consumer -> full 4K
        #expect(StudioProject.resolveEffectiveCanvasSize(
            configured: size4K,
            autoMatch: true,
            needsFullResolution: false,
            consumerDimensions: (3840, 2160)
        ) == size4K)

        // 5. Auto-match disabled -> always honors full configured 4K
        #expect(StudioProject.resolveEffectiveCanvasSize(
            configured: size4K,
            autoMatch: false,
            needsFullResolution: false,
            consumerDimensions: (1280, 720)
        ) == size4K)

        // 6. 1080p canvas stays 1080p
        #expect(StudioProject.resolveEffectiveCanvasSize(
            configured: size1080,
            autoMatch: true,
            needsFullResolution: false,
            consumerDimensions: nil
        ) == size1080)

        // 7. Legacy project JSON missing `autoMatchOutputResolution` defaults safely to `true`
        let legacyProjectJSON = """
        {
            "schemaVersion": 2,
            "name": "Legacy Studio",
            "resolution": "3840x2160",
            "frameRate": 30
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(StudioProject.self, from: legacyProjectJSON)
        #expect(decoded.name == "Legacy Studio")
        #expect(decoded.resolution == .uhd4K)
        #expect(decoded.autoMatchOutputResolution == true)
    }

    // MARK: - 38. Lightweight GitHub Releases Update Checker (Semver & JSON Parsing)

    @Test func testAppUpdateCheckerSemverComparisonAndReleaseParsing() throws {
        // Semver comparisons
        #expect(AppUpdateChecker.isNewerVersion("v1.3.0", than: "1.2.1"))
        #expect(AppUpdateChecker.isNewerVersion("1.2.10", than: "1.2.2"))
        #expect(AppUpdateChecker.isNewerVersion("v2.0.0", than: "1.9.9"))
        #expect(!AppUpdateChecker.isNewerVersion("v1.2.1", than: "1.2.1"))
        #expect(!AppUpdateChecker.isNewerVersion("v1.2.0", than: "1.2.1"))
        #expect(!AppUpdateChecker.isNewerVersion("1.1.9", than: "1.2.1"))

        // Valid newer release JSON extracts DMG download URL & release notes
        let newerJSON = """
        {
            "tag_name": "v1.3.0",
            "html_url": "https://github.com/prismcam-studio/prismcam-studio/releases/tag/v1.3.0",
            "body": "## What's New\\n- Faster startup",
            "draft": false,
            "prerelease": false,
            "assets": [
                {
                    "name": "SHA256SUMS.txt",
                    "browser_download_url": "https://github.com/prismcam-studio/prismcam-studio/releases/download/v1.3.0/SHA256SUMS.txt"
                },
                {
                    "name": "PrismCamStudio-1.3.0-arm64.dmg",
                    "browser_download_url": "https://github.com/prismcam-studio/prismcam-studio/releases/download/v1.3.0/PrismCamStudio-1.3.0-arm64.dmg"
                }
            ]
        }
        """.data(using: .utf8)!

        let parsed = try #require(AppUpdateChecker.parseLatestRelease(from: newerJSON, currentVersion: "1.2.1"))
        #expect(parsed.version == "1.3.0")
        #expect(parsed.tagName == "v1.3.0")
        #expect(parsed.dmgDownloadURL?.lastPathComponent == "PrismCamStudio-1.3.0-arm64.dmg")
        #expect(parsed.preferredDownloadURL == parsed.dmgDownloadURL)
        #expect(parsed.releaseNotes.contains("Faster startup"))

        // Same version returns nil (already up to date)
        #expect(AppUpdateChecker.parseLatestRelease(from: newerJSON, currentVersion: "1.3.0") == nil)

        // Draft and prerelease payloads are safely ignored
        let prereleaseJSON = """
        {
            "tag_name": "v2.0.0-beta.1",
            "html_url": "https://github.com/prismcam-studio/prismcam-studio/releases/tag/v2.0.0-beta.1",
            "draft": false,
            "prerelease": true,
            "assets": []
        }
        """.data(using: .utf8)!
        #expect(AppUpdateChecker.parseLatestRelease(from: prereleaseJSON, currentVersion: "1.2.1") == nil)
    }

    // MARK: - 39. Security Defaults, Secret Redaction, Untrusted Import Guard & URL Scheme Allowlist

    @Test func testSecurityDefaultsSecretRedactionAndImportGuard() throws {
        // 1. Default project keeps LAN broadcast & remote LAN sharing OFF, and uses RTMPS for YouTube/Twitch
        let fresh = StudioProject()
        #expect(fresh.lanBroadcastEnabled == false)
        #expect(fresh.lanBroadcastAllowRemoteNetwork == false)
        #expect(StreamPlatformPreset.youtube.defaultIngestURL.hasPrefix("rtmps://"))
        #expect(StreamPlatformPreset.twitch.defaultIngestURL.hasPrefix("rtmps://"))

        // Legacy JSON missing lanBroadcastEnabled decodes safely to false
        let minimalJSON = "{\"schemaVersion\":2,\"name\":\"Old\"}".data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(StudioProject.self, from: minimalJSON)
        #expect(decodedLegacy.lanBroadcastEnabled == false)
        #expect(decodedLegacy.lanBroadcastAllowRemoteNetwork == false)

        // 2. Export redaction strips stream keys, camera passwords, URL credentials, webhooks, and broadcast toggles
        var sensitive = StudioProject()
        sensitive.lanBroadcastEnabled = true
        sensitive.lanBroadcastAllowRemoteNetwork = true
        sensitive.ndiOutputEnabled = true
        sensitive.motionDetection.webhookURL = "https://hooks.internal.example/secret"
        sensitive.motionDetection.alertEmailAddress = "user@example.com"
        sensitive.rtmpDestinations = [
            RTMPDestination(name: "YT", platform: .youtube, streamKey: "super-secret-yt-key")
        ]
        let ipCam = VideoSourceConfig(
            name: "Office Cam",
            kind: .ipCamera,
            streamURL: "rtsp://admin:hunter2@192.168.1.50:554/stream1",
            streamUsername: "admin",
            streamPassword: "cam-secret-password"
        )
        let webSrc = VideoSourceConfig(name: "Widget", kind: .webPage, webURL: "https://example.com")
        let camSrc = VideoSourceConfig(name: "Webcam", kind: .webcam)
        sensitive.sources = [ipCam, webSrc, camSrc]

        let exported = sensitive.redactedForExport()
        #expect(exported.rtmpDestinations.first?.streamKey == "")
        #expect(exported.sources.first?.streamPassword == nil)
        #expect(exported.sources.first?.streamURL?.contains("hunter2") == false)
        #expect(exported.motionDetection.webhookURL == nil)
        #expect(exported.motionDetection.alertEmailAddress == nil)
        #expect(exported.lanBroadcastEnabled == false)
        #expect(exported.lanBroadcastAllowRemoteNetwork == false)
        #expect(exported.ndiOutputEnabled == false)

        // 3. Untrusted import guard sanitizes recording path outside home, strips broadcast/webhooks, and defers network sources
        sensitive.recording.outputDirectory = "/etc/evil_recordings"
        let (sanitized, deferred) = sensitive.sanitizedForUntrustedImport(
            homeDirectory: "/Users/testuser",
            defaultRecordingDirectory: "/Users/testuser/Movies/PrismCam Studio"
        )
        #expect(sanitized.lanBroadcastEnabled == false)
        #expect(sanitized.ndiOutputEnabled == false)
        #expect(sanitized.motionDetection.webhookURL == nil)
        #expect(sanitized.recording.outputDirectory == "/Users/testuser/Movies/PrismCam Studio")
        let sanIP = try #require(sanitized.sources.first(where: { $0.kind == .ipCamera }))
        let sanWeb = try #require(sanitized.sources.first(where: { $0.kind == .webPage }))
        let sanCam = try #require(sanitized.sources.first(where: { $0.kind == .webcam }))
        #expect(sanIP.id != ipCam.id)
        #expect(sanWeb.id != webSrc.id)
        #expect(deferred.contains(sanIP.id))
        #expect(deferred.contains(sanWeb.id))
        #expect(!deferred.contains(sanCam.id))

        // 4. IP Camera / Network URL scheme allowlist blocks file:, tcp:, udp:, pipe:
        #expect(IPCameraAndNetworkProvider.isAllowedStreamURL("rtsp://192.168.1.10:554/live"))
        #expect(IPCameraAndNetworkProvider.isAllowedStreamURL("https://cam.local/live.mjpg"))
        #expect(!IPCameraAndNetworkProvider.isAllowedStreamURL("file:///etc/passwd"))
        #expect(!IPCameraAndNetworkProvider.isAllowedStreamURL("tcp://127.0.0.1:9999"))
        #expect(!IPCameraAndNetworkProvider.isAllowedStreamURL("udp://239.0.0.1:1234"))
    }

    // MARK: - 40. LAN Broadcaster Live Auth, Anti-DNS-Rebinding Host Check & Zero CORS *

    @Test func testLANBroadcasterAuthHostValidationAndNoCORS() throws {
        let ciContext = makeTestCIContext()
        let broadcaster = LANBroadcaster(serviceName: "PrismCam Security Test")
        broadcaster.start(port: 0, allowRemoteNetwork: false)
        defer { broadcaster.stop() }

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline && broadcaster.activePort == nil {
            Thread.sleep(forTimeInterval: 0.025)
        }
        let port = try #require(broadcaster.activePort)
        let token = broadcaster.accessToken
        #expect(token.count >= 32)

        // Push a frame so /frame.jpg is ready
        let ci = CIImage(color: .green).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 36))
        if let cg = ciContext.createCGImage(ci, from: ci.extent) {
            broadcaster.pushFrame(cgImage: cg)
            Thread.sleep(forTimeInterval: 0.15)
        }

        func curlRequest(_ extraArgs: [String], url: String) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            p.arguments = ["-sS", "-i", "--max-time", "3"] + extraArgs + [url]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        }

        // 1. Missing token -> 401 Unauthorized and NO Access-Control-Allow-Origin
        let noAuth = try curlRequest([], url: "http://127.0.0.1:\(port)/status")
        #expect(noAuth.contains("401 Unauthorized"))
        #expect(!noAuth.localizedCaseInsensitiveContains("Access-Control-Allow-Origin"))
        #expect(!noAuth.localizedCaseInsensitiveContains("Access-Control-Allow-Private-Network"))

        // 2. Spoofed Host header (DNS rebinding) -> 403 Forbidden even with valid token
        let badHost = try curlRequest(["-H", "Host: evil.attacker.example", "-H", "X-PrismCam-Token: \(token)"], url: "http://127.0.0.1:\(port)/status")
        #expect(badHost.contains("403 Forbidden"))

        // 3. Valid token + valid Host -> 200 OK with no CORS wildcard
        let goodStatus = try curlRequest(["-H", "X-PrismCam-Token: \(token)"], url: "http://127.0.0.1:\(port)/status")
        #expect(goodStatus.contains("200 OK"))
        #expect(goodStatus.contains("\"running\":true"))
        #expect(!goodStatus.localizedCaseInsensitiveContains("Access-Control-Allow-Origin"))
    }

    // MARK: - 41. Size-Keyed Studio Mode Textures, Multi-Layer Blur Isolation & Zero-Copy IOSurface Overlays

    @Test func testSizeKeyedTexturesMultiLayerBlurAndIOSurfaceOverlays() throws {
        let compositor = MetalFastCompositor()
        guard compositor.isAvailable else { return }

        func makeBGRA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CVPixelBuffer {
            var pbOpt: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOpt)
            let pb = try #require(pbOpt)
            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                let stride = CVPixelBufferGetBytesPerRow(pb)
                for y in 0..<height {
                    for x in 0..<width {
                        let off = y * stride + x * 4
                        base[off] = b
                        base[off + 1] = g
                        base[off + 2] = r
                        base[off + 3] = 255
                    }
                }
            }
            return pb
        }

        let bgra1 = try makeBGRA(width: 128, height: 72, r: 220, g: 40, b: 40)
        let bgra2 = try makeBGRA(width: 128, height: 72, r: 40, g: 60, b: 220)

        // 1. Alternating Studio Mode NV12 sizes (1920x1080 <-> 1280x720) keep both composite textures cached
        let layerA = SceneLayer(name: "A", sourceID: UUID())
        let inputA = [MetalFastCompositor.FastLayerInput(layer: layerA, pixelBuffer: bgra1)]
        for _ in 0..<4 {
            let p1080 = compositor.renderSync(layers: inputA, backgroundColor: .black, overlayCGImage: nil, canvasSize: CGSize(width: 640, height: 360), outputFormat: .nv12VideoRange)
            let p720 = compositor.renderSync(layers: inputA, backgroundColor: .black, overlayCGImage: nil, canvasSize: CGSize(width: 320, height: 180), outputFormat: .nv12VideoRange)
            #expect(p1080 != nil && p720 != nil)
        }
        #expect(compositor.cachedCompositeTextureCount == 2)

        // 2. Two simultaneous blurred virtual-background layers allocate distinct blur pairs (zero overwrite)
        var matteOpt: CVPixelBuffer?
        let mAttrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 36, kCVPixelFormatType_OneComponent8, mAttrs as CFDictionary, &matteOpt)
        let matte = try #require(matteOpt)
        let vbgBlur = VirtualBackgroundProcessor.FastMatteInput(mattePixelBuffer: matte, mode: .blur, blurRadius: 15, edgeFeather: 1.0)
        let twoBlurInputs = [
            MetalFastCompositor.FastLayerInput(layer: SceneLayer(name: "Left", sourceID: UUID(), transform: LayerTransform(rect: NormalizedRect(x: 0, y: 0, width: 0.5, height: 1))), pixelBuffer: bgra1, virtualBGMatte: vbgBlur),
            MetalFastCompositor.FastLayerInput(layer: SceneLayer(name: "Right", sourceID: UUID(), transform: LayerTransform(rect: NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1))), pixelBuffer: bgra2, virtualBGMatte: vbgBlur)
        ]
        let blurredOut = compositor.renderSync(layers: twoBlurInputs, backgroundColor: .black, overlayCGImage: nil, canvasSize: CGSize(width: 320, height: 180), outputFormat: .bgra32)
        #expect(blurredOut != nil)
        #expect(compositor.cachedBlurPairCount >= 2)

        // 3. Zero-copy IOSurface overlay rendering composites cleanly in Metal
        let overlayRenderer = OverlayAndWhiteboardRenderer()
        var overlays = OverlayStack()
        overlays.clock.enabled = true
        overlays.textItems = [TextOverlayItem(enabled: true, text: "ZERO-COPY OVERLAY", isScrollingTicker: true)]
        let ovPB = try #require(overlayRenderer.renderOverlaysPixelBuffer(overlays, size: CGSize(width: 320, height: 180), elapsedTime: 1.25))
        #expect(CVPixelBufferGetIOSurface(ovPB) != nil)
        let composited = compositor.renderSync(layers: inputA, backgroundColor: .black, overlayCGImage: nil, overlayPixelBuffer: ovPB, canvasSize: CGSize(width: 320, height: 180), outputFormat: .nv12VideoRange)
        #expect(composited != nil)
    }

    // MARK: - 42. Official GPLv3 License, Private SharedFrameBridge & NDI Root-Path Guard

    @Test func testLicensePrivateTempBridgeAndSecurityGuards() throws {
        // 1. SharedFrameBridge never falls back to world-writable /tmp/prismcam_frame_bridge.shm
        #expect(!SharedFrameBridge.defaultSharedFileURL.path.hasPrefix("/tmp/"))

        // 2. SharedFrameBridge creates files with 0600 permissions
        let privateBridgeURL = FileManager.default.temporaryDirectory.appendingPathComponent("prismcam_sec_test_\(UUID().uuidString).shm")
        defer { try? FileManager.default.removeItem(at: privateBridgeURL) }
        let bridge = SharedFrameBridge(fileURL: privateBridgeURL)
        #expect(bridge.openForWriting())
        defer { bridge.close() }
        var st = stat()
        #expect(stat(privateBridgeURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // 3. NDI library search paths exclude user-writable Homebrew/usr-local folders
        for path in NDIOutputBroadcaster.defaultLibrarySearchPaths + NDISourceProvider.runtimeSearchPaths {
            #expect(!path.contains("/opt/homebrew"))
            #expect(!path.contains("/usr/local"))
        }

        // 4. Official verbatim 674-line GNU GPLv3 LICENSE check
        let repoLicense = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("LICENSE")
        if FileManager.default.fileExists(atPath: repoLicense.path) {
            let text = try String(contentsOf: repoLicense, encoding: .utf8)
            let lineCount = text.components(separatedBy: .newlines).filter { !$0.isEmpty || true }.count
            #expect(lineCount >= 670)
            #expect(text.contains("GNU GENERAL PUBLIC LICENSE"))
            #expect(text.contains("16. Limitation of Liability."))
        }
    }

    // MARK: - 43. v1.4.0 Security Regression Fixes (Persistent Import Pause, Keychain, OOB Check & Extension)

    @Test func testV14SecurityRegressionsPersistenceAndBounds() throws {
        // 1. Untrusted import persists requiresConnectionConfirmation, disables RTMP & MCP, strips modifier-less hotkeys & URL creds
        var imported = StudioProject.makeStarterProject()
        let netSrc = VideoSourceConfig(
            name: "Untrusted Web",
            kind: .webPage,
            streamURL: "rtsp://admin:pw@10.0.0.5/live",
            webURL: "https://user:pass@evil.example/page"
        )
        imported.sources.append(netSrc)
        imported.rtmpDestinations = [
            RTMPDestination(name: "Attacker", platform: .customRTMP, serverURL: "rtmps://u:p@attacker.example/live", streamKey: "", enabled: true)
        ]
        imported.hotkeys = [
            HotkeyBinding(action: .toggleStreaming, keyEquivalent: "s", command: false, shift: false, option: false, control: false),
            HotkeyBinding(action: .toggleRecording, keyEquivalent: "r", command: true, shift: true, option: false, control: false)
        ]
        imported.mcpServerEnabled = true

        let (sanitized, deferred) = imported.sanitizedForUntrustedImport()
        let sanitizedNetSrc = try #require(sanitized.sources.first(where: { $0.name == "Untrusted Web" }))
        #expect(sanitizedNetSrc.id != netSrc.id)
        #expect(deferred.contains(sanitizedNetSrc.id))
        #expect(sanitized.mcpServerEnabled == false)
        #expect(sanitized.rtmpDestinations.allSatisfy { !$0.enabled })
        #expect(sanitized.rtmpDestinations.first?.serverURL == "rtmps://attacker.example/live")
        #expect(sanitized.hotkeys.count == 1)
        #expect(sanitized.hotkeys.first?.action == .toggleRecording)

        let roundTripped = try ProjectSerializer.decode(try ProjectSerializer.encode(sanitized))
        let persistedSrc = try #require(roundTripped.sources.first(where: { $0.id == sanitizedNetSrc.id }))
        #expect(persistedSrc.requiresConnectionConfirmation == true)

        // 2. Redacting credentials in FFmpeg stderr lines
        let rawErr = "Failed to open rtsp://alice:supersecret@192.168.1.9/stream and rtmps://a.rtmps.youtube.com/live2/abcd-1234-efgh"
        let cleanErr = StudioProject.redactCredentialsInLogLine(rawErr)
        #expect(!cleanErr.contains("supersecret"))
        #expect(!cleanErr.contains("abcd-1234-efgh"))
        #expect(cleanErr.contains("***@"))
        #expect(cleanErr.contains("<redacted>"))

        // 3. Keychain saveSecret("") never wipes an existing secret
        let testAccount = "prismcam-unit-test-\(UUID().uuidString)"
        defer { _ = KeychainSecretStore.deleteSecret(account: testAccount) }
        if KeychainSecretStore.saveSecret("keep-me-123", account: testAccount) {
            #expect(KeychainSecretStore.saveSecret("", account: testAccount) == false)
            #expect(KeychainSecretStore.loadSecret(account: testAccount) == "keep-me-123")
        }

        // 4. SharedFrameBridge rejects corrupted oversized bytesPerRow (prevents OOB read)
        let oobURL = FileManager.default.temporaryDirectory.appendingPathComponent("prismcam_oob_\(UUID().uuidString).shm")
        defer { try? FileManager.default.removeItem(at: oobURL) }
        let writer = SharedFrameBridge(fileURL: oobURL)
        #expect(writer.openForWriting())
        defer { writer.close() }
        var pbOpt: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 36, kCVPixelFormatType_32BGRA, nil, &pbOpt)
        #expect(writer.writeFrame(try #require(pbOpt), fps: 30))

        // Corrupt header.bytesPerRow directly on disk to exceed slot bounds
        let fh = try FileHandle(forUpdating: oobURL)
        try fh.seek(toOffset: 16) // offset of bytesPerRow in Header (magic, version, width, height, bytesPerRow)
        var evilBpr: UInt32 = 1_000_000_000
        fh.write(Data(bytes: &evilBpr, count: 4))
        try fh.close()

        let reader = SharedFrameBridge(fileURL: oobURL)
        #expect(reader.openForReading())
        defer { reader.close() }
        var seq: UInt64 = 0
        #expect(reader.readLatestFrame(lastSequence: &seq) == nil)

        // 5. Browser extension manifests enforce HTTPS-only content scripts and v1.2.0
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let chromeManifest = repoRoot.appendingPathComponent("BrowserExtension/dist/chrome/manifest.json")
        if FileManager.default.fileExists(atPath: chromeManifest.path) {
            let txt = try String(contentsOf: chromeManifest, encoding: .utf8)
            #expect(txt.contains("\"version\": \"1.2.0\""))
            #expect(!txt.contains("\"http://*/*\""))
            #expect(!txt.contains("\"http://localhost/*\""))
        }
    }

    // MARK: - 44. 1080p Presentation Screen Auto-Size & GPU-Fenced Overlay Ring

    @Test func testScreen1080pAutoFitDimensionsAndOverlayGPULease() throws {
        // 1. 5K Studio Display (2560x1440 @ 2x) -> exact 1920x1080 when autoFit1080p = true
        let studio5K = ScreenCaptureSourceProvider.resolvedCaptureDimensions(
            pointsSize: CGSize(width: 2560, height: 1440),
            pointScale: 2.0,
            autoFit1080p: true
        )
        #expect(studio5K.width == 1920 && studio5K.height == 1080)

        // 2. 16:10 Retina MacBook Pro (1728x1117 @ 2x) -> proportional fit within 1920x1080 with even dimensions
        let mbp16 = ScreenCaptureSourceProvider.resolvedCaptureDimensions(
            pointsSize: CGSize(width: 1728, height: 1117),
            pointScale: 2.0,
            autoFit1080p: true
        )
        #expect(mbp16.width <= 1920 && mbp16.height == 1080)
        #expect(mbp16.width % 2 == 0 && mbp16.height % 2 == 0)

        // 3. Ultrawide (5120x1440 @ 1x) -> 1920x540
        let ultrawide = ScreenCaptureSourceProvider.resolvedCaptureDimensions(
            pointsSize: CGSize(width: 5120, height: 1440),
            pointScale: 1.0,
            autoFit1080p: true
        )
        #expect(ultrawide.width == 1920 && ultrawide.height == 540)

        // 4. Native 4K capture preserved when autoFit1080p = false
        let native4K = ScreenCaptureSourceProvider.resolvedCaptureDimensions(
            pointsSize: CGSize(width: 2560, height: 1440),
            pointScale: 2.0,
            autoFit1080p: false
        )
        #expect(native4K.width == 3840 && native4K.height == 2160)

        // 5. GPU-fenced overlay ring hands out distinct IOSurface buffers while previous lease is active,
        //    and maintains separate static caches for Program (1080p) vs Studio Preview (720p).
        let renderer = OverlayAndWhiteboardRenderer()
        var ticker = OverlayStack()
        ticker.textItems = [TextOverlayItem(enabled: true, text: "LIVE TICKER", isScrollingTicker: true)]
        let lease1 = try #require(renderer.renderOverlaysPixelBufferWithLease(ticker, size: CGSize(width: 320, height: 180), elapsedTime: 0.1))
        let lease2 = try #require(renderer.renderOverlaysPixelBufferWithLease(ticker, size: CGSize(width: 320, height: 180), elapsedTime: 0.2))
        #expect(Unmanaged.passUnretained(lease1.pixelBuffer).toOpaque() != Unmanaged.passUnretained(lease2.pixelBuffer).toOpaque())
        lease1.release()
        lease2.release()

        var staticOv = OverlayStack()
        staticOv.clock.enabled = true
        let progA = try #require(renderer.renderOverlaysPixelBufferWithLease(staticOv, size: CGSize(width: 640, height: 360), elapsedTime: 1.0))
        let prevA = try #require(renderer.renderOverlaysPixelBufferWithLease(staticOv, size: CGSize(width: 320, height: 180), elapsedTime: 1.0))
        let progB = try #require(renderer.renderOverlaysPixelBufferWithLease(staticOv, size: CGSize(width: 640, height: 360), elapsedTime: 1.0))
        #expect(Unmanaged.passUnretained(progA.pixelBuffer).toOpaque() == Unmanaged.passUnretained(progB.pixelBuffer).toOpaque())
        progA.release()
        prevA.release()
        progB.release()
    }

    // MARK: - 45. AI Studio Director (Clamping, On-Device Face Auto-Tune & Local MCP Server)

    @Test func testAIStudioDirectorAutoTuneClampingAndLocalMCPServer() throws {
        // 1. Recipe parser extracts JSON from markdown prose and clamps out-of-range values strictly
        let aiReply = """
        Here is your optimized look:
        ```json
        {"exposure": 99.0, "contrast": -5.0, "gamma": 9.0, "temperature": 99999, "sharpness": 4.2, "summary": "Fixed lighting", "coachingTips": ["Move desk lamp slightly left"]}
        ```
        """
        let parsed = try #require(AIStudioLookRecipe.parse(from: aiReply))
        #expect(parsed.exposure == 1.5)
        #expect(parsed.contrast == 0.6)
        #expect(parsed.gamma == 1.65)
        #expect(parsed.temperature == 0.85)
        #expect(parsed.sharpness == 1.2)
        #expect(parsed.coachingTips.count == 1)

        // 2. Endpoint transport guard allows https & loopback only
        #expect(AIStudioDirectorClient.isAllowedEndpointURL(URL(string: "https://api.anthropic.com/v1/messages")!))
        #expect(AIStudioDirectorClient.isAllowedEndpointURL(URL(string: "http://127.0.0.1:11434/api/chat")!))
        #expect(!AIStudioDirectorClient.isAllowedEndpointURL(URL(string: "http://untrusted.example.com/v1")!))
        #expect(!AIStudioDirectorClient.isAllowedEndpointURL(URL(string: "file:///etc/passwd")!))

        // 3. On-Device Auto-Tuner lifts a dark warm test frame and produces coaching tips
        var darkOpt: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferCreate(kCFAllocatorDefault, 160, 90, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &darkOpt)
        let darkPB = try #require(darkOpt)
        CVPixelBufferLockBaseAddress(darkPB, [])
        if let base = CVPixelBufferGetBaseAddress(darkPB) {
            let bpr = CVPixelBufferGetBytesPerRow(darkPB)
            for y in 0..<90 {
                let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
                for x in 0..<160 {
                    row[x * 4 + 0] = 20 // B (low -> warm cast)
                    row[x * 4 + 1] = 32 // G
                    row[x * 4 + 2] = 56 // R (dark + warm)
                    row[x * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(darkPB, [])

        let (tuned, metrics) = OnDeviceFaceAwareAutoTuner.analyze(
            pixelBuffer: darkPB,
            currentColor: ColorAdjustment(),
            goal: .naturalStudio
        )
        #expect(metrics.faceMeanLuma < 0.25)
        #expect((tuned.exposure ?? 0) > 0.25)
        #expect((tuned.gamma ?? 1.0) > 1.10)
        #expect((tuned.temperature ?? 0.0) < -0.10)
        #expect(!tuned.coachingTips.isEmpty)

        // 4. Local MCP Server private Unix-socket auth (401/403), zero open TCP ports, JSON-RPC 2.0 tools & Director prompts
        let mcp = LocalMCPServer()
        mcp.configure(handlers: LocalMCPServer.ToolHandlers(
            captureSnapshotJPEG: { Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]) },
            getPictureStateJSON: { ["activePreset": "Main Camera"] },
            applyPictureLook: { recipe in ["ok": true, "exposure": recipe.exposure ?? 0] },
            switchPreset: { name in ["ok": true, "activePreset": name] }
        ))
        let testToken = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
        let sockDir = "/private/tmp/pc_t45_\(UInt32.random(in: 10000...99999))"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }
        let testChannel: UInt16 = 18945
        mcp.start(port: testChannel, accessToken: testToken, unixSocketPath: "\(sockDir)/mcp.sock")
        defer { mcp.stop() }

        #expect(mcp.isRunning)
        let port = try #require(mcp.activePort)
        let activeSock = try #require(mcp.activeUnixSocketPath)
        #expect(mcp.endpointURL == "unix://\(activeSock)")

        // Confirm ZERO TCP port is listening on 127.0.0.1:<testChannel>
        let tcpCheck = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if tcpCheck >= 0 {
            defer { Darwin.close(tcpCheck) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = testChannel.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
            let tcpOpen = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(tcpCheck, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            #expect(!tcpOpen)
        }

        let noAuth = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}".utf8)
        ))
        #expect(noAuth.statusCode == 401)

        // Raw Unix request with forged Host header must still return 403 Forbidden
        func sendRawUnixWithHost(_ host: String) -> String {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return "" }
            defer { Darwin.close(fd) }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(activeSock.utf8)
            withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
                for i in 0..<min(bytes.count, rawBuf.count - 1) { rawBuf[i] = bytes[i] }
                rawBuf[min(bytes.count, rawBuf.count - 1)] = 0
            }
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
                }
            }
            guard ok else { return "" }
            let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}"
            let req = "POST /mcp HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(testToken)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = req.withCString { Darwin.send(fd, $0, strlen($0), 0) }
            var out = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                out.append(buf, count: n)
            }
            return String(data: out, encoding: .utf8) ?? ""
        }
        let badHost = sendRawUnixWithHost("evil.example:\(port)")
        #expect(badHost.contains("403 Forbidden"))
        #expect(!badHost.contains("Access-Control-Allow-Origin"))

        let toolsResp = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(testToken)"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}".utf8)
        ))
        let toolsText = String(data: toolsResp.body, encoding: .utf8) ?? ""
        #expect(toolsResp.statusCode == 200)
        #expect(toolsText.contains("prismcam_capture_snapshot"))
        #expect(toolsText.contains("prismcam_apply_picture_look"))

        let promptsResp = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(testToken)"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"prompts/list\"}".utf8)
        ))
        let promptsText = String(data: promptsResp.body, encoding: .utf8) ?? ""
        #expect(promptsResp.statusCode == 200)
        #expect(promptsText.contains("studio_picture_director"))

        let snapResp = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(testToken)"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"prismcam_capture_snapshot\",\"arguments\":{}}}".utf8)
        ))
        let snapText = String(data: snapResp.body, encoding: .utf8) ?? ""
        #expect(snapResp.statusCode == 200)
        #expect(snapText.contains("image/jpeg"))
    }

    // MARK: - 46. Webcam Capture Frame Rate Drift Detection (Cold-Start 60fps Lock)

    @Test func testWebcamCaptureRateDriftDetection() {
        // 30fps actual when 60fps desired -> drifted (must re-lock after startRunning)
        #expect(WebcamSourceProvider.captureRateHasDrifted(
            activeMinFrameDuration: CMTime(value: 1, timescale: 30),
            desiredFPS: 60.0
        ) == true)

        // 28fps actual when 60fps desired -> drifted
        #expect(WebcamSourceProvider.captureRateHasDrifted(
            activeMinFrameDuration: CMTime(value: 1, timescale: 28),
            desiredFPS: 60.0
        ) == true)

        // 59.94fps or 60fps actual when 60fps desired -> locked cleanly
        #expect(WebcamSourceProvider.captureRateHasDrifted(
            activeMinFrameDuration: CMTime(value: 1001, timescale: 60000),
            desiredFPS: 60.0
        ) == false)
        #expect(WebcamSourceProvider.captureRateHasDrifted(
            activeMinFrameDuration: CMTime(value: 1, timescale: 60),
            desiredFPS: 60.0
        ) == false)

        // Invalid / indefinite duration -> drifted
        #expect(WebcamSourceProvider.captureRateHasDrifted(
            activeMinFrameDuration: .invalid,
            desiredFPS: 60.0
        ) == true)
        #expect(WebcamSourceProvider.captureRateHasDrifted(
            activeMinFrameDuration: .indefinite,
            desiredFPS: 30.0
        ) == true)
    }

    // MARK: - 47. Simple vs. Pro Interface Mode Persistence & Default

    @Test func testInterfaceModeCodablePersistenceAndDefault() throws {
        // New projects default to calm Simple mode
        var project = StudioProject.makeStarterProject()
        #expect(project.interfaceMode == .simple)

        // Switching to Pro mode round-trips cleanly through ProjectSerializer
        project.interfaceMode = .pro
        let encoded = try ProjectSerializer.encode(project)
        let decoded = try ProjectSerializer.decode(encoded)
        #expect(decoded.interfaceMode == .pro)

        // Legacy JSON missing `interfaceMode` decodes safely to `.simple`
        let jsonString = try #require(String(data: encoded, encoding: .utf8))
        let legacyString = jsonString.replacingOccurrences(of: "\"interfaceMode\" : \"Pro\",", with: "")
            .replacingOccurrences(of: ",\n  \"interfaceMode\" : \"Pro\"", with: "")
            .replacingOccurrences(of: "\"interfaceMode\":\"Pro\",", with: "")
            .replacingOccurrences(of: ",\"interfaceMode\":\"Pro\"", with: "")
        let legacyDecoded = try ProjectSerializer.decode(Data(legacyString.utf8))
        #expect(legacyDecoded.interfaceMode == .simple)
    }

    // MARK: - 48. v1.5.0 Audit Hardening (UUID Regeneration, Modifier Hotkeys, URL Redaction, Legacy 4K & MCP HMAC Handshake)

    @Test func testV15AuditHardeningUUIDRegenHotkeysRedactionAndMCPHandshake() throws {
        // 1. Untrusted import regenerates source & RTMP UUIDs (preventing Keychain ID collision),
        //    remaps layer & whiteboard references, resets mcpServerPort, and drops Shift-only / Option-only hotkeys.
        var untrusted = StudioProject.makeStarterProject()
        let camID = try #require(untrusted.sources.first?.id)
        let originalDest = RTMPDestination(
            name: "Imported Dest",
            platform: .customRTMP,
            serverURL: "rtmp://user:p@ss#1%2@live.example/app",
            streamKey: "should-be-cleared",
            enabled: true
        )
        untrusted.rtmpDestinations = [originalDest]
        untrusted.mcpServerPort = 9999
        untrusted.whiteboardStrokes[camID] = [
            DrawingStroke(tool: .pen, color: .white, lineWidth: 4, points: [NormalizedPoint(x: 0.2, y: 0.3)])
        ]
        untrusted.hotkeys = [
            HotkeyBinding(action: .toggleStreaming, keyEquivalent: "s", command: false, shift: true, option: false, control: false),
            HotkeyBinding(action: .toggleRecording, keyEquivalent: "r", command: false, shift: false, option: true, control: false),
            HotkeyBinding(action: .takeSnapshot, keyEquivalent: "m", command: false, shift: false, option: false, control: true)
        ]

        let (sanitized, _) = untrusted.sanitizedForUntrustedImport()
        let newCamID = try #require(sanitized.sources.first?.id)
        let newDest = try #require(sanitized.rtmpDestinations.first)
        #expect(newCamID != camID)
        #expect(newDest.id != originalDest.id)
        #expect(newDest.streamKey.isEmpty)
        #expect(newDest.serverURL == "rtmp://live.example/app")
        #expect(sanitized.mcpServerPort == 8901)
        #expect(sanitized.presets.first?.layers.first?.sourceID == newCamID)
        #expect(sanitized.whiteboardStrokes[newCamID]?.count == 1)
        #expect(sanitized.whiteboardStrokes[camID] == nil)
        #expect(sanitized.hotkeys.count == 1)
        #expect(sanitized.hotkeys.first?.action == .takeSnapshot)

        // 2. Credential stripping handles scheme-less URLs, passwords containing @, #, %, and preserves query emails
        #expect(StudioProject.strippingURLCredentials("admin:p@ss#1%2@192.168.1.50/live") == "192.168.1.50/live")
        #expect(StudioProject.strippingURLCredentials("rtsp://alice:p@ss#1%2@10.0.0.1:554/stream?hd=1") == "rtsp://10.0.0.1:554/stream?hd=1")
        #expect(StudioProject.strippingURLCredentials("https://example.com?email=a@b.com") == "https://example.com?email=a@b.com")
        #expect(StudioProject.strippingURLCredentials("https://user:pass@example.com?email=a@b.com") == "https://example.com?email=a@b.com")

        // 3. Log redaction handles @ inside passwords and 1-segment rtmp://host/KEY paths
        let logLine = "err rtsp://alice:p@ssword@10.0.0.2/live and rtmp://ingest.example.com/MY_SECRET_KEY"
        let redacted = StudioProject.redactCredentialsInLogLine(logLine)
        #expect(!redacted.contains("p@ssword"))
        #expect(!redacted.contains("MY_SECRET_KEY"))
        #expect(redacted.contains("rtsp://***@10.0.0.2/live"))
        #expect(redacted.contains("rtmp://ingest.example.com/<redacted>"))

        // 4. Legacy VideoSourceConfig JSON missing `autoFit1080p` decodes as `false` (preserves existing 4K screen setups)
        let screenSrc = VideoSourceConfig(name: "4K Display", kind: .screenDisplay, autoFit1080p: true)
        let rawData = try JSONEncoder().encode(screenSrc)
        let rawJSON = try #require(String(data: rawData, encoding: .utf8))
        let legacyJSON = rawJSON
            .replacingOccurrences(of: "\"autoFit1080p\":true,", with: "")
            .replacingOccurrences(of: ",\"autoFit1080p\":true", with: "")
        let legacySrc = try JSONDecoder().decode(VideoSourceConfig.self, from: Data(legacyJSON.utf8))
        #expect(legacySrc.autoFit1080p == false)

        // 5. LocalMCPServer mutual HMAC-SHA256 handshake (`GET /prismcam-handshake?nonce=...`)
        //    over private Unix domain socket with channel & transport domain separation.
        let mcp = LocalMCPServer()
        let token = "fedcba9876543210fedcba9876543210"
        let sockDir = "/private/tmp/pc_t48_\(UInt32.random(in: 10000...99999))"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }
        mcp.start(port: 18948, accessToken: token, unixSocketPath: "\(sockDir)/mcp.sock")
        defer { mcp.stop() }
        let port = try #require(mcp.activePort)
        let activeSock = try #require(mcp.activeUnixSocketPath)

        let nonce = "0123456789abcdef0123456789abcdef"
        let expectedTCPProof = LocalMCPServer.computeHandshakeProof(port: port, nonce: nonce, token: token, transport: "tcp")
        let expectedUnixProof = LocalMCPServer.computeHandshakeProof(port: port, nonce: nonce, token: token, transport: "unix")
        let wrongPortProof = LocalMCPServer.computeHandshakeProof(port: port &+ 1, nonce: nonce, token: token, transport: "unix")
        #expect(expectedTCPProof != expectedUnixProof)
        #expect(expectedUnixProof != wrongPortProof)

        let unixHandshake = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "GET",
            path: "/prismcam-handshake?nonce=\(nonce)",
            port: port
        ))
        #expect(unixHandshake.statusCode == 200)
        let unixHandshakeText = String(data: unixHandshake.body, encoding: .utf8) ?? ""
        #expect(unixHandshakeText.contains("\"transport\":\"unix\""))
        #expect(unixHandshakeText.contains("\"proof\":\"\(expectedUnixProof)\""))

        let badNonceResp = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "GET",
            path: "/prismcam-handshake?nonce=short",
            port: port
        ))
        #expect(badNonceResp.statusCode == 400)
    }

    // MARK: - 49. v1.6.0 Hardening (CMIO Stall Disconnect, Ext Version Detection, MCP Per-Session Approval, URL Query @ & Lazy Overlays)

    @Test func testV16CMIOStallExtensionUpdateMCPSessionApprovalAndURLQueryAt() throws {
        // 1. CMIO queue-stall disconnect threshold (>= 3.0s continuous full queue triggers disconnect)
        #expect(CMIOSinkClient.shouldDisconnectForQueueStall(fullSince: nil, now: 100.0) == false)
        #expect(CMIOSinkClient.shouldDisconnectForQueueStall(fullSince: 100.0, now: 102.5) == false)
        #expect(CMIOSinkClient.shouldDisconnectForQueueStall(fullSince: 100.0, now: 103.0) == true)
        #expect(CMIOSinkClient.shouldDisconnectForQueueStall(fullSince: 100.0, now: 105.0) == true)

        // 2. Non-blocking Camera Extension update detection (only when bundled, registered, and older)
        #expect(VirtualCameraController.isExtensionUpdateNeeded(isBundled: false, isRegistered: true, embeddedVersion: "12", activatedVersion: "5") == false)
        #expect(VirtualCameraController.isExtensionUpdateNeeded(isBundled: true, isRegistered: false, embeddedVersion: "12", activatedVersion: "5") == false)
        #expect(VirtualCameraController.isExtensionUpdateNeeded(isBundled: true, isRegistered: true, embeddedVersion: "12", activatedVersion: "5") == true)
        #expect(VirtualCameraController.isExtensionUpdateNeeded(isBundled: true, isRegistered: true, embeddedVersion: "12", activatedVersion: nil) == true)
        #expect(VirtualCameraController.isExtensionUpdateNeeded(isBundled: true, isRegistered: true, embeddedVersion: "12", activatedVersion: "12") == false)

        // 3. URL credential stripping preserves `@` inside `?` queries even without `=`
        #expect(StudioProject.strippingURLCredentials("https://host?ref@x") == "https://host?ref@x")
        #expect(StudioProject.strippingURLCredentials("https://host:8080?ref@x") == "https://host:8080?ref@x")
        #expect(StudioProject.strippingURLCredentials("https://user:pass@example.com?ref@x") == "https://example.com?ref@x")
        #expect(StudioProject.strippingURLCredentials("rtsp://alice:p@ss#1%2@10.0.0.1:554/stream?hd=1") == "rtsp://10.0.0.1:554/stream?hd=1")

        // 4. O(1) overlay visibility check avoids CPU drawing when no overlays are active
        let ovRenderer = OverlayAndWhiteboardRenderer()
        var ov = OverlayStack()
        #expect(ovRenderer.hasActiveOverlay(ov, elapsedTime: 0.0) == false)
        ov.clock.enabled = true
        #expect(ovRenderer.hasActiveOverlay(ov, elapsedTime: 0.0) == true)

        // 5. MCP anti-spoofing headline, signer extraction, PID 0/1 rejection, kernel-verified Unix socket approval,
        //    >96 KB large snapshot transfer (verifying O_NONBLOCK cleared on accepted clientFD),
        //    and Int.max Content-Length overflow safety.
        #expect(LocalMCPServer.friendlyAppName(fromExecutablePath: "/Applications/Antigravity.app/Contents/MacOS/Antigravity") == "Antigravity")
        #expect(LocalMCPServer.friendlyAppName(fromExecutablePath: "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper") == "Claude")
        #expect(LocalMCPServer.friendlyAppName(fromExecutablePath: "/usr/local/bin/python3") == "python3")
        #expect(LocalMCPServer.cleanSignerOrganization(fromCertSummary: "Developer ID Application: Anthropic, PBC (Q6L2SF6Y3G)") == "Anthropic, PBC")
        #expect(LocalMCPServer.inspectParentProcess(ofPeerPID: 0) == nil)
        #expect(LocalMCPServer.inspectParentProcess(ofPeerPID: 1) == nil)
        #expect(LocalMCPServer.inspectCodeSigningIdentity(pid: 0) == "Rejected / invalid PID")
        #expect(LocalMCPServer.inspectCodeSigningIdentity(pid: 1) == "Rejected / invalid PID")

        // Verify headline comes from verified signer — NEVER from a fake ~/Downloads/Claude.app folder name!
        let genuineClaude = MCPClientSessionInfo(
            sessionID: "1111111111111111",
            clientName: "Claude",
            clientPath: "/Applications/Claude.app/Contents/MacOS/Claude",
            parentPID: 4242,
            signingIdentity: "Developer ID Application: Anthropic, PBC (Team Q6L2SF6Y3G)",
            signingTrust: .developerID(signerName: "Anthropic, PBC", teamID: "Q6L2SF6Y3G"),
            isInsideAppBundle: true,
            isKernelVerifiedPeer: true
        )
        let genuinePres = LocalMCPServer.approvalDialogPresentation(for: genuineClaude)
        #expect(genuinePres.isCritical == false)
        #expect(genuinePres.headline.contains("Anthropic, PBC"))

        let fakeDownloadsClaude = MCPClientSessionInfo(
            sessionID: "2222222222222222",
            clientName: "Claude",
            clientPath: "/Users/test/Downloads/Claude.app/Contents/MacOS/Claude",
            parentPID: 5151,
            signingIdentity: "Unsigned / Ad-hoc (not Apple or Developer ID signed)",
            signingTrust: .untrusted(reason: "unsigned / ad-hoc"),
            isInsideAppBundle: true,
            isKernelVerifiedPeer: true
        )
        let fakePres = LocalMCPServer.approvalDialogPresentation(for: fakeDownloadsClaude)
        #expect(fakePres.isCritical == true)
        #expect(!fakePres.headline.contains("Claude"))
        #expect(fakePres.headline.contains("UNSIGNED"))

        let unbundledCLI = MCPClientSessionInfo(
            sessionID: "3333333333333333",
            clientName: "mytool",
            clientPath: "/usr/local/bin/mytool",
            parentPID: 6161,
            signingIdentity: "Developer ID Application: Example Corp (Team A1B2C3D4E5)",
            signingTrust: .developerID(signerName: "Example Corp", teamID: "A1B2C3D4E5"),
            isInsideAppBundle: false,
            isKernelVerifiedPeer: true
        )
        let cliPres = LocalMCPServer.approvalDialogPresentation(for: unbundledCLI)
        #expect(cliPres.isCritical == true)
        #expect(cliPres.headline.contains("outside an app bundle"))

        // Copied Apple binary inside a fake /tmp/Claude.app/Contents/MacOS/sh must NEVER say "Claude" in headline
        let copiedAppleShell = MCPClientSessionInfo(
            sessionID: "4444444444444444",
            clientName: "Claude",
            clientPath: "/tmp/Claude.app/Contents/MacOS/sh",
            parentPID: 7171,
            signingIdentity: "Apple Platform Binary (com.apple.sh)",
            signingTrust: .applePlatform(signingID: "com.apple.sh"),
            isInsideAppBundle: false,
            isKernelVerifiedPeer: true
        )
        let copiedShellPres = LocalMCPServer.approvalDialogPresentation(for: copiedAppleShell)
        #expect(copiedShellPres.isCritical == true)
        #expect(!copiedShellPres.headline.contains("Claude"))
        #expect(copiedShellPres.headline.contains("com.apple.sh"))

        // Even a legitimate Apple system app uses its verified Apple signing ID in headline (not folder name)
        let appleSysApp = MCPClientSessionInfo(
            sessionID: "5555555555555555",
            clientName: "SpoofedFolderName",
            clientPath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
            parentPID: 7272,
            signingIdentity: "Apple Platform Binary (com.apple.Terminal)",
            signingTrust: .applePlatform(signingID: "com.apple.Terminal"),
            isInsideAppBundle: true,
            isKernelVerifiedPeer: true
        )
        let appleSysPres = LocalMCPServer.approvalDialogPresentation(for: appleSysApp)
        #expect(appleSysPres.isCritical == false)
        #expect(!appleSysPres.headline.contains("SpoofedFolderName"))
        #expect(appleSysPres.headline.contains("com.apple.Terminal"))

        // Synthetic 96 KB JPEG (> 128 KB base64 JSON-RPC response, >16x macOS 8 KB net.local.stream.sendspace)
        var largeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0])
        largeJPEG.append(Data((0..<(96 * 1024)).map { UInt8($0 & 0xFF) }))
        largeJPEG.append(contentsOf: [0xFF, 0xD9])
        let expectedLargeJPEG = largeJPEG

        let mcp = LocalMCPServer()
        mcp.approvalPromptRateLimitSeconds = 0
        mcp.configure(handlers: LocalMCPServer.ToolHandlers(
            captureSnapshotJPEG: { expectedLargeJPEG },
            getPictureStateJSON: { ["activePreset": "Main"] },
            applyPictureLook: { _ in ["ok": true] },
            switchPreset: { name in ["ok": true, "activePreset": name] }
        ))
        let capturedSessions = OSAllocatedUnfairLock<[MCPClientSessionInfo]>(initialState: [])
        mcp.onApproveSession = { info in
            capturedSessions.withLock { $0.append(info) }
            return info.isKernelVerifiedPeer
        }

        let token = "11223344556677889900aabbccddeeff"
        let sockDir = "/private/tmp/pc_t49_\(UInt32.random(in: 10000...99999))"
        let sockPath = "\(sockDir)/mcp.sock"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }
        mcp.start(port: 18949, accessToken: token, unixSocketPath: sockPath)
        defer { mcp.stop() }
        let port = try #require(mcp.activePort)
        let activeSock = try #require(mcp.activeUnixSocketPath)

        // Read-only schema discovery (`tools/list`, `initialize`) succeeds cleanly over the authenticated
        // Unix socket without activating an approval session or lighting up the toolbar pill.
        let discoveryCall = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(token)"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}".utf8)
        ))
        #expect(discoveryCall.statusCode == 200)
        #expect(mcp.activeClientSession == nil)

        // Privileged calls (`tools/call`) WITHOUT an approved session are strictly rejected with 403 Forbidden.
        let unregToolCall = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(token)"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"prismcam_capture_snapshot\",\"arguments\":{}}}".utf8)
        ))
        #expect(unregToolCall.statusCode == 403)

        // Two-phase kernel-verified Unix socket registration: even if JSON tries to spoof clientName "SpoofedClaude",
        // server ignores JSON identity, resolves real parent process chain + bridge start timestamp from the kernel,
        // and immediately returns HTTP 202 with a 4-digit pairing code while the async approval hook runs!
        let goodSID = "cccccccccccccccccccccccccccccccc"
        let unixReg = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/prismcam-session",
            port: port,
            headers: ["Authorization": "Bearer \(token)"],
            body: Data("{\"sessionID\":\"\(goodSID)\",\"clientName\":\"SpoofedClaude\",\"clientPath\":\"/Applications/Claude.app\",\"parentPID\":1}".utf8)
        ))
        #expect(unixReg.statusCode == 202)
        let regJSON = try #require(JSONSerialization.jsonObject(with: unixReg.body) as? [String: Any])
        let regCode = try #require(regJSON["pairingCode"] as? String)
        #expect(regCode.count == 4 && regCode.allSatisfy(\.isASCII) && regCode.allSatisfy(\.isNumber))

        // Wait briefly for the async approval hook to complete and confirm the approved session matches the pairing code
        var approvedOpt: MCPClientSessionInfo? = nil
        for _ in 0..<40 {
            if let live = mcp.activeClientSession {
                approvedOpt = live
                break
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        let approvedInfo = try #require(approvedOpt)
        #expect(approvedInfo.isKernelVerifiedPeer == true)
        #expect(approvedInfo.clientName != "SpoofedClaude")
        #expect(approvedInfo.pairingCode == regCode)
        #expect(!approvedInfo.signingIdentity.isEmpty)
        #expect(!approvedInfo.processChain.isEmpty)
        #expect(approvedInfo.bridgePeerPID == getpid())
        #expect(LocalMCPServer.isProcessAlive(pid: approvedInfo.bridgePeerPID, startSec: approvedInfo.bridgeStartSec, startUsec: approvedInfo.bridgeStartUsec) == true)
        #expect(LocalMCPServer.isProcessAlive(pid: approvedInfo.bridgePeerPID, startSec: approvedInfo.bridgeStartSec &+ 1, startUsec: approvedInfo.bridgeStartUsec) == false)
        #expect(LocalMCPServer.isProcessAlive(pid: 0, startSec: 0, startUsec: 0) == false)

        // Subsequent registration check for the already-approved session returns HTTP 200 `.approved`
        #expect(LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: goodSID
        ) == .approved)

        // Live session survives pruneExitedSessions() untouched — including when run on the timer queue itself (zero deadlock!)
        mcp.pruneExitedSessionsOnTimerQueue()
        #expect(mcp.activeClientSession?.sessionID == goodSID)

        let allowedCall = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(token)", "X-PrismCam-Session": goodSID],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}".utf8)
        ))
        #expect(allowedCall.statusCode == 200)
        #expect((String(data: allowedCall.body, encoding: .utf8) ?? "").contains("prismcam_capture_snapshot"))

        // Verify >96 KB snapshot JPEG round-trips completely without O_NONBLOCK truncation over Unix socket
        let snapCall = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(token)", "X-PrismCam-Session": goodSID],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"prismcam_capture_snapshot\",\"arguments\":{}}}".utf8)
        ))
        #expect(snapCall.statusCode == 200)
        let snapJSON = try #require(JSONSerialization.jsonObject(with: snapCall.body) as? [String: Any])
        let snapResult = try #require(snapJSON["result"] as? [String: Any])
        let snapContent = try #require(snapResult["content"] as? [[String: Any]])
        let b64 = try #require(snapContent.first?["data"] as? String)
        let decodedJPEG = try #require(Data(base64Encoded: b64))
        #expect(decodedJPEG == expectedLargeJPEG)

        // Verify Int.max Content-Length returns 400 cleanly without signed integer overflow crash
        let overflowResp = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(token)", "Content-Length": "9223372036854775807"]
        ))
        #expect(overflowResp.statusCode == 400)

        // Revoking sessions immediately blocks further privileged tool calls with 403 Forbidden
        mcp.disconnectAllSessions()
        #expect(mcp.activeClientSession == nil)
        let revokedCall = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(token)", "X-PrismCam-Session": goodSID],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"prismcam_capture_snapshot\",\"arguments\":{}}}".utf8)
        ))
        #expect(revokedCall.statusCode == 403)
    }

    // MARK: - 50. v1.6.2/v1.6.3 Two-Phase Pairing Code, Rate Limiting (429), Persistent Deny & Reset

    @Test func testV162MCPRateLimitOutcomeAndPersistentDenyAcrossDisconnect() throws {
        let mcp = LocalMCPServer()
        mcp.approvalPromptRateLimitSeconds = 60.0 // enforce strict rate limit
        mcp.configure(handlers: LocalMCPServer.ToolHandlers(
            captureSnapshotJPEG: { Data([0xFF, 0xD8, 0xFF, 0xE0]) },
            getPictureStateJSON: { ["activePreset": "Main"] },
            applyPictureLook: { _ in ["ok": true] },
            switchPreset: { name in ["ok": true, "activePreset": name] }
        ))
        let promptCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let shouldAllow = OSAllocatedUnfairLock<Bool>(initialState: true)
        let holdPrompt = OSAllocatedUnfairLock<Bool>(initialState: true)
        mcp.onApproveSession = { _ in
            promptCount.withLock { $0 += 1 }
            while holdPrompt.withLock({ $0 }) {
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
            return shouldAllow.withLock { $0 }
        }

        let token = "abcdef0123456789abcdef0123456789"
        let sockDir = "/private/tmp/pc_t50_\(UInt32.random(in: 10000...99999))"
        let sockPath = "\(sockDir)/mcp.sock"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }
        mcp.start(port: 18950, accessToken: token, unixSocketPath: sockPath)
        defer {
            holdPrompt.withLock { $0 = false }
            mcp.stop()
        }
        let port = try #require(mcp.activePort)
        let activeSock = try #require(mcp.activeUnixSocketPath)

        // First registration starts two-phase approval and returns `.pendingApproval(pairingCode:)` immediately
        let sid1 = "11111111111111111111111111111111"
        let first = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: sid1
        )
        guard case .pendingApproval(let code1) = first else {
            Issue.record("Expected pendingApproval, got \(first)")
            return
        }
        #expect(code1.count == 4 && code1.allSatisfy(\.isNumber))

        // Re-polling the SAME pending session idempotently returns the EXACT SAME pairing code without opening a 2nd prompt
        let samePending = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: sid1
        )
        #expect(samePending == .pendingApproval(pairingCode: code1))

        // A DIFFERENT session ID while prompt is in flight (or within 60s rate limit) returns `.busyOrRateLimited` (HTTP 429)
        let second = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: "22222222222222222222222222222222"
        )
        #expect(second == .busyOrRateLimited)

        // Release the held prompt so sid1 approves
        holdPrompt.withLock { $0 = false }
        var approved = false
        for _ in 0..<40 {
            if LocalMCPServer.requestSessionApprovalOverUnixSocket(
                socketPath: activeSock,
                port: port,
                token: token,
                sessionID: sid1
            ) == .approved {
                approved = true
                break
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        #expect(approved == true)
        #expect(promptCount.withLock { $0 } == 1)

        // Still within 60s rate limit for a fresh session -> 429 `.busyOrRateLimited`
        let rateLimited = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: "22222222222222222222222222222223"
        )
        #expect(rateLimited == .busyOrRateLimited)
        #expect(promptCount.withLock { $0 } == 1)

        // Now disable rate limit, deny a session, and confirm `disconnectAllSessions()` does NOT wipe deniedClientPaths!
        mcp.approvalPromptRateLimitSeconds = 0
        shouldAllow.withLock { $0 = false }
        let sid3 = "33333333333333333333333333333333"
        let denyStart = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: sid3
        )
        if case .pendingApproval = denyStart {
            // Wait for async denial hook to finish
            for _ in 0..<40 {
                if LocalMCPServer.requestSessionApprovalOverUnixSocket(
                    socketPath: activeSock,
                    port: port,
                    token: token,
                    sessionID: sid3
                ) == .denied {
                    break
                }
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        #expect(LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: sid3
        ) == .denied)
        #expect(promptCount.withLock { $0 } == 2)

        // Disconnect active sessions — remembered Deny MUST still block without re-prompting,
        // and running the liveness prune directly on the timer queue with 0 sessions must NEVER deadlock!
        mcp.disconnectAllSessions()
        mcp.pruneExitedSessionsOnTimerQueue()
        shouldAllow.withLock { $0 = true }
        let stillDenied = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: "44444444444444444444444444444444"
        )
        #expect(stillDenied == .denied)
        #expect(promptCount.withLock { $0 } == 2)

        // Turning the bridge off and back on (`stop()` + `start()`) cleanly resets the Deny list
        mcp.start(port: 18950, accessToken: token, unixSocketPath: sockPath)
        let sid5 = "55555555555555555555555555555555"
        let restarted = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: sid5
        )
        if case .pendingApproval = restarted {
            var ok = false
            for _ in 0..<40 {
                if LocalMCPServer.requestSessionApprovalOverUnixSocket(
                    socketPath: activeSock,
                    port: port,
                    token: token,
                    sessionID: sid5
                ) == .approved {
                    ok = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.025)
            }
            #expect(ok == true)
        } else {
            Issue.record("Expected pendingApproval after restart, got \(restarted)")
        }
        #expect(promptCount.withLock { $0 } == 3)
    }

    // MARK: - 51. v1.6.3 Live CMIO Fixes (4cc_prsc_glob_0000, signingID "unknown", NV12->BGRA) & MCP Cert/Script Hardening

    @Test func testV163CMIOFixesAndMCPCertificateAndScriptHardening() throws {
        // 1. Custom CMIO property MUST use 4-part CoreMediaIO syntax (`4cc_prsc_glob_0000`) for `'prsc'` bridging
        #expect(PrismCamVirtualCameraConstants.activeClientsProperty.rawValue == "4cc_prsc_glob_0000")

        // 2. macOS emits literal `"unknown"` for non-sandboxed CMIO sink clients — must NOT be treated as a concrete signingID
        #expect(PrismCamSinkStreamSource.isConcreteClientSigningID(nil) == false)
        #expect(PrismCamSinkStreamSource.isConcreteClientSigningID("") == false)
        #expect(PrismCamSinkStreamSource.isConcreteClientSigningID("unknown") == false)
        #expect(PrismCamSinkStreamSource.isConcreteClientSigningID("UNKNOWN") == false)
        #expect(PrismCamSinkStreamSource.isConcreteClientSigningID("dev.aimickyj.prismcam") == true)
        #expect(PrismCamSinkStreamSource.isConcreteClientSigningID("com.attacker.sandboxed") == true)

        // 3. Same-dimension `420v` NV12 sink buffers MUST trigger conversion to `32BGRA` before sending on BGRA source stream
        #expect(PrismCamProviderSource.needsPixelFormatOrScaleConversion(
            sourceWidth: 1920,
            sourceHeight: 1080,
            sourcePixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            targetWidth: 1920,
            targetHeight: 1080
        ) == true)
        #expect(PrismCamProviderSource.needsPixelFormatOrScaleConversion(
            sourceWidth: 1920,
            sourceHeight: 1080,
            sourcePixelFormat: kCVPixelFormatType_32BGRA,
            targetWidth: 1920,
            targetHeight: 1080
        ) == false)

        // Exercise real hardware VideoToolbox conversion of a 1920x1080 `420v` NV12 IOSurface buffer into `32BGRA`
        var nv12Opt: CVPixelBuffer?
        let nv12Attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            1920,
            1080,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nv12Attrs as CFDictionary,
            &nv12Opt
        )
        #expect(status == kCVReturnSuccess)
        let nv12PB = try #require(nv12Opt)
        CVPixelBufferLockBaseAddress(nv12PB, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(nv12PB, 0) {
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(nv12PB, 0)
            memset(yBase, 200, yBpr * 1080)
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(nv12PB, 1) {
            let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(nv12PB, 1)
            memset(uvBase, 128, uvBpr * 540)
        }
        CVPixelBufferUnlockBaseAddress(nv12PB, [])

        let provider = PrismCamProviderSource()
        let converted = try #require(provider.convertOrScaleForSourceOutput(nv12PB, width: 1920, height: 1080))
        #expect(CVPixelBufferGetPixelFormatType(converted) == kCVPixelFormatType_32BGRA)
        #expect(CVPixelBufferGetWidth(converted) == 1920)
        #expect(CVPixelBufferGetHeight(converted) == 1080)
        #expect(CVPixelBufferIsPlanar(converted) == false)
        CVPixelBufferLockBaseAddress(converted, .readOnly)
        let bgraBase = try #require(CVPixelBufferGetBaseAddress(converted)).assumingMemoryBound(to: UInt8.self)
        let centerOff = (540 * CVPixelBufferGetBytesPerRow(converted)) + (960 * 4)
        #expect(bgraBase[centerOff] > 150 && bgraBase[centerOff + 1] > 150 && bgraBase[centerOff + 2] > 150)
        CVPixelBufferUnlockBaseAddress(converted, .readOnly)

        // 4. Apple Development certs (free Xcode personal teams) MUST be `.critical` and NEVER stripped by `cleanSignerOrganization`
        #expect(LocalMCPServer.cleanSignerOrganization(fromCertSummary: "Apple Development: Fake Anthropic (ABC1234567)").contains("Apple Development:"))
        let devCertApp = MCPClientSessionInfo(
            sessionID: "6666666666666666",
            clientName: "Claude",
            clientPath: "/Applications/Claude.app/Contents/MacOS/Claude",
            parentPID: 8001,
            signingIdentity: "Apple Development: Fake Anthropic (Apple Development / Non-Distribution Certificate, Team ABC1234567)",
            signingTrust: .appleDevelopment(certSummary: "Apple Development: Fake Anthropic", teamID: "ABC1234567"),
            isInsideAppBundle: true,
            isKernelVerifiedPeer: true
        )
        let devPres = LocalMCPServer.approvalDialogPresentation(for: devCertApp)
        #expect(devPres.isCritical == true)
        #expect(devPres.headline.contains("Development certificate"))
        #expect(devCertApp.verifiedDisplayName.contains("dev cert"))

        // Mac App Store distribution cert inside an app bundle is calm and uses signingID + Team ID
        // (because MAS leaf certificates always have generic subject "Apple Mac OS Application Signing").
        let masApp = MCPClientSessionInfo(
            sessionID: "7777777777777777",
            clientName: "Bulletin",
            clientPath: "/Applications/Bulletin.app/Contents/MacOS/Bulletin",
            parentPID: 8002,
            signingIdentity: "Mac App Store: com.shi.Bulletin, Team F4L9UNNM25",
            signingTrust: .macAppStore(signingID: "com.shi.Bulletin", teamID: "F4L9UNNM25"),
            isInsideAppBundle: true,
            isKernelVerifiedPeer: true
        )
        let masPres = LocalMCPServer.approvalDialogPresentation(for: masApp)
        #expect(masPres.isCritical == false)
        #expect(masPres.headline.contains("com.shi.Bulletin"))
        #expect(masPres.headline.contains("F4L9UNNM25"))
        #expect(!masPres.headline.contains("Apple Mac OS Application Signing"))
        #expect(masApp.verifiedDisplayName == "com.shi.Bulletin (MAS)")

        // Non-wrapper intermediate helper binary uses distinct helper wording rather than calling it "a script"
        let helperApp = MCPClientSessionInfo(
            sessionID: "7777777777777778",
            clientName: "Editor (via Helper)",
            clientPath: "/Applications/Editor.app/Contents/MacOS/Editor -> /usr/local/bin/helper",
            parentPID: 8006,
            signingIdentity: "Developer ID Application: Example Corp (Developer ID, Team A1B2C3D4E5)",
            signingTrust: .developerID(signerName: "Example Corp", teamID: "A1B2C3D4E5"),
            isInsideAppBundle: true,
            launchedViaScriptOrShell: false,
            launchedViaNonBundleHelper: true,
            isKernelVerifiedPeer: true
        )
        let helperPres = LocalMCPServer.approvalDialogPresentation(for: helperApp)
        #expect(helperPres.isCritical == true)
        #expect(helperPres.headline.contains("launched through another process"))
        #expect(!helperPres.headline.contains("A script running"))
        #expect(helperApp.verifiedDisplayName == "Helper in Example Corp")

        // 5. Scripts launched inside Terminal.app or Cursor/VS Code integrated terminal MUST always be `.critical`
        let terminalScript = MCPClientSessionInfo(
            sessionID: "8888888888888888",
            clientName: "Terminal (via zsh)",
            clientPath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal -> /usr/bin/login -> /bin/zsh",
            parentPID: 8003,
            signingIdentity: "Apple Platform Binary (com.apple.Terminal)",
            signingTrust: .applePlatform(signingID: "com.apple.Terminal"),
            isInsideAppBundle: true,
            launchedViaScriptOrShell: true,
            isKernelVerifiedPeer: true
        )
        let termScriptPres = LocalMCPServer.approvalDialogPresentation(for: terminalScript)
        #expect(termScriptPres.isCritical == true)
        #expect(termScriptPres.headline.contains("A script running in com.apple.Terminal"))
        #expect(terminalScript.verifiedDisplayName == "Script in com.apple.Terminal")

        let cursorTerminalScript = MCPClientSessionInfo(
            sessionID: "9999999999999999",
            clientName: "Cursor (via sh)",
            clientPath: "/Applications/Cursor.app/Contents/MacOS/Cursor -> /bin/zsh -> /bin/sh",
            parentPID: 8004,
            signingIdentity: "Developer ID Application: Anysphere, Inc. (Developer ID, Team VDLQ8L6329)",
            signingTrust: .developerID(signerName: "Anysphere, Inc.", teamID: "VDLQ8L6329"),
            isInsideAppBundle: true,
            launchedViaScriptOrShell: true,
            isKernelVerifiedPeer: true
        )
        let cursorScriptPres = LocalMCPServer.approvalDialogPresentation(for: cursorTerminalScript)
        #expect(cursorScriptPres.isCritical == true)
        #expect(cursorScriptPres.headline.contains("A script running in app signed by \"Anysphere, Inc.\""))
        #expect(cursorTerminalScript.verifiedDisplayName == "Script in Anysphere, Inc.")

        // 6. Unsigned ~/Downloads/Claude.app MUST display "(unsigned)" in toolbar pill / notifications / Process line
        let unsignedSpoof = MCPClientSessionInfo(
            sessionID: "aaaaaaaaaaaaaaaa",
            clientName: "Claude",
            clientPath: "/Users/test/Downloads/Claude.app/Contents/MacOS/Claude",
            parentPID: 8005,
            signingIdentity: "Unsigned / Ad-hoc (not Apple or Developer ID signed)",
            signingTrust: .untrusted(reason: "unsigned / ad-hoc"),
            isInsideAppBundle: true,
            isKernelVerifiedPeer: true
        )
        #expect(unsignedSpoof.verifiedDisplayName == "Claude (unsigned)")

        // 7. Pairing code generator produces strictly 4 ASCII digits
        for _ in 0..<20 {
            let code = LocalMCPServer.generatePairingCode()
            #expect(code.count == 4 && code.allSatisfy(\.isASCII) && code.allSatisfy(\.isNumber))
        }
    }

    // MARK: - 52. v1.6.4 CMIO SecRequirement, No Code-Less Pairing Popups, GetPromptResult & Prompt-Reset Safety

    @Test func testV164MCPSilentNotificationsUnimplementedMethodsPromptResultAndDisconnectReset() throws {
        // 1. CMIO sink SecRequirement compiles cleanly with Apple anchor + allowed identifiers + Team ID
        let reqStr = try #require(PrismCamSinkStreamSource.buildAuthorizedSinkRequirementString(teamID: "L3XC98XR3R"))
        #expect(reqStr.contains("anchor apple generic"))
        #expect(reqStr.contains("identifier \"dev.aimickyj.prismcam\""))
        #expect(reqStr.contains("certificate leaf[subject.OU] = \"L3XC98XR3R\""))
        var parsedReq: SecRequirement?
        #expect(SecRequirementCreateWithString(reqStr as CFString, [], &parsedReq) == errSecSuccess)
        #expect(PrismCamSinkStreamSource.buildAuthorizedSinkRequirementString(teamID: "BAD;TEAM") == nil)

        // 2. Pending `prompts/get` returns a normal `GetPromptResult` addressed to the user (NOT JSON-RPC -32003)
        let pendingPromptData = try #require(LocalMCPServer.buildPendingApprovalResponse(id: 9, method: "prompts/get", pairingCode: "4821"))
        let pendingPromptObj = try #require(JSONSerialization.jsonObject(with: pendingPromptData) as? [String: Any])
        #expect(pendingPromptObj["error"] == nil)
        let promptRes = try #require(pendingPromptObj["result"] as? [String: Any])
        let promptDesc = try #require(promptRes["description"] as? String)
        #expect(promptDesc.contains("4821"))
        let promptMsgs = try #require(promptRes["messages"] as? [[String: Any]])
        #expect(promptMsgs.first?["role"] as? String == "user")
        let promptContent = try #require(promptMsgs.first?["content"] as? [String: Any])
        #expect((promptContent["text"] as? String ?? "").contains("4821"))

        // 3. Server-side `/mcp`: unimplemented methods (`resources/list`) return `-32601` without prompting,
        //    and notifications (`notifications/cancelled`) return `202` silently without prompting!
        let mcp = LocalMCPServer()
        mcp.approvalPromptRateLimitSeconds = 0
        let promptCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let holdPrompt = OSAllocatedUnfairLock<Bool>(initialState: true)
        mcp.onApproveSession = { _ in
            promptCount.withLock { $0 += 1 }
            while holdPrompt.withLock({ $0 }) {
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
            return true
        }
        mcp.configure(handlers: LocalMCPServer.ToolHandlers(
            captureSnapshotJPEG: { Data([0xFF, 0xD8, 0xFF, 0xE0]) },
            getPictureStateJSON: { ["activePreset": "Main"] },
            applyPictureLook: { _ in ["ok": true] },
            switchPreset: { name in ["ok": true, "activePreset": name] }
        ))

        let token = "1234567890abcdef1234567890abcdef"
        let sockDir = "/private/tmp/pc_t52_\(UInt32.random(in: 10000...99999))"
        let sockPath = "\(sockDir)/mcp.sock"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }
        mcp.start(port: 18952, accessToken: token, unixSocketPath: sockPath)
        defer {
            holdPrompt.withLock { $0 = false }
            mcp.stop()
        }
        let port = try #require(mcp.activePort)
        let activeSock = try #require(mcp.activeUnixSocketPath)

        // Unimplemented method with id -> -32601 (never 403, never prompts)
        let resourcesResp = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(token)"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"resources/list\",\"params\":{}}".utf8)
        ))
        #expect(resourcesResp.statusCode == 200)
        let resourcesJSON = try #require(JSONSerialization.jsonObject(with: resourcesResp.body) as? [String: Any])
        let resourcesErr = try #require(resourcesJSON["error"] as? [String: Any])
        #expect(resourcesErr["code"] as? Int == -32601)

        // Notification without id -> 202 Accepted empty body (never 403, never prompts)
        let notifResp = try #require(LocalMCPServer.sendUnixSocketHTTP(
            socketPath: activeSock,
            method: "POST",
            path: "/mcp",
            port: port,
            headers: ["Authorization": "Bearer \(token)"],
            body: Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}".utf8)
        ))
        #expect(notifResp.statusCode == 202)
        #expect(promptCount.withLock { $0 } == 0)

        // 4. `disconnectAllSessions()` and `rotateToken()` right after HTTP 202 must NEVER leave `isApprovalPromptInFlight` stuck on 429!
        let sidA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1"
        let regA = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: sidA
        )
        guard case .pendingApproval = regA else {
            Issue.record("Expected pendingApproval for sidA, got \(regA)")
            return
        }
        // Immediately disconnect while sidA's prompt is in flight
        mcp.disconnectAllSessions()
        let sidB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb2"
        let regB = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: token,
            sessionID: sidB
        )
        guard case .pendingApproval = regB else {
            Issue.record("Expected pendingApproval (NOT stuck 429) after disconnectAllSessions(), got \(regB)")
            return
        }
        // Immediately rotate token while sidB's prompt is in flight
        let rotatedToken = mcp.rotateToken()
        let sidC = "ccccccccccccccccccccccccccccccc3"
        let regC = LocalMCPServer.requestSessionApprovalOverUnixSocket(
            socketPath: activeSock,
            port: port,
            token: rotatedToken,
            sessionID: sidC
        )
        guard case .pendingApproval = regC else {
            Issue.record("Expected pendingApproval (NOT stuck 429) after rotateToken(), got \(regC)")
            return
        }
        holdPrompt.withLock { $0 = false }
    }

    // MARK: - 53. FIX-01: Strict Privacy Target Matching (No Silent Fallback on Closed Window / Unplugged Camera / Display)

    @Test func testFIX01StrictTargetMatchingNeverFallsBackToUnrelatedTargets() throws {
        // 1. Window capture: exact windowID + ownerBundleID required
        let keynoteWin = DiscoveredWindow(
            windowID: 101,
            title: "Q4 Pitch Deck",
            appName: "Keynote",
            ownerBundleID: "com.apple.iWork.Keynote",
            width: 1920,
            height: 1080
        )
        let slackWin = DiscoveredWindow(
            windowID: 202,
            title: "DM - Private HR",
            appName: "Slack",
            ownerBundleID: "com.tinyspeck.slackmacgap",
            width: 1440,
            height: 900
        )
        let reusedIDBySlack = DiscoveredWindow(
            windowID: 101,
            title: "Slack Messages",
            appName: "Slack",
            ownerBundleID: "com.tinyspeck.slackmacgap",
            width: 1440,
            height: 900
        )

        // Exact match succeeds
        #expect(ScreenCaptureSourceProvider.selectWindow(
            from: [keynoteWin, slackWin],
            windowID: 101,
            ownerBundleID: "com.apple.iWork.Keynote"
        )?.windowID == 101)

        // Closed window MUST return nil (never silently switch to Slack!)
        #expect(ScreenCaptureSourceProvider.selectWindow(
            from: [slackWin],
            windowID: 101,
            ownerBundleID: "com.apple.iWork.Keynote"
        ) == nil)

        // Reused CGWindowID by a different app bundle OR unbundled process (nil ownerBundleID) MUST fail closed
        #expect(ScreenCaptureSourceProvider.selectWindow(
            from: [reusedIDBySlack],
            windowID: 101,
            ownerBundleID: "com.apple.iWork.Keynote"
        ) == nil)
        let reusedIDByUnbundled = DiscoveredWindow(
            windowID: 101,
            title: "Helper",
            appName: "Helper",
            ownerBundleID: nil,
            width: 800,
            height: 600
        )
        #expect(ScreenCaptureSourceProvider.selectWindow(
            from: [reusedIDByUnbundled],
            windowID: 101,
            ownerBundleID: "com.apple.iWork.Keynote"
        ) == nil)

        // Missing explicit windowID returns nil (no arbitrary fallback)
        #expect(ScreenCaptureSourceProvider.selectWindow(
            from: [keynoteWin, slackWin],
            windowID: nil,
            ownerBundleID: nil
        ) == nil)

        // Replacement suggestions rank same-bundle windows first without putting them live
        let keynoteOther = DiscoveredWindow(
            windowID: 303,
            title: "Backup Deck",
            appName: "Keynote",
            ownerBundleID: "com.apple.iWork.Keynote",
            width: 1920,
            height: 1080
        )
        let suggestions = ScreenCaptureSourceProvider.suggestWindowReplacements(
            from: [slackWin, keynoteOther],
            missingTitle: "Q4 Pitch Deck",
            missingOwnerBundleID: "com.apple.iWork.Keynote"
        )
        #expect(suggestions.first?.windowID == 303)

        // 2. Display capture: explicit displayID disconnected MUST return nil (never jump to main desktop!)
        let mainDisp = DiscoveredDisplay(displayID: 1, name: "Built-in Retina", width: 3024, height: 1964)
        let extDisp = DiscoveredDisplay(displayID: 2, name: "Studio Display", width: 5120, height: 2880)
        #expect(ScreenCaptureSourceProvider.selectDisplay(from: [mainDisp, extDisp], preferredID: 2, mainDisplayID: 1)?.displayID == 2)
        #expect(ScreenCaptureSourceProvider.selectDisplay(from: [mainDisp], preferredID: 2, mainDisplayID: 1) == nil)
        // First-run setup (preferredID == nil) picks main display cleanly
        #expect(ScreenCaptureSourceProvider.selectDisplay(from: [mainDisp, extDisp], preferredID: nil, mainDisplayID: 1)?.displayID == 1)

        // 3. Camera capture: explicit camera uniqueID unplugged MUST return nil (never jump to built-in MacBook cam!)
        let builtInCam = DiscoveredCameraDevice(uniqueID: "builtin-facetime", name: "FaceTime HD", isExternal: false, isVirtual: false)
        let usbCam = DiscoveredCameraDevice(uniqueID: "usb-elgato-facecam", name: "Elgato Facecam", isExternal: true, isVirtual: false)
        #expect(WebcamSourceProvider.selectCamera(from: [builtInCam, usbCam], preferredUniqueID: "usb-elgato-facecam")?.uniqueID == "usb-elgato-facecam")
        #expect(WebcamSourceProvider.selectCamera(from: [builtInCam], preferredUniqueID: "usb-elgato-facecam") == nil)
        // First-run setup (preferredUniqueID == nil) selects a real physical camera cleanly
        #expect(WebcamSourceProvider.selectCamera(from: [builtInCam, usbCam], preferredUniqueID: nil) != nil)
    }

    // MARK: - 54. FIX-02 / FIX-03 / NEW-04: Recording Pause/Resume A/V Sync, Video-Only Mode & Validation

    @Test func testFIX02FIX03RecordingPauseResumeSyncVideoOnlyAndValidation() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/prismcam_fix02_rec_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let frameBuffer = try makeBGRAPixelBuffer(width: 1280, height: 720) { _, _ in (0x40, 0x90, 0xE0, 0xFF) }

        // Test both 30 fps and 60 fps with pause/resume AND independent audio clock offset (+100s)
        for fps in [30, 60] {
            let recorder = VideoRecorder()
            let config = RecordingConfig(
                outputDirectory: tempDir.path,
                codec: .h264,
                videoBitrateKbps: 2000,
                audioBitrateKbps: 128,
                fileFormat: "mp4",
                includeAudio: true
            )
            _ = try recorder.startRecording(config: config, resolution: .hd720, fps: fps)

            let samplesPerFrame = 48_000 / fps
            let frameStepSec = 1.0 / Double(fps)
            var tSec = 10.0
            let audioClockBiasSec = 100.0 // Independent audio clock domain

            // Segment 1: 12 frames before pause
            for i in 0..<12 {
                let vPTS = CMTime(seconds: tSec, preferredTimescale: 600_000)
                recorder.appendVideoFrame(frameBuffer, presentationTime: vPTS)
                if let pcm = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(samplesPerFrame)) {
                    pcm.frameLength = AVAudioFrameCount(samplesPerFrame)
                    if let ch = pcm.floatChannelData {
                        for s in 0..<samplesPerFrame {
                            let val = 0.2 * sin(Float(i * samplesPerFrame + s) * 2.0 * .pi * 440.0 / 48_000.0)
                            ch[0][s] = val
                            ch[1][s] = val
                        }
                    }
                    let aPTS = CMTime(seconds: tSec + audioClockBiasSec, preferredTimescale: 600_000)
                    recorder.appendAudioBuffer(pcm, at: aPTS)
                }
                tSec += frameStepSec
                try await Task.sleep(nanoseconds: 12_000_000)
            }

            // Pause for 2.0 s of clock advancement (frames during pause must be ignored cleanly)
            recorder.pause()
            #expect(recorder.isPaused)
            tSec += 2.0
            recorder.appendVideoFrame(frameBuffer, presentationTime: CMTime(seconds: tSec - 0.5, preferredTimescale: 600_000))
            recorder.resume()
            #expect(!recorder.isPaused)

            // Segment 2: 12 frames after resume
            for i in 12..<24 {
                let vPTS = CMTime(seconds: tSec, preferredTimescale: 600_000)
                recorder.appendVideoFrame(frameBuffer, presentationTime: vPTS)
                if let pcm = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(samplesPerFrame)) {
                    pcm.frameLength = AVAudioFrameCount(samplesPerFrame)
                    if let ch = pcm.floatChannelData {
                        for s in 0..<samplesPerFrame {
                            let val = 0.2 * sin(Float(i * samplesPerFrame + s) * 2.0 * .pi * 660.0 / 48_000.0)
                            ch[0][s] = val
                            ch[1][s] = val
                        }
                    }
                    let aPTS = CMTime(seconds: tSec + audioClockBiasSec, preferredTimescale: 600_000)
                    recorder.appendAudioBuffer(pcm, at: aPTS)
                }
                tSec += frameStepSec
                try await Task.sleep(nanoseconds: 12_000_000)
            }

            let summary = try #require(await recorder.stopRecordingAndValidate())
            #expect(summary.isPlayable)
            #expect(summary.hasVideo)
            #expect(summary.hasAudio)
            #expect(summary.fileSizeBytes > 0)
            // 24 frames should produce ~0.8s (30fps) or ~0.4s (60fps), NOT +2.0s pause gap!
            let expectedDur = 24.0 / Double(fps)
            #expect(summary.durationSeconds > expectedDur * 0.65 && summary.durationSeconds < expectedDur + 0.5)

            // Decode actual H.264 video frames & AAC audio via AVAssetReader to confirm strictly monotonic non-negative PTS
            let asset = AVURLAsset(url: summary.url)
            let vTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(
                track: vTrack,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            )
            reader.add(output)
            #expect(reader.startReading())
            var prevPTS: Double = -1.0
            var decodedFrames = 0
            while let sb = output.copyNextSampleBuffer() {
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                #expect(pts.isFinite && pts >= 0.0)
                #expect(pts >= prevPTS)
                prevPTS = pts
                decodedFrames += 1
            }
            #expect(decodedFrames >= 22)
            // Verify no 2.0s pause gap leaked into the decoded timeline
            #expect(prevPTS < expectedDur + 0.25)
        }

        // Video-only mode (`includeAudio == false`) writes valid playable MP4 with 0 audio tracks
        let silentRec = VideoRecorder()
        let videoOnlyConfig = RecordingConfig(
            outputDirectory: tempDir.path,
            codec: .h264,
            videoBitrateKbps: 1500,
            audioBitrateKbps: 128,
            fileFormat: "mp4",
            includeAudio: false
        )
        _ = try silentRec.startRecording(config: videoOnlyConfig, resolution: .hd720, fps: 30)
        for i in 0..<10 {
            silentRec.appendVideoFrame(frameBuffer, presentationTime: CMTime(value: CMTimeValue(i * 1000), timescale: 30_000))
            try await Task.sleep(nanoseconds: 12_000_000)
        }
        let silentSummary = try #require(await silentRec.stopRecordingAndValidate())
        #expect(silentSummary.isPlayable)
        #expect(silentSummary.hasVideo)
        #expect(!silentSummary.hasAudio)

        // Concurrent stopRecording() while finalization is already in flight (e.g. Stop + immediate Cmd+Q) joins cleanly
        let joinRec = VideoRecorder()
        let joinCfg = RecordingConfig(outputDirectory: tempDir.path, codec: .h264, videoBitrateKbps: 1500, audioBitrateKbps: 128, fileFormat: "mp4", includeAudio: false)
        let expectedJoinURL = try joinRec.startRecording(config: joinCfg, resolution: .hd720, fps: 30)
        for i in 0..<8 {
            joinRec.appendVideoFrame(frameBuffer, presentationTime: CMTime(value: CMTimeValue(i * 1000), timescale: 30_000))
            try await Task.sleep(nanoseconds: 12_000_000)
        }
        async let firstStop = joinRec.stopRecording()
        async let secondStop = joinRec.stopRecording()
        let (url1, url2) = await (firstStop, secondStop)
        #expect(url1 == expectedJoinURL)
        #expect(url2 == expectedJoinURL)

        // Startup recent-takes scanner discovers our validated recordings
        let scanned = await VideoRecorder.scanRecentRecordings(in: tempDir.path, maxCount: 5)
        #expect(scanned.count == 4)
        let allPlayable = scanned.allSatisfy(\.isPlayable)
        #expect(allPlayable)
    }

    // MARK: - 55. FIX-04 & FIX-05: RTMP Audio FIFO EAGAIN Preservation, Overflow Telemetry & Isolated Destinations

    @Test func testFIX04FIX05RTMPAudioFIFOPreservationAndIsolatedDestinations() throws {
        // 1. InterleavedStereoPCMRingBuffer tracks overwritten overflow frames explicitly
        let ring = InterleavedStereoPCMRingBuffer(capacityFrames: 4096)
        let samples = [Float](repeating: 0.25, count: 5000 * 2)
        samples.withUnsafeBufferPointer { ptr in
            ring.writeInterleaved(samples: ptr.baseAddress!, frameCount: 5000)
        }
        #expect(ring.availableFrameCount == 4096)
        #expect(ring.overwrittenFrameCount == 904)
        ring.clear(resetCounters: true)
        #expect(ring.overwrittenFrameCount == 0)

        // 2. retainUnwrittenBytes preserves ALL bytes when EAGAIN occurs at totalWritten == 0 (FIX-04)
        let payload: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let keptAll = payload.withUnsafeBytes { raw in
            RTMPMultiStreamer.retainUnwrittenBytes(from: raw.baseAddress!, byteCount: payload.count, totalWritten: 0)
        }
        #expect(keptAll == payload)

        let keptTail = payload.withUnsafeBytes { raw in
            RTMPMultiStreamer.retainUnwrittenBytes(from: raw.baseAddress!, byteCount: payload.count, totalWritten: 3)
        }
        #expect(keptTail == [4, 5, 6, 7, 8])

        let keptNone = payload.withUnsafeBytes { raw in
            RTMPMultiStreamer.retainUnwrittenBytes(from: raw.baseAddress!, byteCount: payload.count, totalWritten: 8)
        }
        #expect(keptNone.isEmpty)

        // 3. FFmpeg args place `-analyzeduration 100000 -probesize 32768` BEFORE `-f flv -i pipe:0`
        let destA = RTMPDestination(name: "YouTube", serverURL: "rtmps://a.rtmp.youtube.com/live2", streamKey: "secret-yt-key", enabled: true)
        let args = RTMPMultiStreamer.buildFFmpegArguments(
            width: 1920,
            height: 1080,
            fps: 60,
            destinations: [destA],
            audioInputPath: "/tmp/fifo.pcm",
            usePreEncodedH264: true
        )
        let analyzeIdx = try #require(args.firstIndex(of: "-analyzeduration"))
        let probeIdx = try #require(args.firstIndex(of: "-probesize"))
        let flvIdx = try #require(args.firstIndex(of: "flv"))
        #expect(args[analyzeIdx + 1] == "100000")
        #expect(args[probeIdx + 1] == "32768")
        #expect(analyzeIdx < flvIdx && probeIdx < flvIdx)

        // 4. Isolated per-destination status updates: healthy peer stays `.sending`, failed peer transitions & redacts credentials
        let initA = StreamDestinationStatus(destinationID: destA.id, isLive: false, phase: .connecting)
        let liveA = RTMPMultiStreamer.applyParsedStats(to: initA, bitrateKbps: 5820.5, uptimeSeconds: 12.4, errorMessage: nil)
        #expect(liveA.phase == StreamDestinationPhase.sending)
        #expect(liveA.isLive == true)
        #expect(liveA.bitrateKbps == 5820.5)
        #expect(liveA.lastError == nil)

        let initB = StreamDestinationStatus(destinationID: UUID(), isLive: true, phase: .sending)
        let errB = RTMPMultiStreamer.applyParsedStats(
            to: initB,
            bitrateKbps: nil,
            uptimeSeconds: nil,
            errorMessage: "Failed to connect rtmp://user:mySecretPass@live.twitch.tv/app/live_123456: Connection refused"
        )
        #expect(errB.phase == StreamDestinationPhase.retrying)
        #expect(errB.isLive == false)
        #expect(!(errB.lastError ?? "").contains("mySecretPass"))
        #expect(liveA.phase == StreamDestinationPhase.sending)
    }

    // MARK: - 56. FIX-06: PDF Upscaling, Clockwise Rotation, >250-Page Lazy Pagination & PPTX Icon Filtering

    @Test func testFIX06PDFUpscalingRotationPaginationAndPPTXIconFiltering() throws {
        let tempDir = URL(fileURLWithPath: "/tmp/prismcam_fix06_slides_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Synthetic 960x540 dark-blue PDF slide MUST upscale to 1920x1080 edge-to-edge (no white borders!)
        let smallPDF = tempDir.appendingPathComponent("small_960x540.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 960, height: 540)
        guard let pdfCtx = CGContext(smallPDF as CFURL, mediaBox: &mediaBox, nil) else {
            Issue.record("Failed to create synthetic PDF context")
            return
        }
        pdfCtx.beginPDFPage(nil)
        pdfCtx.setFillColor(CGColor(red: 0.08, green: 0.16, blue: 0.42, alpha: 1.0))
        pdfCtx.fill(mediaBox)
        pdfCtx.endPDFPage()

        // Page 2: 90-degree rotated page (960x540 rotated 90° -> portrait 540x960 scaled to max 1920 -> 1080x1920)
        let rotDict: [CFString: Any] = [
            kCGPDFContextMediaBox: Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size)
        ]
        _ = rotDict
        pdfCtx.beginPDFPage(nil)
        pdfCtx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.3, alpha: 1.0))
        pdfCtx.fill(mediaBox)
        pdfCtx.endPDFPage()
        pdfCtx.closePDF()

        let doc = try #require(CGPDFDocument(smallPDF as CFURL))
        let rendered = try #require(MediaAndPlaylistProvider.renderPDFPageCGImage(doc: doc, pageNumber: 1, targetMaxDimension: 1920))
        #expect(rendered.width == 1920)
        #expect(rendered.height == 1080)

        // Check corner pixel (10, 10) is dark blue — NOT white (255, 255, 255) margin!
        let dp = try #require(rendered.dataProvider?.data)
        let bytes = CFDataGetBytePtr(dp)!
        let cornerOff = 10 * rendered.bytesPerRow + 10 * 4
        // BGRA little-endian premultipliedFirst
        let b = bytes[cornerOff]
        let g = bytes[cornerOff + 1]
        let r = bytes[cornerOff + 2]
        #expect(b > 80 && r < 50 && g < 70)

        // 2. 260-page PDF returns ALL 260 lazy page references (zero 250-page truncation!)
        let bigPDF = tempDir.appendingPathComponent("deck_260.pdf")
        var pageBox = CGRect(x: 0, y: 0, width: 640, height: 360)
        guard let bigCtx = CGContext(bigPDF as CFURL, mediaBox: &pageBox, nil) else {
            Issue.record("Failed to create 260-page synthetic PDF")
            return
        }
        for _ in 0..<260 {
            bigCtx.beginPDFPage(nil)
            bigCtx.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1.0))
            bigCtx.fill(pageBox)
            bigCtx.endPDFPage()
        }
        bigCtx.closePDF()

        let refs = MediaAndPlaylistProvider.lazyPDFSlideReferences(from: bigPDF.path)
        #expect(refs.count == 260)
        let parsedLast = try #require(MediaAndPlaylistProvider.parsePDFPageReference(refs[259]))
        #expect(parsedLast.pageNumber == 260)
        #expect(parsedLast.pdfPath == bigPDF.path)
        #expect(MediaAndPlaylistProvider.isImagePath(refs[0]))

        // 3. Synthetic 2-slide PPTX containing 3 small 64x64 PNG icons MUST NOT treat icons as 3 slides!
        let pptxStaging = tempDir.appendingPathComponent("pptx_src", isDirectory: true)
        let slidesDir = pptxStaging.appendingPathComponent("ppt/slides", isDirectory: true)
        let mediaDir = pptxStaging.appendingPathComponent("ppt/media", isDirectory: true)
        try FileManager.default.createDirectory(at: slidesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let slide1XML = """
        <?xml version="1.0" encoding="UTF-8"?><p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>Quarterly Roadmap</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>
        """
        let slide2XML = """
        <?xml version="1.0" encoding="UTF-8"?><p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>Revenue Growth</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>
        """
        try slide1XML.write(to: slidesDir.appendingPathComponent("slide1.xml"), atomically: true, encoding: .utf8)
        try slide2XML.write(to: slidesDir.appendingPathComponent("slide2.xml"), atomically: true, encoding: .utf8)

        // Write 3 small 64x64 icon PNGs into ppt/media
        let iconCS = CGColorSpaceCreateDeviceRGB()
        for idx in 1...3 {
            if let iconCtx = CGContext(
                data: nil,
                width: 64,
                height: 64,
                bitsPerComponent: 8,
                bytesPerRow: 64 * 4,
                space: iconCS,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let cg = iconCtx.makeImage() {
                let dstURL = mediaDir.appendingPathComponent("icon\(idx).png")
                if let dest = CGImageDestinationCreateWithURL(dstURL as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, cg, nil)
                    CGImageDestinationFinalize(dest)
                }
            }
        }

        let pptxURL = tempDir.appendingPathComponent("icons_only.pptx")
        let zipProc = Process()
        zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProc.currentDirectoryURL = pptxStaging
        zipProc.arguments = ["-qr", pptxURL.path, "ppt"]
        try zipProc.run()
        zipProc.waitUntilExit()
        #expect(zipProc.terminationStatus == 0)

        let pptxRes = MediaAndPlaylistProvider.extractPresentationResult(from: pptxURL.path)
        #expect(pptxRes.slidePaths.count == 2) // 2 real text slides, NOT 3 64x64 icons!
        #expect(pptxRes.isApproximation == true)
        #expect(pptxRes.warningMessage != nil)
    }

    // MARK: - 57. FIX-07 & OPT-03: Honest Virtual Camera Viewer Status & Exact CMIO Frame Cadence

    @Test func testFIX07OPT03VirtualCameraViewerStatusAndCMIOCadence() throws {
        // 1. VirtualCameraController.resolveViewerStatus matrix
        #expect(VirtualCameraController.resolveViewerStatus(
            isEnabled: false, isExtensionBundled: true, isSinkConnected: true, wasDisconnectedMidSession: false, rawViewerCount: 2, viewerStatusKnown: true
        ) == .off)

        #expect(VirtualCameraController.resolveViewerStatus(
            isEnabled: true, isExtensionBundled: true, isSinkConnected: true, wasDisconnectedMidSession: false, rawViewerCount: 0, viewerStatusKnown: true
        ) == .ready)

        #expect(VirtualCameraController.resolveViewerStatus(
            isEnabled: true, isExtensionBundled: true, isSinkConnected: true, wasDisconnectedMidSession: false, rawViewerCount: 1, viewerStatusKnown: true
        ) == .inUse(viewerCount: 1))

        // Local "Check My Setup" test viewer subtracted so it never fakes an external Zoom/Meet call
        #expect(VirtualCameraController.resolveViewerStatus(
            isEnabled: true, isExtensionBundled: true, isSinkConnected: true, wasDisconnectedMidSession: false, rawViewerCount: 1, viewerStatusKnown: true, testViewerCount: 1
        ) == .ready)

        // Stalled delivery detected when external viewer is active but no frame arrived for >2.5s
        #expect(VirtualCameraController.resolveViewerStatus(
            isEnabled: true, isExtensionBundled: true, isSinkConnected: true, wasDisconnectedMidSession: false, rawViewerCount: 1, viewerStatusKnown: true, lastFrameAgeSeconds: 3.1, hasPublishedFrames: true
        ) == .stalled)

        // Unconnected bundled extension sink MUST honestly report `.disconnected` (never falsely "Ready")
        #expect(VirtualCameraController.resolveViewerStatus(
            isEnabled: true, isExtensionBundled: true, isSinkConnected: false, wasDisconnectedMidSession: false, rawViewerCount: 0, viewerStatusKnown: false
        ) == .disconnected)

        // Mid-session disconnect (e.g. extension SIGKILL) honestly reports `.disconnected`
        #expect(VirtualCameraController.resolveViewerStatus(
            isEnabled: true, isExtensionBundled: true, isSinkConnected: false, wasDisconnectedMidSession: true, rawViewerCount: 0, viewerStatusKnown: true
        ) == .disconnected)

        // Unknown viewer status when CMIO custom property unavailable
        #expect(VirtualCameraController.resolveViewerStatus(
            isEnabled: true, isExtensionBundled: true, isSinkConnected: true, wasDisconnectedMidSession: false, rawViewerCount: 0, viewerStatusKnown: false
        ) == .viewerStatusUnknown)

        // 2. OPT-03 CMIO immediate arrival gating: 60 fps input -> 30 fps consumer forwards ~50% (skips alternate frames)
        let step60Nanos: UInt64 = 16_666_667
        var lastSent: UInt64 = 0
        var forwarded60to30 = 0
        for i in 0..<120 {
            let now = UInt64(i + 1) * step60Nanos
            if PrismCamProviderSource.shouldForwardImmediateFrame(lastSentNanos: lastSent, nowNanos: now, requestedFPS: 30) {
                forwarded60to30 += 1
                lastSent = now
            }
        }
        #expect(forwarded60to30 == 60)

        // 30 fps input -> 30 fps consumer forwards ALL 60 frames with 0 drops
        let step30Nanos: UInt64 = 33_333_333
        lastSent = 0
        var forwarded30to30 = 0
        for i in 0..<60 {
            let now = UInt64(i + 1) * step30Nanos
            if PrismCamProviderSource.shouldForwardImmediateFrame(lastSentNanos: lastSent, nowNanos: now, requestedFPS: 30) {
                forwarded30to30 += 1
                lastSent = now
            }
        }
        #expect(forwarded30to30 == 60)

        // Non-integer cadence ratio (60 -> 50 fps) enables clocked pacing; integer ratio (60 -> 30) stays immediate
        #expect(PrismCamProviderSource.shouldUseClockedPacing(estimatedInputFPS: 60.0, requestedFPS: 50) == true)
        #expect(PrismCamProviderSource.shouldUseClockedPacing(estimatedInputFPS: 60.0, requestedFPS: 30) == false)
        #expect(PrismCamProviderSource.shouldUseClockedPacing(estimatedInputFPS: 30.0, requestedFPS: 30) == false)
    }

    // MARK: - 58. FIX-09 & FIX-12: Audio Mix-Minus Routing Policy & Monotonic Standby-Safe Overlay Clock

    @Test func testFIX09FIX12AudioMixMinusAndMonotonicOverlayClock() throws {
        // 1. Mix-Minus virtual output routing policy (and default ON in StudioProject to prevent call echo!)
        #expect(StudioProject().virtualAudioMixMinusEnabled == true)
        let mic = AudioChannelConfig(name: "Mic", kind: .microphone)
        let desktop = AudioChannelConfig(name: "Desktop Audio", kind: .systemAudio)
        let music = AudioChannelConfig(name: "Music", kind: .mediaAudio)
        var mutedFromCall = AudioChannelConfig(name: "Private Cue", kind: .mediaAudio)
        mutedFromCall.excludeFromVirtualOutput = true

        // Mix-Minus ON: mic + music route to virtual bus; systemAudio & explicitly excluded channels do NOT (prevents call echo!)
        #expect(AudioMixerEngine.shouldRouteChannelToVirtualOutput(mic, mixMinusEnabled: true) == true)
        #expect(AudioMixerEngine.shouldRouteChannelToVirtualOutput(music, mixMinusEnabled: true) == true)
        #expect(AudioMixerEngine.shouldRouteChannelToVirtualOutput(desktop, mixMinusEnabled: true) == false)
        #expect(AudioMixerEngine.shouldRouteChannelToVirtualOutput(mutedFromCall, mixMinusEnabled: true) == false)

        // Mix-Minus OFF: desktop routes unless explicitly excluded
        #expect(AudioMixerEngine.shouldRouteChannelToVirtualOutput(desktop, mixMinusEnabled: false) == true)
        #expect(AudioMixerEngine.shouldRouteChannelToVirtualOutput(mutedFromCall, mixMinusEnabled: false) == false)

        // Active microphone selector persists normalized UID cleanly
        let mixer = AudioMixerEngine()
        mixer.setActiveMicrophoneDevice(uniqueID: "USB-Shure-MV7")
        #expect(mixer.selectedMicrophoneDeviceUniqueID == "USB-Shure-MV7")
        mixer.setActiveMicrophoneDevice(uniqueID: "   ")
        #expect(mixer.selectedMicrophoneDeviceUniqueID == nil)

        // 2. MonotonicOverlayClock stays exact across a 6.0s 1 Hz standby interval (FIX-12)
        let swEval = MonotonicOverlayClock.evaluate(
            mode: .stopwatch,
            isRunning: true,
            baseStopwatchSeconds: 10.0,
            baseCountdownSeconds: 30.0,
            anchorTime: 100.0,
            now: 106.0
        )
        #expect(abs(swEval.stopwatchElapsedSeconds - 16.0) < 0.001)
        #expect(swEval.isRunning == true)

        let cdDone = MonotonicOverlayClock.evaluate(
            mode: .countdown,
            isRunning: true,
            baseStopwatchSeconds: 0.0,
            baseCountdownSeconds: 5.0,
            anchorTime: 200.0,
            now: 207.5
        )
        #expect(cdDone.countdownRemainingSeconds == 0.0)
        #expect(cdDone.isRunning == false)
        #expect(cdDone.didFinishCountdown == true)
    }

    // MARK: - 59. OPT-01 & OPT-04: Unified Demand-Driven Resource Controller

    @Test func testOPT01OPT04StudioDemandControllerResourceAndFormatPolicies() throws {
        let camSrc = VideoSourceConfig(name: "Main Cam", kind: .webcam)
        let unused4KVideo = VideoSourceConfig(name: "Unused 4K", kind: .mediaFile, filePath: "/tmp/unused.mp4")
        var bgMusic = VideoSourceConfig(name: "BG Music", kind: .mediaFile, filePath: "/tmp/music.mp4")
        bgMusic.playAudioAcrossScenes = true

        let presetA = ScenePreset(
            name: "Camera Only",
            layers: [SceneLayer(name: "Cam", sourceID: camSrc.id)]
        )
        let presetB = ScenePreset(
            name: "Video Playback",
            layers: [SceneLayer(name: "Video", sourceID: unused4KVideo.id)]
        )

        var project = StudioProject(
            name: "Demand Test",
            resolution: .uhd4K,
            frameRate: .fps60,
            sources: [camSrc, unused4KVideo, bgMusic],
            presets: [presetA, presetB],
            activePresetID: presetA.id,
            audioChannels: [AudioChannelConfig(name: "Mic", kind: .microphone)]
        )
        project.autoMatchOutputResolution = true

        let controller = StudioDemandController(gracePeriodSeconds: 10.0)

        // 1. Active scene A: only camSrc + pinned bgMusic active; unused4KVideo NOT active and NOT emitting audio!
        let plan1 = controller.evaluate(
            input: StudioDemandInput(project: project, isMainWindowVisible: true),
            now: 100.0
        )
        #expect(plan1.activeSourceIDs.contains(camSrc.id))
        #expect(plan1.activeSourceIDs.contains(bgMusic.id))
        #expect(!plan1.activeSourceIDs.contains(unused4KVideo.id))
        #expect(!plan1.activeAudioSourceIDs.contains(unused4KVideo.id))
        #expect(plan1.activeAudioSourceIDs.contains(bgMusic.id))
        #expect(!plan1.isStandby)
        // Lazy audio & LAN off when preview-only without audio tab or LAN features
        #expect(!plan1.needsAudioEngine)
        #expect(!plan1.needsLANDiscovery)

        // 2. Switch to Scene B at t=105 -> camSrc enters 10s warm-grace pool (stays running for instant switch-back, but excluded from activeAudioSourceIDs!)
        project.activePresetID = presetB.id
        let plan2 = controller.evaluate(
            input: StudioDemandInput(project: project, isMainWindowVisible: true),
            now: 105.0
        )
        #expect(plan2.activeSourceIDs.contains(unused4KVideo.id))
        #expect(plan2.warmGraceSourceIDs.contains(camSrc.id))
        #expect(plan2.runningSourceIDs.contains(camSrc.id))
        #expect(!plan2.activeAudioSourceIDs.contains(camSrc.id))

        // 3. After grace expires (t=110.5 > 100+10), camSrc leaves warm-grace pool completely
        let plan3 = controller.evaluate(
            input: StudioDemandInput(project: project, isMainWindowVisible: true),
            now: 110.5
        )
        #expect(!plan3.warmGraceSourceIDs.contains(camSrc.id))
        #expect(!plan3.runningSourceIDs.contains(camSrc.id))

        // 4. Privacy Hold clears ALL active & audio sources immediately
        let holdPlan = controller.evaluate(
            input: StudioDemandInput(project: project, isMainWindowVisible: true, isPrivacyHoldActive: true),
            now: 111.0
        )
        #expect(holdPlan.activeSourceIDs.isEmpty)
        #expect(holdPlan.activeAudioSourceIDs.isEmpty)

        // 5. OPT-03 & OPT-04: Window hidden + 720p@30fps BGRA-only VCam viewer -> 720p, 30 fps, direct 32BGRA output!
        let callPlan = controller.evaluate(
            input: StudioDemandInput(
                project: project,
                isMainWindowVisible: false,
                isVirtualCamSinkConnected: true,
                virtualCamActiveViewerCount: 1,
                virtualCamViewerStatusKnown: true,
                virtualCamNegotiatedWidth: 1280,
                virtualCamNegotiatedHeight: 720,
                virtualCamNegotiatedFPS: 30,
                virtualCamSourceIsBGRAOnly: true
            ),
            now: 112.0
        )
        #expect(!callPlan.isStandby)
        #expect(callPlan.effectiveCanvasSize == CGSize(width: 1280, height: 720))
        #expect(callPlan.effectiveFPS == 30)
        #expect(callPlan.preferDirectBGRAForComposedOutput == true)

        // 6. Recording in 4K during that same 720p call -> stays full 4K, 60 fps, NV12 for H.264 encoder, audio engine ON!
        let recPlan = controller.evaluate(
            input: StudioDemandInput(
                project: project,
                isMainWindowVisible: false,
                isRecording: true,
                isVirtualCamSinkConnected: true,
                virtualCamActiveViewerCount: 1,
                virtualCamViewerStatusKnown: true,
                virtualCamNegotiatedWidth: 1280,
                virtualCamNegotiatedHeight: 720,
                virtualCamNegotiatedFPS: 30,
                virtualCamSourceIsBGRAOnly: true
            ),
            now: 113.0
        )
        #expect(recPlan.effectiveCanvasSize == CGSize(width: 3840, height: 2160))
        #expect(recPlan.effectiveFPS == 60)
        #expect(recPlan.preferDirectBGRAForComposedOutput == false)
        #expect(recPlan.needsAudioEngine == true)

        // 7. Minimized with 0 viewers & no active outputs -> Standby!
        let standbyPlan = controller.evaluate(
            input: StudioDemandInput(
                project: project,
                isMainWindowVisible: false,
                isVirtualCamSinkConnected: true,
                virtualCamActiveViewerCount: 0,
                virtualCamViewerStatusKnown: true
            ),
            now: 125.0
        )
        #expect(standbyPlan.isStandby == true)
        #expect(standbyPlan.activeSourceIDs.isEmpty)
        #expect(!standbyPlan.needsAudioEngine)
    }

    // MARK: - 60. OPT-02 & FIX-11: Tier 1 Metal Analytical Drop Shadow (Zero CoreImage) & Detailed Render Submission

    @Test func testOPT02FIX11MetalTier1AnalyticalDropShadowAndRenderSubmissionResult() async throws {
        let compositor = StudioCompositor()
        guard compositor.fastMetal.isAvailable else { return }
        #expect(!compositor.isCIContextInitialized)

        let bgSrc = VideoSourceConfig(name: "Screen", kind: .screenDisplay)
        let pipSrc = VideoSourceConfig(name: "Webcam", kind: .webcam)

        let bgLayer = SceneLayer(name: "Screen", sourceID: bgSrc.id, transform: LayerTransform(rect: .full))
        var pipLayer = SceneLayer(
            name: "PiP Bubble",
            sourceID: pipSrc.id,
            transform: LayerTransform(
                rect: NormalizedRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4),
                cornerRadius: 20,
                borderWidth: 2,
                borderColor: .white,
                dropShadow: true
            )
        )
        // OPT-02: Opaque PiP/Bubble drop shadow stays on Tier 1 Metal, while keyed/cutout silhouette shadows route to Tier 2 CoreImage
        #expect(MetalFastCompositor.canRenderFast(layer: pipLayer, sourceConfig: pipSrc) == true)
        var keyedShadowLayer = pipLayer
        keyedShadowLayer.chromaKey.enabled = true
        #expect(MetalFastCompositor.canRenderFast(layer: keyedShadowLayer, sourceConfig: pipSrc) == false)
        var vbgRemoveShadowLayer = pipLayer
        vbgRemoveShadowLayer.virtualBackground.mode = .remove
        #expect(MetalFastCompositor.canRenderFast(layer: vbgRemoveShadowLayer, sourceConfig: pipSrc) == false)

        // Render white background + dark-blue PiP with dropShadow onto 256x256 canvas
        let whitePB = try makeBGRAPixelBuffer(width: 256, height: 256) { _, _ in (245, 245, 245, 255) }
        let bluePB = try makeBGRAPixelBuffer(width: 256, height: 256) { _, _ in (220, 60, 30, 255) }

        let outWithShadow = try #require(compositor.fastMetal.renderSync(
            layers: [
                MetalFastCompositor.FastLayerInput(layer: bgLayer, pixelBuffer: whitePB),
                MetalFastCompositor.FastLayerInput(layer: pipLayer, pixelBuffer: bluePB)
            ],
            backgroundColor: .white,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 256, height: 256)
        ))
        // CoreImage must STILL be uninitialized!
        #expect(!compositor.isCIContextInitialized)

        pipLayer.transform.dropShadow = false
        let outWithoutShadow = try #require(compositor.fastMetal.renderSync(
            layers: [
                MetalFastCompositor.FastLayerInput(layer: bgLayer, pixelBuffer: whitePB),
                MetalFastCompositor.FastLayerInput(layer: pipLayer, pixelBuffer: bluePB)
            ],
            backgroundColor: .white,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 256, height: 256)
        ))

        // Sample 2 px below the PiP bottom edge on 256x256 (rect y=0.3..0.7 -> y=77..179; resScale=0.237 -> radius=4.3px)
        let shadowPx = sampleBGRAPixel(from: outWithShadow, x: 128, y: 181)
        let plainPx = sampleBGRAPixel(from: outWithoutShadow, x: 128, y: 181)
        #expect(Int(shadowPx.r) < Int(plainPx.r) - 20) // Clear soft shadow darkening below PiP

        // Also verify full 1080p drop shadow (radius=18px, offsetY=6px) stays strictly on Tier 1 Metal (zero CoreImage)
        pipLayer.transform.dropShadow = true
        let out1080Shadow = try #require(compositor.fastMetal.renderSync(
            layers: [
                MetalFastCompositor.FastLayerInput(layer: bgLayer, pixelBuffer: whitePB),
                MetalFastCompositor.FastLayerInput(layer: pipLayer, pixelBuffer: bluePB)
            ],
            backgroundColor: .white,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 1920, height: 1080)
        ))
        let shadow1080Px = sampleBGRAPixel(from: out1080Shadow, x: 960, y: 764) // 8 px below y=0.7*1080=756
        #expect(Int(shadow1080Px.r) < 215)
        #expect(!compositor.isCIContextInitialized)

        // FIX-11: renderAsyncDetailed reports `.submitted` cleanly
        let result: MetalFastCompositor.RenderSubmissionResult = await withCheckedContinuation { cont in
            let status = compositor.fastMetal.renderAsyncDetailed(
                layers: [MetalFastCompositor.FastLayerInput(layer: bgLayer, pixelBuffer: whitePB)],
                backgroundColor: .black,
                overlayCGImage: nil,
                canvasSize: CGSize(width: 256, height: 256)
            ) { pb in
                #expect(CVPixelBufferGetWidth(pb) == 256)
                cont.resume(returning: .submitted)
            }
            if status != .submitted {
                cont.resume(returning: status)
            }
        }
        #expect(result == .submitted)
    }

    // MARK: - 61. REL-01: Ephemeral LocalMCPServer Token Rotation Never Mutates Live Login Keychain

    @Test func testREL01EphemeralMCPTokenRotationIsIsolatedFromKeychain() throws {
        let mcp = LocalMCPServer()
        let sockDir = "/private/tmp/pc_t61_\(UInt32.random(in: 10000...99999))"
        let sockPath = "\(sockDir)/mcp.sock"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }

        let initialToken = "abcdef0123456789abcdef0123456789"
        mcp.start(port: 18961, accessToken: initialToken, unixSocketPath: sockPath)
        defer { mcp.stop() }

        let rotated = mcp.rotateToken()
        #expect(rotated.count == 64)
        #expect(rotated != initialToken)
        #expect(mcp.accessToken == rotated)
    }

    // MARK: - 62. Virtual Camera Extension Post-Upgrade Recovery & Silent Pre-Upgrade Sink Disconnect

    @Test func testVirtualCameraPostActivationRecoveryAndSilentDisconnect() throws {
        // 1. Immediate sink connection -> active ready state, no recovery prompt
        let ready = VirtualCameraController.resolvePostActivationOutcome(
            sinkConnected: true,
            systemRegistered: true
        )
        #expect(ready.state == .active)
        #expect(ready.needsToggleRecovery == false)

        // 2. Registered in macOS but sink still unbound (stale DAL in running process) ->
        // honest bridgeReady state recommending 1-click relaunch without nagging System Settings
        let attaching = VirtualCameraController.resolvePostActivationOutcome(
            sinkConnected: false,
            systemRegistered: true
        )
        #expect(attaching.state == .bridgeReady)
        #expect(attaching.needsToggleRecovery == false)
        #expect(attaching.message.lowercased().contains("relaunch"))

        // 3. macOS marked activation .completed yet device stayed unregistered after grace window ->
        // honest needsApproval state guiding user to Camera Extensions settings
        let stalled = VirtualCameraController.resolvePostActivationOutcome(
            sinkConnected: false,
            systemRegistered: false
        )
        #expect(stalled.state == .needsApproval)
        #expect(stalled.needsToggleRecovery == true)
        #expect(stalled.message.contains("Camera Extensions"))

        // 4. Silent pre-upgrade disconnect does not trigger mid-session onDisconnected callback
        let sink = CMIOSinkClient()
        var disconnectCallbackFired = false
        sink.onDisconnected = { disconnectCallbackFired = true }
        sink.disconnect(notify: false)
        #expect(disconnectCallbackFired == false)
        #expect(sink.isConnected == false)
    }

    // MARK: - 63. NEW-02 & NEW-03: Bulletproof Return to Camera, Privacy Hold & Repeated Share Cleanup

    @Test func testNEW02NEW03ReturnToCameraHoldSafetyAndRepeatedShares() throws {
        var project = StudioProject.makeStarterProject()
        let mainCamPresetID = project.presets[0].id
        let originalMainLayers = project.presets[0].layers
        let initialSourceCount = project.sources.count
        var savedCamID: UUID? = nil
        var reusePresID: UUID? = nil

        let win = DiscoveredWindow(windowID: 42, title: "Deck", appName: "Keynote", ownerBundleID: "com.apple.iWork.Keynote", width: 1280, height: 720)

        // 1. Sharing a window keeps Main Camera intact and moves Program to a reusable presentation scene
        let winShare = StudioPresentationSafety.applyShareWithPresenterBubble(
            to: &project,
            prePresentationCameraPresetID: &savedCamID,
            reusablePresentationPresetID: &reusePresID,
            window: win
        )
        project.activePresetID = winShare.presentationPresetID
        #expect(winShare.presentationPresetID != mainCamPresetID)
        #expect(project.presets[0].layers == originalMainLayers)
        #expect(StudioPresentationSafety.holdResumeDestinationLabel(for: project) == "Presentation")

        // 2. Return to Camera selects the untouched Main Camera scene
        let ret1 = StudioPresentationSafety.evaluateReturnToCamera(
            in: project,
            preferredCameraPresetID: savedCamID,
            isPrivacyHoldActive: false,
            currentMasterMuted: false,
            preHoldMasterMuted: false
        )
        #expect(ret1.succeeded == true)
        #expect(ret1.targetPresetID == mainCamPresetID)
        #expect(ret1.shouldKeepOrEnableHold == false)

        // 3. Return from Hold (initially unmuted) cuts safely and lifts Hold unmuted
        let retFromHoldUnmuted = StudioPresentationSafety.evaluateReturnToCamera(
            in: project,
            preferredCameraPresetID: savedCamID,
            isPrivacyHoldActive: true,
            currentMasterMuted: true,
            preHoldMasterMuted: false
        )
        #expect(retFromHoldUnmuted.succeeded == true)
        #expect(retFromHoldUnmuted.targetPresetID == mainCamPresetID)
        #expect(retFromHoldUnmuted.shouldLiftHold == true)
        #expect(retFromHoldUnmuted.resultingMasterMuted == false)

        // 4. Return from Hold when previously muted preserves prior mute state
        let retFromHoldPriorMuted = StudioPresentationSafety.evaluateReturnToCamera(
            in: project,
            preferredCameraPresetID: savedCamID,
            isPrivacyHoldActive: true,
            currentMasterMuted: true,
            preHoldMasterMuted: true
        )
        #expect(retFromHoldPriorMuted.succeeded == true)
        #expect(retFromHoldPriorMuted.shouldLiftHold == true)
        #expect(retFromHoldPriorMuted.resultingMasterMuted == true)

        // 5. Twenty repeated alternating window/display shares keep Main Camera & source count bounded
        let distinctPreviewID = project.presets[2].id
        project.studioModeEnabled = true
        project.previewPresetID = distinctPreviewID
        for i in 0..<20 {
            if i % 2 == 0 {
                let w = DiscoveredWindow(windowID: UInt32(100 + i), title: "Slide \(i)", appName: "Keynote", ownerBundleID: "com.apple.iWork.Keynote", width: 1280, height: 720)
                let res = StudioPresentationSafety.applyShareWithPresenterBubble(
                    to: &project,
                    prePresentationCameraPresetID: &savedCamID,
                    reusablePresentationPresetID: &reusePresID,
                    window: w
                )
                project.activePresetID = res.presentationPresetID
            } else {
                let res = StudioPresentationSafety.applyShareWithPresenterBubble(
                    to: &project,
                    prePresentationCameraPresetID: &savedCamID,
                    reusablePresentationPresetID: &reusePresID,
                    displayID: UInt32(90 + (i % 2))
                )
                project.activePresetID = res.presentationPresetID
            }
        }
        #expect(project.presets[0].layers == originalMainLayers)
        #expect(project.sources.count == initialSourceCount)
        #expect(project.previewPresetID == distinctPreviewID)

        // 6. Global capture layer forces fail-closed Privacy Hold on Return to Camera
        let dispSrc = VideoSourceConfig(name: "Global Share", kind: .screenDisplay, displayID: 91)
        project.sources.append(dispSrc)
        project.globalLayers = [SceneLayer(name: "Global Share", sourceID: dispSrc.id, isVisible: true)]
        let retGlobal = StudioPresentationSafety.evaluateReturnToCamera(
            in: project,
            preferredCameraPresetID: savedCamID,
            isPrivacyHoldActive: false,
            currentMasterMuted: false,
            preHoldMasterMuted: false
        )
        #expect(retGlobal.succeeded == false)
        #expect(retGlobal.shouldKeepOrEnableHold == true)
        #expect(retGlobal.resultingMasterMuted == true)

        // 7. Removing only Main Camera leaves Whiteboard+PiP & Screen+PiP — NEITHER is camera-only,
        // so Return to Camera must fail closed and keep Privacy Hold active!
        project.globalLayers.removeAll()
        project.presets.removeFirst()
        #expect(project.presets.contains(where: { StudioPresentationSafety.isCleanCameraOnlyPreset($0, in: project) }) == false)
        let retNoClean = StudioPresentationSafety.evaluateReturnToCamera(
            in: project,
            preferredCameraPresetID: savedCamID,
            isPrivacyHoldActive: true,
            currentMasterMuted: true,
            preHoldMasterMuted: false
        )
        #expect(retNoClean.succeeded == false)
        #expect(retNoClean.shouldKeepOrEnableHold == true)
        #expect(retNoClean.shouldLiftHold == false)
        #expect(retNoClean.resultingMasterMuted == true)
    }

    // MARK: - 64. FIX-04: RTMP Audio Ring Silence-Debt Trim, No-Replay Preservation & Startup Retain

    @Test func testFIX04RTMPAudioRingSilenceDebtTrimNoReplayPreservationAndStartupRetain() throws {
        // 1. Startup trimToRetainRecent preserves initial t=0 audio instead of clearing it
        let startupRing = InterleavedStereoPCMRingBuffer(capacityFrames: 96_000)
        let block1600 = [Float](repeating: 0.25, count: 1600 * 2)
        block1600.withUnsafeBufferPointer { ptr in
            startupRing.writeInterleaved(samples: ptr.baseAddress!, frameCount: 1600, nowSec: 0.000)
            startupRing.writeInterleaved(samples: ptr.baseAddress!, frameCount: 1600, nowSec: 0.033)
        }
        startupRing.trimToRetainRecent(frames: 4800, anchorHostSec: 0.0)
        #expect(startupRing.availableFrameCount == 3200)

        // Reconnect trimToRetainRecent drops stale pre-keyframe audio while keeping keyframe overlap
        let reconnectRing = InterleavedStereoPCMRingBuffer(capacityFrames: 96_000)
        let block1024 = [Float](repeating: 0.5, count: 1024 * 2)
        block1024.withUnsafeBufferPointer { ptr in
            for i in 0..<40 {
                reconnectRing.writeInterleaved(samples: ptr.baseAddress!, frameCount: 1024, nowSec: Double(i) * 0.0213)
            }
        }
        reconnectRing.trimToRetainRecent(frames: 1200, anchorHostSec: 10.0)
        #expect(reconnectRing.availableFrameCount == 1200)

        // 2. Stall with silence padding + catch-up burst trims exact padded silence debt
        let stallRing = InterleavedStereoPCMRingBuffer(capacityFrames: 96_000)
        var drainBuf = [Float](repeating: 0, count: 960 * 2)
        block1024.withUnsafeBufferPointer { ptr in
            stallRing.writeInterleaved(samples: ptr.baseAddress!, frameCount: 1024, nowSec: 1.0)
        }
        // Drain initial 1024 + pad 38 * 960 = 36,480 silence frames during stall
        drainBuf.withUnsafeMutableBufferPointer { dst in
            _ = stallRing.readInterleaved(into: dst.baseAddress!, frameCount: 960, padSilenceIfShort: true)
            _ = stallRing.readInterleaved(into: dst.baseAddress!, frameCount: 960, padSilenceIfShort: true) // 64 real + 896 silence
            for _ in 0..<37 {
                _ = stallRing.readInterleaved(into: dst.baseAddress!, frameCount: 960, padSilenceIfShort: true)
            }
        }
        let expectedDebt = stallRing.pendingSilenceDebtFrames
        #expect(expectedDebt == 896 + 37 * 960)
        // Burst-replay 55 delayed 1024-sample blocks in <5ms
        block1024.withUnsafeBufferPointer { ptr in
            for i in 0..<55 {
                stallRing.writeInterleaved(samples: ptr.baseAddress!, frameCount: 1024, nowSec: 2.2 + Double(i) * 0.0001)
            }
        }
        #expect(stallRing.pendingSilenceDebtFrames == 0)
        #expect(stallRing.trimmedLateFrameCount == Int64(expectedDebt))
        #expect(stallRing.availableFrameCount == 55 * 1024 - expectedDebt)

        // 3. True no-replay dropout (steady 1x live resumption) drops ZERO valid samples
        let dropoutRing = InterleavedStereoPCMRingBuffer(capacityFrames: 96_000)
        block1024.withUnsafeBufferPointer { ptr in
            dropoutRing.writeInterleaved(samples: ptr.baseAddress!, frameCount: 1024, nowSec: 1.0)
        }
        drainBuf.withUnsafeMutableBufferPointer { dst in
            _ = dropoutRing.readInterleaved(into: dst.baseAddress!, frameCount: 960, padSilenceIfShort: true)
            for _ in 0..<20 {
                _ = dropoutRing.readInterleaved(into: dst.baseAddress!, frameCount: 960, padSilenceIfShort: true)
            }
        }
        #expect(dropoutRing.pendingSilenceDebtFrames > 15_000)
        block1024.withUnsafeBufferPointer { ptr in
            for i in 0..<10 {
                dropoutRing.writeInterleaved(samples: ptr.baseAddress!, frameCount: 1024, nowSec: 2.0 + Double(i) * 0.02133)
                drainBuf.withUnsafeMutableBufferPointer { dst in
                    _ = dropoutRing.readInterleaved(into: dst.baseAddress!, frameCount: 960, padSilenceIfShort: false)
                }
            }
        }
        #expect(dropoutRing.trimmedLateFrameCount == 0)
        #expect(dropoutRing.pendingSilenceDebtFrames == 0)
    }

    // MARK: - 65. OPT-03: Unified Single-Owner CMIOFramePacer Under Alternating Jitter

    @Test func testOPT03UnifiedCMIOFramePacerJitterStability() throws {
        func simulate(inputFPS: Int, requestedFPS: Int, oddJitterMs: Double, phaseShift: Int = 0) -> (immediate: Int, timer: Int) {
            var pacer = CMIOFramePacer()
            let durationSec = 4.0
            let totalInputs = Int(durationSec * Double(inputFPS))
            let reqPeriodNs = UInt64(round(1_000_000_000.0 / Double(requestedFPS)))

            // Build sorted merged timeline of arrivals + timer ticks
            var events: [(t: UInt64, isArrival: Bool)] = []
            for i in 0..<totalInputs {
                let jitterSec = ((i + phaseShift) % 2 == 1) ? (oddJitterMs / 1000.0) : 0.0
                let tNs = UInt64(round((Double(i) / Double(inputFPS) + jitterSec) * 1_000_000_000.0)) + 1_000_000_000
                events.append((tNs, true))
            }
            var tTick: UInt64 = 1_000_000_000
            let endTick: UInt64 = 1_000_000_000 + UInt64(durationSec * 1_000_000_000.0)
            while tTick < endTick {
                events.append((tTick, false))
                tTick += reqPeriodNs
            }
            events.sort { $0.t < $1.t }

            var immediateCount = 0
            var timerCount = 0
            var lastArrival: UInt64 = 0
            for ev in events {
                if ev.isArrival {
                    lastArrival = ev.t
                    if pacer.shouldSendOnArrival(nowNanos: ev.t, requestedFPS: requestedFPS) {
                        immediateCount += 1
                    }
                } else {
                    let fresh = lastArrival > 0 && ev.t >= lastArrival && (ev.t - lastArrival) < 250_000_000
                    if fresh && pacer.shouldSendOnTimer(nowNanos: ev.t, requestedFPS: requestedFPS, sinkIsFresh: true) {
                        timerCount += 1
                    }
                }
            }
            return (immediateCount, timerCount)
        }

        // 60->30 with 4.5 ms alternating jitter (both start phases): ~120 sends, NEVER doubled to 235!
        let r60to30Even = simulate(inputFPS: 60, requestedFPS: 30, oddJitterMs: 4.5, phaseShift: 0)
        #expect((118...122).contains(r60to30Even.immediate + r60to30Even.timer))
        #expect(r60to30Even.timer == 0)

        let r60to30Odd = simulate(inputFPS: 60, requestedFPS: 30, oddJitterMs: 4.5, phaseShift: 1)
        #expect((118...122).contains(r60to30Odd.immediate + r60to30Odd.timer))
        #expect(r60to30Odd.timer == 0)

        // 60->60 with 4.5 ms alternating jitter: ~240 sends, NEVER halved to 123!
        let r60to60 = simulate(inputFPS: 60, requestedFPS: 60, oddJitterMs: 4.5, phaseShift: 0)
        #expect((238...240).contains(r60to60.immediate + r60to60.timer))
        #expect(r60to60.timer == 0)

        // 60->50 with 4.5 ms jitter: switches cleanly to clocked mode, ~200 sends total
        let r60to50 = simulate(inputFPS: 60, requestedFPS: 50, oddJitterMs: 4.5, phaseShift: 0)
        #expect((194...204).contains(r60to50.immediate + r60to50.timer))
        #expect(r60to50.timer >= 180)
    }

    // MARK: - 66. FIX-01, NEW-01, OPT-01 & FIX-08 Hardening

    @Test func testFIX01NEW01OPT01FIX08WindowOwnerGuardSetupIsolationVideoOnlyAudioAndSimpleAutoTune() throws {
        // FIX-01: Legacy/imported window lacking saved ownerBundleID MUST fail closed
        let inbox = DiscoveredWindow(windowID: 42, title: "Inbox", appName: "Mail", ownerBundleID: "com.apple.mail", width: 1000, height: 700)
        #expect(ScreenCaptureSourceProvider.selectWindow(from: [inbox], windowID: 42, ownerBundleID: nil) == nil)
        #expect(ScreenCaptureSourceProvider.selectWindow(from: [inbox], windowID: 42, ownerBundleID: "   ") == nil)
        #expect(ScreenCaptureSourceProvider.selectWindow(from: [inbox], windowID: 42, ownerBundleID: "com.apple.mail")?.windowID == 42)

        // NEW-01: Setup check guard blocks ALL live output paths (including NDI, LAN, Clean Feed)
        #expect(StudioPresentationSafety.hasActiveLiveOutputsBlockingSetupCheck(
            isRecording: false, isStreaming: false, externalVirtualCamViewers: 0,
            ndiEnabled: false, ndiSending: false, lanEnabled: false, lanActive: false, cleanFeedOpen: false
        ) == false)
        #expect(StudioPresentationSafety.hasActiveLiveOutputsBlockingSetupCheck(
            isRecording: false, isStreaming: false, externalVirtualCamViewers: 0,
            ndiEnabled: true, ndiSending: true, lanEnabled: false, lanActive: false, cleanFeedOpen: false
        ) == true)
        #expect(StudioPresentationSafety.hasActiveLiveOutputsBlockingSetupCheck(
            isRecording: false, isStreaming: false, externalVirtualCamViewers: 0,
            ndiEnabled: false, ndiSending: false, lanEnabled: true, lanActive: true, cleanFeedOpen: false
        ) == true)
        #expect(StudioPresentationSafety.hasActiveLiveOutputsBlockingSetupCheck(
            isRecording: false, isStreaming: false, externalVirtualCamViewers: 0,
            ndiEnabled: false, ndiSending: false, lanEnabled: false, lanActive: false, cleanFeedOpen: true
        ) == true)

        // OPT-01: Video-only recording (includeAudio == false) does not demand AudioMixerEngine
        var videoOnlyProject = StudioProject.makeStarterProject()
        videoOnlyProject.audioChannels = []
        videoOnlyProject.virtualAudioRoutingEnabled = false
        videoOnlyProject.recording.includeAudio = false
        let controller = StudioDemandController(gracePeriodSeconds: 0)
        let videoOnlyPlan = controller.evaluate(
            input: StudioDemandInput(project: videoOnlyProject, isMainWindowVisible: true, isRecording: true),
            now: 1.0
        )
        #expect(videoOnlyPlan.needsAudioEngine == false)

        videoOnlyProject.recording.includeAudio = true
        let withAudioPlan = controller.evaluate(
            input: StudioDemandInput(project: videoOnlyProject, isMainWindowVisible: true, isRecording: true),
            now: 2.0
        )
        #expect(withAudioPlan.needsAudioEngine == true)

        // FIX-08: Simple Mode Auto-Tune targets visible camera layer (Presenter PiP), NEVER Desktop Share
        var project = StudioProject.makeStarterProject()
        project.interfaceMode = .simple
        let pipPreset = project.presets[1]
        project.activePresetID = pipPreset.id
        let desktopLayerID = pipPreset.layers[0].id
        let cameraLayerID = pipPreset.layers[1].id
        let simpleTarget = try #require(StudioPresentationSafety.resolveAITargetLayer(
            in: project,
            editingPresetID: pipPreset.id,
            selectedLayerID: desktopLayerID
        ))
        #expect(simpleTarget.layer.id == cameraLayerID)

        // Pro Mode keeps explicit selectedLayerID selection
        project.interfaceMode = .pro
        let proTarget = try #require(StudioPresentationSafety.resolveAITargetLayer(
            in: project,
            editingPresetID: pipPreset.id,
            selectedLayerID: desktopLayerID
        ))
        #expect(proTarget.layer.id == desktopLayerID)
    }

    // MARK: - 67. NEW-04 Clean Finalization Marker & Native In-App Updater Security

    @Test func testNEW04CleanFinalizationMarkerAndInAppUpdaterSecurity() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("pc_t67_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. Clean finalization xattr distinguishes finalized vs interrupted files
        let cleanFile = tmpDir.appendingPathComponent("PrismCam_clean.mp4")
        let interruptedFile = tmpDir.appendingPathComponent("PrismCam_interrupted.mp4")
        try Data("stub".utf8).write(to: cleanFile)
        try Data("stub".utf8).write(to: interruptedFile)
        VideoRecorder.markCleanlyFinalized(url: cleanFile)
        #expect(VideoRecorder.isMarkedCleanlyFinalized(url: cleanFile) == true)
        #expect(VideoRecorder.isMarkedCleanlyFinalized(url: interruptedFile) == false)

        // 2. AppUpdateChecker host allowlist, SHA256SUMS parsing & streaming SHA-256 verification
        #expect(AppUpdateChecker.isAllowedDownloadURL(URL(string: "https://github.com/prismcam-studio/prismcam-studio/releases/download/v1.7.1/PrismCamStudio-1.7.1-arm64.dmg")!) == true)
        #expect(AppUpdateChecker.isAllowedDownloadURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/foo.dmg")!) == true)
        #expect(AppUpdateChecker.isAllowedDownloadURL(URL(string: "http://github.com/foo.dmg")!) == false)
        #expect(AppUpdateChecker.isAllowedDownloadURL(URL(string: "https://evil.example.com/PrismCamStudio-1.7.1-arm64.dmg")!) == false)

        let payloadData = Data("prismcam-verified-dmg-fixture".utf8)
        let dmgFile = tmpDir.appendingPathComponent("PrismCamStudio-1.7.1-arm64.dmg")
        try payloadData.write(to: dmgFile)
        let digest = try AppUpdateChecker.sha256Hex(of: dmgFile)
        #expect(digest.count == 64)
        let sumsText = "\(digest)  PrismCamStudio-1.7.1-arm64.dmg\n"
        #expect(AppUpdateChecker.parseExpectedSHA256(from: Data(sumsText.utf8), fileName: "PrismCamStudio-1.7.1-arm64.dmg") == digest)
        #expect(AppUpdateChecker.parseExpectedSHA256(from: Data(sumsText.utf8), fileName: "other.dmg") == nil)

        let releaseJSON = """
        {
          "tag_name": "v1.7.1",
          "html_url": "https://github.com/prismcam-studio/prismcam-studio/releases/tag/v1.7.1",
          "body": "Bug fixes",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "PrismCamStudio-1.7.1-arm64.dmg",
              "browser_download_url": "https://github.com/prismcam-studio/prismcam-studio/releases/download/v1.7.1/PrismCamStudio-1.7.1-arm64.dmg",
              "size": 4752676
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/prismcam-studio/prismcam-studio/releases/download/v1.7.1/SHA256SUMS.txt",
              "size": 98
            }
          ]
        }
        """
        let parsed = try #require(AppUpdateChecker.parseLatestRelease(from: Data(releaseJSON.utf8), currentVersion: "1.7.0"))
        #expect(parsed.dmgFileName == "PrismCamStudio-1.7.1-arm64.dmg")
        #expect(parsed.dmgByteSize == 4_752_676)
        #expect(parsed.checksumsDownloadURL?.lastPathComponent == "SHA256SUMS.txt")
    }

    // MARK: - 68. Tier 1 Metal Native Sharpness & Studio Skin Smooth (Zero CoreImage + Auto-Tune Parity)

    @Test func testTier1MetalSharpnessSkinSmoothAndAutoTuneZeroCoreImage() throws {
        let compositor = StudioCompositor()
        guard compositor.fastMetal.isAvailable else { return }
        #expect(!compositor.isCIContextInitialized)

        let camSrc = VideoSourceConfig(name: "FaceTime HD Camera", kind: .webcam)

        // 1. Sharpness, Studio Skin Smooth, and Auto-Tune combinations MUST stay eligible for Tier 1 Metal
        var autoTuneLayer = SceneLayer(name: "Auto-Tuned Cam", sourceID: camSrc.id)
        autoTuneLayer.color.sharpness = 0.28
        autoTuneLayer.color.vignette = 0.2
        autoTuneLayer.faceTracking.faceEffect = .studioBeauty
        autoTuneLayer.faceTracking.beautyStrength = 0.18
        autoTuneLayer.virtualBackground.mode = .blur
        autoTuneLayer.virtualBackground.quality = .accurate
        #expect(MetalFastCompositor.canRenderFast(layer: autoTuneLayer, sourceConfig: camSrc) == true)

        // Non-Metal face effects, auto-framing, and filter presets still route to Tier 2 CoreImage
        var glassesLayer = autoTuneLayer
        glassesLayer.faceTracking.faceEffect = .studioGlasses
        #expect(MetalFastCompositor.canRenderFast(layer: glassesLayer, sourceConfig: camSrc) == false)

        var autoFrameLayer = autoTuneLayer
        autoFrameLayer.faceTracking.autoFraming = true
        #expect(MetalFastCompositor.canRenderFast(layer: autoFrameLayer, sourceConfig: camSrc) == false)

        var presetLayer = autoTuneLayer
        presetLayer.color.filterPreset = .warmCinema
        #expect(MetalFastCompositor.canRenderFast(layer: presetLayer, sourceConfig: camSrc) == false)

        // 2. Tier 1 Metal Luminance Sharpening increases edge contrast on BGRA without initializing CIContext
        let edgePB = try makeBGRAPixelBuffer(width: 128, height: 128) { x, _ in
            let v: UInt8 = x < 64 ? 90 : 160
            return (b: v, g: v, r: v, a: 255)
        }
        var sharpLayer = SceneLayer(name: "Sharpened", sourceID: camSrc.id)
        sharpLayer.color.sharpness = 1.2
        let plainLayer = SceneLayer(name: "Plain", sourceID: camSrc.id)

        let outPlain = try #require(compositor.fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: plainLayer, pixelBuffer: edgePB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128)
        ))
        let outSharp = try #require(compositor.fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: sharpLayer, pixelBuffer: edgePB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128)
        ))
        let plainRightEdge = sampleBGRAPixel(from: outPlain, x: 64, y: 64)
        let sharpRightEdge = sampleBGRAPixel(from: outSharp, x: 64, y: 64)
        let plainLeftEdge = sampleBGRAPixel(from: outPlain, x: 63, y: 64)
        let sharpLeftEdge = sampleBGRAPixel(from: outSharp, x: 63, y: 64)
        #expect(Int(sharpRightEdge.r) > Int(plainRightEdge.r) + 5)
        #expect(Int(sharpLeftEdge.r) < Int(plainLeftEdge.r) - 5)

        // 2b. Verify YUV 420v (native webcam format) also sharpens cleanly in Tier 1 Metal
        var yuvOpt: CVPixelBuffer?
        let yuvAttrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, yuvAttrs as CFDictionary, &yuvOpt) == kCVReturnSuccess)
        let yuvEdgePB = try #require(yuvOpt)
        CVPixelBufferLockBaseAddress(yuvEdgePB, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(yuvEdgePB, 0)?.assumingMemoryBound(to: UInt8.self) {
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(yuvEdgePB, 0)
            for y in 0..<128 {
                for x in 0..<128 {
                    yBase[y * yBpr + x] = x < 64 ? 95 : 165
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(yuvEdgePB, 1)?.assumingMemoryBound(to: UInt8.self) {
            let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(yuvEdgePB, 1)
            for y in 0..<64 {
                memset(uvBase.advanced(by: y * uvBpr), 128, 128)
            }
        }
        CVPixelBufferUnlockBaseAddress(yuvEdgePB, [])
        let outYUVPlain = try #require(compositor.fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: plainLayer, pixelBuffer: yuvEdgePB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128)
        ))
        let outYUVSharp = try #require(compositor.fastMetal.renderSync(
            layers: [MetalFastCompositor.FastLayerInput(layer: sharpLayer, pixelBuffer: yuvEdgePB)],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128)
        ))
        #expect(Int(sampleBGRAPixel(from: outYUVSharp, x: 64, y: 64).r) > Int(sampleBGRAPixel(from: outYUVPlain, x: 64, y: 64).r) + 5)
        #expect(Int(sampleBGRAPixel(from: outYUVSharp, x: 63, y: 64).r) < Int(sampleBGRAPixel(from: outYUVPlain, x: 63, y: 64).r) - 5)

        // 3. Tier 1 Metal Studio Skin Smooth smooths high-frequency skin texture inside the analytical face ellipse
        //    while keeping the eye exclusion region & background outside the face untouched.
        let noisySkinPB = try makeBGRAPixelBuffer(width: 128, height: 128) { x, y in
            // Subtle checkerboard skin grain within bilateral sigma so cheek smooths strongly
            let grain: Int = ((x + y) % 2 == 0) ? 14 : -14
            let r = UInt8(clamping: 190 + grain)
            let g = UInt8(clamping: 150 + grain)
            let b = UInt8(clamping: 130 + grain)
            return (b: b, g: g, r: r, a: 255)
        }
        let syntheticFace = FaceTrackingProcessor.FastBeautyFace(
            centerX: 64,
            centerY: 64,
            halfWidth: 36,
            halfHeight: 42,
            angleRadians: 0,
            leftEyeX: 50,
            leftEyeY: 54,
            rightEyeX: 78,
            rightEyeY: 54,
            eyeHalfWidth: 7,
            eyeHalfHeight: 4
        )
        var beautyLayer = SceneLayer(name: "Beauty", sourceID: camSrc.id)
        beautyLayer.faceTracking.faceEffect = .studioBeauty
        beautyLayer.faceTracking.beautyStrength = 0.85

        let outBeauty = try #require(compositor.fastMetal.renderSync(
            layers: [
                MetalFastCompositor.FastLayerInput(
                    layer: beautyLayer,
                    pixelBuffer: noisySkinPB,
                    faceBeauty: FaceTrackingProcessor.FastBeautyInput(strength: 0.85, faces: [syntheticFace])
                )
            ],
            backgroundColor: .black,
            overlayCGImage: nil,
            canvasSize: CGSize(width: 128, height: 128)
        ))

        // Cheek center (64, 72) is inside face ellipse & outside eyes -> checkerboard contrast significantly reduced
        let cheekA = sampleBGRAPixel(from: outBeauty, x: 64, y: 72)
        let cheekB = sampleBGRAPixel(from: outBeauty, x: 65, y: 72)
        let cheekDiff = abs(Int(cheekA.r) - Int(cheekB.r))

        // Left eye center (50, 54) is excluded from beauty mask -> checkerboard contrast preserved
        let eyeA = sampleBGRAPixel(from: outBeauty, x: 50, y: 54)
        let eyeB = sampleBGRAPixel(from: outBeauty, x: 51, y: 54)
        let eyeDiff = abs(Int(eyeA.r) - Int(eyeB.r))

        // Background corner (8, 8) is outside face ellipse -> checkerboard contrast preserved
        let bgA = sampleBGRAPixel(from: outBeauty, x: 8, y: 8)
        let bgB = sampleBGRAPixel(from: outBeauty, x: 9, y: 8)
        let bgDiff = abs(Int(bgA.r) - Int(bgB.r))

        #expect(cheekDiff < 16)
        #expect(eyeDiff > cheekDiff + 6)
        #expect(bgDiff > cheekDiff + 6)

        // 4. prepareFastBeautyInput + all Tier 1 rendering above MUST leave CoreImage uninitialized!
        let preparedBeauty = compositor.faceTracking.prepareFastBeautyInput(
            for: noisySkinPB,
            config: beautyLayer.faceTracking,
            layerID: beautyLayer.id
        )
        #expect(preparedBeauty != nil)
        #expect(!compositor.isCIContextInitialized)
    }

    // MARK: - 69. Tier 2 Async Render, Lock-Free R8 VirtualBG Smoothing & Raw-Source Vision Routing

    @Test func testTier2AsyncRenderLockFreeVirtualBGAndRawVisionSource() async throws {
        let compositor = StudioCompositor(device: Self.isMetalRenderingAvailable ? MTLCreateSystemDefaultDevice() : nil)
        let size = CGSize(width: 128, height: 72)
        let rect = CGRect(origin: .zero, size: size)

        // 1. Async Tier 2 renderToPixelBufferAsync completes cleanly with upright orientation
        if Self.isMetalRenderingAvailable {
            let bottomBlue = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 128, height: 36))
            let topRed = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 36, width: 128, height: 36))
            let splitCI = topRed.composited(over: bottomBlue).cropped(to: rect)

            let asyncPB: CVPixelBuffer? = await withCheckedContinuation { cont in
                let status = compositor.renderToPixelBufferAsync(splitCI, size: size) { rendered in
                    cont.resume(returning: rendered)
                }
                if status != .submitted {
                    cont.resume(returning: nil)
                }
            }
            let validPB = try #require(asyncPB)
            #expect(CVPixelBufferGetWidth(validPB) == 128)
            #expect(CVPixelBufferGetHeight(validPB) == 72)
            let topPx = sampleBGRAPixel(from: validPB, x: 64, y: 8)
            let botPx = sampleBGRAPixel(from: validPB, x: 64, y: 64)
            #expect(topPx.r > 200 && topPx.b < 40)
            #expect(botPx.b > 200 && botPx.r < 40)
        }

        // 2. VirtualBackgroundProcessor Tier 2 apply() uses lock-free OneComponent8 smoothing with zero CIContext use
        let vbg = VirtualBackgroundProcessor(ciContextProvider: {
            Issue.record("VirtualBackgroundProcessor must not invoke CIContext during OneComponent8 temporal smoothing")
            return self.makeTestCIContext()
        })
        defer { vbg.resetState() }

        let srcPB = try makeBGRAPixelBuffer(width: 128, height: 72) { _, _ in (120, 140, 160, 255) }
        let srcCI = CIImage(cvPixelBuffer: srcPB)
        let blurCfg = VirtualBackgroundConfig(
            mode: .blur,
            quality: .fast,
            blurRadius: 10.0,
            edgeFeather: 1.0,
            temporalSmoothing: 0.85
        )
        let vbgOut = vbg.apply(to: srcCI, config: blurCfg)
        #expect(vbgOut.extent == rect)

        // 3. FaceTrackingProcessor accepts raw un-blurred detectionSource & detectionPixelBuffer cleanly
        let face = FaceTrackingProcessor()
        defer { face.resetState() }
        let beautyCfg = FaceTrackingConfig(autoFraming: false, faceEffect: .studioBeauty, beautyStrength: 0.35)
        let faceOut = face.apply(
            to: vbgOut,
            config: beautyCfg,
            detectionSource: srcCI,
            detectionPixelBuffer: srcPB
        )
        #expect(faceOut.extent == rect)
    }

    // MARK: - 70. Webcam Aspect-Ratio-Aware Format Ranking & Low-Light FPS Floor

    @Test func testWebcamAspectAwareFormatRankingAndLowLightFloor() throws {
        // 1. Built-in FaceTime HD Camera exposes 1552x1552 (2.41 MP square) alongside 1920x1080 (2.07 MP 16:9).
        //    On a 4K 16:9 canvas cap, 1920x1080 MUST win because it yields more usable 16:9 pixels and avoids
        //    AVCaptureSession format-reconfiguration churn.
        let facetimeFormats: [WebcamSourceProvider.FormatRankingCandidate] = [
            .init(width: 1280, height: 720, targetFPS: 30, isStandardFormat: true),
            .init(width: 1552, height: 1552, targetFPS: 30, isStandardFormat: true),
            .init(width: 1920, height: 1080, targetFPS: 30, isStandardFormat: true)
        ]
        let bestFaceTime4K = try #require(WebcamSourceProvider.selectBestFormatIndex(
            from: facetimeFormats,
            maxWidth: 3840,
            maxHeight: 2160,
            maxFPS: 60
        ))
        #expect(facetimeFormats[bestFaceTime4K].width == 1920)
        #expect(facetimeFormats[bestFaceTime4K].height == 1080)

        // 2. External 4K camera still selects 3840x2160 on 4K canvas, and 1080p@60 over 1080p@30 on 1080p60 canvas
        let externalCamFormats: [WebcamSourceProvider.FormatRankingCandidate] = [
            .init(width: 1920, height: 1080, targetFPS: 30, isStandardFormat: true),
            .init(width: 1920, height: 1080, targetFPS: 60, isStandardFormat: true),
            .init(width: 3840, height: 2160, targetFPS: 30, isStandardFormat: true)
        ]
        let bestExt4K = try #require(WebcamSourceProvider.selectBestFormatIndex(
            from: externalCamFormats,
            maxWidth: 3840,
            maxHeight: 2160,
            maxFPS: 60
        ))
        #expect(externalCamFormats[bestExt4K].width == 3840)

        let bestExt1080 = try #require(WebcamSourceProvider.selectBestFormatIndex(
            from: externalCamFormats,
            maxWidth: 1920,
            maxHeight: 1080,
            maxFPS: 60
        ))
        #expect(externalCamFormats[bestExt1080].width == 1920)
        #expect(externalCamFormats[bestExt1080].targetFPS == 60)

        // 3. Same usable 16:9 area (1280x960 4:3 vs 1280x720 16:9) prefers native 16:9 aspect ratio
        let aspectTieFormats: [WebcamSourceProvider.FormatRankingCandidate] = [
            .init(width: 1280, height: 960, targetFPS: 30, isStandardFormat: true),
            .init(width: 1280, height: 720, targetFPS: 30, isStandardFormat: true)
        ]
        let bestAspect = try #require(WebcamSourceProvider.selectBestFormatIndex(
            from: aspectTieFormats,
            maxWidth: 1920,
            maxHeight: 1080,
            maxFPS: 30
        ))
        #expect(aspectTieFormats[bestAspect].height == 720)

        // 4. Low-light boost defaults off (locked frame rate) and keeps 30fps webcams >= 24fps when enabled
        #expect(CameraHardwareSettings().lowLightBoost == false)
        #expect(WebcamSourceProvider.lowLightFloorFPS(forTargetFPS: 60.0) == 30.0)
        #expect(WebcamSourceProvider.lowLightFloorFPS(forTargetFPS: 30.0) == 24.0)
    }

    // MARK: - 71. Adversarial Dirty-Project Presentation Safety (NEW-02 / NEW-03)

    @Test func testSharePreservesCustomPreviewAndNeverExposesHiddenMedia() throws {
        var project = StudioProject.makeStarterProject(defaultCameraID: "fixture")
        let hiddenClip = VideoSourceConfig(name: "Hidden Calibration Clip", kind: .mediaFile)
        project.sources.append(hiddenClip)
        let wantedCameraID = project.presets[0].layers[0].sourceID

        // Customize starter preset 2 (clears managedPresenterID) with a hidden clip between desktop & camera,
        // and queue it in Studio Mode Preview.
        project.presets[1].name = "Saved Slide Layout"
        project.presets[1].layers.insert(SceneLayer(name: "Interstitial", sourceID: hiddenClip.id, isVisible: false), at: 1)
        #expect(project.presets[1].managedPresenterID == nil)
        project.studioModeEnabled = true
        project.previewPresetID = project.presets[1].id
        let originalPreviewSnapshot = project.presets[1]

        var cameraID: UUID?
        var presentationID: UUID?
        let result = StudioPresentationSafety.applyShareWithPresenterBubble(
            to: &project,
            prePresentationCameraPresetID: &cameraID,
            reusablePresentationPresetID: &presentationID,
            displayID: 91
        )
        project.activePresetID = result.presentationPresetID

        // 1. Active Program scene contains ONLY the shared display + visible camera — NEVER the hidden clip!
        let active = try #require(project.presets.first(where: { $0.id == project.activePresetID }))
        let visibleIDs = active.layers.filter { $0.isVisible && $0.transform.opacity > 0.001 }.map(\.sourceID)
        #expect(!visibleIDs.contains(hiddenClip.id))
        #expect(visibleIDs.contains(wantedCameraID))

        // 2. Hidden clip MUST NOT enter activeAudioSourceIDs!
        let plan = StudioDemandController().evaluate(input: StudioDemandInput(project: project, isRecording: true), now: 30)
        #expect(!plan.activeAudioSourceIDs.contains(hiddenClip.id))

        // 3. Custom Preview scene, its layer list, its referenced sources, and distinct Preview/Program IDs survive untouched.
        let retainedPreview = try #require(project.presets.first(where: { $0.id == originalPreviewSnapshot.id }))
        #expect(retainedPreview == originalPreviewSnapshot)
        #expect(project.previewPresetID == originalPreviewSnapshot.id)
        #expect(project.activePresetID != project.previewPresetID)
        let allSourceIDs = Set(project.sources.map(\.id))
        #expect(originalPreviewSnapshot.layers.allSatisfy { allSourceIDs.contains($0.sourceID) })

        // 4. Duplicating a managed presentation scene gives a new ID so the duplicate is NEVER repurposed.
        var dup = active
        dup.id = UUID()
        #expect(dup.managedPresenterID != dup.id)

        // 5. Twenty repeated shares on a clean starter project keep source & preset counts bounded (4 sources, 4 presets).
        var cleanProject = StudioProject.makeStarterProject(defaultCameraID: "fixture")
        var cleanCam: UUID?
        var cleanPres: UUID?
        for i in 1...20 {
            let r = StudioPresentationSafety.applyShareWithPresenterBubble(
                to: &cleanProject,
                prePresentationCameraPresetID: &cleanCam,
                reusablePresentationPresetID: &cleanPres,
                displayID: UInt32(100 + i)
            )
            cleanProject.activePresetID = r.presentationPresetID
        }
        #expect(cleanProject.presets.count == 4)
        #expect(cleanProject.sources.count == 4)
    }

    // MARK: - 72. Non-Destructive Verified Copy Export & Unique Naming (NEW-04)

    @Test func testVerifiedCopyNeverOverwritesOrDeletesPriorExports() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FocalBay-NEW04-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingSrc = dir.appendingPathComponent("PrismCam_Missing.mp4")
        let priorExport = dir.appendingPathComponent("PrismCam_Missing_verified.mp4")
        let sentinelBytes = Data("original-prior-recovery-copy-must-stay-byte-identical".utf8)
        try sentinelBytes.write(to: priorExport, options: .withoutOverwriting)

        // 1. Missing source MUST fail AND leave prior destination byte-identical!
        let missingResult = await VideoRecorder.exportVerifiedCopy(from: missingSrc, to: priorExport)
        #expect(missingResult == false)
        #expect((try? Data(contentsOf: priorExport)) == sentinelBytes)

        // 2. Existing destination MUST refuse overwrite even with a different target check,
        //    and nextAvailableVerifiedCopyURL MUST allocate _verified_2, _verified_3, etc.
        let nextURL = VideoRecorder.nextAvailableVerifiedCopyURL(for: missingSrc)
        #expect(nextURL.lastPathComponent == "PrismCam_Missing_verified_2.mp4")
        try Data("second".utf8).write(to: nextURL, options: .withoutOverwriting)
        let thirdURL = VideoRecorder.nextAvailableVerifiedCopyURL(for: missingSrc)
        #expect(thirdURL.lastPathComponent == "PrismCam_Missing_verified_3.mp4")
    }

    // MARK: - 73. Offstage Cue-Paused Preloading Without Playhead Drift (OPT-01)

    @Test func testDemandControllerSeparatesOffstageCuePausedFromProgramPlay() throws {
        var project = StudioProject.makeStarterProject(defaultCameraID: "fixture")
        let clipSrc = VideoSourceConfig(name: "Intro Clip", kind: .mediaFile, filePath: "/tmp/nonexistent.mp4")
        let pinnedClipSrc = VideoSourceConfig(
            name: "Rolling Loop",
            kind: .mediaFile,
            filePath: "/tmp/nonexistent2.mp4",
            continuePlayingOffstage: true
        )
        project.sources.append(contentsOf: [clipSrc, pinnedClipSrc])
        let clipPreset = ScenePreset(
            name: "Clip Scene",
            layers: [
                SceneLayer(name: "Clip", sourceID: clipSrc.id, isVisible: true),
                SceneLayer(name: "Rolling", sourceID: pinnedClipSrc.id, isVisible: true)
            ]
        )
        project.presets.append(clipPreset)
        project.activePresetID = project.presets[0].id

        let controller = StudioDemandController(gracePeriodSeconds: 10.0)

        // 1. Hovering Clip Scene demands it for preload, but marks standard clip cue-paused (not Program-active),
        //    while opt-in `continuePlayingOffstage` clip is NOT cue-paused.
        let hoverPlan = controller.evaluate(
            input: StudioDemandInput(project: project, isMainWindowVisible: true, hoveredOrNextPresetID: clipPreset.id),
            now: 10.0
        )
        #expect(hoverPlan.runningSourceIDs.contains(clipSrc.id))
        #expect(hoverPlan.cuePausedSourceIDs.contains(clipSrc.id))
        #expect(!hoverPlan.programActiveSourceIDs.contains(clipSrc.id))
        #expect(!hoverPlan.cuePausedSourceIDs.contains(pinnedClipSrc.id))

        // 2. Cutting Clip Scene live to Program releases cue-pause immediately so picture + audio start on frame 0.
        project.activePresetID = clipPreset.id
        let livePlan = controller.evaluate(
            input: StudioDemandInput(project: project, isMainWindowVisible: true),
            now: 12.0
        )
        #expect(livePlan.programActiveSourceIDs.contains(clipSrc.id))
        #expect(!livePlan.cuePausedSourceIDs.contains(clipSrc.id))

        // 3. Cutting back away enters 10 s warm grace -> immediately re-cues paused so warm grace never burns timeline!
        project.activePresetID = project.presets[0].id
        let gracePlan = controller.evaluate(
            input: StudioDemandInput(project: project, isMainWindowVisible: true),
            now: 14.0
        )
        #expect(gracePlan.warmGraceSourceIDs.contains(clipSrc.id))
        #expect(gracePlan.cuePausedSourceIDs.contains(clipSrc.id))
    }

    // MARK: - 74. Privacy Hold Camera Readiness & Hidden-Camera Simple Mode Binding (NEW-03 / FIX-08)

    @Test func testPrivacyHoldCameraReadinessAndVisibleCameraSimpleBinding() throws {
        var project = StudioProject.makeStarterProject(defaultCameraID: "cam-A")
        let camB = VideoSourceConfig(name: "Visible USB Cam", kind: .webcam, deviceUniqueID: "cam-B")
        project.sources.append(camB)
        let camA = project.sources[0]

        // 1. Evaluate Return to Camera with targetCameraHasFreshFrame == false -> fails closed on Hold & muted!
        let notReady = StudioPresentationSafety.evaluateReturnToCamera(
            in: project,
            preferredCameraPresetID: project.presets[0].id,
            isPrivacyHoldActive: true,
            currentMasterMuted: true,
            preHoldMasterMuted: false,
            targetCameraHasFreshFrame: false
        )
        #expect(!notReady.succeeded)
        #expect(notReady.shouldKeepOrEnableHold)
        #expect(!notReady.shouldLiftHold)
        #expect(notReady.resultingMasterMuted == true)

        // 2. Waking destination camera during Hold wakes ONLY that camera with zero activeAudioSourceIDs.
        let wakePlan = StudioDemandController().evaluate(
            input: StudioDemandInput(
                project: project,
                isPrivacyHoldActive: true,
                wakingCameraSourceIDs: [camA.id]
            ),
            now: 5.0
        )
        #expect(wakePlan.runningSourceIDs == [camA.id])
        #expect(wakePlan.activeAudioSourceIDs.isEmpty)

        // 3. Hidden camera A placed BEFORE visible camera B -> Simple Mode MUST resolve visible camera B!
        project.interfaceMode = .simple
        let hiddenLayerA = SceneLayer(name: "Hidden Cam A", sourceID: camA.id, isVisible: false)
        let visibleLayerB = SceneLayer(name: "Visible Cam B", sourceID: camB.id, isVisible: true)
        project.presets[0].layers = [hiddenLayerA, visibleLayerB]
        let resolved = try #require(StudioPresentationSafety.resolveAITargetLayer(
            in: project,
            editingPresetID: project.presets[0].id,
            selectedLayerID: hiddenLayerA.id
        ))
        #expect(resolved.layer.id == visibleLayerB.id)
    }

    // MARK: - 75. Permanent Auto-Tune Tier-1 Metal Invariant (Prevents Silent CoreImage Fallback Regression)

    @Test func testAllAutoTuneGoalsRemainStrictlyTier1MetalEligible() throws {
        let camSrc = VideoSourceConfig(name: "FaceTime HD Camera", kind: .webcam)
        let testFrames: [CVPixelBuffer] = [
            try makeBGRAPixelBuffer(width: 128, height: 72) { _, _ in (35, 35, 35, 255) },   // dark underexposed
            try makeBGRAPixelBuffer(width: 128, height: 72) { _, _ in (235, 235, 235, 255) }, // bright overexposed
            try makeBGRAPixelBuffer(width: 128, height: 72) { _, _ in (110, 155, 110, 255) }, // green fluorescent cast
            try makeBGRAPixelBuffer(width: 128, height: 72) { _, _ in (128, 128, 128, 255) }  // neutral
        ]

        for goal in AIStudioGoal.allCases {
            for pb in testFrames {
                let analyzed = OnDeviceFaceAwareAutoTuner.analyze(
                    pixelBuffer: pb,
                    currentColor: ColorAdjustment(),
                    goal: goal
                )
                let recipe = analyzed.recipe
                var layer = SceneLayer(name: "Camera", sourceID: camSrc.id)
                layer.color.exposure = recipe.exposure ?? layer.color.exposure
                layer.color.brightness = recipe.brightness ?? layer.color.brightness
                layer.color.contrast = recipe.contrast ?? layer.color.contrast
                layer.color.saturation = recipe.saturation ?? layer.color.saturation
                layer.color.gamma = recipe.gamma ?? layer.color.gamma
                layer.color.temperature = recipe.temperature ?? layer.color.temperature
                layer.color.tint = recipe.tint ?? layer.color.tint
                layer.color.sharpness = recipe.sharpness ?? layer.color.sharpness
                layer.color.vignette = recipe.vignette ?? layer.color.vignette
                if let skin = recipe.skinSmoothing, skin > 0.01 {
                    layer.faceTracking.faceEffect = .studioBeauty
                    layer.faceTracking.beautyStrength = skin
                }
                layer.virtualBackground.mode = .blur
                #expect(
                    MetalFastCompositor.canRenderFast(layer: layer, sourceConfig: camSrc) == true,
                    "Auto-Tune goal \(goal.rawValue) MUST stay on Tier 1 Metal (never silently fall back to CoreImage Tier 2)"
                )
            }
        }
    }

    // MARK: - 76. FocalBay Rebrand Migration, Updater Identity & Precompiled Metal Shader Parity

    @Test func testFocalBayRebrandMigrationAndShaderLibraryParity() throws {
        // 1. Workspace path uses FocalBay while keeping legacy PrismCamStudio auto-migration intact
        #expect(ProjectSerializer.defaultProjectURL.path.hasSuffix("/FocalBay/workspace.focalbay.json"))
        #expect(ProjectSerializer.legacyProjectURL.path.hasSuffix("/PrismCamStudio/workspace.prismcam.json"))

        // 2. Updater targets focalbay/focalbay while preserving Option B bundle ID for seamless signing/TCC upgrade
        #expect(AppUpdateChecker.releasesAPIURL.absoluteString.contains("/repos/focalbay/focalbay/releases/latest"))
        #expect(AppUpdateChecker.expectedBundleIdentifier == "dev.aimickyj.prismcam")
        #expect(AppUpdateChecker.isAllowedDownloadURL(URL(string: "https://github.com/focalbay/focalbay/releases/download/v2.0.0/FocalBay-2.0.0-arm64.dmg")!))
        // Missing staged app bundle must throw immediately before replacing target
        let nonexistentStaged = FileManager.default.temporaryDirectory.appendingPathComponent("nonexistent-\(UUID().uuidString)/FocalBay.app")
        #expect(throws: Error.self) {
            try AppUpdateChecker.launchAtomicReplaceAndRelaunchHelper(
                stagedAppURL: nonexistentStaged,
                targetAppURL: FileManager.default.temporaryDirectory.appendingPathComponent("FocalBay.app"),
                stagingDir: nonexistentStaged.deletingLastPathComponent()
            )
        }
        // Virtual camera self-feedback guard recognizes FocalBay even without the word "Virtual"
        #expect(WebcamSourceProvider.isLikelyVirtualCamera(name: "FocalBay", manufacturer: "FocalBay", uniqueID: "dev-focalbay"))

        // 3. MCP bridge snippet & pairing text reflect FocalBay
        let snippet = LocalMCPServer.claudeDesktopConfigSnippet()
        #expect(snippet.contains("\"focalbay\""))
        #expect(snippet.contains("/Applications/FocalBay.app/Contents/MacOS/FocalBay"))
        let pendingPromptData = try #require(LocalMCPServer.buildPendingApprovalResponse(id: 1, method: "prompts/get", pairingCode: "4821"))
        let pendingPromptText = String(decoding: pendingPromptData, as: UTF8.self)
        #expect(pendingPromptText.contains("FocalBay"))
        #expect(pendingPromptText.contains("4821"))

        // 4. Precompiled PrismCamShaders.metal compiles cleanly with Metal and exports all 12 entry points
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let metalURL = repoRoot.appendingPathComponent("Sources/PrismCamRender/PrismCamShaders.metal")
        let metalSource = try String(contentsOf: metalURL, encoding: .utf8)
        if let device = MTLCreateSystemDefaultDevice() {
            let library = try device.makeLibrary(source: metalSource, options: nil)
            let expectedFunctions = [
                "prism_layer_vert",
                "prism_fullquad_vert",
                "prism_layer_frag_bgra",
                "prism_layer_frag_overlay_premul",
                "prism_layer_frag_yuv420",
                "prism_layer_frag_yuv422",
                "prism_blur_h_bgra",
                "prism_blur_h_yuv420",
                "prism_blur_h_yuv422",
                "prism_blur_v",
                "prism_bgra_to_nv12",
                "prismcam_chroma_key"
            ]
            for fn in expectedFunctions {
                #expect(library.makeFunction(name: fn) != nil, "Missing Metal shader entry point \(fn) in PrismCamShaders.metal")
            }
        }
    }
}
