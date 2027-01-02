#include <metal_stdlib>
using namespace metal;

// MARK: - PrismCam Studio Precompiled Metal Shader Library
// Compiled by Xcode into `default.metallib` for zero-compile-time app startup on Apple Silicon.

// Function Constants for Tier 1 TBDR Compositor Specialization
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
                alpha *= matte;
            } else if (mode < 2.5f) {
                rgb = mix(half3(u.vbgColor.rgb), rgb, matte);
            } else {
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

// MARK: - CoreImage Fallback Chroma Key Compute Kernel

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

static inline float ck_smoothstep_clamped(float edge0, float edge1, float x) {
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

    float3 rgb = clamp(src.rgb / inAlpha, 0.0f, 1.0f);
    float Y  =  0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
    float Cb = -0.11457f * rgb.r - 0.38543f * rgb.g + 0.50000f * rgb.b;
    float Cr =  0.50000f * rgb.r - 0.45415f * rgb.g - 0.04585f * rgb.b;

    float2 pixelChroma = float2(Cb, Cr);
    float2 keyChroma = float2(u.keyCb, u.keyCr);
    float dist = length(pixelChroma - keyChroma);

    float keyAlpha = ck_smoothstep_clamped(u.similarity, u.similarity + max(u.smoothness, 0.001f), dist);

    float keyLen = length(keyChroma);
    if (u.spillSuppression > 0.001f && keyLen > 0.001f && keyAlpha > 0.0001f) {
        float2 keyDir = keyChroma / keyLen;
        float proj = dot(pixelChroma, keyDir);
        if (proj > 0.0f) {
            float edgeProximity = 1.0f - ck_smoothstep_clamped(
                u.similarity,
                u.similarity + max(u.smoothness, 0.001f) + 0.24f,
                dist
            );
            float spillWeight = clamp(u.spillSuppression * max(edgeProximity, 0.55f), 0.0f, 1.0f);
            float2 despilled = pixelChroma - keyDir * (proj * spillWeight);

            float dr = Y + 1.5748f * despilled.y;
            float dg = Y - 0.18733f * despilled.x - 0.46812f * despilled.y;
            float db = Y + 1.8556f * despilled.x;
            rgb = clamp(float3(dr, dg, db), 0.0f, 1.0f);
        }
    }

    float finalAlpha = clamp(inAlpha * keyAlpha, 0.0f, 1.0f);
    outTex.write(float4(rgb * finalAlpha, finalAlpha), gid);
}
