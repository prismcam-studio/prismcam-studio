import Foundation
import CoreImage
import CoreGraphics
import Metal
import PrismCamCore

// MARK: - Metal Uniforms

private struct ChromaKeyUniforms {
    var keyCb: Float
    var keyCr: Float
    var similarity: Float
    var smoothness: Float
    var spillSuppression: Float
    var pad0: Float = 0
    var pad1: Float = 0
    var pad2: Float = 0
}

// MARK: - CoreImage Metal Compute Processor Kernel

private final class MetalChromaKeyKernel: CIImageProcessorKernel {
    static let pipelineKey = "pipeline"
    static let uniformsKey = "uniforms"

    override class func formatForInput(at input: Int32) -> CIFormat {
        .RGBA8
    }

    override class var outputFormat: CIFormat {
        .RGBA8
    }

    override class var synchronizeInputs: Bool {
        false
    }

    override class func roi(
        forInput input: Int32,
        arguments: [String: Any]?,
        outputRect: CGRect
    ) -> CGRect {
        outputRect
    }

    override class func process(
        with inputs: [CIImageProcessorInput]?,
        arguments: [String: Any]?,
        output: CIImageProcessorOutput
    ) throws {
        guard let input = inputs?.first,
              var uniforms = arguments?[uniformsKey] as? ChromaKeyUniforms else {
            return
        }

        // Fast path: Apple Silicon Metal Compute Shader
        if let pipeline = arguments?[pipelineKey] as? MTLComputePipelineState,
           let inputTexture = input.metalTexture,
           let outputTexture = output.metalTexture,
           let commandBuffer = output.metalCommandBuffer,
           let encoder = commandBuffer.makeComputeCommandEncoder() {

            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(inputTexture, index: 0)
            encoder.setTexture(outputTexture, index: 1)
            encoder.setBytes(&uniforms, length: MemoryLayout<ChromaKeyUniforms>.stride, index: 0)

            let width = min(max(1, Int(output.region.width.rounded())), outputTexture.width)
            let height = min(max(1, Int(output.region.height.rounded())), outputTexture.height)
            let w = min(16, max(1, pipeline.threadExecutionWidth))
            let h = min(16, max(1, pipeline.maxTotalThreadsPerThreadgroup / w))
            let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
            let threadsPerGrid = MTLSize(width: width, height: height, depth: 1)

            encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
            encoder.endEncoding()
            return
        }

        // Software fallback path when rendered on a non-Metal CIContext
        let width = Int(output.region.width)
        let height = Int(output.region.height)
        guard width > 0, height > 0 else { return }

        let srcBase = input.baseAddress
        let dstBase = output.baseAddress
        let srcBpr = input.bytesPerRow
        let dstBpr = output.bytesPerRow

        for y in 0..<height {
            let srcRow = srcBase.advanced(by: y * srcBpr).assumingMemoryBound(to: UInt8.self)
            let dstRow = dstBase.advanced(by: y * dstBpr).assumingMemoryBound(to: UInt8.self)

            for x in 0..<width {
                let i = x * 4
                let inA = Float(srcRow[i + 3]) / 255.0
                if inA <= 0.0001 {
                    dstRow[i] = 0
                    dstRow[i + 1] = 0
                    dstRow[i + 2] = 0
                    dstRow[i + 3] = 0
                    continue
                }
                let r = min(max((Float(srcRow[i]) / 255.0) / inA, 0), 1)
                let g = min(max((Float(srcRow[i + 1]) / 255.0) / inA, 0), 1)
                let b = min(max((Float(srcRow[i + 2]) / 255.0) / inA, 0), 1)

                let (outR, outG, outB, outA) = ChromaKeyProcessor.evaluatePixel(
                    r: r, g: g, b: b, inAlpha: inA, uniforms: uniforms
                )
                dstRow[i] = UInt8(min(max(outR * 255.0 + 0.5, 0), 255))
                dstRow[i + 1] = UInt8(min(max(outG * 255.0 + 0.5, 0), 255))
                dstRow[i + 2] = UInt8(min(max(outB * 255.0 + 0.5, 0), 255))
                dstRow[i + 3] = UInt8(min(max(outA * 255.0 + 0.5, 0), 255))
            }
        }
    }
}

// MARK: - Chroma Key Processor

/// Real-time Apple Silicon GPU Chroma Keyer using a runtime-compiled Metal compute shader
/// (with a 64x64x64 3D `CIColorCubeWithColorSpace` LUT fallback when Metal is unavailable).
public final class ChromaKeyProcessor {
    private static let lutDimension = 64

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ChromaKeyUniforms {
        float keyCb;
        float keyCr;
        float similarity;
        float smoothness;
        float spillSuppression;
        float pad0;
        float pad1;
        float pad2;
    };

    inline float smoothstep_clamped(float edge0, float edge1, float x) {
        float denom = max(edge1 - edge0, 0.0001f);
        float t = clamp((x - edge0) / denom, 0.0f, 1.0f);
        return t * t * (3.0f - 2.0f * t);
    }

    kernel void prismcam_chroma_key(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant ChromaKeyUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
            return;
        }
        if (gid.x >= inTex.get_width() || gid.y >= inTex.get_height()) {
            outTex.write(float4(0.0f), gid);
            return;
        }

        float4 src = inTex.read(gid);
        float inAlpha = src.a;
        if (inAlpha <= 0.0001f) {
            outTex.write(float4(0.0f), gid);
            return;
        }

        // Unpremultiply incoming premultiplied RGBA
        float3 rgb = clamp(src.rgb / inAlpha, 0.0f, 1.0f);

        // BT.709 RGB -> YCbCr
        float Y  =  0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
        float Cb = -0.11457f * rgb.r - 0.38543f * rgb.g + 0.50000f * rgb.b;
        float Cr =  0.50000f * rgb.r - 0.45415f * rgb.g - 0.04585f * rgb.b;

        float2 pixelChroma = float2(Cb, Cr);
        float2 keyChroma = float2(u.keyCb, u.keyCr);
        float dist = length(pixelChroma - keyChroma);

        // Smooth alpha ramp from similarity to similarity + smoothness
        float keyAlpha = smoothstep_clamped(u.similarity, u.similarity + max(u.smoothness, 0.001f), dist);

        // Broadcast-grade YCbCr chroma projection spill suppression
        float keyLen = length(keyChroma);
        if (u.spillSuppression > 0.001f && keyLen > 0.001f && keyAlpha > 0.0001f) {
            float2 keyDir = keyChroma / keyLen;
            float proj = dot(pixelChroma, keyDir);
            if (proj > 0.0f) {
                float edgeProximity = 1.0f - smoothstep_clamped(
                    u.similarity,
                    u.similarity + max(u.smoothness, 0.001f) + 0.24f,
                    dist
                );
                // Strongest at semi-transparent fringes, gentle global bounce suppression on subject
                float spillWeight = clamp(u.spillSuppression * max(edgeProximity, 0.55f), 0.0f, 1.0f);
                float2 despilled = pixelChroma - keyDir * (proj * spillWeight);

                // Inverse BT.709 YCbCr -> RGB preserving original luminance Y
                float dr = Y + 1.5748f * despilled.y;
                float dg = Y - 0.18733f * despilled.x - 0.46812f * despilled.y;
                float db = Y + 1.8556f * despilled.x;
                rgb = clamp(float3(dr, dg, db), 0.0f, 1.0f);
            }
        }

        float finalAlpha = clamp(inAlpha * keyAlpha, 0.0f, 1.0f);
        // Output premultiplied RGBA for Core Image
        outTex.write(float4(rgb * finalAlpha, finalAlpha), gid);
    }
    """

    private let device: MTLDevice?
    private let pipelineState: MTLComputePipelineState?
    private let lock = NSLock()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // Cached 64x64x64 LUT fallback
    private var cachedCubeConfig: ChromaKeyConfig?
    private var cachedCubeData: Data?

    /// True when the runtime-compiled Metal compute pipeline is active.
    public var isMetalComputeAvailable: Bool {
        pipelineState != nil
    }

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.device = device
        if let dev = device {
            do {
                let library: MTLLibrary
                if let precompiled = try? dev.makeDefaultLibrary(bundle: Bundle.main),
                   precompiled.makeFunction(name: "prismcam_chroma_key") != nil {
                    library = precompiled
                } else {
                    let options = MTLCompileOptions()
                    library = try dev.makeLibrary(source: Self.metalShaderSource, options: options)
                }
                if let function = library.makeFunction(name: "prismcam_chroma_key") {
                    self.pipelineState = try dev.makeComputePipelineState(function: function)
                } else {
                    self.pipelineState = nil
                }
            } catch {
                self.pipelineState = nil
            }
        } else {
            self.pipelineState = nil
        }
    }

    /// Applies YCbCr chroma keying, spill suppression, and optional morphological edge choke.
    public func apply(to image: CIImage, config: ChromaKeyConfig) -> CIImage {
        guard config.enabled else { return image }
        let extent = image.extent
        guard !extent.isEmpty, extent.width.isFinite, extent.height.isFinite else { return image }

        let uniforms = makeUniforms(from: config)
        var keyed: CIImage

        if let pipeline = pipelineState,
           let result = try? MetalChromaKeyKernel.apply(
               withExtent: extent,
               inputs: [image],
               arguments: [
                   MetalChromaKeyKernel.pipelineKey: pipeline,
                   MetalChromaKeyKernel.uniformsKey: uniforms
               ]
           ) {
            keyed = result
        } else {
            keyed = applyColorCubeFallback(to: image, config: config)
        }

        if config.edgeChoke > 0.01 {
            keyed = applyEdgeChoke(to: keyed, radius: config.edgeChoke, extent: extent)
        }

        return keyed
    }

    /// Pure CoreImage 64x64x64 3D `CIColorCubeWithColorSpace` fallback implementing identical YCbCr math.
    public func applyColorCubeFallback(to image: CIImage, config: ChromaKeyConfig) -> CIImage {
        guard config.enabled else { return image }
        let cubeData = getOrBuildColorCube(config: config)
        guard let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(Self.lutDimension, forKey: "inputCubeDimension")
        filter.setValue(cubeData, forKey: "inputCubeData")
        filter.setValue(colorSpace, forKey: "inputColorSpace")
        return filter.outputImage?.cropped(to: image.extent) ?? image
    }

    // MARK: - Private Helpers

    private func makeUniforms(from config: ChromaKeyConfig) -> ChromaKeyUniforms {
        let kr = Float(min(max(config.keyColor.r, 0), 1))
        let kg = Float(min(max(config.keyColor.g, 0), 1))
        let kb = Float(min(max(config.keyColor.b, 0), 1))

        let keyCb = -0.11457 * kr - 0.38543 * kg + 0.50000 * kb
        let keyCr =  0.50000 * kr - 0.45415 * kg - 0.04585 * kb

        return ChromaKeyUniforms(
            keyCb: keyCb,
            keyCr: keyCr,
            similarity: Float(min(max(config.similarity, 0.005), 0.95)),
            smoothness: Float(min(max(config.smoothness, 0.001), 0.8)),
            spillSuppression: Float(min(max(config.spillSuppression, 0.0), 1.0))
        )
    }

    private func applyEdgeChoke(to image: CIImage, radius: Double, extent: CGRect) -> CIImage {
        let clampedRadius = Float(min(max(radius, 0.1), 8.0))

        // Extract alpha channel as opaque grayscale (a, a, a, 1)
        guard let alphaExtractor = CIFilter(name: "CIColorMatrix") else { return image }
        alphaExtractor.setValue(image, forKey: kCIInputImageKey)
        alphaExtractor.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputRVector")
        alphaExtractor.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputGVector")
        alphaExtractor.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputBVector")
        alphaExtractor.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputAVector")
        alphaExtractor.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputBiasVector")

        guard let alphaMask = alphaExtractor.outputImage?.cropped(to: extent) else { return image }

        // Morphological minimum erodes bright foreground alpha inward
        guard let erode = CIFilter(name: "CIMorphologyMinimum") else { return image }
        erode.setValue(alphaMask.clampedToExtent(), forKey: kCIInputImageKey)
        erode.setValue(clampedRadius, forKey: kCIInputRadiusKey)

        guard var chokedMask = erode.outputImage?.cropped(to: extent) else { return image }

        // Subtle anti-aliasing soften on eroded edge to prevent hard stair-stepping
        let softenSigma = min(0.6, Double(clampedRadius) * 0.25)
        if softenSigma > 0.05 {
            chokedMask = chokedMask
                .clampedToExtent()
                .applyingGaussianBlur(sigma: softenSigma)
                .cropped(to: extent)
        }

        guard let blend = CIFilter(name: "CIBlendWithMask") else { return image }
        blend.setValue(image, forKey: kCIInputImageKey)
        blend.setValue(CIImage.clear.cropped(to: extent), forKey: kCIInputBackgroundImageKey)
        blend.setValue(chokedMask, forKey: kCIInputMaskImageKey)

        return blend.outputImage?.cropped(to: extent) ?? image
    }

    private func getOrBuildColorCube(config: ChromaKeyConfig) -> Data {
        lock.lock()
        defer { lock.unlock() }

        var cacheKey = config
        cacheKey.edgeChoke = 0 // LUT does not depend on edgeChoke
        if cachedCubeConfig == cacheKey, let data = cachedCubeData {
            return data
        }

        let dim = Self.lutDimension
        let uniforms = makeUniforms(from: config)
        var cube = [Float](repeating: 0, count: dim * dim * dim * 4)
        let invScale = 1.0 / Float(dim - 1)

        var idx = 0
        for bIdx in 0..<dim {
            let b = Float(bIdx) * invScale
            for gIdx in 0..<dim {
                let g = Float(gIdx) * invScale
                for rIdx in 0..<dim {
                    let r = Float(rIdx) * invScale
                    let (pr, pg, pb, pa) = Self.evaluatePixel(r: r, g: g, b: b, inAlpha: 1.0, uniforms: uniforms)
                    cube[idx] = pr
                    cube[idx + 1] = pg
                    cube[idx + 2] = pb
                    cube[idx + 3] = pa
                    idx += 4
                }
            }
        }

        let data = cube.withUnsafeBufferPointer { Data(buffer: $0) }
        cachedCubeConfig = cacheKey
        cachedCubeData = data
        return data
    }

    fileprivate static func evaluatePixel(
        r: Float,
        g: Float,
        b: Float,
        inAlpha: Float,
        uniforms u: ChromaKeyUniforms
    ) -> (Float, Float, Float, Float) {
        let y  =  0.2126 * r + 0.7152 * g + 0.0722 * b
        let cb = -0.11457 * r - 0.38543 * g + 0.50000 * b
        let cr =  0.50000 * r - 0.45415 * g - 0.04585 * b

        let dCb = cb - u.keyCb
        let dCr = cr - u.keyCr
        let dist = sqrtf(dCb * dCb + dCr * dCr)

        let smooth = max(u.smoothness, 0.001)
        let tKey = min(max((dist - u.similarity) / smooth, 0), 1)
        let keyAlpha = tKey * tKey * (3.0 - 2.0 * tKey)

        var outR = r
        var outG = g
        var outB = b

        let keyLen = sqrtf(u.keyCb * u.keyCb + u.keyCr * u.keyCr)
        if u.spillSuppression > 0.001 && keyLen > 0.001 && keyAlpha > 0.0001 {
            let kDirCb = u.keyCb / keyLen
            let kDirCr = u.keyCr / keyLen
            let proj = cb * kDirCb + cr * kDirCr
            if proj > 0 {
                let tEdge = min(max((dist - u.similarity) / (smooth + 0.24), 0), 1)
                let edgeProximity = 1.0 - (tEdge * tEdge * (3.0 - 2.0 * tEdge))
                let spillWeight = min(max(u.spillSuppression * max(edgeProximity, 0.55), 0), 1)
                let newCb = cb - kDirCb * (proj * spillWeight)
                let newCr = cr - kDirCr * (proj * spillWeight)

                outR = min(max(y + 1.5748 * newCr, 0), 1)
                outG = min(max(y - 0.18733 * newCb - 0.46812 * newCr, 0), 1)
                outB = min(max(y + 1.8556 * newCb, 0), 1)
            }
        }

        let finalAlpha = min(max(inAlpha * keyAlpha, 0), 1)
        return (outR * finalAlpha, outG * finalAlpha, outB * finalAlpha, finalAlpha)
    }
}
