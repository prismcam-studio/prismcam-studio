import Foundation
import CoreImage
import CoreGraphics
import PrismCamCore

/// GPU-accelerated color grading & cinematic filter preset processor using Core Image.
public final class ColorAndEffectsProcessor {
    private struct CachedCubeLUT {
        let modificationDate: Date?
        let dimension: Int
        let data: Data
    }

    private static let lutCacheLock = NSLock()
    private static var lutCache: [String: CachedCubeLUT] = [:]
    private static var lutCacheOrder: [String] = []
    private static let maxCachedLUTs = 16
    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    public init() {}

    /// Applies full `ColorAdjustment` controls and any selected `VideoFilterPreset`.
    public func apply(to image: CIImage, config: ColorAdjustment) -> CIImage {
        guard !config.isIdentity else { return image }
        let extent = image.extent
        guard !extent.isEmpty, extent.width.isFinite, extent.height.isFinite else { return image }

        var current = image

        // 1. Exposure
        if abs(config.exposure) > 0.001, let filter = CIFilter(name: "CIExposureAdjust") {
            filter.setValue(current, forKey: kCIInputImageKey)
            filter.setValue(Float(min(max(config.exposure, -4.0), 4.0)), forKey: kCIInputEVKey)
            if let out = filter.outputImage { current = out }
        }

        // 2. White Balance Temperature & Tint
        if abs(config.temperature) > 0.001 || abs(config.tint) > 0.001,
           let filter = CIFilter(name: "CITemperatureAndTint") {
            let tempShift = min(max(config.temperature, -1.0), 1.0) * 2600.0
            let tintShift = min(max(config.tint, -1.0), 1.0) * 90.0
            filter.setValue(current, forKey: kCIInputImageKey)
            // Shifting neutral higher than 6500K warms the image; lower cools it
            filter.setValue(CIVector(x: CGFloat(6500.0 + tempShift), y: CGFloat(-tintShift)), forKey: "inputNeutral")
            filter.setValue(CIVector(x: 6500.0, y: 0.0), forKey: "inputTargetNeutral")
            if let out = filter.outputImage { current = out }
        }

        // 3. Brightness, Contrast, Saturation
        if abs(config.brightness) > 0.001 ||
            abs(config.contrast - 1.0) > 0.001 ||
            abs(config.saturation - 1.0) > 0.001,
           let filter = CIFilter(name: "CIColorControls") {
            filter.setValue(current, forKey: kCIInputImageKey)
            filter.setValue(Float(min(max(config.brightness, -1.0), 1.0)), forKey: kCIInputBrightnessKey)
            filter.setValue(Float(min(max(config.contrast, 0.1), 3.0)), forKey: kCIInputContrastKey)
            filter.setValue(Float(min(max(config.saturation, 0.0), 3.0)), forKey: kCIInputSaturationKey)
            if let out = filter.outputImage { current = out }
        }

        // 4. Gamma
        if abs(config.gamma - 1.0) > 0.001, let filter = CIFilter(name: "CIGammaAdjust") {
            let clampedGamma = min(max(config.gamma, 0.25), 3.0)
            // Inverse power so raising Gamma lifts midtones intuitively
            filter.setValue(current, forKey: kCIInputImageKey)
            filter.setValue(Float(1.0 / clampedGamma), forKey: "inputPower")
            if let out = filter.outputImage { current = out }
        }

        // 5. Luminance Sharpening
        if config.sharpness > 0.001, let filter = CIFilter(name: "CISharpenLuminance") {
            filter.setValue(current.clampedToExtent(), forKey: kCIInputImageKey)
            filter.setValue(Float(min(max(config.sharpness, 0.0), 2.5)), forKey: kCIInputSharpnessKey)
            filter.setValue(Float(1.6), forKey: kCIInputRadiusKey)
            if let out = filter.outputImage { current = out.cropped(to: extent) }
        }

        // 6. Vignette
        if config.vignette > 0.001, let filter = CIFilter(name: "CIVignette") {
            filter.setValue(current, forKey: kCIInputImageKey)
            filter.setValue(Float(min(max(config.vignette, 0.0), 2.5)), forKey: kCIInputIntensityKey)
            filter.setValue(Float(1.5), forKey: kCIInputRadiusKey)
            if let out = filter.outputImage { current = out.cropped(to: extent) }
        }

        // 7. Cinematic Video Filter Preset
        if config.filterPreset != .none {
            current = applyPreset(config.filterPreset, to: current, extent: extent)
        }

        // 8. Custom .cube 3D LUT
        if config.hasCustomLUT, let lutPath = config.customLUTPath {
            current = applyCustomLUT(atPath: lutPath, intensity: config.customLUTIntensity, to: current, extent: extent)
        }

        return current.cropped(to: extent)
    }

    // MARK: - All 11 VideoFilterPreset Looks

    public func applyPreset(_ preset: VideoFilterPreset, to image: CIImage, extent: CGRect? = nil) -> CIImage {
        let bounds = extent ?? image.extent
        switch preset {
        case .none:
            return image

        case .studioClean:
            var out = image
            out = applyTemperature(out, neutralKelvin: 6750, tint: -4)
            out = applyColorControls(out, brightness: 0.015, contrast: 1.07, saturation: 1.06)
            out = applyVibrance(out, amount: 0.16)
            out = applySharpen(out, sharpness: 0.35, radius: 1.4, extent: bounds)
            return out

        case .warmCinema:
            var out = image
            out = applyTemperature(out, neutralKelvin: 7550, tint: -8)
            out = applyToneCurve(
                out,
                p0: CGPoint(x: 0.0, y: 0.03),
                p1: CGPoint(x: 0.25, y: 0.21),
                p2: CGPoint(x: 0.50, y: 0.52),
                p3: CGPoint(x: 0.75, y: 0.79),
                p4: CGPoint(x: 1.0, y: 0.97)
            )
            out = applyColorControls(out, brightness: 0.0, contrast: 1.10, saturation: 1.08)
            out = applyVignette(out, intensity: 0.45, radius: 1.6, extent: bounds)
            return out

        case .tealOrange:
            var out = image
            // Split-tone grade: push shadows toward cool teal, highlights toward warm amber
            if let matrix = CIFilter(name: "CIColorMatrix") {
                matrix.setValue(out, forKey: kCIInputImageKey)
                matrix.setValue(CIVector(x: 1.12, y: 0.04, z: -0.04, w: 0), forKey: "inputRVector")
                matrix.setValue(CIVector(x: 0.00, y: 1.02, z: 0.04, w: 0), forKey: "inputGVector")
                matrix.setValue(CIVector(x: -0.06, y: 0.06, z: 1.08, w: 0), forKey: "inputBVector")
                matrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
                matrix.setValue(CIVector(x: -0.03, y: 0.015, z: 0.045, w: 0), forKey: "inputBiasVector")
                if let mOut = matrix.outputImage { out = mOut }
            }
            out = applyColorControls(out, brightness: 0.0, contrast: 1.14, saturation: 1.18)
            out = applyVibrance(out, amount: 0.25)
            out = applyVignette(out, intensity: 0.35, radius: 1.7, extent: bounds)
            return out

        case .noirBW:
            var out = image
            if let noir = CIFilter(name: "CIPhotoEffectNoir") {
                noir.setValue(out, forKey: kCIInputImageKey)
                if let nOut = noir.outputImage { out = nOut }
            } else {
                out = applyColorControls(out, brightness: 0, contrast: 1.2, saturation: 0)
            }
            out = applyColorControls(out, brightness: -0.02, contrast: 1.14, saturation: 0.0)
            out = applyVignette(out, intensity: 0.65, radius: 1.45, extent: bounds)
            return out

        case .vintageFilm:
            var out = image
            if let fade = CIFilter(name: "CIPhotoEffectFade") {
                fade.setValue(out, forKey: kCIInputImageKey)
                if let fOut = fade.outputImage { out = fOut }
            }
            out = applyTemperature(out, neutralKelvin: 7350, tint: 8)
            out = applyToneCurve(
                out,
                p0: CGPoint(x: 0.0, y: 0.06),
                p1: CGPoint(x: 0.25, y: 0.25),
                p2: CGPoint(x: 0.50, y: 0.51),
                p3: CGPoint(x: 0.75, y: 0.74),
                p4: CGPoint(x: 1.0, y: 0.94)
            )
            out = applyVignette(out, intensity: 0.55, radius: 1.5, extent: bounds)
            return out

        case .crispDaylight:
            var out = image
            if let exp = CIFilter(name: "CIExposureAdjust") {
                exp.setValue(out, forKey: kCIInputImageKey)
                exp.setValue(Float(0.22), forKey: kCIInputEVKey)
                if let eOut = exp.outputImage { out = eOut }
            }
            out = applyTemperature(out, neutralKelvin: 5950, tint: -4)
            out = applyColorControls(out, brightness: 0.01, contrast: 1.08, saturation: 1.10)
            out = applyVibrance(out, amount: 0.28)
            out = applySharpen(out, sharpness: 0.45, radius: 1.5, extent: bounds)
            return out

        case .cyberpunk:
            var out = image
            // Neon cyan-magenta push with luminous highlight bloom
            if let matrix = CIFilter(name: "CIColorMatrix") {
                matrix.setValue(out, forKey: kCIInputImageKey)
                matrix.setValue(CIVector(x: 1.14, y: -0.05, z: 0.14, w: 0), forKey: "inputRVector")
                matrix.setValue(CIVector(x: -0.04, y: 0.96, z: 0.12, w: 0), forKey: "inputGVector")
                matrix.setValue(CIVector(x: 0.10, y: 0.06, z: 1.24, w: 0), forKey: "inputBVector")
                matrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
                matrix.setValue(CIVector(x: 0.02, y: -0.02, z: 0.06, w: 0), forKey: "inputBiasVector")
                if let mOut = matrix.outputImage { out = mOut }
            }
            out = applyColorControls(out, brightness: -0.02, contrast: 1.22, saturation: 1.42)
            if let bloom = CIFilter(name: "CIBloom") {
                bloom.setValue(out.clampedToExtent(), forKey: kCIInputImageKey)
                bloom.setValue(Float(9.0), forKey: kCIInputRadiusKey)
                bloom.setValue(Float(0.38), forKey: kCIInputIntensityKey)
                if let bOut = bloom.outputImage {
                    out = bOut.cropped(to: bounds)
                }
            }
            out = applyVignette(out, intensity: 0.45, radius: 1.5, extent: bounds)
            return out

        case .softGlow:
            var out = image
            out = applyTemperature(out, neutralKelvin: 6850, tint: -5)
            if let bloom = CIFilter(name: "CIBloom") {
                bloom.setValue(out.clampedToExtent(), forKey: kCIInputImageKey)
                bloom.setValue(Float(15.0), forKey: kCIInputRadiusKey)
                bloom.setValue(Float(0.45), forKey: kCIInputIntensityKey)
                if let bOut = bloom.outputImage {
                    out = bOut.cropped(to: bounds)
                }
            }
            out = applyColorControls(out, brightness: 0.02, contrast: 0.96, saturation: 1.05)
            return out

        case .comicSketch:
            guard let comic = CIFilter(name: "CIComicEffect") else { return image }
            comic.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
            guard let comicOut = comic.outputImage?.cropped(to: bounds) else { return image }
            // Preserve input alpha mask if layer had chroma key / virtual background removal
            if let sourceIn = CIFilter(name: "CISourceInCompositing") {
                sourceIn.setValue(comicOut, forKey: kCIInputImageKey)
                sourceIn.setValue(image, forKey: kCIInputBackgroundImageKey)
                return sourceIn.outputImage?.cropped(to: bounds) ?? comicOut
            }
            return comicOut

        case .pixelate:
            guard let pix = CIFilter(name: "CIPixellate") else { return image }
            let scale = max(8.0, min(bounds.width, bounds.height) / 56.0)
            pix.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
            pix.setValue(Float(scale), forKey: kCIInputScaleKey)
            pix.setValue(CIVector(x: bounds.midX, y: bounds.midY), forKey: kCIInputCenterKey)
            return pix.outputImage?.cropped(to: bounds) ?? image
        }
    }

    // MARK: - Filter Building Blocks

    private func applyColorControls(_ image: CIImage, brightness: Double, contrast: Double, saturation: Double) -> CIImage {
        guard let filter = CIFilter(name: "CIColorControls") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(Float(brightness), forKey: kCIInputBrightnessKey)
        filter.setValue(Float(contrast), forKey: kCIInputContrastKey)
        filter.setValue(Float(saturation), forKey: kCIInputSaturationKey)
        return filter.outputImage ?? image
    }

    private func applyTemperature(_ image: CIImage, neutralKelvin: Double, tint: Double) -> CIImage {
        guard let filter = CIFilter(name: "CITemperatureAndTint") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(CIVector(x: CGFloat(neutralKelvin), y: CGFloat(tint)), forKey: "inputNeutral")
        filter.setValue(CIVector(x: 6500.0, y: 0.0), forKey: "inputTargetNeutral")
        return filter.outputImage ?? image
    }

    private func applyVibrance(_ image: CIImage, amount: Double) -> CIImage {
        guard let filter = CIFilter(name: "CIVibrance") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(Float(amount), forKey: "inputAmount")
        return filter.outputImage ?? image
    }

    private func applySharpen(_ image: CIImage, sharpness: Double, radius: Double, extent: CGRect) -> CIImage {
        guard let filter = CIFilter(name: "CISharpenLuminance") else { return image }
        filter.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(Float(sharpness), forKey: kCIInputSharpnessKey)
        filter.setValue(Float(radius), forKey: kCIInputRadiusKey)
        return filter.outputImage?.cropped(to: extent) ?? image
    }

    private func applyVignette(_ image: CIImage, intensity: Double, radius: Double, extent: CGRect) -> CIImage {
        guard let filter = CIFilter(name: "CIVignette") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(Float(intensity), forKey: kCIInputIntensityKey)
        filter.setValue(Float(radius), forKey: kCIInputRadiusKey)
        return filter.outputImage?.cropped(to: extent) ?? image
    }

    private func applyToneCurve(
        _ image: CIImage,
        p0: CGPoint,
        p1: CGPoint,
        p2: CGPoint,
        p3: CGPoint,
        p4: CGPoint
    ) -> CIImage {
        guard let filter = CIFilter(name: "CIToneCurve") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgPoint: p0), forKey: "inputPoint0")
        filter.setValue(CIVector(cgPoint: p1), forKey: "inputPoint1")
        filter.setValue(CIVector(cgPoint: p2), forKey: "inputPoint2")
        filter.setValue(CIVector(cgPoint: p3), forKey: "inputPoint3")
        filter.setValue(CIVector(cgPoint: p4), forKey: "inputPoint4")
        return filter.outputImage ?? image
    }

    // MARK: - Custom .cube 3D LUT Parsing, Caching & GPU Application

    /// Parses an Adobe/DaVinci `.cube` 3D LUT file into `CIColorCubeWithColorSpace`-ready
    /// RGBA Float32 cube data (Red varies fastest, then Green, then Blue).
    /// Supports `LUT_3D_SIZE` from `2` to `65`, automatically resampling `65` down to `64`
    /// (Core Image's maximum supported cube dimension) via trilinear interpolation.
    public static func parseCubeLUT(contents: String) -> (dimension: Int, data: Data)? {
        var dimension: Int?
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var rgbValues: [Float] = []

        for rawLine in contents.components(separatedBy: .newlines) {
            // Strip # comments and trim whitespace
            let uncommented: Substring
            if let hashIndex = rawLine.firstIndex(of: "#") {
                uncommented = rawLine[..<hashIndex]
            } else {
                uncommented = rawLine[...]
            }
            let line = uncommented.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            let tokens = line.split(whereSeparator: { $0.isWhitespace })
            guard !tokens.isEmpty else { continue }

            let head = tokens[0]
            if head == "LUT_3D_SIZE" {
                guard tokens.count >= 2, let n = Int(tokens[1]), n >= 2, n <= 65 else {
                    return nil
                }
                dimension = n
                rgbValues.reserveCapacity(n * n * n * 3)
                continue
            } else if head == "LUT_1D_SIZE" {
                // Only 3D LUTs are supported
                return nil
            } else if head == "DOMAIN_MIN" {
                if tokens.count >= 4,
                   let r = Float(tokens[1]), let g = Float(tokens[2]), let b = Float(tokens[3]),
                   r.isFinite, g.isFinite, b.isFinite {
                    domainMin = SIMD3<Float>(r, g, b)
                }
                continue
            } else if head == "DOMAIN_MAX" {
                if tokens.count >= 4,
                   let r = Float(tokens[1]), let g = Float(tokens[2]), let b = Float(tokens[3]),
                   r.isFinite, g.isFinite, b.isFinite {
                    domainMax = SIMD3<Float>(r, g, b)
                }
                continue
            } else if head.first?.isLetter == true {
                // Skip metadata keywords such as TITLE, LUT_1D_INPUT_RANGE, etc.
                continue
            }

            // Data line: R G B
            guard tokens.count >= 3,
                  let r = Float(tokens[0]), let g = Float(tokens[1]), let b = Float(tokens[2]),
                  r.isFinite, g.isFinite, b.isFinite else {
                return nil
            }
            rgbValues.append(r)
            rgbValues.append(g)
            rgbValues.append(b)
        }

        guard let n = dimension else { return nil }
        let expectedCount = n * n * n
        guard rgbValues.count == expectedCount * 3 else { return nil }

        // Normalize output values if a non-standard domain range was declared
        let domainSpan = domainMax - domainMin
        let hasCustomDomain =
            abs(domainMin.x) > 1e-5 || abs(domainMin.y) > 1e-5 || abs(domainMin.z) > 1e-5 ||
            abs(domainMax.x - 1) > 1e-5 || abs(domainMax.y - 1) > 1e-5 || abs(domainMax.z - 1) > 1e-5
        if hasCustomDomain && domainSpan.x > 1e-5 && domainSpan.y > 1e-5 && domainSpan.z > 1e-5 {
            for i in stride(from: 0, to: rgbValues.count, by: 3) {
                rgbValues[i]     = min(max((rgbValues[i]     - domainMin.x) / domainSpan.x, 0), 1)
                rgbValues[i + 1] = min(max((rgbValues[i + 1] - domainMin.y) / domainSpan.y, 0), 1)
                rgbValues[i + 2] = min(max((rgbValues[i + 2] - domainMin.z) / domainSpan.z, 0), 1)
            }
        }

        // Core Image CIColorCubeWithColorSpace max dimension on macOS is 64.
        // Trilinearly resample 65x65x65 DaVinci Resolve LUTs down to 64x64x64.
        if n == 65 {
            let targetN = 64
            let targetCount = targetN * targetN * targetN
            var rgba = [Float](repeating: 1.0, count: targetCount * 4)
            let scale = Float(n - 1) / Float(targetN - 1)

            @inline(__always)
            func sample(_ ri: Int, _ gi: Int, _ bi: Int) -> SIMD3<Float> {
                let idx = (ri + gi * n + bi * n * n) * 3
                return SIMD3<Float>(rgbValues[idx], rgbValues[idx + 1], rgbValues[idx + 2])
            }

            for b in 0..<targetN {
                let fbCoord = Float(b) * scale
                let b0 = min(Int(fbCoord), n - 2)
                let b1 = b0 + 1
                let fb = fbCoord - Float(b0)

                for g in 0..<targetN {
                    let fgCoord = Float(g) * scale
                    let g0 = min(Int(fgCoord), n - 2)
                    let g1 = g0 + 1
                    let fg = fgCoord - Float(g0)

                    for r in 0..<targetN {
                        let frCoord = Float(r) * scale
                        let r0 = min(Int(frCoord), n - 2)
                        let r1 = r0 + 1
                        let fr = frCoord - Float(r0)

                        let c000 = sample(r0, g0, b0)
                        let c100 = sample(r1, g0, b0)
                        let c010 = sample(r0, g1, b0)
                        let c110 = sample(r1, g1, b0)
                        let c001 = sample(r0, g0, b1)
                        let c101 = sample(r1, g0, b1)
                        let c011 = sample(r0, g1, b1)
                        let c111 = sample(r1, g1, b1)

                        let c00 = c000 + (c100 - c000) * fr
                        let c10 = c010 + (c110 - c010) * fr
                        let c01 = c001 + (c101 - c001) * fr
                        let c11 = c011 + (c111 - c011) * fr

                        let c0 = c00 + (c10 - c00) * fg
                        let c1 = c01 + (c11 - c01) * fg

                        let c = c0 + (c1 - c0) * fb
                        let outIdx = (r + g * targetN + b * targetN * targetN) * 4
                        rgba[outIdx]     = c.x
                        rgba[outIdx + 1] = c.y
                        rgba[outIdx + 2] = c.z
                        rgba[outIdx + 3] = 1.0
                    }
                }
            }

            let data = rgba.withUnsafeBytes { Data($0) }
            return (dimension: targetN, data: data)
        }

        var rgba = [Float](repeating: 1.0, count: expectedCount * 4)
        for i in 0..<expectedCount {
            let src = i * 3
            let dst = i * 4
            rgba[dst]     = rgbValues[src]
            rgba[dst + 1] = rgbValues[src + 1]
            rgba[dst + 2] = rgbValues[src + 2]
            rgba[dst + 3] = 1.0
        }
        let data = rgba.withUnsafeBytes { Data($0) }
        return (dimension: n, data: data)
    }

    /// Thread-safe, modification-date-aware 16-entry cached `.cube` 3D LUT loader shared by
    /// CoreImage (`ColorAndEffectsProcessor`) and Tier 1 Metal (`MetalFastCompositor`).
    public static func loadCubeLUT(path: String) -> (dimension: Int, data: Data)? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let attrs = try? FileManager.default.attributesOfItem(atPath: trimmed)
        let modDate = attrs?[.modificationDate] as? Date

        lutCacheLock.lock()
        if let cached = lutCache[trimmed], cached.modificationDate == modDate {
            lutCacheOrder.removeAll { $0 == trimmed }
            lutCacheOrder.append(trimmed)
            lutCacheLock.unlock()
            return (cached.dimension, cached.data)
        }
        lutCacheLock.unlock()

        let url = URL(fileURLWithPath: trimmed)
        guard let contents = (try? String(contentsOf: url, encoding: .utf8))
            ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else {
            return nil
        }
        guard let parsed = parseCubeLUT(contents: contents) else {
            return nil
        }

        lutCacheLock.lock()
        lutCache[trimmed] = CachedCubeLUT(
            modificationDate: modDate,
            dimension: parsed.dimension,
            data: parsed.data
        )
        lutCacheOrder.removeAll { $0 == trimmed }
        lutCacheOrder.append(trimmed)
        if lutCacheOrder.count > maxCachedLUTs, let oldest = lutCacheOrder.first {
            lutCacheOrder.removeFirst()
            lutCache.removeValue(forKey: oldest)
        }
        lutCacheLock.unlock()

        return parsed
    }

    private func applyCustomLUT(atPath path: String, intensity: Double, to image: CIImage, extent: CGRect) -> CIImage {
        let clampedIntensity = min(max(intensity, 0.0), 1.0)
        guard clampedIntensity > 0.001,
              let cube = Self.loadCubeLUT(path: path),
              let filter = CIFilter(name: "CIColorCubeWithColorSpace") else {
            return image
        }

        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(cube.dimension, forKey: "inputCubeDimension")
        filter.setValue(cube.data as NSData, forKey: "inputCubeData")
        filter.setValue(Self.srgbColorSpace, forKey: "inputColorSpace")

        guard let lutOut = filter.outputImage?.cropped(to: extent) else {
            return image
        }

        if clampedIntensity < 0.999, let dissolve = CIFilter(name: "CIDissolveTransition") {
            dissolve.setValue(image, forKey: kCIInputImageKey)
            dissolve.setValue(lutOut, forKey: kCIInputTargetImageKey)
            dissolve.setValue(Float(clampedIntensity), forKey: kCIInputTimeKey)
            if let blended = dissolve.outputImage {
                return blended.cropped(to: extent)
            }
        }

        return lutOut
    }
}
