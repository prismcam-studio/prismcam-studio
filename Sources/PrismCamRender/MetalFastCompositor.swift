import Foundation
import CoreGraphics
import CoreVideo
import IOSurface
import Metal
import simd
import PrismCamCore

/// Ultra-fast Apple Silicon TBDR (Tile-Based Deferred Rendering) Metal uber-shader compositor.
/// - Single-pass FP16 (`half`/`half3`/`half4`) compositing with Metal Function Constant specialization
///   (`kHasChromaKey`, `kHasColorGrade`, `kHasCustomLUT`, `kHasVirtualBG`, `kHasSharpen`, `kHasSkinSmooth`)
///   so unused branches are compiled out.
/// - Native hardware `texture3d` `.cube` 3D LUT sampling & Tier 1 Apple Neural Engine Virtual Background
///   (including 1/4-res 2-pass lossless-compressed Gaussian blur, studio/custom images, and looping video backdrops).
/// - Native bi-planar NV12 (`420v`) Rec.709 output (−62.5% IOSurface RAM & bandwidth) via lossless-compressed
///   private intermediate + fused 2×2 FP16 compute conversion, alongside zero-copy `32BGRA` output.
public final class MetalFastCompositor: @unchecked Sendable {

    // MARK: - Output Pixel Format & Submission Result

    public enum OutputPixelFormat: UInt32, Hashable, Sendable {
        case bgra32 = 0
        case nv12VideoRange = 1
    }

    /// Explicit GPU submission outcome so callers distinguish completed frames, busy-GPU skips,
    /// and Tier 2 fallback without over-counting ticks as rendered frames (FIX-11).
    public enum RenderSubmissionResult: Equatable, Sendable {
        case submitted
        case skippedBusy
        case unavailable
    }

    // MARK: - Function-Constant Specialization Keys

    private enum SourceFormatKind: UInt8, Hashable {
        case bgra = 0
        case yuv420 = 1
        case yuv422 = 2
    }

    private struct FeatureFlags: OptionSet, Hashable {
        let rawValue: UInt8
        static let chromaKey  = FeatureFlags(rawValue: 1 << 0)
        static let colorGrade = FeatureFlags(rawValue: 1 << 1)
        static let customLUT  = FeatureFlags(rawValue: 1 << 2)
        static let virtualBG  = FeatureFlags(rawValue: 1 << 3)
        static let sharpen    = FeatureFlags(rawValue: 1 << 4)
        static let skinSmooth = FeatureFlags(rawValue: 1 << 5)
    }

    private struct PipelineVariantKey: Hashable {
        let format: SourceFormatKind
        let features: FeatureFlags
    }

    private struct TexSizeKey: Hashable {
        let width: Int
        let height: Int
    }

    private struct BlurTexKey: Hashable {
        let width: Int
        let height: Int
        let slotIndex: Int
    }

    private struct PoolKey: Hashable {
        let width: Int
        let height: Int
        let format: OutputPixelFormat
    }

    // MARK: - Uniform Buffer Layouts (Match MSL Byte-for-Byte)

    private struct LayerUniforms {
        // Destination rect in canvas pixels (top-left origin): (x, y, width, height)
        var destRect: SIMD4<Float>
        // (canvasWidth, canvasHeight, rotationRadians, opacity)
        var canvasAndRot: SIMD4<Float>
        // Source UV sub-rect after crop + zoom/pan + aspect mapping: (u0, v0, uScale, vScale)
        var uvRect: SIMD4<Float>
        // (flipH, flipV, cornerRadiusPx, borderWidthPx)
        var shapeParams: SIMD4<Float>
        // Border color RGBA
        var borderColor: SIMD4<Float>
        // Color grading 1: (brightness, contrast, saturation, exposureMultiplier)
        var color1: SIMD4<Float>
        // Color grading 2: (gamma, temperature, tint, vignette)
        var color2: SIMD4<Float>
        // Chroma key 1: (keyR, keyG, keyB, enabledFlag)
        var chroma1: SIMD4<Float>
        // Chroma key 2: (similarity, smoothness, spillSuppression, yuvRangeFlag: 0=video, 1=full, 2=uyvy, 3=yuyv)
        var chroma2: SIMD4<Float>
        // Hardware / camera trim: (hwExposureMult, hwWarmthShift, sourceWidth, sourceHeight)
        var extra: SIMD4<Float>
        // 3D LUT parameters: (lutIntensity, lutScale, lutOffset, reserved)
        var lutParams: SIMD4<Float>
        // Virtual BG parameters: (modeCode: 0=off,1=remove,2=solid,3=textured; featherSoftness; bgUsesSourceUV; bgAspectMode)
        var vbgParams: SIMD4<Float>
        // Virtual BG solid replacement color RGBA
        var vbgColor: SIMD4<Float>
        // Analytical SDF soft drop shadow: (radiusPx, offsetYPx, opacity, enabled)
        var shadowParams: SIMD4<Float>
        // Enhancement params: (sharpness, beautyStrength, faceCount, reserved)
        var enhanceParams: SIMD4<Float>
        // Analytical elliptical face beauty regions (top-left source pixel coords; up to 2 faces)
        var face0Box: SIMD4<Float>      // (centerX, centerY, invHalfW, invHalfH)
        var face0RotEye: SIMD4<Float>   // (cosAngle, sinAngle, invEyeHalfW, invEyeHalfH)
        var face0Eyes: SIMD4<Float>     // (leftEyeX, leftEyeY, rightEyeX, rightEyeY)
        var face1Box: SIMD4<Float>
        var face1RotEye: SIMD4<Float>
        var face1Eyes: SIMD4<Float>
    }

    private struct BlurUniforms {
        // (texelStepX, texelStepY, radiusScale, yuvMode)
        var params: SIMD4<Float>
        // (srcWidth, srcHeight, 0, 0)
        var dims: SIMD4<Float>
    }

    public struct FastLayerInput {
        public let layer: SceneLayer
        public let pixelBuffer: CVPixelBuffer
        public let hardwareSettings: CameraHardwareSettings?
        public let virtualBGMatte: VirtualBackgroundProcessor.FastMatteInput?
        public let faceBeauty: FaceTrackingProcessor.FastBeautyInput?

        public init(
            layer: SceneLayer,
            pixelBuffer: CVPixelBuffer,
            hardwareSettings: CameraHardwareSettings? = nil,
            virtualBGMatte: VirtualBackgroundProcessor.FastMatteInput? = nil,
            faceBeauty: FaceTrackingProcessor.FastBeautyInput? = nil
        ) {
            self.layer = layer
            self.pixelBuffer = pixelBuffer
            self.hardwareSettings = hardwareSettings
            self.virtualBGMatte = virtualBGMatte
            self.faceBeauty = faceBeauty
        }
    }

    // MARK: - Embedded Metal Shading Language (Specialized via Function Constants)

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant bool kHasChromaKey  [[function_constant(0)]];
    constant bool kHasColorGrade [[function_constant(1)]];
    constant bool kHasCustomLUT  [[function_constant(2)]];
    constant bool kHasVirtualBG  [[function_constant(3)]];
    constant bool kHasSharpen    [[function_constant(4)]];
    constant bool kHasSkinSmooth [[function_constant(5)]];

    struct LayerUniforms {
        float4 destRect;      // x, y, w, h in pixels (top-left origin)
        float4 canvasAndRot;  // canvasW, canvasH, rotationRadians, opacity
        float4 uvRect;        // u0, v0, uScale, vScale
        float4 shapeParams;   // flipH, flipV, cornerRadiusPx, borderWidthPx
        float4 borderColor;   // r, g, b, a
        float4 color1;        // brightness, contrast, saturation, exposureMult
        float4 color2;        // gamma, temperature, tint, vignette
        float4 chroma1;       // keyR, keyG, keyB, enabled
        float4 chroma2;       // similarity, smoothness, spillSuppression, yuvMode
        float4 extra;         // hwExposureMult, hwWarmthShift, srcWidth, srcHeight
        float4 lutParams;     // lutIntensity, lutScale, lutOffset, reserved
        float4 vbgParams;     // modeCode (0=off,1=remove,2=solid,3=textured), featherSoftness, bgUsesSourceUV, reserved
        float4 vbgColor;      // solidR, solidG, solidB, solidA
        float4 shadowParams;  // radiusPx, offsetYPx, opacity, enabled
        float4 enhanceParams; // sharpness, beautyStrength, faceCount, reserved
        float4 face0Box;      // centerX_px, centerY_px, invHalfW_px, invHalfH_px
        float4 face0RotEye;   // cosA, sinA, invEyeHalfW_px, invEyeHalfH_px
        float4 face0Eyes;     // leftEyeX_px, leftEyeY_px, rightEyeX_px, rightEyeY_px
        float4 face1Box;
        float4 face1RotEye;
        float4 face1Eyes;
    };

    struct BlurUniforms {
        float4 params;        // stepX, stepY, radiusScale, yuvMode
        float4 dims;          // srcWidth, srcHeight, 0, 0
    };

    struct VertexOut {
        float4 position [[position]];
        float2 localUV;       // 0..1 within destRect
        float2 localPx;       // pixel offset from destRect center
    };

    struct FullQuadOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut prism_layer_vert(
        uint vid [[vertex_id]],
        constant LayerUniforms &u [[buffer(0)]]
    ) {
        const float2 corners[4] = {
            float2(0.0, 0.0),
            float2(1.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 1.0)
        };
        float2 uv = corners[vid];
        float2 halfSize = u.destRect.zw * 0.5;
        float2 center = u.destRect.xy + halfSize;
        float shadowPad = (u.shadowParams.w > 0.5) ? (u.shadowParams.x * 1.8 + abs(u.shadowParams.y) + 2.0) : 0.0;
        float2 expandedSize = u.destRect.zw + float2(shadowPad * 2.0);
        float2 local = (uv - 0.5) * expandedSize;
        float2 contentUV = (local + halfSize) / max(u.destRect.zw, float2(1.0));

        float rot = u.canvasAndRot.z;
        float2 rotated = local;
        if (abs(rot) > 0.0001) {
            float c = cos(rot);
            float s = sin(rot);
            rotated = float2(local.x * c - local.y * s, local.x * s + local.y * c);
        }

        float2 px = center + rotated;
        float ndcX = (px.x / u.canvasAndRot.x) * 2.0 - 1.0;
        float ndcY = 1.0 - (px.y / u.canvasAndRot.y) * 2.0;

        VertexOut out;
        out.position = float4(ndcX, ndcY, 0.0, 1.0);
        out.localUV = contentUV;
        out.localPx = local;
        return out;
    }

    vertex FullQuadOut prism_fullquad_vert(uint vid [[vertex_id]]) {
        const float2 corners[4] = {
            float2(0.0, 0.0),
            float2(1.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 1.0)
        };
        float2 uv = corners[vid];
        FullQuadOut out;
        out.position = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
        out.uv = uv;
        return out;
    }

    static inline float2 computeSampleUV(float2 localUV, constant LayerUniforms &u) {
        float2 uv = localUV;
        if (u.shapeParams.x > 0.5) { uv.x = 1.0 - uv.x; }
        if (u.shapeParams.y > 0.5) { uv.y = 1.0 - uv.y; }
        return u.uvRect.xy + uv * u.uvRect.zw;
    }

    static inline float roundedBoxSDF(float2 p, float2 halfExtent, float radius) {
        float2 q = abs(p) - (halfExtent - float2(radius));
        return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    }

    static inline half computeDropShadowAlpha(float2 localPx, constant LayerUniforms &u) {
        if (u.shadowParams.w <= 0.5f) { return 0.0h; }
        float2 halfExtent = u.destRect.zw * 0.5f;
        float clampedR = min(u.shapeParams.z, min(halfExtent.x, halfExtent.y));
        float2 shifted = localPx - float2(0.0f, u.shadowParams.y);
        float sDist = roundedBoxSDF(shifted, halfExtent, clampedR);
        float sigma = max(1.0f, u.shadowParams.x * 0.48f);
        float falloff = (sDist <= 0.0f) ? 1.0f : exp(-(sDist * sDist) / (2.0f * sigma * sigma));
        return half(falloff * u.shadowParams.z);
    }

    static inline half2 rgbToCbCr(half3 rgb) {
        half cb = -0.1146h * rgb.r - 0.3854h * rgb.g + 0.5000h * rgb.b;
        half cr =  0.5000h * rgb.r - 0.4542h * rgb.g - 0.0458h * rgb.b;
        return half2(cb, cr);
    }

    static inline half3 ycbcrToRGB(half y, half cb, half cr, half isFullRange) {
        half yf = isFullRange > 0.5h ? y : (y - 16.0h / 255.0h) * (255.0h / 219.0h);
        half cbf = (cb - 0.5h) * (isFullRange > 0.5h ? 1.0h : (255.0h / 224.0h));
        half crf = (cr - 0.5h) * (isFullRange > 0.5h ? 1.0h : (255.0h / 224.0h));
        half r = yf + 1.5748h * crf;
        half g = yf - 0.1873h * cbf - 0.4681h * crf;
        half b = yf + 1.8556h * cbf;
        return clamp(half3(r, g, b), 0.0h, 1.0h);
    }

    static inline half3 sampleYUV422At(
        texture2d<half, access::sample> texPacked,
        float2 uv,
        float srcWidth,
        float yuvMode
    ) {
        constexpr sampler sLinear(filter::linear, address::clamp_to_edge);
        half4 p = texPacked.sample(sLinear, uv);
        half y = (yuvMode < 2.5f) ? ((p.g + p.a) * 0.5h) : ((p.r + p.b) * 0.5h);
        half cb = (yuvMode < 2.5f) ? p.r : p.g;
        half cr = (yuvMode < 2.5f) ? p.b : p.a;
        return ycbcrToRGB(y, cb, cr, 0.0h);
    }

    static inline half evalFaceBeautyMask(
        float2 px,
        float4 box,
        float4 rotEye,
        float4 eyes
    ) {
        float2 d = px - box.xy;
        float c = rotEye.x;
        float s = rotEye.y;
        float2 localFace = float2(d.x * c + d.y * s, -d.x * s + d.y * c);
        float faceDist = length(localFace * box.zw);
        half faceMask = half(1.0f - smoothstep(0.76f, 1.14f, faceDist));
        if (faceMask <= 0.001h) {
            return 0.0h;
        }
        float2 dL = px - eyes.xy;
        float2 localL = float2(dL.x * c + dL.y * s, -dL.x * s + dL.y * c) * rotEye.zw;
        half eyeL = half(smoothstep(0.70f, 1.35f, length(localL)));

        float2 dR = px - eyes.zw;
        float2 localR = float2(dR.x * c + dR.y * s, -dR.x * s + dR.y * c) * rotEye.zw;
        half eyeR = half(smoothstep(0.70f, 1.35f, length(localR)));

        return faceMask * eyeL * eyeR;
    }

    static inline half evalLayerSkinMask(float2 sampleUV, constant LayerUniforms &u) {
        if (u.enhanceParams.z < 0.5f) {
            return 0.45h; // Gentle full-frame fallback before Vision locks onto a face
        }
        float2 px = sampleUV * u.extra.zw;
        half m = evalFaceBeautyMask(px, u.face0Box, u.face0RotEye, u.face0Eyes);
        if (u.enhanceParams.z >= 1.5f) {
            m = max(m, evalFaceBeautyMask(px, u.face1Box, u.face1RotEye, u.face1Eyes));
        }
        return m;
    }

    static inline half bilateralWeight(half3 centerRGB, half3 sampleRGB, half invSigma2) {
        half3 diff = sampleRGB - centerRGB;
        return exp(-dot(diff, diff) * invSigma2);
    }

    static inline half3 applyStudioBeautyPolish(half3 baseRGB, half3 smoothRGB, half strength, half skinMask) {
        half blendAmt = clamp(strength * 0.72h, 0.0h, 0.85h);
        half3 beauty = mix(baseRGB, smoothRGB, blendAmt);
        beauty.r *= (1.0h + strength * 0.028h);
        beauty.b *= (1.0h - strength * 0.022h);
        beauty = (beauty - 0.5h) * (1.0h + strength * 0.035h) + 0.5h + strength * 0.020h;
        half luma = dot(clamp(beauty, 0.0h, 1.0h), half3(0.2126h, 0.7152h, 0.0722h));
        half shadowLift = (1.0h - luma) * (1.0h - luma) * strength * 0.06h;
        beauty = clamp(beauty + half3(shadowLift), 0.0h, 1.0h);
        return mix(baseRGB, beauty, skinMask);
    }

    static inline half3 applyLuminanceSharpen(half3 rgb, half centerLuma, half neighborAvgLuma, half sharpness) {
        half detail = centerLuma - neighborAvgLuma;
        half gain = clamp(sharpness, 0.0h, 2.5h) * 0.75h;
        half boost = clamp(detail * gain, -0.35h, 0.35h);
        return clamp(rgb + half3(boost), 0.0h, 1.0h);
    }

    static inline half4 applyEffectsAndShape(
        half4 rgba,
        float2 sampleUV,
        float2 localUV,
        float2 localPx,
        constant LayerUniforms &u,
        texture3d<float, access::sample> lutTex,
        texture2d<half, access::sample> matteTex,
        texture2d<half, access::sample> bgTex
    ) {
        half3 rgb = rgba.rgb;
        half alpha = rgba.a;

        // 0. Tier 1 Apple Neural Engine Virtual Background (compiled out when kHasVirtualBG == false)
        if (kHasVirtualBG) {
            constexpr sampler vbgSampler(filter::linear, address::clamp_to_edge);
            float mode = u.vbgParams.x;
            if (mode > 0.5f) {
                half rawMatte = matteTex.sample(vbgSampler, sampleUV).r;
                half feather = clamp(half(u.vbgParams.y), 0.01h, 0.45h);
                half matte = smoothstep(0.5h - feather, 0.5h + feather, rawMatte);
                if (mode < 1.5f) {
                    // Mode 1: Transparent person cutout
                    alpha *= matte;
                } else if (mode < 2.5f) {
                    // Mode 2: Solid color replacement
                    rgb = mix(half3(u.vbgColor.rgb), rgb, matte);
                } else {
                    // Mode 3: Blurred source / studio backdrop / custom image / looping video
                    float2 bgUV = u.vbgParams.z > 0.5f ? sampleUV : localUV;
                    half3 bgRGB = bgTex.sample(vbgSampler, bgUV).rgb;
                    rgb = mix(bgRGB, rgb, matte);
                }
            }
        }

        // 1. Optional camera software exposure & white balance trim
        if (abs(u.extra.x - 1.0f) > 0.001f) {
            rgb *= half(u.extra.x);
        }
        if (abs(u.extra.y) > 0.001f) {
            half w = half(u.extra.y);
            rgb.r *= (1.0h + w * 0.18h);
            rgb.b *= (1.0h - w * 0.18h);
        }

        // 2. Chroma Key (compiled out when kHasChromaKey == false)
        if (kHasChromaKey && u.chroma1.w > 0.5f) {
            half2 pixChroma = rgbToCbCr(rgb);
            half2 keyChroma = rgbToCbCr(half3(u.chroma1.rgb));
            half dist = distance(pixChroma, keyChroma);
            half sim = max(0.01h, half(u.chroma2.x));
            half sm = max(0.005h, half(u.chroma2.y));
            half mask = smoothstep(sim, sim + sm, dist);
            alpha *= mask;

            half spill = half(u.chroma2.z);
            if (spill > 0.001h && mask < 0.999h) {
                half spillAmt = clamp((1.0h - smoothstep(sim, sim + sm * 2.2h, dist)) * spill, 0.0h, 1.0h);
                half luma = dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
                rgb = mix(rgb, half3(luma), spillAmt * 0.85h);
            }
        }

        // 3. Color Grading (compiled out when kHasColorGrade == false)
        if (kHasColorGrade) {
            half exposureMult = half(u.color1.w);
            half brightness = half(u.color1.x);
            half contrast = half(u.color1.y);
            half saturation = half(u.color1.z);
            half gammaVal = half(u.color2.x);
            half temp = half(u.color2.y);
            half tint = half(u.color2.z);
            half vignette = half(u.color2.w);

            if (abs(exposureMult - 1.0h) > 0.001h) {
                rgb *= exposureMult;
            }
            if (abs(temp) > 0.001h || abs(tint) > 0.001h) {
                rgb.r *= (1.0h + temp * 0.16h);
                rgb.b *= (1.0h - temp * 0.16h);
                rgb.g *= (1.0h + tint * 0.12h);
            }
            if (abs(contrast - 1.0h) > 0.001h || abs(brightness) > 0.001h) {
                rgb = (rgb - 0.5h) * contrast + 0.5h + brightness;
            }
            if (abs(saturation - 1.0h) > 0.001h) {
                half luma = dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
                rgb = mix(half3(luma), rgb, saturation);
            }
            rgb = clamp(rgb, 0.0h, 1.0h);
            if (abs(gammaVal - 1.0h) > 0.001h) {
                rgb = pow(max(rgb, half3(0.0001h)), half3(1.0h / max(gammaVal, 0.01h)));
            }
            if (vignette > 0.001h) {
                float d = length((localUV - 0.5f) * 2.0f);
                half vig = 1.0h - half(smoothstep(0.45f, 1.45f, d)) * clamp(vignette * 0.45h, 0.0h, 0.92h);
                rgb *= vig;
            }
        }

        // 3b. Native Hardware 3D LUT (.cube) (compiled out when kHasCustomLUT == false)
        if (kHasCustomLUT && u.lutParams.x > 0.001f) {
            constexpr sampler lutSampler(filter::linear, address::clamp_to_edge);
            float3 lutCoord = clamp(float3(rgb), 0.0f, 1.0f) * u.lutParams.y + u.lutParams.z;
            half3 lutRGB = half3(lutTex.sample(lutSampler, lutCoord).rgb);
            rgb = mix(rgb, lutRGB, half(u.lutParams.x));
        }

        // 4. SDF Anti-Aliased Rounded Corners + Crisp Border Ring + Analytical Soft Drop Shadow (OPT-02)
        float radius = u.shapeParams.z;
        float borderW = u.shapeParams.w;
        bool hasShadow = u.shadowParams.w > 0.5f;
        if (radius > 0.5f || borderW > 0.4f || hasShadow) {
            float2 halfExtent = u.destRect.zw * 0.5f;
            float clampedR = min(radius, min(halfExtent.x, halfExtent.y));
            float dist = roundedBoxSDF(localPx, halfExtent, clampedR);
            half shapeAlpha = half(1.0f - smoothstep(-0.75f, 0.75f, dist));
            alpha *= shapeAlpha;

            if (borderW > 0.4f && u.borderColor.a > 0.01f) {
                float innerDist = dist + borderW;
                half borderMix = half(smoothstep(-0.75f, 0.75f, innerDist)) * shapeAlpha;
                half4 borderCol = half4(u.borderColor);
                rgb = mix(rgb, borderCol.rgb, borderMix * borderCol.a);
                alpha = max(alpha, borderMix * borderCol.a);
            }

            if (hasShadow && dist > -0.75f && alpha < 0.999h) {
                half sAlpha = computeDropShadowAlpha(localPx, u);
                half outA = alpha + sAlpha * (1.0h - alpha);
                rgb = (outA > 0.0005h) ? ((rgb * alpha) / outA) : half3(0.0h);
                alpha = outA;
            }
        }

        alpha *= half(u.canvasAndRot.w);
        return half4(clamp(rgb, 0.0h, 1.0h), clamp(alpha, 0.0h, 1.0h));
    }

    fragment half4 prism_layer_frag_bgra(
        VertexOut in [[stage_in]],
        constant LayerUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> tex [[texture(0)]],
        texture3d<float, access::sample> lutTex [[texture(2)]],
        texture2d<half, access::sample> matteTex [[texture(3)]],
        texture2d<half, access::sample> bgTex [[texture(4)]]
    ) {
        if (in.localUV.x < 0.0f || in.localUV.x > 1.0f || in.localUV.y < 0.0f || in.localUV.y > 1.0f) {
            half sAlpha = computeDropShadowAlpha(in.localPx, u) * half(u.canvasAndRot.w);
            return half4(0.0h, 0.0h, 0.0h, clamp(sAlpha, 0.0h, 1.0h));
        }
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 uv = computeSampleUV(in.localUV, u);
        if (uv.x < 0.0f || uv.x > 1.0f || uv.y < 0.0f || uv.y > 1.0f) {
            return half4(0.0h);
        }
        half4 sampleColor = tex.sample(s, uv);
        half3 rgb = sampleColor.rgb;
        float2 texel = 1.0f / max(u.extra.zw, float2(1.0f));
        half skinMask = 0.0h;
        if (kHasSkinSmooth && u.enhanceParams.y > 0.005f) {
            skinMask = evalLayerSkinMask(uv, u);
            if (skinMask > 0.002h) {
                half strength = clamp(half(u.enhanceParams.y), 0.0h, 1.0h);
                float radiusPx = clamp(u.extra.w / 540.0f, 1.0f, 2.5f) * (0.70f + 0.45f * float(strength));
                float2 r1 = texel * radiusPx;
                float2 r2 = texel * (radiusPx * 1.35f);
                half sigmaC = 0.11h + strength * 0.08h;
                half invSigma2 = 0.5h / (sigmaC * sigmaC);
                half3 acc = rgb;
                half wSum = 1.0h;
                const float2 offs[8] = {
                    float2( r1.x, 0.0f), float2(-r1.x, 0.0f), float2(0.0f,  r1.y), float2(0.0f, -r1.y),
                    float2( r2.x,  r2.y), float2(-r2.x,  r2.y), float2( r2.x, -r2.y), float2(-r2.x, -r2.y)
                };
                for (int i = 0; i < 8; ++i) {
                    half3 tap = tex.sample(s, uv + offs[i]).rgb;
                    half w = bilateralWeight(rgb, tap, invSigma2) * ((i < 4) ? 0.85h : 0.60h);
                    acc += tap * w;
                    wSum += w;
                }
                rgb = applyStudioBeautyPolish(rgb, acc / wSum, strength, skinMask);
            }
        }
        if (kHasSharpen && u.enhanceParams.x > 0.01f) {
            half3 n = tex.sample(s, uv + float2(0.0f, -texel.y)).rgb;
            half3 so = tex.sample(s, uv + float2(0.0f,  texel.y)).rgb;
            half3 w = tex.sample(s, uv + float2(-texel.x, 0.0f)).rgb;
            half3 e = tex.sample(s, uv + float2( texel.x, 0.0f)).rgb;
            const half3 lumaW = half3(0.2126h, 0.7152h, 0.0722h);
            half centerL = dot(sampleColor.rgb, lumaW);
            half avgL = 0.25h * (dot(n, lumaW) + dot(so, lumaW) + dot(w, lumaW) + dot(e, lumaW));
            half sharpAmt = half(u.enhanceParams.x);
            if (kHasSkinSmooth && u.enhanceParams.y > 0.005f) {
                sharpAmt *= (1.0h - skinMask * clamp(half(u.enhanceParams.y) * 0.75h, 0.0h, 0.75h));
            }
            rgb = applyLuminanceSharpen(rgb, centerL, avgL, sharpAmt);
        }
        sampleColor.rgb = rgb;
        return applyEffectsAndShape(sampleColor, uv, in.localUV, in.localPx, u, lutTex, matteTex, bgTex);
    }

    fragment half4 prism_layer_frag_overlay_premul(
        VertexOut in [[stage_in]],
        constant LayerUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> tex [[texture(0)]]
    ) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        half4 c = tex.sample(s, in.localUV);
        half3 straight = c.a > 0.001h ? (c.rgb / c.a) : half3(0.0h);
        return half4(straight, c.a * half(u.canvasAndRot.w));
    }

    fragment half4 prism_layer_frag_yuv420(
        VertexOut in [[stage_in]],
        constant LayerUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> texY [[texture(0)]],
        texture2d<half, access::sample> texCbCr [[texture(1)]],
        texture3d<float, access::sample> lutTex [[texture(2)]],
        texture2d<half, access::sample> matteTex [[texture(3)]],
        texture2d<half, access::sample> bgTex [[texture(4)]]
    ) {
        if (in.localUV.x < 0.0f || in.localUV.x > 1.0f || in.localUV.y < 0.0f || in.localUV.y > 1.0f) {
            half sAlpha = computeDropShadowAlpha(in.localPx, u) * half(u.canvasAndRot.w);
            return half4(0.0h, 0.0h, 0.0h, clamp(sAlpha, 0.0h, 1.0h));
        }
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 uv = computeSampleUV(in.localUV, u);
        if (uv.x < 0.0f || uv.x > 1.0f || uv.y < 0.0f || uv.y > 1.0f) {
            return half4(0.0h);
        }
        half y = texY.sample(s, uv).r;
        half2 cbcr = texCbCr.sample(s, uv).rg;
        half isFull = half(u.chroma2.w);
        half3 rgb = ycbcrToRGB(y, cbcr.x, cbcr.y, isFull);
        float2 texel = 1.0f / max(u.extra.zw, float2(1.0f));
        half skinMask = 0.0h;
        if (kHasSkinSmooth && u.enhanceParams.y > 0.005f) {
            skinMask = evalLayerSkinMask(uv, u);
            if (skinMask > 0.002h) {
                half strength = clamp(half(u.enhanceParams.y), 0.0h, 1.0h);
                float radiusPx = clamp(u.extra.w / 540.0f, 1.0f, 2.5f) * (0.70f + 0.45f * float(strength));
                float2 r1 = texel * radiusPx;
                float2 r2 = texel * (radiusPx * 1.35f);
                half sigmaC = 0.11h + strength * 0.08h;
                half invSigma2 = 0.5h / (sigmaC * sigmaC);
                half3 acc = rgb;
                half wSum = 1.0h;
                const float2 offs[8] = {
                    float2( r1.x, 0.0f), float2(-r1.x, 0.0f), float2(0.0f,  r1.y), float2(0.0f, -r1.y),
                    float2( r2.x,  r2.y), float2(-r2.x,  r2.y), float2( r2.x, -r2.y), float2(-r2.x, -r2.y)
                };
                for (int i = 0; i < 8; ++i) {
                    float2 tuv = uv + offs[i];
                    half ty = texY.sample(s, tuv).r;
                    half2 tc = texCbCr.sample(s, tuv).rg;
                    half3 tap = ycbcrToRGB(ty, tc.x, tc.y, isFull);
                    half w = bilateralWeight(rgb, tap, invSigma2) * ((i < 4) ? 0.85h : 0.60h);
                    acc += tap * w;
                    wSum += w;
                }
                rgb = applyStudioBeautyPolish(rgb, acc / wSum, strength, skinMask);
            }
        }
        if (kHasSharpen && u.enhanceParams.x > 0.01f) {
            half yN = texY.sample(s, uv + float2(0.0f, -texel.y)).r;
            half yS = texY.sample(s, uv + float2(0.0f,  texel.y)).r;
            half yW = texY.sample(s, uv + float2(-texel.x, 0.0f)).r;
            half yE = texY.sample(s, uv + float2( texel.x, 0.0f)).r;
            half lumaScale = (isFull > 0.5h) ? 1.0h : (255.0h / 219.0h);
            half yAvg = 0.25h * (yN + yS + yW + yE);
            half sharpAmt = half(u.enhanceParams.x);
            if (kHasSkinSmooth && u.enhanceParams.y > 0.005f) {
                sharpAmt *= (1.0h - skinMask * clamp(half(u.enhanceParams.y) * 0.75h, 0.0h, 0.75h));
            }
            rgb = applyLuminanceSharpen(rgb, y * lumaScale, yAvg * lumaScale, sharpAmt);
        }
        return applyEffectsAndShape(half4(rgb, 1.0h), uv, in.localUV, in.localPx, u, lutTex, matteTex, bgTex);
    }

    fragment half4 prism_layer_frag_yuv422(
        VertexOut in [[stage_in]],
        constant LayerUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> texPacked [[texture(0)]],
        texture3d<float, access::sample> lutTex [[texture(2)]],
        texture2d<half, access::sample> matteTex [[texture(3)]],
        texture2d<half, access::sample> bgTex [[texture(4)]]
    ) {
        if (in.localUV.x < 0.0f || in.localUV.x > 1.0f || in.localUV.y < 0.0f || in.localUV.y > 1.0f) {
            half sAlpha = computeDropShadowAlpha(in.localPx, u) * half(u.canvasAndRot.w);
            return half4(0.0h, 0.0h, 0.0h, clamp(sAlpha, 0.0h, 1.0h));
        }
        constexpr sampler sNearest(filter::nearest, address::clamp_to_edge);
        constexpr sampler sLinear(filter::linear, address::clamp_to_edge);
        float2 uv = computeSampleUV(in.localUV, u);
        if (uv.x < 0.0f || uv.x > 1.0f || uv.y < 0.0f || uv.y > 1.0f) {
            return half4(0.0h);
        }
        float pixelX = uv.x * u.extra.z;
        half4 packed = texPacked.sample(sNearest, uv);
        half4 packedSmooth = texPacked.sample(sLinear, uv);
        bool isOdd = (int(floor(pixelX)) & 1) != 0;
        half y;
        half cb;
        half cr;
        if (u.chroma2.w < 2.5f) {
            y = isOdd ? packed.a : packed.g;
            cb = packedSmooth.r;
            cr = packedSmooth.b;
        } else {
            y = isOdd ? packed.b : packed.r;
            cb = packedSmooth.g;
            cr = packedSmooth.a;
        }
        half3 baseRGB = ycbcrToRGB(y, cb, cr, 0.0h);
        half3 rgb = baseRGB;
        float2 texel = 1.0f / max(u.extra.zw, float2(1.0f));
        half skinMask = 0.0h;
        if (kHasSkinSmooth && u.enhanceParams.y > 0.005f) {
            skinMask = evalLayerSkinMask(uv, u);
            if (skinMask > 0.002h) {
                half strength = clamp(half(u.enhanceParams.y), 0.0h, 1.0h);
                float radiusPx = clamp(u.extra.w / 540.0f, 1.0f, 2.5f) * (0.70f + 0.45f * float(strength));
                float2 r1 = texel * radiusPx;
                float2 r2 = texel * (radiusPx * 1.35f);
                half sigmaC = 0.11h + strength * 0.08h;
                half invSigma2 = 0.5h / (sigmaC * sigmaC);
                half3 acc = rgb;
                half wSum = 1.0h;
                const float2 offs[8] = {
                    float2( r1.x, 0.0f), float2(-r1.x, 0.0f), float2(0.0f,  r1.y), float2(0.0f, -r1.y),
                    float2( r2.x,  r2.y), float2(-r2.x,  r2.y), float2( r2.x, -r2.y), float2(-r2.x, -r2.y)
                };
                for (int i = 0; i < 8; ++i) {
                    half3 tap = sampleYUV422At(texPacked, uv + offs[i], u.extra.z, u.chroma2.w);
                    half w = bilateralWeight(rgb, tap, invSigma2) * ((i < 4) ? 0.85h : 0.60h);
                    acc += tap * w;
                    wSum += w;
                }
                rgb = applyStudioBeautyPolish(rgb, acc / wSum, strength, skinMask);
            }
        }
        if (kHasSharpen && u.enhanceParams.x > 0.01f) {
            half3 n = sampleYUV422At(texPacked, uv + float2(0.0f, -texel.y), u.extra.z, u.chroma2.w);
            half3 so = sampleYUV422At(texPacked, uv + float2(0.0f,  texel.y), u.extra.z, u.chroma2.w);
            half3 w = sampleYUV422At(texPacked, uv + float2(-texel.x, 0.0f), u.extra.z, u.chroma2.w);
            half3 e = sampleYUV422At(texPacked, uv + float2( texel.x, 0.0f), u.extra.z, u.chroma2.w);
            const half3 lumaW = half3(0.2126h, 0.7152h, 0.0722h);
            half centerL = dot(baseRGB, lumaW);
            half avgL = 0.25h * (dot(n, lumaW) + dot(so, lumaW) + dot(w, lumaW) + dot(e, lumaW));
            half sharpAmt = half(u.enhanceParams.x);
            if (kHasSkinSmooth && u.enhanceParams.y > 0.005f) {
                sharpAmt *= (1.0h - skinMask * clamp(half(u.enhanceParams.y) * 0.75h, 0.0h, 0.75h));
            }
            rgb = applyLuminanceSharpen(rgb, centerL, avgL, sharpAmt);
        }
        return applyEffectsAndShape(half4(rgb, 1.0h), uv, in.localUV, in.localPx, u, lutTex, matteTex, bgTex);
    }

    // MARK: - 1/4-Res 2-Pass Separable Gaussian Blur for Tier 1 Virtual Background

    fragment half4 prism_blur_h_bgra(
        FullQuadOut in [[stage_in]],
        constant BlurUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> tex [[texture(0)]]
    ) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        const half w[5] = { 0.227027h, 0.1945946h, 0.1216216h, 0.054054h, 0.016216h };
        float2 step = float2(u.params.x * u.params.z, 0.0f);
        half3 acc = tex.sample(s, in.uv).rgb * w[0];
        for (int i = 1; i < 5; ++i) {
            float2 off = step * float(i);
            acc += (tex.sample(s, in.uv + off).rgb + tex.sample(s, in.uv - off).rgb) * w[i];
        }
        return half4(acc, 1.0h);
    }

    fragment half4 prism_blur_h_yuv420(
        FullQuadOut in [[stage_in]],
        constant BlurUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> texY [[texture(0)]],
        texture2d<half, access::sample> texCbCr [[texture(1)]]
    ) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        const half w[5] = { 0.227027h, 0.1945946h, 0.1216216h, 0.054054h, 0.016216h };
        float2 step = float2(u.params.x * u.params.z, 0.0f);
        half isFull = half(u.params.w);
        half2 c0 = texCbCr.sample(s, in.uv).rg;
        half3 acc = ycbcrToRGB(texY.sample(s, in.uv).r, c0.x, c0.y, isFull) * w[0];
        for (int i = 1; i < 5; ++i) {
            float2 off = step * float(i);
            float2 uvp = in.uv + off;
            float2 uvm = in.uv - off;
            half2 cp = texCbCr.sample(s, uvp).rg;
            half2 cm = texCbCr.sample(s, uvm).rg;
            half3 rp = ycbcrToRGB(texY.sample(s, uvp).r, cp.x, cp.y, isFull);
            half3 rm = ycbcrToRGB(texY.sample(s, uvm).r, cm.x, cm.y, isFull);
            acc += (rp + rm) * w[i];
        }
        return half4(acc, 1.0h);
    }

    fragment half4 prism_blur_h_yuv422(
        FullQuadOut in [[stage_in]],
        constant BlurUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> texPacked [[texture(0)]]
    ) {
        const half w[5] = { 0.227027h, 0.1945946h, 0.1216216h, 0.054054h, 0.016216h };
        float2 step = float2(u.params.x * u.params.z, 0.0f);
        half3 acc = sampleYUV422At(texPacked, in.uv, u.dims.x, u.params.w) * w[0];
        for (int i = 1; i < 5; ++i) {
            float2 off = step * float(i);
            acc += (sampleYUV422At(texPacked, in.uv + off, u.dims.x, u.params.w) +
                    sampleYUV422At(texPacked, in.uv - off, u.dims.x, u.params.w)) * w[i];
        }
        return half4(acc, 1.0h);
    }

    fragment half4 prism_blur_v(
        FullQuadOut in [[stage_in]],
        constant BlurUniforms &u [[buffer(0)]],
        texture2d<half, access::sample> tex [[texture(0)]]
    ) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        const half w[5] = { 0.227027h, 0.1945946h, 0.1216216h, 0.054054h, 0.016216h };
        float2 step = float2(0.0f, u.params.y * u.params.z);
        half3 acc = tex.sample(s, in.uv).rgb * w[0];
        for (int i = 1; i < 5; ++i) {
            float2 off = step * float(i);
            acc += (tex.sample(s, in.uv + off).rgb + tex.sample(s, in.uv - off).rgb) * w[i];
        }
        return half4(acc, 1.0h);
    }

    // MARK: - Fused 2x2 FP16 Rec.709 Video-Range BGRA -> NV12 (420v) Compute Kernel

    static inline half rgbToY709Video(half3 rgb) {
        half luma = dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
        return clamp((16.0h / 255.0h) + (219.0h / 255.0h) * luma, 0.0h, 1.0h);
    }

    static inline half2 rgbToCbCr709Video(half3 rgb) {
        half cb = -0.1146h * rgb.r - 0.3854h * rgb.g + 0.5000h * rgb.b;
        half cr =  0.5000h * rgb.r - 0.4542h * rgb.g - 0.0458h * rgb.b;
        half cbOut = clamp((128.0h / 255.0h) + (224.0h / 255.0h) * cb, 0.0h, 1.0h);
        half crOut = clamp((128.0h / 255.0h) + (224.0h / 255.0h) * cr, 0.0h, 1.0h);
        return half2(cbOut, crOut);
    }

    kernel void prism_bgra_to_nv12(
        texture2d<half, access::read> srcBGRA [[texture(0)]],
        texture2d<half, access::write> outY [[texture(1)]],
        texture2d<half, access::write> outCbCr [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint2 uvDims = uint2(outCbCr.get_width(), outCbCr.get_height());
        if (gid.x >= uvDims.x || gid.y >= uvDims.y) {
            return;
        }
        uint2 p = gid * 2;
        uint2 maxCoord = uint2(srcBGRA.get_width() - 1, srcBGRA.get_height() - 1);
        uint2 p00 = min(p, maxCoord);
        uint2 p10 = min(p + uint2(1, 0), maxCoord);
        uint2 p01 = min(p + uint2(0, 1), maxCoord);
        uint2 p11 = min(p + uint2(1, 1), maxCoord);

        half3 c00 = srcBGRA.read(p00).rgb;
        half3 c10 = srcBGRA.read(p10).rgb;
        half3 c01 = srcBGRA.read(p01).rgb;
        half3 c11 = srcBGRA.read(p11).rgb;

        outY.write(half4(rgbToY709Video(c00), 0.0h, 0.0h, 1.0h), p00);
        outY.write(half4(rgbToY709Video(c10), 0.0h, 0.0h, 1.0h), p10);
        outY.write(half4(rgbToY709Video(c01), 0.0h, 0.0h, 1.0h), p01);
        outY.write(half4(rgbToY709Video(c11), 0.0h, 0.0h, 1.0h), p11);

        half3 avg = (c00 + c10 + c01 + c11) * 0.25h;
        half2 cbcr = rgbToCbCr709Video(avg);
        outCbCr.write(half4(cbcr.x, cbcr.y, 0.0h, 1.0h), gid);
    }
    """

    // MARK: - Metal Objects & Caches

    public let isAvailable: Bool
    /// `true` when shaders were loaded directly from the precompiled bundle `default.metallib` (zero runtime compile).
    public let isUsingPrecompiledMetallib: Bool
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let library: MTLLibrary?
    private let vertexFunction: MTLFunction?
    private let pipelineOverlay: MTLRenderPipelineState?
    private let pipelineBlurHBgra: MTLRenderPipelineState?
    private let pipelineBlurHYuv420: MTLRenderPipelineState?
    private let pipelineBlurHYuv422: MTLRenderPipelineState?
    private let pipelineBlurV: MTLRenderPipelineState?
    private let computeBGRAtoNV12: MTLComputePipelineState?
    private let dummyLUTTexture: MTLTexture?
    private let dummyMatteTexture: MTLTexture?
    private let dummyBGTexture: MTLTexture?
    private var textureCache: CVMetalTextureCache?

    private let lock = NSLock()
    private var specializedPipelines: [PipelineVariantKey: MTLRenderPipelineState] = [:]
    private var poolMap: [PoolKey: CVPixelBufferPool] = [:]
    private var poolLastUsed: [PoolKey: UInt64] = [:]
    private var poolAccessClock: UInt64 = 0
    private var compositeTexCache: [TexSizeKey: MTLTexture] = [:]
    private var compositeTexOrder: [TexSizeKey] = []
    private var blurTexCache: [BlurTexKey: (a: MTLTexture, b: MTLTexture)] = [:]
    private var blurTexOrder: [BlurTexKey] = []
    private static let maxCachedCompositeTextures = 2
    private static let maxCachedBlurPairs = 4
    private static let lutStatThrottleInterval: CFTimeInterval = 2.0
    private var cachedOverlayCGID: ObjectIdentifier?
    private var cachedOverlayTexture: MTLTexture?
    private var cachedBackdropCGID: ObjectIdentifier?
    private var cachedBackdropTexture: MTLTexture?
    private var lutTextureCache: [String: (modDate: Date?, lastStatCheck: CFTimeInterval, texture: MTLTexture)] = [:]
    private var lutTextureCacheOrder: [String] = []
    private static let maxCachedLUTTextures = 8
    private var frameCounter: UInt64 = 0

    /// Double-buffered async GPU submission semaphore (prevents >2 concurrent frames in flight).
    private let inFlightSemaphore = DispatchSemaphore(value: 2)
    /// Dedicated thumbnail in-flight slot so background preset cards never starve Program/Preview frames.
    private let thumbnailSemaphore = DispatchSemaphore(value: 1)

    /// Number of Function-Constant-specialized render pipelines currently cached.
    public var specializedPipelineCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return specializedPipelines.count
    }

    /// Number of size-keyed private composite textures currently cached (<= 2 for Program + Studio Preview).
    public var cachedCompositeTextureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return compositeTexCache.count
    }

    /// Number of per-layer blur texture pairs currently cached (prevents multi-layer blur overwrite).
    public var cachedBlurPairCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return blurTexCache.count
    }

    // MARK: - Initialization

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), commandQueue: MTLCommandQueue? = nil) {
        self.device = device
        let queue = commandQueue ?? device?.makeCommandQueue()
        self.commandQueue = queue

        guard let dev = device, queue != nil else {
            self.library = nil
            self.vertexFunction = nil
            self.pipelineOverlay = nil
            self.pipelineBlurHBgra = nil
            self.pipelineBlurHYuv420 = nil
            self.pipelineBlurHYuv422 = nil
            self.pipelineBlurV = nil
            self.computeBGRAtoNV12 = nil
            self.dummyLUTTexture = nil
            self.dummyMatteTexture = nil
            self.dummyBGTexture = nil
            self.isUsingPrecompiledMetallib = false
            self.isAvailable = false
            return
        }

        var cacheOpt: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cacheOpt)
        self.textureCache = cacheOpt
        self.dummyLUTTexture = Self.makeDummyLUTTexture(device: dev)
        self.dummyMatteTexture = Self.makeDummy2DTexture(device: dev, pixelFormat: .r8Unorm, bytes: [255])
        self.dummyBGTexture = Self.makeDummy2DTexture(device: dev, pixelFormat: .bgra8Unorm, bytes: [0, 0, 0, 255])

        do {
            let lib: MTLLibrary
            if let precompiled = try? dev.makeDefaultLibrary(bundle: Bundle.main),
               precompiled.makeFunction(name: "prism_layer_vert") != nil,
               precompiled.makeFunction(name: "prism_bgra_to_nv12") != nil {
                lib = precompiled
                self.isUsingPrecompiledMetallib = true
            } else {
                lib = try dev.makeLibrary(source: Self.mslSource, options: nil)
                self.isUsingPrecompiledMetallib = false
            }
            self.library = lib
            let vert = lib.makeFunction(name: "prism_layer_vert")
            let fullQuadVert = lib.makeFunction(name: "prism_fullquad_vert")
            self.vertexFunction = vert
            self.pipelineOverlay = Self.makeBlendPipeline(device: dev, vert: vert, frag: lib.makeFunction(name: "prism_layer_frag_overlay_premul"))
            self.pipelineBlurHBgra = Self.makeOpaquePipeline(device: dev, vert: fullQuadVert, frag: lib.makeFunction(name: "prism_blur_h_bgra"))
            self.pipelineBlurHYuv420 = Self.makeOpaquePipeline(device: dev, vert: fullQuadVert, frag: lib.makeFunction(name: "prism_blur_h_yuv420"))
            self.pipelineBlurHYuv422 = Self.makeOpaquePipeline(device: dev, vert: fullQuadVert, frag: lib.makeFunction(name: "prism_blur_h_yuv422"))
            self.pipelineBlurV = Self.makeOpaquePipeline(device: dev, vert: fullQuadVert, frag: lib.makeFunction(name: "prism_blur_v"))
            if let nv12Fn = lib.makeFunction(name: "prism_bgra_to_nv12") {
                self.computeBGRAtoNV12 = try? dev.makeComputePipelineState(function: nv12Fn)
            } else {
                self.computeBGRAtoNV12 = nil
            }

            // Pre-compile the 3 zero-feature fast default pipelines so frame #1 has zero compile stall
            let baseBGRA = Self.compileSpecializedPipeline(device: dev, library: lib, vert: vert, format: .bgra, features: [])
            let baseYUV420 = Self.compileSpecializedPipeline(device: dev, library: lib, vert: vert, format: .yuv420, features: [])
            let baseYUV422 = Self.compileSpecializedPipeline(device: dev, library: lib, vert: vert, format: .yuv422, features: [])
            if let baseBGRA { specializedPipelines[PipelineVariantKey(format: .bgra, features: [])] = baseBGRA }
            if let baseYUV420 { specializedPipelines[PipelineVariantKey(format: .yuv420, features: [])] = baseYUV420 }
            if let baseYUV422 { specializedPipelines[PipelineVariantKey(format: .yuv422, features: [])] = baseYUV422 }

            self.isAvailable = (
                baseBGRA != nil &&
                baseYUV420 != nil &&
                self.textureCache != nil &&
                self.dummyLUTTexture != nil &&
                self.dummyMatteTexture != nil &&
                self.dummyBGTexture != nil
            )

            // Asynchronously pre-warm the most common specialized variants off the main thread
            // so enabling Virtual BG, Chroma Key, or Color Grading never causes a first-toggle hitch.
            if self.isAvailable {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    guard let self else { return }
                    let commonFeatures: [FeatureFlags] = [
                        [.virtualBG],
                        [.colorGrade],
                        [.chromaKey],
                        [.virtualBG, .colorGrade],
                        [.colorGrade, .sharpen],
                        [.virtualBG, .colorGrade, .sharpen, .skinSmooth]
                    ]
                    for fmt in [SourceFormatKind.yuv420, .bgra, .yuv422] {
                        for feat in commonFeatures {
                            _ = self.pipeline(for: fmt, features: feat)
                        }
                    }
                }
            }
        } catch {
            self.library = nil
            self.vertexFunction = nil
            self.pipelineOverlay = nil
            self.pipelineBlurHBgra = nil
            self.pipelineBlurHYuv420 = nil
            self.pipelineBlurHYuv422 = nil
            self.pipelineBlurV = nil
            self.computeBGRAtoNV12 = nil
            self.isUsingPrecompiledMetallib = false
            self.isAvailable = false
        }
    }

    private static func makeBlendPipeline(device: MTLDevice, vert: MTLFunction?, frag: MTLFunction?) -> MTLRenderPipelineState? {
        guard let vert, let frag else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        let att = desc.colorAttachments[0]!
        att.pixelFormat = .bgra8Unorm
        att.isBlendingEnabled = true
        att.rgbBlendOperation = .add
        att.alphaBlendOperation = .add
        att.sourceRGBBlendFactor = .sourceAlpha
        att.destinationRGBBlendFactor = .oneMinusSourceAlpha
        att.sourceAlphaBlendFactor = .one
        att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: desc)
    }

    private static func makeOpaquePipeline(device: MTLDevice, vert: MTLFunction?, frag: MTLFunction?) -> MTLRenderPipelineState? {
        guard let vert, let frag else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0]!.pixelFormat = .bgra8Unorm
        desc.colorAttachments[0]!.isBlendingEnabled = false
        return try? device.makeRenderPipelineState(descriptor: desc)
    }

    private static func compileSpecializedPipeline(
        device: MTLDevice,
        library: MTLLibrary,
        vert: MTLFunction?,
        format: SourceFormatKind,
        features: FeatureFlags
    ) -> MTLRenderPipelineState? {
        guard let vert else { return nil }
        let fnName: String
        switch format {
        case .bgra:   fnName = "prism_layer_frag_bgra"
        case .yuv420: fnName = "prism_layer_frag_yuv420"
        case .yuv422: fnName = "prism_layer_frag_yuv422"
        }

        let constants = MTLFunctionConstantValues()
        var hasChroma = features.contains(.chromaKey)
        var hasColor  = features.contains(.colorGrade)
        var hasLUT    = features.contains(.customLUT)
        var hasVBG    = features.contains(.virtualBG)
        var hasSharp  = features.contains(.sharpen)
        var hasBeauty = features.contains(.skinSmooth)
        constants.setConstantValue(&hasChroma, type: .bool, index: 0)
        constants.setConstantValue(&hasColor,  type: .bool, index: 1)
        constants.setConstantValue(&hasLUT,    type: .bool, index: 2)
        constants.setConstantValue(&hasVBG,    type: .bool, index: 3)
        constants.setConstantValue(&hasSharp,  type: .bool, index: 4)
        constants.setConstantValue(&hasBeauty, type: .bool, index: 5)

        guard let frag = try? library.makeFunction(name: fnName, constantValues: constants) else {
            return nil
        }
        return makeBlendPipeline(device: device, vert: vert, frag: frag)
    }

    private func pipeline(for format: SourceFormatKind, features: FeatureFlags) -> MTLRenderPipelineState? {
        let key = PipelineVariantKey(format: format, features: features)
        lock.lock()
        if let cached = specializedPipelines[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let dev = device, let lib = library else { return nil }
        guard let compiled = Self.compileSpecializedPipeline(
            device: dev,
            library: lib,
            vert: vertexFunction,
            format: format,
            features: features
        ) else {
            return nil
        }

        lock.lock()
        specializedPipelines[key] = compiled
        lock.unlock()
        return compiled
    }

    // MARK: - Eligibility Checks

    /// Returns `true` when `pixelBuffer` uses a pixel format directly sampled by our fused Metal shaders.
    public static func supportsPixelFormat(_ pixelFormat: OSType) -> Bool {
        switch pixelFormat {
        case kCVPixelFormatType_32BGRA,
             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8,
             kCVPixelFormatType_422YpCbCr8_yuvs:
            return true
        default:
            return false
        }
    }

    /// Returns `true` when `layer` can be rendered in our Tier 1 FP16 Metal pipeline without CoreImage.
    /// Supports Virtual Backgrounds, Chroma Key, Color Grading, Sharpness, Studio Skin Smooth, `.cube` 3D LUTs,
    /// and analytical SDF drop shadows (OPT-02).
    public static func canRenderFast(layer: SceneLayer, sourceConfig: VideoSourceConfig?) -> Bool {
        guard !(layer.chromaKey.enabled && layer.chromaKey.edgeChoke > 0.01) else { return false }
        // Keyed or background-removed transparent cutouts need silhouette drop shadows from CoreImage Tier 2,
        // whereas opaque PiP/Bubble frames use Tier 1 analytical rounded-box SDF drop shadows (OPT-02).
        guard !(layer.transform.dropShadow && (layer.chromaKey.enabled || layer.virtualBackground.mode == .remove)) else { return false }
        guard !layer.faceTracking.autoFraming &&
              (layer.faceTracking.faceEffect == .none || layer.faceTracking.faceEffect == .studioBeauty) else { return false }
        guard layer.color.filterPreset == .none else { return false }
        if let cfg = sourceConfig {
            switch cfg.kind {
            case .webcam, .screenDisplay, .appWindow, .screenRegion:
                return true
            default:
                return false
            }
        }
        return false
    }

    // MARK: - Async Double-Buffered & Synchronous Rendering

    /// Encodes a fused Apple Silicon TBDR Metal render pass and returns an explicit `RenderSubmissionResult`
    /// so callers can distinguish submitted GPU work from busy-GPU skips and unsupported fallback (FIX-11).
    @discardableResult
    public func renderAsyncDetailed(
        layers: [FastLayerInput],
        backgroundColor: RGBA,
        overlayCGImage: CGImage?,
        overlayPixelBuffer: CVPixelBuffer? = nil,
        overlayPixelBufferProvider: (() -> (pixelBuffer: CVPixelBuffer, release: () -> Void)?)? = nil,
        canvasSize: CGSize,
        outputFormat: OutputPixelFormat = .bgra32,
        isThumbnail: Bool = false,
        overlayCompletion: (() -> Void)? = nil,
        completion: @escaping (CVPixelBuffer) -> Void
    ) -> RenderSubmissionResult {
        guard isAvailable else {
            overlayCompletion?()
            return .unavailable
        }
        let sem = isThumbnail ? thumbnailSemaphore : inFlightSemaphore
        guard sem.wait(timeout: .now()) == .success else {
            overlayCompletion?()
            return .skippedBusy
        }

        // Lazy overlay rasterization AFTER acquiring the GPU slot so dropped frames incur zero CPU overlay work.
        var resolvedOverlayPB = overlayPixelBuffer
        var providerRelease: (() -> Void)?
        if resolvedOverlayPB == nil, let provided = overlayPixelBufferProvider?() {
            resolvedOverlayPB = provided.pixelBuffer
            providerRelease = provided.release
        }

        guard let encoded = encodeRenderCommandBuffer(
            layers: layers,
            backgroundColor: backgroundColor,
            overlayCGImage: overlayCGImage,
            overlayPixelBuffer: resolvedOverlayPB,
            canvasSize: canvasSize,
            outputFormat: outputFormat
        ) else {
            providerRelease?()
            overlayCompletion?()
            sem.signal()
            return .unavailable
        }

        let pb = encoded.pixelBuffer
        let retainedCVTextures = encoded.retainedTextures
        let retainedOverlayPB = resolvedOverlayPB
        encoded.commandBuffer.addCompletedHandler { _ in
            withExtendedLifetime((retainedCVTextures, retainedOverlayPB)) {}
            providerRelease?()
            overlayCompletion?()
            sem.signal()
            completion(pb)
        }
        encoded.commandBuffer.commit()
        return .submitted
    }

    @discardableResult
    public func renderAsync(
        layers: [FastLayerInput],
        backgroundColor: RGBA,
        overlayCGImage: CGImage?,
        overlayPixelBuffer: CVPixelBuffer? = nil,
        overlayPixelBufferProvider: (() -> (pixelBuffer: CVPixelBuffer, release: () -> Void)?)? = nil,
        canvasSize: CGSize,
        outputFormat: OutputPixelFormat = .bgra32,
        isThumbnail: Bool = false,
        overlayCompletion: (() -> Void)? = nil,
        completion: @escaping (CVPixelBuffer) -> Void
    ) -> Bool {
        let result = renderAsyncDetailed(
            layers: layers,
            backgroundColor: backgroundColor,
            overlayCGImage: overlayCGImage,
            overlayPixelBuffer: overlayPixelBuffer,
            overlayPixelBufferProvider: overlayPixelBufferProvider,
            canvasSize: canvasSize,
            outputFormat: outputFormat,
            isThumbnail: isThumbnail,
            overlayCompletion: overlayCompletion,
            completion: completion
        )
        switch result {
        case .submitted:
            return true
        case .skippedBusy:
            return !isThumbnail
        case .unavailable:
            return false
        }
    }

    /// Synchronous variant (for unit tests, snapshots, and benchmarks).
    public func renderSync(
        layers: [FastLayerInput],
        backgroundColor: RGBA,
        overlayCGImage: CGImage?,
        overlayPixelBuffer: CVPixelBuffer? = nil,
        canvasSize: CGSize,
        outputFormat: OutputPixelFormat = .bgra32
    ) -> CVPixelBuffer? {
        guard isAvailable else { return nil }
        guard let encoded = encodeRenderCommandBuffer(
            layers: layers,
            backgroundColor: backgroundColor,
            overlayCGImage: overlayCGImage,
            overlayPixelBuffer: overlayPixelBuffer,
            canvasSize: canvasSize,
            outputFormat: outputFormat
        ) else {
            return nil
        }

        encoded.commandBuffer.commit()
        encoded.commandBuffer.waitUntilCompleted()
        withExtendedLifetime((encoded.retainedTextures, overlayPixelBuffer)) {}
        return encoded.pixelBuffer
    }

    /// Flushes Metal texture caches, private intermediate textures, and excess pooled IOSurfaces.
    public func trimMemory(clearAllPools: Bool = false) {
        lock.lock()
        let cache = textureCache
        let pools = Array(poolMap.values)
        if clearAllPools {
            poolMap.removeAll()
            poolLastUsed.removeAll()
            compositeTexCache.removeAll()
            compositeTexOrder.removeAll()
            blurTexCache.removeAll()
            blurTexOrder.removeAll()
            cachedOverlayCGID = nil
            cachedOverlayTexture = nil
            cachedBackdropCGID = nil
            cachedBackdropTexture = nil
            lutTextureCache.removeAll()
            lutTextureCacheOrder.removeAll()
        }
        lock.unlock()

        if let cache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        for pool in pools {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
        }
    }

    // MARK: - Core TBDR Metal Encoding

    private func encodeRenderCommandBuffer(
        layers: [FastLayerInput],
        backgroundColor: RGBA,
        overlayCGImage: CGImage?,
        overlayPixelBuffer: CVPixelBuffer?,
        canvasSize: CGSize,
        outputFormat: OutputPixelFormat
    ) -> (commandBuffer: MTLCommandBuffer, pixelBuffer: CVPixelBuffer, retainedTextures: [CVMetalTexture])? {
        let rawW = max(2, Int(canvasSize.width.rounded()))
        let rawH = max(2, Int(canvasSize.height.rounded()))
        let wantNV12 = (outputFormat == .nv12VideoRange && computeBGRAtoNV12 != nil)
        let w = wantNV12 ? max(2, (rawW + 1) & ~1) : rawW
        let h = wantNV12 ? max(2, (rawH + 1) & ~1) : rawH
        let actualFormat: OutputPixelFormat = wantNV12 ? .nv12VideoRange : .bgra32

        guard let cmdQueue = commandQueue,
              let cache = textureCache,
              let pixelBuffer = acquirePixelBuffer(width: w, height: h, format: actualFormat),
              let cmdBuf = cmdQueue.makeCommandBuffer() else {
            return nil
        }

        var retainedCVTextures: [CVMetalTexture] = []
        retainedCVTextures.reserveCapacity(layers.count * 4 + 4)

        let renderTargetTexture: MTLTexture
        var nv12OutY: MTLTexture? = nil
        var nv12OutCbCr: MTLTexture? = nil

        if actualFormat == .nv12VideoRange {
            guard let privTarget = ensureCompositePrivateTexture(width: w, height: h),
                  let cvY = makeCVTexture(cache: cache, pixelBuffer: pixelBuffer, pixelFormat: .r8Unorm, width: w, height: h, plane: 0),
                  let cvUV = makeCVTexture(cache: cache, pixelBuffer: pixelBuffer, pixelFormat: .rg8Unorm, width: w / 2, height: h / 2, plane: 1),
                  let texY = CVMetalTextureGetTexture(cvY),
                  let texUV = CVMetalTextureGetTexture(cvUV) else {
                return nil
            }
            retainedCVTextures.append(cvY)
            retainedCVTextures.append(cvUV)
            renderTargetTexture = privTarget
            nv12OutY = texY
            nv12OutCbCr = texUV
        } else {
            guard let destCVTex = makeCVTexture(cache: cache, pixelBuffer: pixelBuffer, pixelFormat: .bgra8Unorm, width: w, height: h, plane: 0),
                  let destTexture = CVMetalTextureGetTexture(destCVTex) else {
                return nil
            }
            retainedCVTextures.append(destCVTex)
            renderTargetTexture = destTexture
        }

        // Pre-pass: Prepare source textures & optional 1/4-res lossless-compressed blur for AI Virtual BG `.blur`
        struct PreparedLayer {
            let item: FastLayerInput
            let srcW: Int
            let srcH: Int
            let fmt: OSType
            let formatKind: SourceFormatKind
            let tex0: MTLTexture
            let tex1: MTLTexture?
            let matteTex: MTLTexture?
            let bgTex: MTLTexture?
        }

        var prepared: [PreparedLayer] = []
        prepared.reserveCapacity(layers.count)
        var blurLayerSlotIndex = 0

        for item in layers {
            let pb = item.pixelBuffer
            let srcW = CVPixelBufferGetWidth(pb)
            let srcH = CVPixelBufferGetHeight(pb)
            guard srcW >= 2, srcH >= 2 else { continue }
            let fmt = CVPixelBufferGetPixelFormatType(pb)

            let formatKind: SourceFormatKind
            let tex0: MTLTexture
            let tex1: MTLTexture?

            switch fmt {
            case kCVPixelFormatType_32BGRA:
                guard let cvTex = makeCVTexture(cache: cache, pixelBuffer: pb, pixelFormat: .bgra8Unorm, width: srcW, height: srcH, plane: 0),
                      let mtlTex = CVMetalTextureGetTexture(cvTex) else { continue }
                retainedCVTextures.append(cvTex)
                formatKind = .bgra
                tex0 = mtlTex
                tex1 = nil

            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
                let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
                let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
                let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
                let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
                guard let cvY = makeCVTexture(cache: cache, pixelBuffer: pb, pixelFormat: .r8Unorm, width: yW, height: yH, plane: 0),
                      let cvUV = makeCVTexture(cache: cache, pixelBuffer: pb, pixelFormat: .rg8Unorm, width: uvW, height: uvH, plane: 1),
                      let tY = CVMetalTextureGetTexture(cvY),
                      let tUV = CVMetalTextureGetTexture(cvUV) else { continue }
                retainedCVTextures.append(cvY)
                retainedCVTextures.append(cvUV)
                formatKind = .yuv420
                tex0 = tY
                tex1 = tUV

            case kCVPixelFormatType_422YpCbCr8,
                 kCVPixelFormatType_422YpCbCr8_yuvs:
                let packedW = max(1, srcW / 2)
                guard let cvPacked = makeCVTexture(cache: cache, pixelBuffer: pb, pixelFormat: .rgba8Unorm, width: packedW, height: srcH, plane: 0),
                      let tPacked = CVMetalTextureGetTexture(cvPacked) else { continue }
                retainedCVTextures.append(cvPacked)
                formatKind = .yuv422
                tex0 = tPacked
                tex1 = nil

            default:
                continue
            }

            var matteTex: MTLTexture? = nil
            var bgTex: MTLTexture? = nil
            if let vbg = item.virtualBGMatte, vbg.mode != .off {
                let mW = CVPixelBufferGetWidth(vbg.mattePixelBuffer)
                let mH = CVPixelBufferGetHeight(vbg.mattePixelBuffer)
                if mW >= 2, mH >= 2,
                   let cvMatte = makeCVTexture(cache: cache, pixelBuffer: vbg.mattePixelBuffer, pixelFormat: .r8Unorm, width: mW, height: mH, plane: 0),
                   let tMatte = CVMetalTextureGetTexture(cvMatte) {
                    retainedCVTextures.append(cvMatte)
                    matteTex = tMatte

                    switch vbg.mode {
                    case .blur:
                        let currentBlurSlot = blurLayerSlotIndex
                        blurLayerSlotIndex += 1
                        bgTex = encodeQuarterResGaussianBlur(
                            cmdBuf: cmdBuf,
                            formatKind: formatKind,
                            pixelFormat: fmt,
                            tex0: tex0,
                            tex1: tex1,
                            srcWidth: srcW,
                            srcHeight: srcH,
                            blurRadius: vbg.blurRadius,
                            slotIndex: currentBlurSlot
                        )
                    case .builtInStudio, .customImage:
                        if let cg = vbg.backdropCGImage {
                            bgTex = cachedBackdropMTLTexture(for: cg)
                        }
                    case .customVideo:
                        if let vPB = vbg.backdropVideoBuffer {
                            let vW = CVPixelBufferGetWidth(vPB)
                            let vH = CVPixelBufferGetHeight(vPB)
                            if vW >= 2, vH >= 2,
                               let cvBG = makeCVTexture(cache: cache, pixelBuffer: vPB, pixelFormat: .bgra8Unorm, width: vW, height: vH, plane: 0),
                               let tBG = CVMetalTextureGetTexture(cvBG) {
                                retainedCVTextures.append(cvBG)
                                bgTex = tBG
                            }
                        } else if let cg = vbg.backdropCGImage {
                            bgTex = cachedBackdropMTLTexture(for: cg)
                        }
                    case .off, .remove, .solidColor:
                        break
                    }
                }
            }

            prepared.append(
                PreparedLayer(
                    item: item,
                    srcW: srcW,
                    srcH: srcH,
                    fmt: fmt,
                    formatKind: formatKind,
                    tex0: tex0,
                    tex1: tex1,
                    matteTex: matteTex,
                    bgTex: bgTex
                )
            )
        }

        // Main TBDR Compositing Pass
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = renderTargetTexture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(
            red: backgroundColor.r,
            green: backgroundColor.g,
            blue: backgroundColor.b,
            alpha: backgroundColor.a
        )

        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return nil
        }
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1))

        let resScale = Float(h) / 1080.0

        for p in prepared {
            let item = p.item
            var resolvedLUTTex = dummyLUTTexture
            var lutParams = SIMD4<Float>(0, 0, 0, 0)
            var features: FeatureFlags = []

            if item.layer.chromaKey.enabled {
                features.insert(.chromaKey)
            }
            if !item.layer.color.isBasicIdentity {
                features.insert(.colorGrade)
            }
            let sharpnessVal = Float(min(max(item.layer.color.sharpness, 0.0), 2.5))
            if sharpnessVal > 0.01 {
                features.insert(.sharpen)
            }
            let effectiveBeauty: FaceTrackingProcessor.FastBeautyInput?
            if let supplied = item.faceBeauty, supplied.strength > 0.005 {
                effectiveBeauty = supplied
            } else if item.layer.faceTracking.faceEffect == .studioBeauty,
                      item.layer.faceTracking.beautyStrength > 0.005 {
                effectiveBeauty = FaceTrackingProcessor.FastBeautyInput(
                    strength: Float(min(max(item.layer.faceTracking.beautyStrength, 0.0), 1.0)),
                    faces: []
                )
            } else {
                effectiveBeauty = nil
            }
            if effectiveBeauty != nil {
                features.insert(.skinSmooth)
            }
            if item.layer.color.hasCustomLUT,
               let lutPath = item.layer.color.customLUTPath,
               let lutTex = cached3DLUTTexture(forPath: lutPath),
               lutTex.width >= 2 {
                let dim = Float(lutTex.width)
                let intensity = Float(min(max(item.layer.color.customLUTIntensity, 0.0), 1.0))
                if intensity > 0.001 {
                    lutParams = SIMD4<Float>(intensity, (dim - 1.0) / dim, 0.5 / dim, 0.0)
                    resolvedLUTTex = lutTex
                    features.insert(.customLUT)
                }
            }

            var vbgParams = SIMD4<Float>(0, 0.08, 0, 0)
            var vbgColor = SIMD4<Float>(0, 0, 0, 1)
            let resolvedMatteTex = p.matteTex ?? dummyMatteTexture
            let resolvedBGTex = p.bgTex ?? dummyBGTexture
            if let vbg = item.virtualBGMatte, p.matteTex != nil, vbg.mode != .off {
                let featherSoftness = min(max(vbg.edgeFeather * 0.04, 0.02), 0.45)
                switch vbg.mode {
                case .remove:
                    vbgParams = SIMD4<Float>(1.0, featherSoftness, 0.0, 0.0)
                    features.insert(.virtualBG)
                case .solidColor:
                    vbgParams = SIMD4<Float>(2.0, featherSoftness, 0.0, 0.0)
                    vbgColor = SIMD4<Float>(Float(vbg.solidColor.r), Float(vbg.solidColor.g), Float(vbg.solidColor.b), Float(vbg.solidColor.a))
                    features.insert(.virtualBG)
                case .blur:
                    if p.bgTex != nil {
                        vbgParams = SIMD4<Float>(3.0, featherSoftness, 1.0, 0.0)
                        features.insert(.virtualBG)
                    }
                case .builtInStudio, .customImage, .customVideo:
                    if p.bgTex != nil {
                        vbgParams = SIMD4<Float>(3.0, featherSoftness, 0.0, 0.0)
                        features.insert(.virtualBG)
                    } else {
                        vbgParams = SIMD4<Float>(2.0, featherSoftness, 0.0, 0.0)
                        vbgColor = SIMD4<Float>(Float(vbg.solidColor.r), Float(vbg.solidColor.g), Float(vbg.solidColor.b), 1.0)
                        features.insert(.virtualBG)
                    }
                case .off:
                    break
                }
            }

            guard let pipe = pipeline(for: p.formatKind, features: features) else {
                continue
            }

            var uniforms = buildUniforms(
                layer: item.layer,
                srcWidth: p.srcW,
                srcHeight: p.srcH,
                canvasWidth: w,
                canvasHeight: h,
                resScale: resScale,
                hardware: item.hardwareSettings,
                pixelFormat: p.fmt,
                lutParams: lutParams,
                vbgParams: vbgParams,
                vbgColor: vbgColor,
                sharpness: sharpnessVal,
                faceBeauty: effectiveBeauty
            )

            encoder.setRenderPipelineState(pipe)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            encoder.setFragmentTexture(p.tex0, index: 0)
            if let tex1 = p.tex1 {
                encoder.setFragmentTexture(tex1, index: 1)
            }
            if let lut = resolvedLUTTex {
                encoder.setFragmentTexture(lut, index: 2)
            }
            if let matte = resolvedMatteTex {
                encoder.setFragmentTexture(matte, index: 3)
            }
            if let bg = resolvedBGTex {
                encoder.setFragmentTexture(bg, index: 4)
            }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        // Composite broadcast overlays (Lower Thirds, Clocks, Watermarks, Annotations) in the SAME pass!
        // Prefers zero-copy IOSurface CVPixelBuffer (0 CPU copy, 0 MTLTexture alloc); falls back to CGImage if supplied.
        var resolvedOverlayTex: MTLTexture? = nil
        if let overlayPB = overlayPixelBuffer {
            let ovW = CVPixelBufferGetWidth(overlayPB)
            let ovH = CVPixelBufferGetHeight(overlayPB)
            if ovW >= 1, ovH >= 1,
               let cvOv = makeCVTexture(cache: cache, pixelBuffer: overlayPB, pixelFormat: .bgra8Unorm, width: ovW, height: ovH, plane: 0),
               let tOv = CVMetalTextureGetTexture(cvOv) {
                retainedCVTextures.append(cvOv)
                resolvedOverlayTex = tOv
            }
        } else if let overlayCG = overlayCGImage {
            resolvedOverlayTex = cachedOverlayMTLTexture(for: overlayCG)
        }

        if let pipe = pipelineOverlay,
           let overlayTex = resolvedOverlayTex {
            var ovUniforms = LayerUniforms(
                destRect: SIMD4<Float>(0, 0, Float(w), Float(h)),
                canvasAndRot: SIMD4<Float>(Float(w), Float(h), 0, 1.0),
                uvRect: SIMD4<Float>(0, 0, 1, 1),
                shapeParams: SIMD4<Float>(0, 0, 0, 0),
                borderColor: SIMD4<Float>(0, 0, 0, 0),
                color1: SIMD4<Float>(0, 1, 1, 1),
                color2: SIMD4<Float>(1, 0, 0, 0),
                chroma1: SIMD4<Float>(0, 0, 0, 0),
                chroma2: SIMD4<Float>(0.3, 0.1, 0, 0),
                extra: SIMD4<Float>(1, 0, Float(overlayTex.width), Float(overlayTex.height)),
                lutParams: SIMD4<Float>(0, 0, 0, 0),
                vbgParams: SIMD4<Float>(0, 0, 0, 0),
                vbgColor: SIMD4<Float>(0, 0, 0, 1),
                shadowParams: SIMD4<Float>(0, 0, 0, 0),
                enhanceParams: SIMD4<Float>(0, 0, 0, 0),
                face0Box: SIMD4<Float>(0, 0, 0, 0),
                face0RotEye: SIMD4<Float>(1, 0, 0, 0),
                face0Eyes: SIMD4<Float>(0, 0, 0, 0),
                face1Box: SIMD4<Float>(0, 0, 0, 0),
                face1RotEye: SIMD4<Float>(1, 0, 0, 0),
                face1Eyes: SIMD4<Float>(0, 0, 0, 0)
            )
            encoder.setRenderPipelineState(pipe)
            encoder.setVertexBytes(&ovUniforms, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&ovUniforms, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            encoder.setFragmentTexture(overlayTex, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        encoder.endEncoding()

        // Fused 2x2 FP16 Compute Conversion -> Native NV12 (420v) IOSurface in the SAME command buffer!
        if actualFormat == .nv12VideoRange,
           let computePipe = computeBGRAtoNV12,
           let outY = nv12OutY,
           let outCbCr = nv12OutCbCr,
           let computeEnc = cmdBuf.makeComputeCommandEncoder() {
            computeEnc.setComputePipelineState(computePipe)
            computeEnc.setTexture(renderTargetTexture, index: 0)
            computeEnc.setTexture(outY, index: 1)
            computeEnc.setTexture(outCbCr, index: 2)
            let tgSize = MTLSize(width: 16, height: 16, depth: 1)
            let gridSize = MTLSize(width: w / 2, height: h / 2, depth: 1)
            computeEnc.dispatchThreads(gridSize, threadsPerThreadgroup: tgSize)
            computeEnc.endEncoding()
        }

        // Flush CVMetalTextureCache frequently (every 8 frames, <2us) so 4K IOSurfaces recycle into a 2-buffer pool immediately.
        lock.lock()
        frameCounter &+= 1
        let shouldFlush = (frameCounter % 8 == 0)
        lock.unlock()
        if shouldFlush {
            CVMetalTextureCacheFlush(cache, 0)
        }

        return (cmdBuf, pixelBuffer, retainedCVTextures)
    }

    // MARK: - 1/4-Res 2-Pass Separable Lossless Blur

    private func encodeQuarterResGaussianBlur(
        cmdBuf: MTLCommandBuffer,
        formatKind: SourceFormatKind,
        pixelFormat: OSType,
        tex0: MTLTexture,
        tex1: MTLTexture?,
        srcWidth: Int,
        srcHeight: Int,
        blurRadius: Float,
        slotIndex: Int
    ) -> MTLTexture? {
        let blurW = max(64, srcWidth / 4)
        let blurH = max(64, srcHeight / 4)

        guard let (tmpA, tmpB) = ensureBlurPrivateTexturePair(width: blurW, height: blurH, slotIndex: slotIndex),
              let pipeV = pipelineBlurV else {
            return nil
        }

        let pipeH: MTLRenderPipelineState?
        switch formatKind {
        case .bgra:   pipeH = pipelineBlurHBgra
        case .yuv420: pipeH = pipelineBlurHYuv420
        case .yuv422: pipeH = pipelineBlurHYuv422
        }
        guard let validPipeH = pipeH else { return nil }

        let yuvMode: Float
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: yuvMode = 1.0
        case kCVPixelFormatType_422YpCbCr8: yuvMode = 2.0
        case kCVPixelFormatType_422YpCbCr8_yuvs: yuvMode = 3.0
        default: yuvMode = 0.0
        }

        // Map user blurRadius (1...60) cleanly into 1/4-res texel step multiplier
        let radiusScale = max(0.5, min(blurRadius / 6.0, 6.0))
        var uBlur = BlurUniforms(
            params: SIMD4<Float>(1.0 / Float(blurW), 1.0 / Float(blurH), radiusScale, yuvMode),
            dims: SIMD4<Float>(Float(srcWidth), Float(srcHeight), 0, 0)
        )

        // Pass 1: Horizontal + 4x Downsample -> tmpA
        let passA = MTLRenderPassDescriptor()
        passA.colorAttachments[0].texture = tmpA
        passA.colorAttachments[0].loadAction = .dontCare
        passA.colorAttachments[0].storeAction = .store
        guard let encA = cmdBuf.makeRenderCommandEncoder(descriptor: passA) else { return nil }
        encA.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(blurW), height: Double(blurH), znear: 0, zfar: 1))
        encA.setRenderPipelineState(validPipeH)
        encA.setFragmentBytes(&uBlur, length: MemoryLayout<BlurUniforms>.stride, index: 0)
        encA.setFragmentTexture(tex0, index: 0)
        if let tex1 {
            encA.setFragmentTexture(tex1, index: 1)
        }
        encA.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encA.endEncoding()

        // Pass 2: Vertical -> tmpB
        let passB = MTLRenderPassDescriptor()
        passB.colorAttachments[0].texture = tmpB
        passB.colorAttachments[0].loadAction = .dontCare
        passB.colorAttachments[0].storeAction = .store
        guard let encB = cmdBuf.makeRenderCommandEncoder(descriptor: passB) else { return nil }
        encB.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(blurW), height: Double(blurH), znear: 0, zfar: 1))
        encB.setRenderPipelineState(pipeV)
        encB.setFragmentBytes(&uBlur, length: MemoryLayout<BlurUniforms>.stride, index: 0)
        encB.setFragmentTexture(tmpA, index: 0)
        encB.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encB.endEncoding()

        return tmpB
    }

    /// Allocates or reuses a size-keyed GPU-only private lossless-compressed composite texture (0 Studio Mode thrashing).
    private func ensureCompositePrivateTexture(width: Int, height: Int) -> MTLTexture? {
        guard let dev = device else { return nil }
        let key = TexSizeKey(width: width, height: height)
        lock.lock()
        if let existing = compositeTexCache[key] {
            if compositeTexOrder.last != key {
                compositeTexOrder.removeAll { $0 == key }
                compositeTexOrder.append(key)
            }
            lock.unlock()
            return existing
        }
        lock.unlock()

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        desc.compressionType = .lossless
        guard let created = dev.makeTexture(descriptor: desc) else { return nil }

        lock.lock()
        compositeTexCache[key] = created
        compositeTexOrder.removeAll { $0 == key }
        compositeTexOrder.append(key)
        while compositeTexOrder.count > Self.maxCachedCompositeTextures, let oldest = compositeTexOrder.first {
            compositeTexOrder.removeFirst()
            compositeTexCache.removeValue(forKey: oldest)
        }
        lock.unlock()
        return created
    }

    /// Allocates or reuses a per-layer + size-keyed pair of 1/4-res blur textures so multiple blurred
    /// virtual-background layers in the same frame and alternating Studio Mode sizes never collide or reallocate.
    private func ensureBlurPrivateTexturePair(width: Int, height: Int, slotIndex: Int) -> (MTLTexture, MTLTexture)? {
        guard let dev = device else { return nil }
        let key = BlurTexKey(width: width, height: height, slotIndex: slotIndex)
        lock.lock()
        if let existing = blurTexCache[key] {
            if blurTexOrder.last != key {
                blurTexOrder.removeAll { $0 == key }
                blurTexOrder.append(key)
            }
            lock.unlock()
            return existing
        }
        lock.unlock()

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        desc.compressionType = .lossless
        guard let texA = dev.makeTexture(descriptor: desc),
              let texB = dev.makeTexture(descriptor: desc) else { return nil }

        lock.lock()
        blurTexCache[key] = (texA, texB)
        blurTexOrder.removeAll { $0 == key }
        blurTexOrder.append(key)
        while blurTexOrder.count > Self.maxCachedBlurPairs, let oldest = blurTexOrder.first {
            blurTexOrder.removeFirst()
            blurTexCache.removeValue(forKey: oldest)
        }
        lock.unlock()
        return (texA, texB)
    }

    // MARK: - Uniform Calculation

    private func buildUniforms(
        layer: SceneLayer,
        srcWidth: Int,
        srcHeight: Int,
        canvasWidth: Int,
        canvasHeight: Int,
        resScale: Float,
        hardware: CameraHardwareSettings?,
        pixelFormat: OSType,
        lutParams: SIMD4<Float>,
        vbgParams: SIMD4<Float>,
        vbgColor: SIMD4<Float>,
        sharpness: Float,
        faceBeauty: FaceTrackingProcessor.FastBeautyInput?
    ) -> LayerUniforms {
        let t = layer.transform
        let destX = Float(t.rect.x) * Float(canvasWidth)
        let destY = Float(t.rect.y) * Float(canvasHeight)
        let destW = max(1.0, Float(t.rect.width) * Float(canvasWidth))
        let destH = max(1.0, Float(t.rect.height) * Float(canvasHeight))

        // 1. Edge Crop Insets (normalized 0...0.49)
        let cropL = Float(min(max(t.crop.left, 0), 0.49))
        let cropR = Float(min(max(t.crop.right, 0), 0.49))
        let cropT = Float(min(max(t.crop.top, 0), 0.49))
        let cropB = Float(min(max(t.crop.bottom, 0), 0.49))
        var u0 = cropL
        var v0 = cropT
        var uSpan = max(0.02, 1.0 - cropL - cropR)
        var vSpan = max(0.02, 1.0 - cropT - cropB)

        // 2. Digital Zoom (1x...8x) + Pan (-1...1)
        let zoom = Float(min(max(t.zoom, 1.0), 8.0))
        if zoom > 1.001 {
            let visU = uSpan / zoom
            let visV = vSpan / zoom
            let maxPanU = (uSpan - visU) * 0.5
            let maxPanV = (vSpan - visV) * 0.5
            let rawPanX = Float(min(max(t.panX, -1.0), 1.0))
            let rawPanY = Float(min(max(t.panY, -1.0), 1.0))
            let panX = t.flipHorizontal ? -rawPanX : rawPanX
            let panY = t.flipVertical ? -rawPanY : rawPanY
            u0 = u0 + (uSpan - visU) * 0.5 + panX * maxPanU
            v0 = v0 + (vSpan - visV) * 0.5 + panY * maxPanV
            uSpan = visU
            vSpan = visV
        }

        // 3. Scale Mode (aspectFill / aspectFit / stretch)
        let effSrcW = Float(srcWidth) * uSpan
        let effSrcH = Float(srcHeight) * vSpan
        let srcAspect = effSrcW / max(1.0, effSrcH)
        let dstAspect = destW / max(1.0, destH)

        var finalDestX = destX
        var finalDestY = destY
        var finalDestW = destW
        var finalDestH = destH

        switch t.scaleMode {
        case .aspectFill:
            if srcAspect > dstAspect {
                let keepRatio = dstAspect / srcAspect
                let newUSpan = uSpan * keepRatio
                u0 += (uSpan - newUSpan) * 0.5
                uSpan = newUSpan
            } else if srcAspect < dstAspect {
                let keepRatio = srcAspect / dstAspect
                let newVSpan = vSpan * keepRatio
                v0 += (vSpan - newVSpan) * 0.5
                vSpan = newVSpan
            }
        case .aspectFit:
            if srcAspect > dstAspect {
                let fittedH = destW / max(0.001, srcAspect)
                finalDestY = destY + (destH - fittedH) * 0.5
                finalDestH = fittedH
            } else if srcAspect < dstAspect {
                let fittedW = destH * srcAspect
                finalDestX = destX + (destW - fittedW) * 0.5
                finalDestW = fittedW
            }
        case .stretch:
            break
        }

        let yuvMode: Float
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: yuvMode = 1.0
        case kCVPixelFormatType_422YpCbCr8: yuvMode = 2.0
        case kCVPixelFormatType_422YpCbCr8_yuvs: yuvMode = 3.0
        default: yuvMode = 0.0
        }

        var hwExpMult: Float = 1.0
        var hwWarmth: Float = 0.0
        if let hw = hardware {
            if !hw.autoExposure && abs(hw.exposureBias) > 0.005 {
                hwExpMult = pow(2.0, Float(hw.exposureBias))
            }
            if !hw.autoWhiteBalance && abs(hw.whiteBalanceKelvin - 5200.0) > 10.0 {
                hwWarmth = Float(min(max((hw.whiteBalanceKelvin - 5200.0) / 3000.0, -1.0), 1.0))
            }
        }

        let c = layer.color
        let ck = layer.chromaKey

        return LayerUniforms(
            destRect: SIMD4<Float>(finalDestX, finalDestY, finalDestW, finalDestH),
            canvasAndRot: SIMD4<Float>(
                Float(canvasWidth),
                Float(canvasHeight),
                Float(t.rotationDegrees * .pi / 180.0),
                Float(min(max(t.opacity, 0.0), 1.0))
            ),
            uvRect: SIMD4<Float>(u0, v0, uSpan, vSpan),
            shapeParams: SIMD4<Float>(
                t.flipHorizontal ? 1.0 : 0.0,
                t.flipVertical ? 1.0 : 0.0,
                Float(max(0, t.cornerRadius)) * resScale,
                Float(max(0, t.borderWidth)) * resScale
            ),
            borderColor: SIMD4<Float>(
                Float(t.borderColor.r),
                Float(t.borderColor.g),
                Float(t.borderColor.b),
                Float(t.borderColor.a)
            ),
            color1: SIMD4<Float>(
                Float(c.brightness),
                Float(c.contrast),
                Float(c.saturation),
                pow(2.0, Float(c.exposure))
            ),
            color2: SIMD4<Float>(
                Float(c.gamma),
                Float(c.temperature),
                Float(c.tint),
                Float(c.vignette)
            ),
            chroma1: SIMD4<Float>(
                Float(ck.keyColor.r),
                Float(ck.keyColor.g),
                Float(ck.keyColor.b),
                ck.enabled ? 1.0 : 0.0
            ),
            chroma2: SIMD4<Float>(
                Float(ck.similarity),
                Float(ck.smoothness),
                Float(ck.spillSuppression),
                yuvMode
            ),
            extra: SIMD4<Float>(hwExpMult, hwWarmth, Float(srcWidth), Float(srcHeight)),
            lutParams: lutParams,
            vbgParams: vbgParams,
            vbgColor: vbgColor,
            shadowParams: t.dropShadow
                ? SIMD4<Float>(18.0 * resScale, 6.0 * resScale, 0.42, 1.0)
                : SIMD4<Float>(0, 0, 0, 0),
            enhanceParams: SIMD4<Float>(
                sharpness,
                faceBeauty?.strength ?? 0.0,
                Float(min(faceBeauty?.faces.count ?? 0, 2)),
                0.0
            ),
            face0Box: Self.packFaceBox(faceBeauty?.faces.first),
            face0RotEye: Self.packFaceRotEye(faceBeauty?.faces.first),
            face0Eyes: Self.packFaceEyes(faceBeauty?.faces.first),
            face1Box: Self.packFaceBox(faceBeauty?.faces.dropFirst().first),
            face1RotEye: Self.packFaceRotEye(faceBeauty?.faces.dropFirst().first),
            face1Eyes: Self.packFaceEyes(faceBeauty?.faces.dropFirst().first)
        )
    }

    private static func packFaceBox(_ face: FaceTrackingProcessor.FastBeautyFace?) -> SIMD4<Float> {
        guard let f = face else { return SIMD4<Float>(0, 0, 0, 0) }
        return SIMD4<Float>(f.centerX, f.centerY, 1.0 / max(1.0, f.halfWidth), 1.0 / max(1.0, f.halfHeight))
    }

    private static func packFaceRotEye(_ face: FaceTrackingProcessor.FastBeautyFace?) -> SIMD4<Float> {
        guard let f = face else { return SIMD4<Float>(1, 0, 0, 0) }
        return SIMD4<Float>(cos(f.angleRadians), sin(f.angleRadians), 1.0 / max(1.0, f.eyeHalfWidth), 1.0 / max(1.0, f.eyeHalfHeight))
    }

    private static func packFaceEyes(_ face: FaceTrackingProcessor.FastBeautyFace?) -> SIMD4<Float> {
        guard let f = face else { return SIMD4<Float>(0, 0, 0, 0) }
        return SIMD4<Float>(f.leftEyeX, f.leftEyeY, f.rightEyeX, f.rightEyeY)
    }

    // MARK: - Dummy & Native Hardware 3D LUT Texture Helpers

    private static func makeDummy2DTexture(device: MTLDevice, pixelFormat: MTLPixelFormat, bytes: [UInt8]) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: bytes.count)
            }
        }
        return tex
    }

    private static func makeDummyLUTTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba32Float
        desc.width = 1
        desc.height = 1
        desc.depth = 1
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let identityPixel: [Float] = [0.0, 0.0, 0.0, 1.0]
        identityPixel.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, 1, 1, 1),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: 4 * MemoryLayout<Float>.size,
                bytesPerImage: 4 * MemoryLayout<Float>.size
            )
        }
        return tex
    }

    private func cached3DLUTTexture(forPath path: String) -> MTLTexture? {
        guard let dev = device else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if let cached = lutTextureCache[trimmed] {
            if (now - cached.lastStatCheck) < Self.lutStatThrottleInterval {
                lock.unlock()
                return cached.texture
            }
            lock.unlock()
            let attrs = try? FileManager.default.attributesOfItem(atPath: trimmed)
            let modDate = attrs?[.modificationDate] as? Date
            lock.lock()
            if let current = lutTextureCache[trimmed], current.modDate == modDate {
                lutTextureCache[trimmed] = (modDate: modDate, lastStatCheck: now, texture: current.texture)
                lutTextureCacheOrder.removeAll { $0 == trimmed }
                lutTextureCacheOrder.append(trimmed)
                lock.unlock()
                return current.texture
            }
            lock.unlock()
        } else {
            lock.unlock()
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: trimmed)
        let modDate = attrs?[.modificationDate] as? Date

        guard let parsed = ColorAndEffectsProcessor.loadCubeLUT(path: trimmed) else {
            return nil
        }
        let dim = parsed.dimension
        let bytesPerRow = dim * 4 * MemoryLayout<Float>.size
        let bytesPerImage = dim * dim * 4 * MemoryLayout<Float>.size
        guard dim >= 2, parsed.data.count >= bytesPerImage * dim else {
            return nil
        }

        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba32Float
        desc.width = dim
        desc.height = dim
        desc.depth = dim
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = dev.makeTexture(descriptor: desc) else { return nil }

        parsed.data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, dim, dim, dim),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }

        lock.lock()
        lutTextureCache[trimmed] = (modDate: modDate, lastStatCheck: now, texture: tex)
        lutTextureCacheOrder.removeAll { $0 == trimmed }
        lutTextureCacheOrder.append(trimmed)
        if lutTextureCacheOrder.count > Self.maxCachedLUTTextures, let oldest = lutTextureCacheOrder.first {
            lutTextureCacheOrder.removeFirst()
            lutTextureCache.removeValue(forKey: oldest)
        }
        lock.unlock()

        return tex
    }

    // MARK: - Zero-Copy Texture & Pool Helpers

    private func makeCVTexture(
        cache: CVMetalTextureCache,
        pixelBuffer: CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        width: Int,
        height: Int,
        plane: Int
    ) -> CVMetalTexture? {
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            pixelFormat,
            width,
            height,
            plane,
            &cvTexture
        )
        return status == kCVReturnSuccess ? cvTexture : nil
    }

    private func acquirePixelBuffer(width: Int, height: Int, format: OutputPixelFormat) -> CVPixelBuffer? {
        let key = PoolKey(width: width, height: height, format: format)
        lock.lock()
        poolAccessClock &+= 1
        let nowTick = poolAccessClock
        let pool: CVPixelBufferPool?
        if let existing = poolMap[key] {
            poolLastUsed[key] = nowTick
            pool = existing
        } else {
            if poolMap.count >= 3, let lruKey = poolLastUsed.min(by: { $0.value < $1.value })?.key {
                if let evictedPool = poolMap.removeValue(forKey: lruKey) {
                    CVPixelBufferPoolFlush(evictedPool, .excessBuffers)
                }
                poolLastUsed.removeValue(forKey: lruKey)
            }
            let cvFormat: OSType = (format == .nv12VideoRange)
                ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                : kCVPixelFormatType_32BGRA
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 2,
                kCVPixelBufferPoolMaximumBufferAgeKey as String: 1.5
            ]
            let pbAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: cvFormat,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var created: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &created)
            if status == kCVReturnSuccess, let valid = created {
                poolMap[key] = valid
                poolLastUsed[key] = nowTick
                pool = valid
            } else {
                pool = nil
            }
        }
        lock.unlock()

        guard let validPool = pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, validPool, &pb) == kCVReturnSuccess,
              let validPB = pb else {
            return nil
        }

        if format == .nv12VideoRange {
            // Explicit Rec.709 Video-Range color attachments so WindowServer, QuickTime, & VideoToolbox
            // render pixel-identical sRGB/Rec.709 colors with zero gamma shift.
            CVBufferSetAttachment(validPB, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(validPB, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(validPB, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        return validPB
    }

    private func uploadCGImageTexture(_ cgImage: CGImage) -> MTLTexture? {
        guard let dev = device else { return nil }
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 1, h >= 1 else { return nil }

        let bytesPerRow = w * 4
        var rawData = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rawData,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = dev.makeTexture(descriptor: desc) else { return nil }
        rawData.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
        }
        return tex
    }

    private func cachedOverlayMTLTexture(for cgImage: CGImage) -> MTLTexture? {
        let cgID = ObjectIdentifier(cgImage)
        lock.lock()
        if cachedOverlayCGID == cgID, let existing = cachedOverlayTexture {
            lock.unlock()
            return existing
        }
        lock.unlock()

        guard let tex = uploadCGImageTexture(cgImage) else { return nil }
        lock.lock()
        cachedOverlayCGID = cgID
        cachedOverlayTexture = tex
        lock.unlock()
        return tex
    }

    private func cachedBackdropMTLTexture(for cgImage: CGImage) -> MTLTexture? {
        let cgID = ObjectIdentifier(cgImage)
        lock.lock()
        if cachedBackdropCGID == cgID, let existing = cachedBackdropTexture {
            lock.unlock()
            return existing
        }
        lock.unlock()

        guard let tex = uploadCGImageTexture(cgImage) else { return nil }
        lock.lock()
        cachedBackdropCGID = cgID
        cachedBackdropTexture = tex
        lock.unlock()
        return tex
    }
}

private extension ColorAdjustment {
    /// True when all basic color sliders & vignette are neutral (independent of custom `.cube` LUT).
    var isBasicIdentity: Bool {
        abs(brightness) < 0.001 &&
        abs(contrast - 1.0) < 0.001 &&
        abs(saturation - 1.0) < 0.001 &&
        abs(exposure) < 0.001 &&
        abs(gamma - 1.0) < 0.001 &&
        abs(temperature) < 0.001 &&
        abs(tint) < 0.001 &&
        abs(vignette) < 0.001
    }
}
