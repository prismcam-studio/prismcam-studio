import Foundation
import AppKit
import SwiftUI
import CoreImage
import CoreGraphics
import CoreVideo
import QuartzCore
import Darwin
import PrismCamCore
import PrismCamRender
import PrismCamMedia

// MARK: - Automated GPU Smoke Test (--smoke-test)

@MainActor
private func runSmokeTest() -> Never {
    // Initialize NSApplication context safely for AppKit-backed utilities (e.g. HotkeyManager)
    _ = NSApplication.shared

    let engine = StudioEngine(loadSavedProject: false)
    defer {
        engine.hotkeyManager.stop()
    }

    let resolution = engine.project.resolution
    let canvasSize = resolution.size
    engine.compositor.configurePixelBufferPool(for: resolution)

    // Synthetic GPU input frame so webcam layers produce real imagery in headless environments
    let syntheticFrame = makeSyntheticSmokeImage(size: canvasSize)
    let sourcesByID = Dictionary(uniqueKeysWithValues: engine.project.sources.map { ($0.id, $0) })
    let lookup: (UUID) -> (VideoSourceConfig?, CIImage?) = { id in
        let cfg = sourcesByID[id]
        if cfg?.kind == .whiteboard || cfg?.kind == .solidColor {
            return (cfg, nil)
        }
        return (cfg, syntheticFrame)
    }

    // Enable lower third & clock briefly to exercise overlay rendering alongside layer compositing
    engine.project.overlays.lowerThird.enabled = true
    engine.project.overlays.clock.enabled = true

    guard !engine.project.presets.isEmpty else {
        fputs("PRISMCAM_SMOKE_TEST_FAILED: No presets in starter project.\n", stderr)
        Foundation.exit(1)
    }

    var renderedPixelBufferCount = 0
    for frameIndex in 0..<3 {
        let elapsed = Double(frameIndex) / Double(max(1, engine.project.frameRate.rawValue))
        let preset = engine.project.presets[frameIndex % engine.project.presets.count]

        var composed = engine.compositor.composePreset(
            preset,
            globalLayers: engine.project.globalLayers,
            sourceLookup: lookup,
            whiteboardStrokes: engine.project.whiteboardStrokes,
            canvasSize: canvasSize,
            elapsedTime: elapsed
        )

        // Exercise GPU transition blending on frame 1
        if frameIndex == 1, engine.project.presets.count > 1 {
            let nextPreset = engine.project.presets[0]
            let other = engine.compositor.composePreset(
                nextPreset,
                globalLayers: engine.project.globalLayers,
                sourceLookup: lookup,
                whiteboardStrokes: engine.project.whiteboardStrokes,
                canvasSize: canvasSize,
                elapsedTime: elapsed
            )
            composed = engine.compositor.applyTransition(
                from: other,
                to: composed,
                kind: .fade,
                progress: 0.5,
                canvasSize: canvasSize
            )
        }

        composed = engine.compositor.compositeOverlays(
            engine.project.overlays,
            over: composed,
            canvasSize: canvasSize,
            elapsedTime: elapsed
        )

        if engine.compositor.renderToPixelBuffer(composed, size: canvasSize) != nil {
            renderedPixelBufferCount += 1
        }

        if let cgImage = engine.compositor.createCGImage(from: composed, size: canvasSize) {
            engine.programCGImage = cgImage
        }
    }

    guard renderedPixelBufferCount == 3,
          let finalCG = engine.programCGImage,
          finalCG.width == resolution.width,
          finalCG.height == resolution.height else {
        fputs(
            "PRISMCAM_SMOKE_TEST_FAILED: pixelBuffers=\(renderedPixelBufferCount) cgImage=\(engine.programCGImage != nil)\n",
            stderr
        )
        Foundation.exit(1)
    }

    // FIX-08: Verify Auto-Tune stable UUID Undo survives preset reordering
    if let firstPresetID = engine.project.presets.first?.id,
       let firstLayer = engine.project.presets.first?.layers.first {
        let origExposure = firstLayer.color.exposure
        engine.applyAILookRecipe(AIStudioLookRecipe(exposure: origExposure + 0.35), sourceLabel: "SmokeAutoTune")
        guard engine.canRevertAILook else {
            fputs("PRISMCAM_SMOKE_TEST_FAILED: Auto-Tune undo stack did not record snapshot.\n", stderr)
            Foundation.exit(1)
        }
        // Reorder presets so array index changes — UUID-keyed undo MUST still find & revert the exact layer!
        engine.project.presets.reverse()
        engine.revertAILookRecipe()
        if let revertedPreset = engine.project.presets.first(where: { $0.id == firstPresetID }),
           let revertedLayer = revertedPreset.layers.first(where: { $0.id == firstLayer.id }) {
            guard abs(revertedLayer.color.exposure - origExposure) < 0.001 else {
                fputs("PRISMCAM_SMOKE_TEST_FAILED: Auto-Tune undo failed to restore exact layer after preset reorder.\n", stderr)
                Foundation.exit(1)
            }
        }
        engine.project.presets.reverse()
    }

    // NEW-03: Verify Privacy Hold toggles cleanly and restores master audio mute state
    let wasMasterMuted = engine.isMasterMuted
    engine.togglePrivacyHold()
    guard engine.isPrivacyHoldActive && engine.isMasterMuted else {
        fputs("PRISMCAM_SMOKE_TEST_FAILED: Privacy Hold did not engage and mute master audio.\n", stderr)
        Foundation.exit(1)
    }
    engine.togglePrivacyHold()
    guard !engine.isPrivacyHoldActive && engine.isMasterMuted == wasMasterMuted else {
        fputs("PRISMCAM_SMOKE_TEST_FAILED: Privacy Hold did not cleanly restore prior mute state.\n", stderr)
        Foundation.exit(1)
    }

    // FIX-10: Headless SwiftUI layout fit verification at 1120x680, 1280x800, and 1460x880
    for targetSize in [CGSize(width: 1120, height: 680), CGSize(width: 1280, height: 800), CGSize(width: 1460, height: 880)] {
        let rootHost = NSHostingView(rootView: StudioRootView(engine: engine))
        rootHost.frame = NSRect(origin: .zero, size: targetSize)
        rootHost.layoutSubtreeIfNeeded()
        let toolbarHost = NSHostingView(rootView: TopToolbarView(engine: engine))
        toolbarHost.frame = NSRect(x: 0, y: 0, width: targetSize.width, height: 48)
        toolbarHost.layoutSubtreeIfNeeded()
        guard toolbarHost.fittingSize.width <= targetSize.width + 2 else {
            fputs("PRISMCAM_SMOKE_TEST_FAILED: TopToolbarView overflowed at width \(targetSize.width) (fitting=\(toolbarHost.fittingSize.width)).\n", stderr)
            Foundation.exit(1)
        }
    }

    print("PRISMCAM_SMOKE_TEST_OK resolution=\(finalCG.width)x\(finalCG.height) gpu=\"\(engine.compositor.gpuName)\" frames=\(renderedPixelBufferCount) ui_layouts=3")
    fflush(stdout)
    Foundation.exit(0)
}

private func makeSyntheticSmokeImage(size: CGSize) -> CIImage {
    let rect = CGRect(origin: .zero, size: size)
    if let grad = CIFilter(name: "CILinearGradient") {
        grad.setValue(CIVector(x: 0, y: size.height), forKey: "inputPoint0")
        grad.setValue(CIColor(red: 0.14, green: 0.36, blue: 0.78, alpha: 1.0), forKey: "inputColor0")
        grad.setValue(CIVector(x: size.width, y: 0), forKey: "inputPoint1")
        grad.setValue(CIColor(red: 0.08, green: 0.11, blue: 0.22, alpha: 1.0), forKey: "inputColor1")
        if let out = grad.outputImage {
            return out.cropped(to: rect)
        }
    }
    return CIImage(color: CIColor(red: 0.12, green: 0.24, blue: 0.45, alpha: 1.0)).cropped(to: rect)
}

// MARK: - Headless Apple Silicon Performance & Memory Soak (--benchmark)

private struct BenchmarkResult {
    let name: String
    let meanMs: Double
    let p50Ms: Double
    let p95Ms: Double
    let p99Ms: Double
    let budgetP95Ms: Double
    let passed: Bool
}

private func currentPhysFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0.0 }
    return Double(info.phys_footprint) / (1024.0 * 1024.0)
}

private func makeSyntheticPixelBuffer(width: Int, height: Int, greenScreen: Bool = false) -> CVPixelBuffer? {
    let attrs: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
    ]
    var pb: CVPixelBuffer?
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &pb
    )
    guard status == kCVReturnSuccess, let pixelBuffer = pb else { return nil }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = ptr + y * bytesPerRow
            if greenScreen {
                let inSubjectY = (y >= height / 4 && y < (height * 3) / 4)
                for x in 0..<width {
                    let off = x * 4
                    if inSubjectY && x >= width / 3 && x < (width * 2) / 3 {
                        row[off + 0] = 190
                        row[off + 1] = 140
                        row[off + 2] = 90
                        row[off + 3] = 255
                    } else {
                        row[off + 0] = 46
                        row[off + 1] = 209
                        row[off + 2] = 0
                        row[off + 3] = 255
                    }
                }
            } else {
                let g = UInt8((y * 255) / max(1, height))
                for x in 0..<width {
                    let off = x * 4
                    row[off + 0] = UInt8((x * 255) / max(1, width))
                    row[off + 1] = g
                    row[off + 2] = 48
                    row[off + 3] = 255
                }
            }
        }
    }
    return pixelBuffer
}

private func writeTemporaryCubeLUT(size: Int = 17) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("prismcam_bench_\(UUID().uuidString).cube")
    var lines: [String] = []
    lines.reserveCapacity(size * size * size + 4)
    lines.append("TITLE \"PrismCam Benchmark 3D LUT\"")
    lines.append("LUT_3D_SIZE \(size)")
    let denom = Double(max(1, size - 1))
    for b in 0..<size {
        let fb = Double(b) / denom
        for g in 0..<size {
            let fg = Double(g) / denom
            for r in 0..<size {
                let fr = Double(r) / denom
                let outR = min(1.0, max(0.0, fr * 1.03))
                let outG = min(1.0, max(0.0, fg * 1.00))
                let outB = min(1.0, max(0.0, fb * 0.96))
                lines.append(String(format: "%.5f %.5f %.5f", outR, outG, outB))
            }
        }
    }
    try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    return url
}

private func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
    return sorted[idx]
}

private func measureTier(
    name: String,
    warmupFrames: Int = 15,
    timedFrames: Int = 90,
    budgetP95Ms: Double,
    renderFrame: (Int) -> Bool
) -> BenchmarkResult {
    for i in 0..<warmupFrames {
        autoreleasepool {
            _ = renderFrame(i)
        }
    }

    var samples: [Double] = []
    samples.reserveCapacity(timedFrames)
    var allSucceeded = true

    for i in 0..<timedFrames {
        let t0 = CACurrentMediaTime()
        let ok = autoreleasepool {
            renderFrame(warmupFrames + i)
        }
        let dtMs = (CACurrentMediaTime() - t0) * 1000.0
        if !ok { allSucceeded = false }
        samples.append(dtMs)
    }

    let sorted = samples.sorted()
    let mean = samples.reduce(0.0, +) / Double(max(1, samples.count))
    let p50 = percentile(sorted, 0.50)
    let p95 = percentile(sorted, 0.95)
    let p99 = percentile(sorted, 0.99)
    let passed = allSucceeded && p95 < budgetP95Ms

    return BenchmarkResult(
        name: name,
        meanMs: mean,
        p50Ms: p50,
        p95Ms: p95,
        p99Ms: p99,
        budgetP95Ms: budgetP95Ms,
        passed: passed
    )
}

@MainActor
private func runBenchmarkSuite() -> Never {
    let compositor = StudioCompositor()
    let size1080 = CGSize(width: 1920, height: 1080)
    let size4K = CGSize(width: 3840, height: 2160)
    let bgColor = RGBA(r: 0.05, g: 0.06, b: 0.08, a: 1.0)

    guard let pb1080 = makeSyntheticPixelBuffer(width: 1920, height: 1080),
          let pb4K = makeSyntheticPixelBuffer(width: 3840, height: 2160),
          let pbGreen1080 = makeSyntheticPixelBuffer(width: 1920, height: 1080, greenScreen: true) else {
        fputs("PRISMCAM_BENCHMARK_FAILED reason=\"Failed to allocate synthetic IOSurface CVPixelBuffers\"\n", stderr)
        Foundation.exit(1)
    }

    var peakFootprintMB = currentPhysFootprintMB()
    var results: [BenchmarkResult] = []

    // 1. tier1_metal_1080p
    let layer1080 = SceneLayer(
        name: "Cam 1080p",
        sourceID: UUID(),
        transform: LayerTransform(
            rect: .full,
            zoom: 1.15,
            cornerRadius: 12,
            borderWidth: 2,
            borderColor: .white
        ),
        color: ColorAdjustment(contrast: 1.08, saturation: 1.1)
    )
    let input1080 = [MetalFastCompositor.FastLayerInput(layer: layer1080, pixelBuffer: pb1080)]
    results.append(measureTier(name: "tier1_metal_1080p", budgetP95Ms: 8.0) { _ in
        compositor.fastMetal.renderSync(
            layers: input1080,
            backgroundColor: bgColor,
            overlayCGImage: nil,
            canvasSize: size1080
        ) != nil
    })
    peakFootprintMB = max(peakFootprintMB, currentPhysFootprintMB())

    // 2. tier1_metal_4k
    let layer4K = SceneLayer(
        name: "Cam 4K",
        sourceID: UUID(),
        transform: LayerTransform(rect: .full, zoom: 1.1),
        color: ColorAdjustment(contrast: 1.08, saturation: 1.1)
    )
    let input4K = [MetalFastCompositor.FastLayerInput(layer: layer4K, pixelBuffer: pb4K)]
    results.append(measureTier(name: "tier1_metal_4k", budgetP95Ms: 16.0) { _ in
        compositor.fastMetal.renderSync(
            layers: input4K,
            backgroundColor: bgColor,
            overlayCGImage: nil,
            canvasSize: size4K
        ) != nil
    })
    peakFootprintMB = max(peakFootprintMB, currentPhysFootprintMB())

    // 3. tier1_metal_chromakey_overlay
    var overlayStack = OverlayStack()
    overlayStack.lowerThird = LowerThirdConfig(
        enabled: true,
        title: "PrismCam Studio",
        subtitle: "Apple Silicon Metal TBDR",
        style: .minimalGlass
    )
    guard let lowerThirdCG = compositor.overlayRenderer.renderOverlaysCGImage(
        overlayStack,
        size: size1080,
        elapsedTime: 1.0
    ) else {
        fputs("PRISMCAM_BENCHMARK_FAILED reason=\"Failed to render Lower Third overlay CGImage\"\n", stderr)
        Foundation.exit(1)
    }

    let chromaLayer = SceneLayer(
        name: "Chroma Cam",
        sourceID: UUID(),
        chromaKey: ChromaKeyConfig(enabled: true)
    )
    let inputChroma = [MetalFastCompositor.FastLayerInput(layer: chromaLayer, pixelBuffer: pbGreen1080)]
    results.append(measureTier(name: "tier1_metal_chromakey_overlay", budgetP95Ms: 10.0) { _ in
        compositor.fastMetal.renderSync(
            layers: inputChroma,
            backgroundColor: bgColor,
            overlayCGImage: lowerThirdCG,
            canvasSize: size1080
        ) != nil
    })
    peakFootprintMB = max(peakFootprintMB, currentPhysFootprintMB())

    // 4. tier1_metal_3dlut_1080p (Hardware 3D texture .cube LUT inside Tier 1 Metal — zero CoreImage!)
    let lutURL: URL
    do {
        lutURL = try writeTemporaryCubeLUT(size: 17)
    } catch {
        fputs("PRISMCAM_BENCHMARK_FAILED reason=\"Failed to write temporary .cube LUT: \(error)\"\n", stderr)
        Foundation.exit(1)
    }
    defer {
        try? FileManager.default.removeItem(at: lutURL)
    }

    let lutLayer1080 = SceneLayer(
        name: "Cam 1080p 3D LUT",
        sourceID: UUID(),
        transform: LayerTransform(rect: .full, zoom: 1.05),
        color: ColorAdjustment(customLUTPath: lutURL.path, customLUTIntensity: 0.85)
    )
    let inputLUT1080 = [MetalFastCompositor.FastLayerInput(layer: lutLayer1080, pixelBuffer: pb1080)]
    results.append(measureTier(name: "tier1_metal_3dlut_1080p", budgetP95Ms: 8.0) { _ in
        compositor.fastMetal.renderSync(
            layers: inputLUT1080,
            backgroundColor: bgColor,
            overlayCGImage: nil,
            canvasSize: size1080
        ) != nil
    })

    // 4b. tier1_metal_nv12_4k (Native 4K bi-planar NV12 output — -62.5% IOSurface memory & bandwidth!)
    results.append(measureTier(name: "tier1_metal_nv12_4k", budgetP95Ms: 16.0) { _ in
        compositor.fastMetal.renderSync(
            layers: input4K,
            backgroundColor: bgColor,
            overlayCGImage: nil,
            canvasSize: size4K,
            outputFormat: .nv12VideoRange
        ) != nil
    })

    // 4c. tier1_metal_virtualbg_blur_1080p (Tier 1 FP16 Metal 1/4-res lossless blur + r8Unorm matte — zero CoreImage!)
    var benchMatteOpt: CVPixelBuffer?
    let benchMatteAttrs: [String: Any] = [
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:]
    ]
    CVPixelBufferCreate(kCFAllocatorDefault, 512, 384, kCVPixelFormatType_OneComponent8, benchMatteAttrs as CFDictionary, &benchMatteOpt)
    if let benchMatte = benchMatteOpt {
        CVPixelBufferLockBaseAddress(benchMatte, [])
        if let base = CVPixelBufferGetBaseAddress(benchMatte)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRow(benchMatte)
            for y in 0..<384 {
                for x in 0..<512 {
                    let dx = Double(x - 256) / 140.0
                    let dy = Double(y - 210) / 170.0
                    base[y * stride + x] = (dx * dx + dy * dy <= 1.0) ? 255 : 0
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(benchMatte, [])
        let vbgLayer = SceneLayer(name: "VBG Blur 1080p", sourceID: UUID())
        let vbgMatte = VirtualBackgroundProcessor.FastMatteInput(
            mattePixelBuffer: benchMatte,
            mode: .blur,
            blurRadius: 20.0,
            edgeFeather: 1.5
        )
        let inputVBG = [MetalFastCompositor.FastLayerInput(layer: vbgLayer, pixelBuffer: pb1080, virtualBGMatte: vbgMatte)]
        results.append(measureTier(name: "tier1_metal_vbg_blur_1080p", budgetP95Ms: 8.0) { _ in
            compositor.fastMetal.renderSync(
                layers: inputVBG,
                backgroundColor: bgColor,
                overlayCGImage: nil,
                canvasSize: size1080,
                outputFormat: .nv12VideoRange
            ) != nil
        })

        // 4c-2. tier1_metal_autotune_vbg_1080p (Auto-Tune sharpness + Studio Skin Smooth + Virtual BG blur — zero CoreImage!)
        var autoTuneLayer = SceneLayer(name: "Auto-Tune + VBG Blur 1080p", sourceID: UUID())
        autoTuneLayer.color.sharpness = 0.28
        autoTuneLayer.color.vignette = 0.2
        autoTuneLayer.faceTracking.faceEffect = .studioBeauty
        autoTuneLayer.faceTracking.beautyStrength = 0.18
        let benchFace = FaceTrackingProcessor.FastBeautyFace(
            centerX: 960,
            centerY: 500,
            halfWidth: 210,
            halfHeight: 260,
            angleRadians: 0,
            leftEyeX: 880,
            leftEyeY: 440,
            rightEyeX: 1040,
            rightEyeY: 440,
            eyeHalfWidth: 42,
            eyeHalfHeight: 24
        )
        let inputAutoTuneVBG = [
            MetalFastCompositor.FastLayerInput(
                layer: autoTuneLayer,
                pixelBuffer: pb1080,
                virtualBGMatte: vbgMatte,
                faceBeauty: FaceTrackingProcessor.FastBeautyInput(strength: 0.18, faces: [benchFace])
            )
        ]
        results.append(measureTier(name: "tier1_metal_autotune_vbg_1080p", budgetP95Ms: 10.0) { _ in
            compositor.fastMetal.renderSync(
                layers: inputAutoTuneVBG,
                backgroundColor: bgColor,
                overlayCGImage: nil,
                canvasSize: size1080,
                outputFormat: .nv12VideoRange
            ) != nil
        })
    }

    // 4d. tier1_metal_pip_shadow_1080p (OPT-02: Screen + PiP Bubble with analytical SDF drop shadow — zero CoreImage!)
    let pipShadowBG = SceneLayer(name: "Screen 1080p", sourceID: UUID(), transform: LayerTransform(rect: .full))
    let pipShadowFG = SceneLayer(
        name: "PiP Bubble Shadow",
        sourceID: UUID(),
        transform: LayerTransform(
            rect: NormalizedRect(x: 0.68, y: 0.64, width: 0.28, height: 0.28),
            cornerRadius: 20,
            borderWidth: 2,
            borderColor: .white,
            dropShadow: true
        )
    )
    let inputPiPShadow = [
        MetalFastCompositor.FastLayerInput(layer: pipShadowBG, pixelBuffer: pb1080),
        MetalFastCompositor.FastLayerInput(layer: pipShadowFG, pixelBuffer: pbGreen1080)
    ]
    results.append(measureTier(name: "tier1_metal_pip_shadow_1080p", budgetP95Ms: 8.0) { _ in
        compositor.fastMetal.renderSync(
            layers: inputPiPShadow,
            backgroundColor: bgColor,
            overlayCGImage: nil,
            canvasSize: size1080,
            outputFormat: .bgra32
        ) != nil
    })

    let tier1LazyCIInvariant = !compositor.isCIContextInitialized

    // 4b. tier1_studio_mode_overlay (alternating 1080p + 720p NV12 Studio Mode + zero-copy IOSurface animated overlay)
    var benchOverlays = OverlayStack()
    benchOverlays.clock.enabled = true
    benchOverlays.textItems = [
        TextOverlayItem(enabled: true, text: "PrismCam Studio Apple Silicon Benchmark Ticker", isScrollingTicker: true)
    ]
    let size720 = CGSize(width: 1280, height: 720)
    results.append(measureTier(name: "tier1_studio_mode_overlay", budgetP95Ms: 12.0) { idx in
        let ovPB = compositor.overlayRenderer.renderOverlaysPixelBuffer(
            benchOverlays,
            size: size1080,
            elapsedTime: Double(idx) / 60.0
        )
        let okProg = compositor.fastMetal.renderSync(
            layers: input1080,
            backgroundColor: bgColor,
            overlayCGImage: nil,
            overlayPixelBuffer: ovPB,
            canvasSize: size1080,
            outputFormat: .nv12VideoRange
        ) != nil
        let okPrev = compositor.fastMetal.renderSync(
            layers: input1080,
            backgroundColor: bgColor,
            overlayCGImage: nil,
            canvasSize: size720,
            outputFormat: .nv12VideoRange
        ) != nil
        return okProg && okPrev
    })

    let tier1OnlyFootprintMB = currentPhysFootprintMB()
    peakFootprintMB = max(peakFootprintMB, tier1OnlyFootprintMB)

    // 5. tier2_coreimage_lut_pip (explicit Tier 2 CoreImage PiP verification)

    compositor.configurePixelBufferPool(for: .fullHD1080)
    let srcMain = VideoSourceConfig(name: "Main Feed", kind: .webcam)
    let srcPiP = VideoSourceConfig(name: "PiP Feed", kind: .webcam)
    let ciMain = CIImage(cvPixelBuffer: pb1080)
    let ciPiP = CIImage(cvPixelBuffer: pbGreen1080)
    let sourceMap: [UUID: (VideoSourceConfig?, CIImage?)] = [
        srcMain.id: (srcMain, ciMain),
        srcPiP.id: (srcPiP, ciPiP)
    ]

    let pipPreset = ScenePreset(
        name: "Bench PiP LUT",
        layers: [
            SceneLayer(
                name: "Background Feed",
                sourceID: srcMain.id,
                transform: LayerTransform(rect: .full),
                color: ColorAdjustment(customLUTPath: lutURL.path, customLUTIntensity: 0.85)
            ),
            SceneLayer(
                name: "PiP Overlay",
                sourceID: srcPiP.id,
                transform: LayerTransform(
                    rect: NormalizedRect(x: 0.68, y: 0.64, width: 0.28, height: 0.28),
                    cornerRadius: 16,
                    borderWidth: 2,
                    borderColor: .white
                ),
                color: ColorAdjustment(customLUTPath: lutURL.path, customLUTIntensity: 0.85)
            )
        ]
    )

    results.append(measureTier(name: "tier2_coreimage_lut_pip", budgetP95Ms: 20.0) { idx in
        let composed = compositor.composePreset(
            pipPreset,
            globalLayers: [],
            sourceLookup: { id in sourceMap[id] ?? (nil, nil) },
            whiteboardStrokes: [:],
            canvasSize: size1080,
            elapsedTime: Double(idx) / 60.0
        )
        return compositor.renderToPixelBuffer(composed, size: size1080) != nil
    })
    peakFootprintMB = max(peakFootprintMB, currentPhysFootprintMB())

    // 5. Memory Stability Soak (soak_4k_240f)
    // Run a short warmup before taking baseline so one-time caches are settled
    for _ in 0..<10 {
        autoreleasepool {
            _ = compositor.fastMetal.renderSync(
                layers: input4K,
                backgroundColor: bgColor,
                overlayCGImage: nil,
                canvasSize: size4K
            )
        }
    }
    let baselineMB = currentPhysFootprintMB()
    var soakSucceeded = true
    for _ in 0..<240 {
        autoreleasepool {
            let pb = compositor.fastMetal.renderSync(
                layers: input4K,
                backgroundColor: bgColor,
                overlayCGImage: nil,
                canvasSize: size4K
            )
            if pb == nil { soakSucceeded = false }
        }
    }
    let afterSoakMB = currentPhysFootprintMB()
    peakFootprintMB = max(peakFootprintMB, afterSoakMB)
    let deltaMB = afterSoakMB - baselineMB
    let soakBudgetMB = 45.0
    let soakPassed = soakSucceeded && deltaMB < soakBudgetMB

    // Print aligned benchmark table
    print("PrismCam Studio Headless Benchmark — GPU: \(compositor.gpuName)")
    print(String(repeating: "-", count: 88))
    print(
        "Benchmark".padding(toLength: 32, withPad: " ", startingAt: 0) + " " +
        "Mean(ms)".padding(toLength: 8, withPad: " ", startingAt: 0) + " " +
        "p50(ms)".padding(toLength: 8, withPad: " ", startingAt: 0) + " " +
        "p95(ms)".padding(toLength: 8, withPad: " ", startingAt: 0) + " " +
        "p99(ms)".padding(toLength: 8, withPad: " ", startingAt: 0) + " " +
        "Budget".padding(toLength: 10, withPad: " ", startingAt: 0) + " " +
        "Status"
    )
    print(String(repeating: "-", count: 88))
    for r in results {
        let nameCol = r.name.padding(toLength: 32, withPad: " ", startingAt: 0)
        let statusCol = r.passed ? "PASS" : "FAIL"
        let line = String(
            format: "%@ %8.2f %8.2f %8.2f %8.2f %8.1fms %@",
            nameCol, r.meanMs, r.p50Ms, r.p95Ms, r.p99Ms, r.budgetP95Ms, statusCol
        )
        print(line)
    }
    print(String(repeating: "-", count: 88))
    let soakStatus = soakPassed ? "PASS" : "FAIL"
    print(String(
        format: "soak_4k_240f: baseline=%.2f MB  after=%.2f MB  delta=%+.2f MB  budget=<%.1f MB  [%@]",
        baselineMB, afterSoakMB, deltaMB, soakBudgetMB, soakStatus
    ))
    let lazyCIStatus = tier1LazyCIInvariant ? "PASS" : "FAIL"
    print(String(
        format: "lazy_cicontext_tier1: initialized=%@  tier1_footprint=%.2f MB  metallib=%@  cached_composite_tex=%d  [%@]",
        tier1LazyCIInvariant ? "false" : "true",
        tier1OnlyFootprintMB,
        compositor.fastMetal.isUsingPrecompiledMetallib ? "precompiled" : "source-fallback",
        compositor.fastMetal.cachedCompositeTextureCount,
        lazyCIStatus
    ))

    let allPassed = results.allSatisfy(\.passed) && soakPassed && tier1LazyCIInvariant
    if allPassed {
        print(String(
            format: "PRISMCAM_BENCHMARK_OK gpu=\"%@\" peak_footprint_mb=%.2f soak_delta_mb=%.2f",
            compositor.gpuName, peakFootprintMB, deltaMB
        ))
        fflush(stdout)
        Foundation.exit(0)
    } else {
        fputs(String(
            format: "PRISMCAM_BENCHMARK_FAILED gpu=\"%@\" peak_footprint_mb=%.2f soak_delta_mb=%.2f\n",
            compositor.gpuName, peakFootprintMB, deltaMB
        ), stderr)
        fflush(stderr)
        Foundation.exit(1)
    }
}

// MARK: - Native macOS Application Delegate

@MainActor
final class StudioAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var engine: StudioEngine?
    private var mainWindow: NSWindow?
    private var occlusionObserver: NSObjectProtocol?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var hasCompletedAsyncShutdown: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        let studioEngine = StudioEngine(loadSavedProject: true)
        self.engine = studioEngine

        buildMainMenu()

        let rootView = StudioRootView(engine: studioEngine)
        let hostingView = NSHostingView(rootView: rootView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1460, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PrismCam Studio"
        window.minSize = NSSize(width: 1120, height: 680)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentView = hostingView
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.mainWindow = window

        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak studioEngine, weak window] _ in
            guard let studioEngine, let window else { return }
            let visible = window.occlusionState.contains(.visible) && !window.isMiniaturized
            Task { @MainActor in
                studioEngine.setMainWindowVisible(visible)
            }
        }

        studioEngine.startEngine()
        setupStatusBarItem()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Keeps live virtual-camera calls & recordings alive in the menu bar when the user closes the main window (`NEW-02`).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let engine else { return true }
        let extViewers = engine.virtualCamera.externalViewerStatus.count
        let hasLiveConsumer = engine.isRecording || engine.isStreaming || extViewers > 0
        if hasLiveConsumer {
            engine.setMainWindowVisible(false)
            return false
        }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindowAction()
        }
        return true
    }

    /// Defers quit cleanly while finalizing an active recording or draining RTMP streams (`FIX-03`),
    /// bounded by a 10-second safety deadline so a wedged writer can never block macOS quit forever.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine, !hasCompletedAsyncShutdown else { return .terminateNow }
        if engine.isRecording || engine.isFinalizingRecording || engine.isStreaming {
            var didReply = false
            let replyOnce: @MainActor () -> Void = { [weak self] in
                guard !didReply else { return }
                didReply = true
                self?.hasCompletedAsyncShutdown = true
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            Task { @MainActor in
                await engine.shutdownAsync()
                replyOnce()
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                replyOnce()
            }
            return .terminateLater
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        if !hasCompletedAsyncShutdown {
            engine?.shutdown()
            hasCompletedAsyncShutdown = true
        }
    }

    // MARK: - Menu Bar Quick Control (NEW-02)

    private func setupStatusBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "video.fill", accessibilityDescription: "PrismCam Studio")
            button.toolTip = "PrismCam Studio Quick Control"
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.statusItem = item
        self.statusMenu = menu
        rebuildStatusBarMenu()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusMenu {
            rebuildStatusBarMenu()
        }
    }

    private func rebuildStatusBarMenu() {
        guard let menu = statusMenu else { return }
        menu.removeAllItems()
        guard let engine else { return }

        let vcamLabel = engine.telemetry.virtualCameraViewerStatus.shortLabel
        let statusTitle: String
        if engine.isPrivacyHoldActive {
            statusTitle = "Status: Privacy Hold Active"
        } else if engine.isRecording {
            statusTitle = "Status: Recording · Camera \(vcamLabel)"
        } else {
            statusTitle = "Virtual Camera: \(vcamLabel)"
        }
        let statusRow = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusRow.isEnabled = false
        menu.addItem(statusRow)
        menu.addItem(NSMenuItem.separator())

        let camItem = NSMenuItem(title: "Return to Camera", action: #selector(returnToCameraAction), keyEquivalent: "")
        camItem.target = self
        menu.addItem(camItem)

        let presentItem = NSMenuItem(title: "Present Screen (Bubble)", action: #selector(presentScreenAction), keyEquivalent: "")
        presentItem.target = self
        menu.addItem(presentItem)

        let holdTitle = engine.isPrivacyHoldActive
            ? "Resume \(engine.currentHoldResumeDestinationLabel) (End Hold)"
            : "Privacy Hold (Back Shortly)"
        let holdItem = NSMenuItem(title: holdTitle, action: #selector(togglePrivacyHoldAction), keyEquivalent: "")
        holdItem.target = self
        menu.addItem(holdItem)

        let recTitle = engine.isRecording ? "Stop Recording" : "Start Recording"
        let recItem = NSMenuItem(title: recTitle, action: #selector(toggleRecordingAction), keyEquivalent: "")
        recItem.target = self
        menu.addItem(recItem)

        menu.addItem(NSMenuItem.separator())

        let showItem = NSMenuItem(title: "Show PrismCam Studio", action: #selector(showMainWindowAction), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let quitItem = NSMenuItem(title: "Quit PrismCam Studio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        if let button = statusItem?.button {
            let symbolName: String
            if engine.isPrivacyHoldActive {
                symbolName = "eye.slash.fill"
            } else if engine.isRecording {
                symbolName = "record.circle.fill"
            } else {
                symbolName = "video.fill"
            }
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "PrismCam Studio")
        }
    }

    @objc private func showMainWindowAction() {
        guard let window = mainWindow else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        engine?.setMainWindowVisible(true)
    }

    @objc private func returnToCameraAction() {
        engine?.returnToCameraScene()
        rebuildStatusBarMenu()
    }

    @objc private func presentScreenAction() {
        engine?.shareScreenWithPresenterBubble()
        rebuildStatusBarMenu()
    }

    @objc private func togglePrivacyHoldAction() {
        engine?.togglePrivacyHold()
        rebuildStatusBarMenu()
    }

    @objc private func toggleRecordingAction() {
        engine?.toggleRecording()
        rebuildStatusBarMenu()
    }

    // MARK: - Menu Bar Actions

    @objc private func saveWorkspaceAction() {
        engine?.saveProjectQuietly()
        engine?.notify("Workspace saved.")
    }

    @objc private func newPresetAction() {
        engine?.addPreset()
    }

    @objc private func toggleStudioModeAction() {
        engine?.project.studioModeEnabled.toggle()
    }

    @objc private func toggleCleanFeedAction() {
        guard let engine else { return }
        engine.toggleCleanFeedWindow {
            CleanFeedPopoutView(engine: engine)
        }
    }

    @objc private func takeSnapshotAction() {
        engine?.takeSnapshot()
    }

    @objc private func checkForUpdatesAction() {
        guard let engine else { return }
        Task<Void, Never> { @MainActor in
            await engine.checkForUpdates(userInitiated: true)
        }
    }

    // MARK: - Native Menu Bar Construction

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About PrismCam Studio", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        let checkUpdatesItem = appMenu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdatesAction), keyEquivalent: "")
        checkUpdatesItem.target = self
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Hide PrismCam Studio", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit PrismCam Studio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File Menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let newPreset = fileMenu.addItem(withTitle: "New Preset", action: #selector(newPresetAction), keyEquivalent: "n")
        newPreset.target = self
        let saveWorkspace = fileMenu.addItem(withTitle: "Save Workspace", action: #selector(saveWorkspaceAction), keyEquivalent: "s")
        saveWorkspace.target = self
        fileMenu.addItem(NSMenuItem.separator())
        let snapshotItem = fileMenu.addItem(withTitle: "Take Snapshot", action: #selector(takeSnapshotAction), keyEquivalent: "")
        snapshotItem.target = self
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit Menu (enables standard clipboard & selection shortcuts in SwiftUI TextFields)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // View Menu
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let studioMode = viewMenu.addItem(withTitle: "Toggle Studio Dual-View", action: #selector(toggleStudioModeAction), keyEquivalent: "d")
        studioMode.keyEquivalentModifierMask = [.command, .option]
        studioMode.target = self
        let cleanFeed = viewMenu.addItem(withTitle: "Toggle Clean Feed Window", action: #selector(toggleCleanFeedAction), keyEquivalent: "f")
        cleanFeed.keyEquivalentModifierMask = [.command, .option]
        cleanFeed.target = self
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }
}

// MARK: - Executable Entry Point

if CommandLine.arguments.contains("--mcp-bridge") {
    var mcpPort: UInt16 = LocalMCPServer.defaultPort
    if let idx = CommandLine.arguments.firstIndex(of: "--mcp-port"),
       idx + 1 < CommandLine.arguments.count,
       let parsed = UInt16(CommandLine.arguments[idx + 1]),
       parsed >= 1024 {
        mcpPort = parsed
    }
    LocalMCPServer.runStdioBridge(port: mcpPort)
} else if CommandLine.arguments.contains("--smoke-test") {
    MainActor.assumeIsolated {
        runSmokeTest()
    }
} else if CommandLine.arguments.contains("--benchmark") {
    MainActor.assumeIsolated {
        runBenchmarkSuite()
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = StudioAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
