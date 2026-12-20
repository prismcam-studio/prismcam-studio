import Foundation
import CoreVideo
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: - AI Studio Director Goals, Providers & Strictly Clamped Visual Recipe

public enum AIStudioGoal: String, Codable, CaseIterable, Identifiable, Sendable {
    case naturalStudio = "Natural Studio Call"
    case crispPresentation = "Crisp Presentation"
    case warmCinematic = "Warm Cinematic"
    case lowLightRescue = "Low-Light Rescue"

    public var id: String { rawValue }

    public var promptDescription: String {
        switch self {
        case .naturalStudio:
            return "Natural, flattering, true-to-life studio webcam look with balanced skin tones, clean exposure, and subtle depth."
        case .crispPresentation:
            return "Bright, crisp, energetic executive presentation look with clear facial visibility, neutral white balance, and gentle sharpness."
        case .warmCinematic:
            return "Warm, rich podcast/cinema look with soft highlight rolloff, subtle warmth, gentle vignette, and studio depth."
        case .lowLightRescue:
            return "Recover a dark or uneven low-light room cleanly by lifting face shadows and exposure without blowing out highlights or oversaturating noise."
        }
    }
}

public enum AIProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case ollama = "Ollama (Local)"
    case lmStudio = "LM Studio / MLX (Local)"
    case anthropic = "Anthropic Claude API"
    case openai = "OpenAI API"
    case gemini = "Google Gemini API"
    case customOpenAI = "Custom OpenAI-Compatible"

    public var id: String { rawValue }

    public var isLocal: Bool {
        self == .ollama || self == .lmStudio
    }

    public var defaultEndpointURL: String {
        switch self {
        case .ollama: return "http://127.0.0.1:11434"
        case .lmStudio: return "http://127.0.0.1:1234/v1"
        case .anthropic: return "https://api.anthropic.com/v1/messages"
        case .openai: return "https://api.openai.com/v1/chat/completions"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/models"
        case .customOpenAI: return "https://openrouter.ai/api/v1/chat/completions"
        }
    }

    public var defaultModel: String {
        switch self {
        case .ollama: return "llama3.2-vision"
        case .lmStudio: return "local-vision-model"
        case .anthropic: return "claude-sonnet-4-20250514"
        case .openai: return "gpt-4o"
        case .gemini: return "gemini-2.5-flash"
        case .customOpenAI: return "anthropic/claude-sonnet-4"
        }
    }

    public var keychainAccount: String {
        "ai-provider-api-key-\(rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))"
    }
}

/// Strictly bounded, data-only visual & camera look recipe produced by either On-Device Face-Aware Auto-Tune,
/// Direct Vision AI, or a connected Local MCP AI Director (Claude Desktop / Cursor / Antigravity).
/// Cannot ever touch network settings, RTMP keys, recording paths, URLs, or hotkeys.
public struct AIStudioLookRecipe: Codable, Equatable, Sendable {
    public var exposure: Double?
    public var brightness: Double?
    public var contrast: Double?
    public var saturation: Double?
    public var gamma: Double?
    public var temperature: Double?
    public var tint: Double?
    public var sharpness: Double?
    public var vignette: Double?

    // Optional studio beauty / background polish
    public var skinSmoothing: Double?
    public var backgroundBlurRadius: Double?

    // Optional camera hardware (UVC) hints
    public var lockAutoFocus: Bool?
    public var cameraExposureBias: Double?
    public var cameraWhiteBalanceKelvin: Double?

    // Human-readable explanation & real-world physical coaching tips
    public var summary: String
    public var coachingTips: [String]

    public init(
        exposure: Double? = nil,
        brightness: Double? = nil,
        contrast: Double? = nil,
        saturation: Double? = nil,
        gamma: Double? = nil,
        temperature: Double? = nil,
        tint: Double? = nil,
        sharpness: Double? = nil,
        vignette: Double? = nil,
        skinSmoothing: Double? = nil,
        backgroundBlurRadius: Double? = nil,
        lockAutoFocus: Bool? = nil,
        cameraExposureBias: Double? = nil,
        cameraWhiteBalanceKelvin: Double? = nil,
        summary: String = "Applied balanced studio picture settings.",
        coachingTips: [String] = []
    ) {
        self.exposure = exposure
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
        self.gamma = gamma
        self.temperature = temperature
        self.tint = tint
        self.sharpness = sharpness
        self.vignette = vignette
        self.skinSmoothing = skinSmoothing
        self.backgroundBlurRadius = backgroundBlurRadius
        self.lockAutoFocus = lockAutoFocus
        self.cameraExposureBias = cameraExposureBias
        self.cameraWhiteBalanceKelvin = cameraWhiteBalanceKelvin
        self.summary = summary
        self.coachingTips = coachingTips
    }

    private enum CodingKeys: String, CodingKey {
        case exposure, brightness, contrast, saturation, gamma, temperature, tint
        case sharpness, vignette
        case skinSmoothing, backgroundBlurRadius
        case lockAutoFocus, cameraExposureBias, cameraWhiteBalanceKelvin
        case summary, coachingTips
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure)
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness)
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast)
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation)
        gamma = try c.decodeIfPresent(Double.self, forKey: .gamma)
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
        tint = try c.decodeIfPresent(Double.self, forKey: .tint)
        sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness)
        vignette = try c.decodeIfPresent(Double.self, forKey: .vignette)
        skinSmoothing = try c.decodeIfPresent(Double.self, forKey: .skinSmoothing)
        backgroundBlurRadius = try c.decodeIfPresent(Double.self, forKey: .backgroundBlurRadius)
        lockAutoFocus = try c.decodeIfPresent(Bool.self, forKey: .lockAutoFocus)
        cameraExposureBias = try c.decodeIfPresent(Double.self, forKey: .cameraExposureBias)
        cameraWhiteBalanceKelvin = try c.decodeIfPresent(Double.self, forKey: .cameraWhiteBalanceKelvin)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? "Applied AI studio look."
        coachingTips = try c.decodeIfPresent([String].self, forKey: .coachingTips) ?? []
    }

    /// Clamps every field to safe visual bounds so no AI response can black out, blow out, or corrupt picture state.
    public func clamped() -> AIStudioLookRecipe {
        func clampOpt(_ v: Double?, _ lo: Double, _ hi: Double) -> Double? {
            guard let v, v.isFinite else { return nil }
            return min(hi, max(lo, v))
        }
        // If an external LLM accidentally emits Kelvin (e.g. 5600) instead of normalized -1..1, convert cleanly.
        let normalizedTemp: Double? = temperature.flatMap { raw in
            guard raw.isFinite else { return nil }
            if raw > 1000.0 {
                return min(0.85, max(-0.85, (raw - 6500.0) / 3000.0))
            }
            return min(0.85, max(-0.85, raw))
        }
        let cleanSummary = String(summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(260))
        let cleanTips = coachingTips
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180)) }
            .filter { !$0.isEmpty }
            .prefix(4)

        return AIStudioLookRecipe(
            exposure: clampOpt(exposure, -1.5, 1.5),
            brightness: clampOpt(brightness, -0.35, 0.35),
            contrast: clampOpt(contrast, 0.6, 1.5),
            saturation: clampOpt(saturation, 0.4, 1.6),
            gamma: clampOpt(gamma, 0.65, 1.65),
            temperature: normalizedTemp,
            tint: clampOpt(tint, -0.75, 0.75),
            sharpness: clampOpt(sharpness, 0.0, 1.2),
            vignette: clampOpt(vignette, 0.0, 0.8),
            skinSmoothing: clampOpt(skinSmoothing, 0.0, 0.75),
            backgroundBlurRadius: clampOpt(backgroundBlurRadius, 0.0, 28.0),
            lockAutoFocus: lockAutoFocus,
            cameraExposureBias: clampOpt(cameraExposureBias, -1.5, 1.5),
            cameraWhiteBalanceKelvin: clampOpt(cameraWhiteBalanceKelvin, 3000, 7500),
            summary: cleanSummary.isEmpty ? "Applied balanced studio picture settings." : cleanSummary,
            coachingTips: Array(cleanTips)
        )
    }

    /// Applies this recipe's clamped color parameters onto an existing `ColorAdjustment`.
    public func applied(to base: ColorAdjustment) -> ColorAdjustment {
        let safe = clamped()
        var out = base
        if let v = safe.exposure { out.exposure = v }
        if let v = safe.brightness { out.brightness = v }
        if let v = safe.contrast { out.contrast = v }
        if let v = safe.saturation { out.saturation = v }
        if let v = safe.gamma { out.gamma = v }
        if let v = safe.temperature { out.temperature = v }
        if let v = safe.tint { out.tint = v }
        if let v = safe.sharpness { out.sharpness = v }
        if let v = safe.vignette { out.vignette = v }
        return out
    }

    /// Returns concise human-readable change badges comparing this recipe against `current`.
    public func changeSummaryItems(against current: ColorAdjustment) -> [String] {
        let safe = clamped()
        var items: [String] = []
        if let v = safe.exposure, abs(v - current.exposure) >= 0.03 {
            items.append(String(format: "Exposure %+.2f", v))
        }
        if let v = safe.gamma, abs(v - current.gamma) >= 0.03 {
            items.append(String(format: "Gamma %.2f", v))
        }
        if let v = safe.contrast, abs(v - current.contrast) >= 0.02 {
            items.append(String(format: "Contrast %.2f", v))
        }
        if let v = safe.temperature, abs(v - current.temperature) >= 0.03 {
            items.append(String(format: "Temp %+.2f", v))
        }
        if let v = safe.tint, abs(v - current.tint) >= 0.03 {
            items.append(String(format: "Tint %+.2f", v))
        }
        if let v = safe.saturation, abs(v - current.saturation) >= 0.03 {
            items.append(String(format: "Saturation %.2f", v))
        }
        if let v = safe.sharpness, abs(v - current.sharpness) >= 0.04 {
            items.append(String(format: "Sharpness %.2f", v))
        }
        if let v = safe.skinSmoothing, v >= 0.05 {
            items.append("Skin Soft \(Int((v * 100).rounded()))%")
        }
        if let v = safe.backgroundBlurRadius, v >= 1.0 {
            items.append("BG Blur \(Int(v.rounded()))px")
        }
        if safe.lockAutoFocus == true {
            items.append("Lock Focus")
        }
        return items
    }

    /// Extracts and decodes a clamped `AIStudioLookRecipe` from an AI response string,
    /// cleanly handling markdown prose or ```json ... ``` fenced blocks.
    public static func parse(from rawResponse: String) -> AIStudioLookRecipe? {
        let trimmed = rawResponse.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let decoder = JSONDecoder()

        // 1. Direct JSON decode
        if let data = trimmed.data(using: .utf8),
           let direct = try? decoder.decode(AIStudioLookRecipe.self, from: data) {
            return direct.clamped()
        }

        // 2. Extract outermost balanced `{ ... }` object (handles markdown fences & surrounding commentary)
        if let startIdx = trimmed.firstIndex(of: "{"),
           let endIdx = trimmed.lastIndex(of: "}"),
           startIdx < endIdx {
            let slice = String(trimmed[startIdx...endIdx])
            if let data = slice.data(using: .utf8),
               let parsed = try? decoder.decode(AIStudioLookRecipe.self, from: data) {
                return parsed.clamped()
            }
        }
        return nil
    }
}

// MARK: - Keychain Extensions for MCP Token & Optional AI Provider Keys

public extension KeychainSecretStore {
    static let mcpBridgeTokenAccount = "mcp-bridge-access-token"

    /// Loads or creates the persistent loopback MCP authentication token stored strictly in Keychain
    /// (so external MCP configs like Claude Desktop never need to store plaintext tokens).
    static func loadOrCreateMCPBridgeToken() -> String {
        if let existing = loadSecret(account: mcpBridgeTokenAccount), existing.count >= 24 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 24)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        let generated = bytes.map { String(format: "%02x", $0) }.joined()
        _ = saveSecret(generated, account: mcpBridgeTokenAccount)
        return generated
    }

    @discardableResult
    static func rotateMCPBridgeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        let generated = bytes.map { String(format: "%02x", $0) }.joined()
        _ = saveSecret(generated, account: mcpBridgeTokenAccount)
        return generated
    }

    @discardableResult
    static func saveAIProviderKey(_ key: String, for provider: AIProviderKind) -> Bool {
        saveSecret(key, account: provider.keychainAccount)
    }

    static func loadAIProviderKey(for provider: AIProviderKind) -> String? {
        loadSecret(account: provider.keychainAccount)
    }

    @discardableResult
    static func deleteAIProviderKey(for provider: AIProviderKind) -> Bool {
        deleteSecret(account: provider.keychainAccount)
    }
}

// MARK: - Instant Face-Aware On-Device Auto-Tuner (100% Offline, Apple Silicon Neural Engine)

public enum OnDeviceFaceAwareAutoTuner {
    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])

    public struct AnalysisMetrics: Equatable, Sendable {
        public let faceDetected: Bool
        public let faceMeanLuma: Double
        public let backgroundMeanLuma: Double
        public let faceContrastStdDev: Double
        public let faceCenterY: Double // 0 = bottom, 1 = top (Vision normalized coords)
        public let redToBlueRatio: Double
        public let greenTintDeviation: Double
        public let clippedHighlightFraction: Double
    }

    /// Analyzes a live `CVPixelBuffer` using Apple Vision face detection + portrait histogram/white-balance math
    /// to generate a balanced, natural studio look plus actionable physical lighting/framing tips — 100% offline.
    public static func analyze(
        pixelBuffer: CVPixelBuffer,
        currentColor: ColorAdjustment,
        goal: AIStudioGoal = .naturalStudio
    ) -> (recipe: AIStudioLookRecipe, metrics: AnalysisMetrics) {
        // 1. Detect primary face region via Vision (falls back gracefully to portrait center box)
        var detectedFaceRect: CGRect?
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        if (try? handler.perform([request])) != nil,
           let observations = request.results, !observations.isEmpty {
            let primary = observations.max {
                ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
            }
            detectedFaceRect = primary?.boundingBox
        }

        // 2. Downsample to a fast 160x90 RGBA8 scratch buffer via CoreImage/CoreGraphics
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let srcExtent = ciImage.extent
        let sampleW = 160
        let sampleH = 90
        let scaleX = CGFloat(sampleW) / max(1, srcExtent.width)
        let scaleY = CGFloat(sampleH) / max(1, srcExtent.height)
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        var rgba = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        sharedCIContext.render(
            scaled,
            toBitmap: &rgba,
            rowBytes: sampleW * 4,
            bounds: CGRect(x: 0, y: 0, width: sampleW, height: sampleH),
            format: .RGBA8,
            colorSpace: srgb
        )

        // Vision boundingBox is bottom-left normalized; CIContext render top-to-bottom row 0 = top
        let normFace = detectedFaceRect ?? CGRect(x: 0.30, y: 0.25, width: 0.40, height: 0.50)
        let faceMinX = Int((normFace.minX * CGFloat(sampleW)).rounded())
        let faceMaxX = Int((normFace.maxX * CGFloat(sampleW)).rounded())
        // Flip Y from Vision bottom-origin to bitmap top-origin
        let faceTopY = Int(((1.0 - normFace.maxY) * CGFloat(sampleH)).rounded())
        let faceBotY = Int(((1.0 - normFace.minY) * CGFloat(sampleH)).rounded())

        var faceLumaSum = 0.0
        var faceLumaSqSum = 0.0
        var faceRSum = 0.0
        var faceGSum = 0.0
        var faceBSum = 0.0
        var faceCount = 0

        var bgLumaSum = 0.0
        var bgCount = 0
        var clippedCount = 0
        let totalPixels = sampleW * sampleH

        for y in 0..<sampleH {
            for x in 0..<sampleW {
                let idx = (y * sampleW + x) * 4
                let r = Double(rgba[idx]) / 255.0
                let g = Double(rgba[idx + 1]) / 255.0
                let b = Double(rgba[idx + 2]) / 255.0
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b

                if r > 0.96 && g > 0.96 && b > 0.96 {
                    clippedCount += 1
                }

                let inFace = (x >= faceMinX && x <= faceMaxX && y >= faceTopY && y <= faceBotY)
                if inFace {
                    faceLumaSum += luma
                    faceLumaSqSum += luma * luma
                    faceRSum += r
                    faceGSum += g
                    faceBSum += b
                    faceCount += 1
                } else {
                    bgLumaSum += luma
                    bgCount += 1
                }
            }
        }

        let safeFaceCount = max(1, faceCount)
        let safeBgCount = max(1, bgCount)
        let faceMean = faceLumaSum / Double(safeFaceCount)
        let faceVar = max(0.0, (faceLumaSqSum / Double(safeFaceCount)) - (faceMean * faceMean))
        let faceStd = sqrt(faceVar)
        let bgMean = bgLumaSum / Double(safeBgCount)
        let meanR = faceRSum / Double(safeFaceCount)
        let meanG = faceGSum / Double(safeFaceCount)
        let meanB = max(0.02, faceBSum / Double(safeFaceCount))
        let rbRatio = meanR / meanB
        let greenDev = meanG - ((meanR + meanB) * 0.5)
        let clippedFrac = Double(clippedCount) / Double(max(1, totalPixels))

        let metrics = AnalysisMetrics(
            faceDetected: detectedFaceRect != nil,
            faceMeanLuma: faceMean,
            backgroundMeanLuma: bgMean,
            faceContrastStdDev: faceStd,
            faceCenterY: Double(normFace.midY),
            redToBlueRatio: rbRatio,
            greenTintDeviation: greenDev,
            clippedHighlightFraction: clippedFrac
        )

        // 3. Convert measured scene lighting into balanced, natural adjustments
        let targetFaceLuma: Double = {
            switch goal {
            case .naturalStudio: return 0.52
            case .crispPresentation: return 0.57
            case .warmCinematic: return 0.48
            case .lowLightRescue: return 0.54
            }
        }()

        let isBacklit = (bgMean - faceMean) > 0.16 && bgMean > 0.55
        let lumaError = targetFaceLuma - faceMean
        var exposure = currentColor.exposure + (lumaError * 1.45)
        // Metal shader computes pow(rgb, 1.0 / gamma): gamma > 1.0 lifts shadows & midtones without clipping highlights.
        var gamma = currentColor.gamma

        if isBacklit {
            gamma = max(gamma, 1.24)
            exposure = min(0.45, exposure)
        } else if faceMean < 0.34 {
            gamma = max(gamma, 1.18)
        }
        if clippedFrac > 0.08 {
            exposure = min(exposure, 0.15)
            gamma = max(0.92, min(gamma, 1.08))
        }

        // Contrast: lift flat scenes gently, tame overly harsh scenes
        var contrast = 1.04
        if faceStd < 0.13 {
            contrast = 1.10
        } else if faceStd > 0.27 {
            contrast = 0.96
        }
        if goal == .warmCinematic { contrast += 0.04 }
        if goal == .crispPresentation { contrast += 0.03 }

        // White balance (`temperature` in -1.0...1.0: negative cools, positive warms):
        // Natural skin typically has R/B ~ 1.18–1.28; correct strong warm/cool casts smoothly.
        var temperature = 0.0
        if rbRatio > 1.45 {
            // Too warm / yellow indoor bulb -> cool slightly
            temperature = max(-0.55, -(rbRatio - 1.30) * 0.45)
        } else if rbRatio < 0.96 {
            // Too blue / cold monitor light -> warm slightly
            temperature = min(0.50, (1.08 - rbRatio) * 0.55)
        }
        if goal == .warmCinematic {
            temperature = min(0.45, temperature + 0.14)
        }

        // Subtle green/magenta tint compensation (`tint` in -1.0...1.0: negative removes green fluorescent cast)
        var tint = 0.0
        if greenDev > 0.06 {
            tint = max(-0.35, -(greenDev - 0.04) * 2.2)
        } else if greenDev < -0.06 {
            tint = min(0.35, (-0.04 - greenDev) * 2.2)
        }

        let saturation: Double = (goal == .lowLightRescue) ? 0.96 : (goal == .warmCinematic ? 1.08 : 1.05)
        let sharpness: Double = (goal == .crispPresentation) ? 0.28 : 0.18
        let vignette: Double = (goal == .warmCinematic) ? 0.22 : 0.0
        let skinSmooth: Double? = (goal == .naturalStudio || goal == .warmCinematic) ? 0.18 : nil

        // 4. Build actionable physical coaching tips
        var tips: [String] = []
        if isBacklit {
            tips.append("Strong backlight behind you — lifted midtone gamma on your face; dimming the window or adding a soft front light will boost clarity.")
        } else if faceMean < 0.32 {
            tips.append("Low light on your face — turning up monitor brightness or adding a diffused desk lamp will reduce webcam grain.")
        }
        if clippedFrac > 0.10 {
            tips.append("Bright highlights detected — capped exposure to protect highlight detail.")
        }
        if rbRatio > 1.48 {
            tips.append("Warm yellow room cast detected — cooled white balance for natural skin tones.")
        } else if rbRatio < 0.94 {
            tips.append("Cool blue screen cast detected — warmed white balance for healthier skin tones.")
        }
        if detectedFaceRect != nil && normFace.midY < 0.38 {
            tips.append("Your face sits low in the frame — tilting or raising the camera slightly closer to eye level improves framing.")
        }
        if tips.isEmpty {
            tips.append("Lighting is already well balanced — applied subtle studio polish for \(goal.rawValue).")
        }

        let summary: String = detectedFaceRect != nil
            ? "Face-aware Apple Silicon Auto-Tune calibrated exposure, gamma, contrast, and white balance for \(goal.rawValue)."
            : "On-device portrait Auto-Tune balanced frame exposure, gamma, contrast, and white balance for \(goal.rawValue)."

        let recipe = AIStudioLookRecipe(
            exposure: exposure,
            brightness: 0.0,
            contrast: contrast,
            saturation: saturation,
            gamma: gamma,
            temperature: temperature,
            tint: tint,
            sharpness: sharpness,
            vignette: vignette,
            skinSmoothing: skinSmooth,
            summary: summary,
            coachingTips: tips
        ).clamped()

        return (recipe, metrics)
    }
}

// MARK: - Direct Vision AI Client (Local Ollama / LM Studio + Anthropic / OpenAI / Gemini + Web Chat Prompt)

public enum AIStudioDirectorError: LocalizedError {
    case invalidEndpointURL(String)
    case missingAPIKey(String)
    case networkFailure(String)
    case unparseableResponse(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpointURL(let msg): return msg
        case .missingAPIKey(let provider): return "Enter an API key for \(provider) (stored safely in macOS Keychain)."
        case .networkFailure(let msg): return msg
        case .unparseableResponse(let msg): return msg
        }
    }
}

public enum AIStudioDirectorClient {
    /// Strict transport check: remote endpoints MUST use HTTPS; plain HTTP is allowed ONLY on loopback (`127.0.0.1`, `localhost`, `::1`).
    public static func isAllowedEndpointURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if scheme == "http" {
            return host == "127.0.0.1" || host == "localhost" || host == "::1"
        }
        return false
    }

    /// Builds a structured optimization prompt for either Direct Vision API calls or web chat apps (Claude / ChatGPT / Gemini).
    public static func buildOptimizationPrompt(
        currentColor: ColorAdjustment,
        currentHardware: CameraHardwareSettings?,
        goal: AIStudioGoal,
        userNote: String = "",
        passNumber: Int = 1
    ) -> String {
        let hwLine: String
        if let hw = currentHardware {
            hwLine = String(
                format: "Camera hardware: autoExposure=%@, exposureBias=%.2f, autoWB=%@, wbKelvin=%.0f, autoFocus=%@",
                hw.autoExposure ? "true" : "false",
                hw.exposureBias,
                hw.autoWhiteBalance ? "true" : "false",
                hw.whiteBalanceKelvin,
                hw.autoFocus ? "true" : "false"
            )
        } else {
            hwLine = "Camera hardware: software grading only"
        }

        let noteLine = userNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : "\nUser request: \(userNote.trimmingCharacters(in: .whitespacesAndNewlines))"
        let passNote = passNumber > 1
            ? "\nThis is Verification Pass \(passNumber): inspect the updated rendered result and make fine refinements only if needed."
            : ""

        return """
        You are an expert studio cinematographer optimizing a live macOS webcam frame in PrismCam Studio.
        Target look: \(goal.rawValue) — \(goal.promptDescription)\(noteLine)\(passNote)

        Current PrismCam color settings:
        exposure=\(String(format: "%.2f", currentColor.exposure)), brightness=\(String(format: "%.2f", currentColor.brightness)), contrast=\(String(format: "%.2f", currentColor.contrast)), saturation=\(String(format: "%.2f", currentColor.saturation)), gamma=\(String(format: "%.2f", currentColor.gamma)), temperature=\(String(format: "%.2f", currentColor.temperature)), tint=\(String(format: "%.2f", currentColor.tint)), sharpness=\(String(format: "%.2f", currentColor.sharpness)), vignette=\(String(format: "%.2f", currentColor.vignette))
        \(hwLine)

        Analyze the attached frame (face exposure, backlighting, color cast, contrast, sharpness, framing) and reply ONLY with a single valid JSON object matching this exact schema (no markdown commentary outside JSON):
        {
          "exposure": -1.5 to 1.5 (0 is neutral),
          "brightness": -0.35 to 0.35 (0 is neutral),
          "contrast": 0.6 to 1.5 (1.0 is neutral),
          "saturation": 0.4 to 1.6 (1.0 is neutral),
          "gamma": 0.65 to 1.65 (1.0 is neutral; >1.0 lifts face shadows/midtones without clipping highlights),
          "temperature": -0.85 to 0.85 (0.0 is neutral; negative = cooler, positive = warmer),
          "tint": -0.75 to 0.75 (0.0 is neutral; negative = magenta/anti-green, positive = greener),
          "sharpness": 0.0 to 1.2,
          "vignette": 0.0 to 0.8,
          "skinSmoothing": 0.0 to 0.75 (optional),
          "backgroundBlurRadius": 0 to 28 (optional),
          "lockAutoFocus": true or false (optional, set true only if focus looks unstable/soft),
          "summary": "1 concise sentence describing what you improved",
          "coachingTips": ["up to 3 short practical tips on real lighting, backlight, or camera framing"]
        }
        """
    }

    /// Encodes a `CGImage` into a compact, vision-friendly JPEG (~768px wide) so inference is fast & private.
    public static func encodeVisionJPEG(from cgImage: CGImage, maxWidth: Int = 768, quality: CGFloat = 0.82) -> Data? {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return nil }

        let targetImage: CGImage
        if srcW > maxWidth {
            let scale = CGFloat(maxWidth) / CGFloat(srcW)
            let dstW = max(2, Int((CGFloat(srcW) * scale).rounded()) & ~1)
            let dstH = max(2, Int((CGFloat(srcH) * scale).rounded()) & ~1)
            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(
                data: nil,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: dstW * 4,
                space: srgb,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
                targetImage = ctx.makeImage() ?? cgImage
            } else {
                targetImage = cgImage
            }
        } else {
            targetImage = cgImage
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    /// Auto-discovers locally running models from Ollama (`127.0.0.1:11434`) or LM Studio (`127.0.0.1:1234/v1`).
    public static func discoverLocalModels(for provider: AIProviderKind, baseEndpoint: String? = nil) async -> [String] {
        guard provider.isLocal else { return [] }
        let base = (baseEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? baseEndpoint!.trimmingCharacters(in: .whitespacesAndNewlines)
            : provider.defaultEndpointURL
        let cleanBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        let targetStr = (provider == .ollama) ? "\(cleanBase)/api/tags" : "\(cleanBase)/models"
        guard let url = URL(string: targetStr), isAllowedEndpointURL(url) else { return [] }

        var req = URLRequest(url: url, timeoutInterval: 2.5)
        req.httpMethod = "GET"

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return []
            }
            if provider == .ollama, let models = json["models"] as? [[String: Any]] {
                return models.compactMap { $0["name"] as? String }
            }
            if let models = json["data"] as? [[String: Any]] {
                return models.compactMap { $0["id"] as? String }
            }
            return []
        } catch {
            return []
        }
    }

    /// Sends a single live camera frame directly to the user's chosen local or cloud Vision AI provider
    /// and returns a strictly validated, clamped `AIStudioLookRecipe`.
    public static func optimizeFrame(
        jpegData: Data,
        currentColor: ColorAdjustment,
        currentHardware: CameraHardwareSettings?,
        goal: AIStudioGoal,
        userNote: String,
        provider: AIProviderKind,
        model: String,
        endpointURLString: String,
        apiKey: String?,
        passNumber: Int = 1
    ) async throws -> AIStudioLookRecipe {
        let prompt = buildOptimizationPrompt(
            currentColor: currentColor,
            currentHardware: currentHardware,
            goal: goal,
            userNote: userNote,
            passNumber: passNumber
        )
        let imageBase64 = jpegData.base64EncodedString()
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? provider.defaultModel : model.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawEndpoint = endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? provider.defaultEndpointURL
            : endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBase = rawEndpoint.hasSuffix("/") ? String(rawEndpoint.dropLast()) : rawEndpoint

        if !provider.isLocal {
            let key = (apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                throw AIStudioDirectorError.missingAPIKey(provider.rawValue)
            }
        }

        let requestURL: URL
        var req: URLRequest
        let payloadObj: [String: Any]

        switch provider {
        case .ollama:
            guard let url = URL(string: "\(cleanBase)/api/chat"), isAllowedEndpointURL(url) else {
                throw AIStudioDirectorError.invalidEndpointURL("Ollama endpoint must be http://127.0.0.1 or https://")
            }
            requestURL = url
            req = URLRequest(url: requestURL, timeoutInterval: 45)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            payloadObj = [
                "model": trimmedModel,
                "stream": false,
                "format": "json",
                "messages": [[
                    "role": "user",
                    "content": prompt,
                    "images": [imageBase64]
                ]]
            ]

        case .anthropic:
            guard let url = URL(string: cleanBase), isAllowedEndpointURL(url) else {
                throw AIStudioDirectorError.invalidEndpointURL("Anthropic endpoint must use https://")
            }
            requestURL = url
            req = URLRequest(url: requestURL, timeoutInterval: 35)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            payloadObj = [
                "model": trimmedModel,
                "max_tokens": 512,
                "messages": [[
                    "role": "user",
                    "content": [
                        [
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": "image/jpeg",
                                "data": imageBase64
                            ]
                        ],
                        [
                            "type": "text",
                            "text": prompt
                        ]
                    ]
                ]]
            ]

        case .gemini:
            let fullGeminiStr = "\(cleanBase)/\(trimmedModel):generateContent"
            guard let url = URL(string: fullGeminiStr), isAllowedEndpointURL(url) else {
                throw AIStudioDirectorError.invalidEndpointURL("Gemini endpoint must use https://")
            }
            requestURL = url
            req = URLRequest(url: requestURL, timeoutInterval: 35)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", forHTTPHeaderField: "x-goog-api-key")
            payloadObj = [
                "contents": [[
                    "parts": [
                        [
                            "inline_data": [
                                "mime_type": "image/jpeg",
                                "data": imageBase64
                            ]
                        ],
                        ["text": prompt]
                    ]
                ]],
                "generationConfig": [
                    "responseMimeType": "application/json"
                ]
            ]

        case .lmStudio, .openai, .customOpenAI:
            let chatURLStr = (provider == .lmStudio && !cleanBase.hasSuffix("/chat/completions"))
                ? "\(cleanBase)/chat/completions"
                : cleanBase
            guard let url = URL(string: chatURLStr), isAllowedEndpointURL(url) else {
                throw AIStudioDirectorError.invalidEndpointURL("Endpoint must be https:// (or http://127.0.0.1 for local servers)")
            }
            requestURL = url
            req = URLRequest(url: requestURL, timeoutInterval: 40)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            payloadObj = [
                "model": trimmedModel,
                "max_tokens": 512,
                "messages": [[
                    "role": "user",
                    "content": [
                        [
                            "type": "image_url",
                            "image_url": ["url": "data:image/jpeg;base64,\(imageBase64)"]
                        ],
                        [
                            "type": "text",
                            "text": prompt
                        ]
                    ]
                ]]
            ]
        }

        req.httpBody = try JSONSerialization.data(withJSONObject: payloadObj)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw AIStudioDirectorError.networkFailure("Could not reach \(provider.rawValue): \(error.localizedDescription)")
        }

        guard let http = response as? HTTPURLResponse else {
            throw AIStudioDirectorError.networkFailure("Unexpected non-HTTP response from \(provider.rawValue).")
        }
        guard (200..<300).contains(http.statusCode) else {
            let bodyPreview = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw AIStudioDirectorError.networkFailure("\(provider.rawValue) returned HTTP \(http.statusCode): \(bodyPreview)")
        }

        let extractedText = extractAssistantText(from: data, provider: provider)
        guard let text = extractedText, let recipe = AIStudioLookRecipe.parse(from: text) else {
            throw AIStudioDirectorError.unparseableResponse("The model responded, but did not return valid PrismCam look JSON.")
        }
        return recipe
    }

    private static func extractAssistantText(from data: Data, provider: AIProviderKind) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(data: data, encoding: .utf8)
        }
        switch provider {
        case .ollama:
            if let msg = json["message"] as? [String: Any], let content = msg["content"] as? String {
                return content
            }
            return json["response"] as? String
        case .anthropic:
            if let contentArr = json["content"] as? [[String: Any]] {
                return contentArr.compactMap { $0["text"] as? String }.joined(separator: "\n")
            }
            return nil
        case .gemini:
            if let candidates = json["candidates"] as? [[String: Any]],
               let first = candidates.first,
               let content = first["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            }
            return nil
        case .lmStudio, .openai, .customOpenAI:
            if let choices = json["choices"] as? [[String: Any]],
               let first = choices.first,
               let message = first["message"] as? [String: Any],
               let content = message["content"] as? String {
                return content
            }
            return nil
        }
    }
}
