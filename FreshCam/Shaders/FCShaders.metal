#include <metal_stdlib>
using namespace metal;

// MARK: - Shared Helpers

static inline float fcLuma(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

static inline float fcHash21(float2 p) {
    p = fract(p * float2(123.34f, 456.21f));
    p += dot(p, p + 45.32f);
    return fract(p.x * p.y);
}

static inline float3 fcLinearP3ToSRGB(float3 linearP3) {
    float3 srgbLin = float3(
         1.224745266f * linearP3.r - 0.224904365f * linearP3.g,
        -0.042057996f * linearP3.r + 1.042081006f * linearP3.g - 0.000079000f * linearP3.b,
        -0.019642282f * linearP3.r - 0.078654917f * linearP3.g + 1.098537199f * linearP3.b
    );
    srgbLin = max(srgbLin, float3(0.0f));
    float3 low = srgbLin * 12.92f;
    float3 high = 1.055f * pow(srgbLin, float3(1.0f / 2.4f)) - 0.055f;
    return clamp(select(high, low, srgbLin <= float3(0.0031308f)), 0.0f, 1.0f);
}

static inline float fcSkinProbability(float3 linearP3) {
    float3 rgb = fcLinearP3ToSRGB(linearP3);
    float r = rgb.r * 255.0f;
    float g = rgb.g * 255.0f;
    float b = rgb.b * 255.0f;
    float y  =  0.299f * r + 0.587f * g + 0.114f * b;
    float cb = 128.0f - 0.168736f * r - 0.331264f * g + 0.5f * b;
    float cr = 128.0f + 0.5f * r - 0.418688f * g - 0.081312f * b;
    float cbW = smoothstep(70.0f, 86.0f, cb) * (1.0f - smoothstep(122.0f, 138.0f, cb));
    float crW = smoothstep(127.0f, 139.0f, cr) * (1.0f - smoothstep(170.0f, 186.0f, cr));
    float lumW = smoothstep(20.0f, 52.0f, y);
    return clamp(cbW * crW * lumW, 0.0f, 1.0f);
}

static inline uint fcCFAColour(int x, int y, uint pattern) {
    uint px = uint(x & 1);
    uint py = uint(y & 1);
    if (pattern == 0u) { // RGGB
        if (py == 0u) return px == 0u ? 0u : 1u;
        return px == 0u ? 1u : 2u;
    }
    if (pattern == 1u) { // BGGR
        if (py == 0u) return px == 0u ? 2u : 1u;
        return px == 0u ? 1u : 0u;
    }
    if (pattern == 2u) { // GRBG
        if (py == 0u) return px == 0u ? 1u : 0u;
        return px == 0u ? 2u : 1u;
    }
    // GBRG
    if (py == 0u) return px == 0u ? 1u : 2u;
    return px == 0u ? 0u : 1u;
}

// MARK: - 1. Incremental 3..12 Frame Bayer RAW Accumulator (Even-CFA Parity + Ghost Rejection)

struct FCBayerAccumParams {
    uint width;
    uint height;
    uint cfaPattern;
    uint refRowBytes;
    uint candRowBytes;
    int shiftX;
    int shiftY;
    float exposureScale;
    uint isFirstFrame;
    uint isReferenceFrame;
    float blackR;
    float blackG;
    float blackB;
    float whiteR;
    float whiteG;
    float whiteB;
    float ghostThreshold;
    float reserved;
};

static inline float fcReadNormalizedBayer(
    device const ushort *buf,
    uint rowBytes,
    int x,
    int y,
    constant FCBayerAccumParams &p
) {
    int sx = clamp(x, 0, int(p.width) - 1);
    int sy = clamp(y, 0, int(p.height) - 1);
    uint idx = uint(sy) * (rowBytes / 2u) + uint(sx);
    float raw = float(buf[idx] & 0x3FFFu);
    uint col = fcCFAColour(sx, sy, p.cfaPattern);
    float blk = (col == 0u) ? p.blackR : ((col == 1u) ? p.blackG : p.blackB);
    float wht = (col == 0u) ? p.whiteR : ((col == 1u) ? p.whiteG : p.whiteB);
    return clamp((raw - blk) / max(wht - blk, 1.0f), 0.0f, 1.0f);
}

kernel void fcBayerAccumulate(
    device const ushort *refBuf [[buffer(0)]],
    device const ushort *candBuf [[buffer(1)]],
    texture2d<float, access::read> prevVal [[texture(0)]],
    texture2d<float, access::read> prevWeight [[texture(1)]],
    texture2d<float, access::write> outVal [[texture(2)]],
    texture2d<float, access::write> outWeight [[texture(3)]],
    constant FCBayerAccumParams &p [[buffer(2)]],
    device atomic_uint *ghostCounter [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    int x = int(gid.x);
    int y = int(gid.y);

    // Strictly enforce even CFA shifts so R/G/B photosite parity can never flip
    int evenShiftX = p.shiftX - (p.shiftX & 1);
    int evenShiftY = p.shiftY - (p.shiftY & 1);
    int parityX = x & 1;
    int parityY = y & 1;
    int maxX = ((int(p.width) - 1) & ~1) | parityX;
    if (maxX >= int(p.width)) maxX -= 2;
    int maxY = ((int(p.height) - 1) & ~1) | parityY;
    if (maxY >= int(p.height)) maxY -= 2;
    int cx = clamp(x + evenShiftX, parityX, max(parityX, maxX));
    int cy = clamp(y + evenShiftY, parityY, max(parityY, maxY));

    float refSample = fcReadNormalizedBayer(refBuf, p.refRowBytes, x, y, p);
    float candSample = fcReadNormalizedBayer(candBuf, p.candRowBytes, cx, cy, p);
    float scale = max(p.exposureScale, 0.001f);
    float radiance = candSample * scale;

    // Shot-noise optimal confidence weighting:
    // - Long bracket frames (scale < 1) get boosted in dark shadows and cleanly rejected when clipped (> 0.96).
    // - Short reference frame dominates highlights so skies/lights never clip or turn pink.
    float shadowConf = smoothstep(0.0005f, 0.025f, candSample);
    float highlightConf = 1.0f - smoothstep(0.84f, 0.975f, candSample);
    float conf = (p.isReferenceFrame != 0u)
        ? max(shadowConf * highlightConf, 0.06f)
        : (shadowConf * highlightConf);

    float variance = max(candSample * scale * scale + 0.00025f * scale * scale, 0.00025f);
    float weight = conf / variance;

    // Same-CFA 3x3 patch consistency check (step=2) to reject local hand/subject motion ghosts
    if (p.isReferenceFrame == 0u && refSample > 0.015f && refSample < 0.94f) {
        float diffSum = 0.0f;
        float refPatch = 0.0f;
        for (int dy = -2; dy <= 2; dy += 2) {
            for (int dx = -2; dx <= 2; dx += 2) {
                float rN = fcReadNormalizedBayer(refBuf, p.refRowBytes, x + dx, y + dy, p);
                float cN = fcReadNormalizedBayer(candBuf, p.candRowBytes, cx + dx, cy + dy, p) * scale;
                diffSum += abs(cN - rN);
                refPatch += rN;
            }
        }
        float mad = diffSum / 9.0f;
        float meanRef = refPatch / 9.0f;
        float thresh = p.ghostThreshold * max(meanRef, 0.08f);
        if (mad > thresh) {
            atomic_fetch_add_explicit(ghostCounter, 1u, memory_order_relaxed);
            float shrink = exp(-pow((mad - thresh) / max(thresh, 0.02f), 2.0f) * 3.0f);
            weight *= max(shrink, 0.005f);
        }
    }

    float accV = (p.isFirstFrame != 0u) ? 0.0f : prevVal.read(gid).r;
    float accW = (p.isFirstFrame != 0u) ? 0.0f : prevWeight.read(gid).r;
    if (isfinite(weight) && isfinite(radiance) && weight > 0.0f) {
        accV += radiance * weight;
        accW += weight;
    }

    outVal.write(float4(accV, 0.0f, 0.0f, 1.0f), gid);
    outWeight.write(float4(accW, 0.0f, 0.0f, 1.0f), gid);
}

kernel void fcBayerFinalize(
    texture2d<float, access::read> accVal [[texture(0)]],
    texture2d<float, access::read> accWeight [[texture(1)]],
    texture2d<half, access::write> mergedBayer [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= mergedBayer.get_width() || gid.y >= mergedBayer.get_height()) return;
    float v = accVal.read(gid).r;
    float w = max(accWeight.read(gid).r, 1e-6f);
    float res = v / w;
    if (!isfinite(res) || res < 0.0f) res = 0.0f;
    mergedBayer.write(half4(half(res), half(0.0f), half(0.0f), half(1.0f)), gid);
}

// MARK: - 2. RCD-Inspired Directional Demosaic + Highlight Color Recovery + D50->DisplayP3

struct FCBayerDemosaicParams {
    uint width;
    uint height;
    uint cfaPattern;
    float highlightCeiling;
    float wbR;
    float wbG;
    float wbB;
    float exposureBoost;
    float m00; float m01; float m02;
    float m10; float m11; float m12;
    float m20; float m21; float m22;
};

static inline float fcReadHalfBayer(texture2d<half, access::read> bayer, int x, int y) {
    int sx = clamp(x, 0, int(bayer.get_width()) - 1);
    int sy = clamp(y, 0, int(bayer.get_height()) - 1);
    return float(bayer.read(uint2(uint(sx), uint(sy))).r);
}

static inline float fcInterpGreenAtRB(texture2d<half, access::read> bayer, int x, int y) {
    float c  = fcReadHalfBayer(bayer, x, y);
    float l1 = fcReadHalfBayer(bayer, x - 1, y);
    float r1 = fcReadHalfBayer(bayer, x + 1, y);
    float u1 = fcReadHalfBayer(bayer, x, y - 1);
    float d1 = fcReadHalfBayer(bayer, x, y + 1);
    float l2 = fcReadHalfBayer(bayer, x - 2, y);
    float r2 = fcReadHalfBayer(bayer, x + 2, y);
    float u2 = fcReadHalfBayer(bayer, x, y - 2);
    float d2 = fcReadHalfBayer(bayer, x, y + 2);

    // Ratio-Corrected Directional (RCD-style) smooth directional weight instead of hard branch
    float gH = 0.5f * (l1 + r1) + 0.25f * (2.0f * c - l2 - r2);
    float gV = 0.5f * (u1 + d1) + 0.25f * (2.0f * c - u2 - d2);
    float gradH = abs(l1 - r1) + 0.5f * abs(2.0f * c - l2 - r2) + 1e-5f;
    float gradV = abs(u1 - d1) + 0.5f * abs(2.0f * c - u2 - d2) + 1e-5f;
    float wH = 1.0f / (gradH * gradH);
    float wV = 1.0f / (gradV * gradV);
    return max((gH * wH + gV * wV) / (wH + wV), 0.0f);
}

kernel void fcBayerRCDDemosaic(
    texture2d<half, access::read> bayer [[texture(0)]],
    texture2d<half, access::write> output [[texture(1)]],
    constant FCBayerDemosaicParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.width || gid.y >= p.height) return;
    int x = int(gid.x);
    int y = int(gid.y);
    uint site = fcCFAColour(x, y, p.cfaPattern);
    float c = fcReadHalfBayer(bayer, x, y);

    float red = 0.0f;
    float green = 0.0f;
    float blue = 0.0f;

    if (site == 0u || site == 2u) {
        green = fcInterpGreenAtRB(bayer, x, y);

        // Color-difference interpolation across diagonals: (C - G) stays smooth across edges!
        float ul = fcReadHalfBayer(bayer, x - 1, y - 1) - fcInterpGreenAtRB(bayer, x - 1, y - 1);
        float ur = fcReadHalfBayer(bayer, x + 1, y - 1) - fcInterpGreenAtRB(bayer, x + 1, y - 1);
        float ll = fcReadHalfBayer(bayer, x - 1, y + 1) - fcInterpGreenAtRB(bayer, x - 1, y + 1);
        float lr = fcReadHalfBayer(bayer, x + 1, y + 1) - fcInterpGreenAtRB(bayer, x + 1, y + 1);

        // Directional diagonal weighting (P/Q diagonals) reduces color moire on fine hair/fabrics
        float gradP = abs(ul - lr) + 1e-5f;
        float gradQ = abs(ur - ll) + 1e-5f;
        float wP = 1.0f / (gradP * gradP);
        float wQ = 1.0f / (gradQ * gradQ);
        float oppDiff = (0.5f * (ul + lr) * wP + 0.5f * (ur + ll) * wQ) / (wP + wQ);
        float opp = max(green + oppDiff, 0.0f);

        if (site == 0u) {
            red = c;
            blue = opp;
        } else {
            blue = c;
            red = opp;
        }
    } else {
        green = c;
        bool redHorizontal = (fcCFAColour(x - 1, y, p.cfaPattern) == 0u);
        float lDiff = fcReadHalfBayer(bayer, x - 1, y) - fcInterpGreenAtRB(bayer, x - 1, y);
        float rDiff = fcReadHalfBayer(bayer, x + 1, y) - fcInterpGreenAtRB(bayer, x + 1, y);
        float uDiff = fcReadHalfBayer(bayer, x, y - 1) - fcInterpGreenAtRB(bayer, x, y - 1);
        float dDiff = fcReadHalfBayer(bayer, x, y + 1) - fcInterpGreenAtRB(bayer, x, y + 1);

        float horiz = max(green + 0.5f * (lDiff + rDiff), 0.0f);
        float vert  = max(green + 0.5f * (uDiff + dDiff), 0.0f);
        if (redHorizontal) {
            red = horiz;
            blue = vert;
        } else {
            red = vert;
            blue = horiz;
        }
    }

    float rawPeak = max(red, max(green, blue));
    float3 camRGB = float3(
        max(red * p.wbR, 0.0f),
        max(green * p.wbG, 0.0f),
        max(blue * p.wbB, 0.0f)
    );

    // Highlight color-propagation recovery: clipped raw highlights desaturate cleanly to neutral white
    // instead of turning magenta/pink when R/B gains exceed green gain.
    if (p.highlightCeiling > 0.1f) {
        float satBlend = smoothstep(p.highlightCeiling * 0.84f, p.highlightCeiling * 0.99f, rawPeak);
        if (satBlend > 0.001f) {
            float neutral = max(camRGB.g, min(camRGB.r, camRGB.b));
            camRGB = mix(camRGB, float3(neutral), satBlend);
        }
    }

    camRGB *= max(p.exposureBoost, 0.1f);

    float3 displayP3 = float3(
        p.m00 * camRGB.r + p.m01 * camRGB.g + p.m02 * camRGB.b,
        p.m10 * camRGB.r + p.m11 * camRGB.g + p.m12 * camRGB.b,
        p.m20 * camRGB.r + p.m21 * camRGB.g + p.m22 * camRGB.b
    );
    if (!all(isfinite(displayP3))) displayP3 = camRGB;
    displayP3 = max(displayP3, float3(0.0f));
    output.write(half4(half3(displayP3), half(1.0f)), gid);
}

// MARK: - 3. DSLR Capture Sharpening (Noise-Variance Masked Optical Deconvolution)

struct FCSharpenParams {
    float strength;
    float noiseFloor;
    float haloLimit;
    float reserved;
};

kernel void fcCaptureSharpening(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant FCSharpenParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 center = inTex.read(gid);
    if (p.strength < 0.005f || gid.x == 0 || gid.y == 0 || gid.x + 1 >= w || gid.y + 1 >= h) {
        outTex.write(center, gid);
        return;
    }

    float cL = fcLuma(center.rgb);
    float nL = fcLuma(inTex.read(uint2(gid.x, gid.y - 1)).rgb);
    float sL = fcLuma(inTex.read(uint2(gid.x, gid.y + 1)).rgb);
    float eL = fcLuma(inTex.read(uint2(gid.x + 1, gid.y)).rgb);
    float wL = fcLuma(inTex.read(uint2(gid.x - 1, gid.y)).rgb);
    float neL = fcLuma(inTex.read(uint2(gid.x + 1, gid.y - 1)).rgb);
    float nwL = fcLuma(inTex.read(uint2(gid.x - 1, gid.y - 1)).rgb);
    float seL = fcLuma(inTex.read(uint2(gid.x + 1, gid.y + 1)).rgb);
    float swL = fcLuma(inTex.read(uint2(gid.x - 1, gid.y + 1)).rgb);

    float blurL = (4.0f * cL + 2.0f * (nL + sL + eL + wL) + (neL + nwL + seL + swL)) / 16.0f;
    float detail = cL - blurL;

    // Local edge energy gates sharpening so flat noisy shadows stay smooth
    float gx = (eL - wL) * 0.5f;
    float gy = (sL - nL) * 0.5f;
    float edgeMag = sqrt(gx * gx + gy * gy);
    float mask = smoothstep(p.noiseFloor, p.noiseFloor * 4.0f, edgeMag);

    float clampedDetail = clamp(detail * p.strength * 1.45f * mask, -p.haloLimit, p.haloLimit);
    float targetL = max(cL + clampedDetail, 0.0f);
    float ratio = (cL > 1e-4f) ? (targetL / cL) : 1.0f;
    outTex.write(float4(max(center.rgb * ratio, float3(0.0f)), center.a), gid);
}

// MARK: - 4. 16-bit Half-Float RGB HDR Merge (Front Camera & Fallback Bursts)

struct FCRGBHDRMergeParams {
    float ghostThreshold;
    float wellExposedSigma;
    float isFirstFrame;
    float isReferenceFrame;
};

kernel void fcRGBHDRMerge(
    texture2d<float, access::read> refTex [[texture(0)]],
    texture2d<float, access::read> frameTex [[texture(1)]],
    texture2d<float, access::read> accColor [[texture(2)]],
    texture2d<float, access::read> accWeight [[texture(3)]],
    texture2d<float, access::write> outColor [[texture(4)]],
    texture2d<float, access::write> outWeight [[texture(5)]],
    constant FCRGBHDRMergeParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outColor.get_width() || gid.y >= outColor.get_height()) return;
    float3 refC = max(refTex.read(gid).rgb, float3(0.0f));
    float3 curC = max(frameTex.read(gid).rgb, float3(0.0f));

    float sigma2 = max(2.0f * p.wellExposedSigma * p.wellExposedSigma, 1e-4f);
    float curL = fcLuma(curC);
    float d = clamp(curL, 0.0f, 1.5f) - 0.45f;
    float wExp = exp(-(d * d) / sigma2);

    float refL = max(fcLuma(refC), 0.04f);
    float curLSafe = max(curL, 0.04f);
    float3 refNorm = refC / refL;
    float3 curNorm = curC / curLSafe;
    float dist = length(curNorm - refNorm) * 0.6f + abs(curL - refL) * 0.4f;
    float ghostW = (p.isReferenceFrame > 0.5f)
        ? 1.0f
        : (1.0f - smoothstep(p.ghostThreshold * 0.6f, p.ghostThreshold * 1.6f, dist));

    float w = max(wExp * mix(0.03f, 1.0f, ghostW), (p.isReferenceFrame > 0.5f) ? 0.15f : 0.01f);
    float3 prevC = (p.isFirstFrame > 0.5f) ? float3(0.0f) : accColor.read(gid).rgb;
    float prevW = (p.isFirstFrame > 0.5f) ? 0.0f : accWeight.read(gid).r;

    outColor.write(float4(prevC + curC * w, 1.0f), gid);
    outWeight.write(float4(prevW + w, 0.0f, 0.0f, 1.0f), gid);
}

kernel void fcRGBHDRNormalize(
    texture2d<float, access::read> accColor [[texture(0)]],
    texture2d<float, access::read> accWeight [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    float3 sumC = accColor.read(gid).rgb;
    float sumW = max(accWeight.read(gid).r, 1e-5f);
    outTex.write(float4(max(sumC / sumW, float3(0.0f)), 1.0f), gid);
}

// MARK: - 5. AgX DSLR Scene-Referred Tone Mapper (Preserves Skin Tones & Natural Highlights)

struct FCAgXParams {
    float exposureEV;
    float shadowLift;
    float highlightRecover;
    float contrast;
    float vibrance;
    float warmth;
    uint applyAgXCurve;
    float reserved1;
};

static inline float3 fcAgXDefaultContrastApprox(float3 x) {
    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    return + 15.5f     * x4 * x2
           - 40.14f    * x4 * x
           + 31.96f    * x4
           - 6.868f    * x2 * x
           + 0.4298f   * x2
           + 0.1191f   * x
           - 0.00232f;
}

static inline float3 fcApplyAgX(float3 linearRGB) {
    // AgX inset matrix (smooth highlight rolloff without hue skew on skin/gold/sky)
    const float3x3 agxInset = float3x3(
        float3(0.842479062253094f, 0.0423282422610123f, 0.0423756549057051f),
        float3(0.0784335999999992f, 0.878468636469772f, 0.0784336f),
        float3(0.0792237451477643f, 0.0791661274605434f, 0.879142973793104f)
    );
    const float3x3 agxOutset = float3x3(
        float3( 1.19687900512017f,  -0.0528968517574562f, -0.0529716355144438f),
        float3(-0.0980208811401368f, 1.15190312990417f,   -0.0980434501171241f),
        float3(-0.0990297440797205f,-0.0989611768448433f,  1.15107367264116f)
    );

    float3 val = max(linearRGB, float3(1e-6f));
    val = agxInset * val;
    val = clamp(log2(val), -12.47393f, 4.026069f);
    val = (val - (-12.47393f)) / (4.026069f - (-12.47393f));
    val = fcAgXDefaultContrastApprox(val);
    val = agxOutset * val;
    val = clamp(val, 0.0f, 1.0f);
    // Convert AgX display-encoded curve back to linear working space for CIContext output
    return pow(val, float3(2.2f));
}

kernel void fcAgXToneMap(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant FCAgXParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    float4 px = inTex.read(gid);
    float3 c = max(px.rgb, float3(0.0f));

    // Exposure & Warmth in scene-linear space
    c *= exp2(p.exposureEV);
    if (abs(p.warmth) > 0.005f) {
        c.r *= (1.0f + p.warmth * 0.14f);
        c.b *= (1.0f - p.warmth * 0.14f);
    }

    // Smooth shadow recovery & highlight compression before AgX curve
    float lum = fcLuma(c);
    if (abs(p.shadowLift) > 0.005f) {
        float shMask = pow(clamp(1.0f - clamp(lum, 0.0f, 1.0f), 0.0f, 1.0f), 1.9f);
        c *= exp2(p.shadowLift * 1.35f * shMask);
    }
    if (abs(p.highlightRecover) > 0.005f) {
        float hiMask = smoothstep(0.45f, 1.8f, lum);
        c *= exp2(-p.highlightRecover * 1.05f * hiMask);
    }

    float3 mapped = (p.applyAgXCurve != 0u) ? fcApplyAgX(c) : clamp(c / (1.0f + max(c - float3(0.85f), float3(0.0f)) * 0.25f), 0.0f, 1.0f);

    // Midtone contrast & natural vibrance (protects saturated skin tones)
    if (abs(p.contrast) > 0.005f) {
        float mL = max(fcLuma(mapped), 1e-5f);
        float pivot = 0.18f;
        float adjL = pivot * pow(mL / pivot, 1.0f + p.contrast * 0.75f);
        mapped = clamp(mapped * (adjL / mL), 0.0f, 1.0f);
    }
    if (abs(p.vibrance) > 0.005f) {
        float mx = max(mapped.r, max(mapped.g, mapped.b));
        float mn = min(mapped.r, min(mapped.g, mapped.b));
        float sat = (mx > 1e-4f) ? ((mx - mn) / mx) : 0.0f;
        float l = fcLuma(mapped);
        float amt = p.vibrance * (1.0f - sat * 0.65f);
        mapped = clamp(mix(float3(l), mapped, 1.0f + amt), 0.0f, 1.0f);
    }

    outTex.write(float4(mapped, px.a), gid);
}

// MARK: - 6. Night Sight Adaptive Brightness Lift & Shadow Recovery

struct FCNightSightParams {
    float gain;
    float shadowLift;
    float highlightRoll;
    float contrast;
};

kernel void fcNightSightBoost(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant FCNightSightParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    float4 px = inTex.read(gid);
    float3 c = max(px.rgb, float3(0.0f));

    c *= max(p.gain, 1.0f);
    float lum = fcLuma(c);
    float shMask = smoothstep(0.0015f, 0.025f, lum) * pow(clamp(1.0f - clamp(lum, 0.0f, 1.0f), 0.0f, 1.0f), 1.6f);
    c *= (1.0f + p.shadowLift * shMask * 1.5f);

    // Keep extended-linear headroom smoothly compressed for bright street lamps
    float boostedL = max(fcLuma(c), 1e-5f);
    float shoulder = boostedL / (1.0f + boostedL * 0.45f * clamp(p.highlightRoll, 0.0f, 1.0f));
    c *= (shoulder / boostedL);

    float outL = fcLuma(c);
    c = mix(float3(outL), c, 1.06f);
    outTex.write(float4(max(c, float3(0.0f)), px.a), gid);
}

// MARK: - 7. Edge-Aware Chroma-First Denoise (Night Sight & High-ISO RAW)

struct FCChromaDenoiseParams {
    float strength;
    float reserved0;
    float reserved1;
    float reserved2;
};

kernel void fcChromaDenoise(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant FCChromaDenoiseParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 center = inTex.read(gid);
    if (p.strength < 0.005f) {
        outTex.write(center, gid);
        return;
    }

    float cL = fcLuma(center.rgb);
    float3 cChroma = center.rgb - float3(cL);
    float3 sumChroma = float3(0.0f);
    float sumW = 0.0f;

    for (int dy = -2; dy <= 2; dy++) {
        int sy = clamp(int(gid.y) + dy * 2, 0, int(h) - 1);
        for (int dx = -2; dx <= 2; dx++) {
            int sx = clamp(int(gid.x) + dx * 2, 0, int(w) - 1);
            float3 s = inTex.read(uint2(sx, sy)).rgb;
            float sL = fcLuma(s);
            float dl = sL - cL;
            float wEdge = exp(-(dl * dl) * 30.0f);
            sumChroma += (s - float3(sL)) * wEdge;
            sumW += wEdge;
        }
    }

    float3 smoothChroma = sumChroma / max(sumW, 1e-5f);
    float3 outRGB = max(float3(cL) + mix(cChroma, smoothChroma, clamp(p.strength * 0.88f, 0.0f, 0.92f)), float3(0.0f));
    outTex.write(float4(outRGB, center.a), gid);
}

// MARK: - 8. Frequency-Separated Pore-Preserving Skin Smoothing

struct FCSkinParams {
    float smoothStrength;
    float textureRetention;
    float rednessEvening;
    float reserved;
};

kernel void fcBilateralSkinSmooth(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::read> maskTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant FCSkinParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 center = inTex.read(gid);
    float maskVal = clamp(maskTex.read(gid).r, 0.0f, 1.0f);
    float skinW = maskVal * fcSkinProbability(center.rgb);
    if (skinW < 0.02f || (p.smoothStrength < 0.005f && p.rednessEvening < 0.005f)) {
        outTex.write(center, gid);
        return;
    }

    float3 sum = float3(0.0f);
    float wSum = 0.0f;
    float sigmaC = 0.075f + 0.045f * p.smoothStrength;
    float invSigmaC = 1.0f / (2.0f * sigmaC * sigmaC);

    for (int dy = -3; dy <= 3; dy++) {
        int sy = clamp(int(gid.y) + dy * 2, 0, int(h) - 1);
        for (int dx = -3; dx <= 3; dx++) {
            int sx = clamp(int(gid.x) + dx * 2, 0, int(w) - 1);
            float3 s = inTex.read(uint2(sx, sy)).rgb;
            float3 diff = s - center.rgb;
            float rw = exp(-dot(diff, diff) * invSigmaC);
            float sw = exp(-float(dx * dx + dy * dy) * 0.14f);
            float ww = rw * sw;
            sum += s * ww;
            wSum += ww;
        }
    }

    float3 lowFreq = sum / max(wSum, 1e-5f);
    float3 highFreq = center.rgb - lowFreq;
    float3 reconstructed = lowFreq + highFreq * clamp(p.textureRetention, 0.0f, 1.0f);
    float3 result = mix(center.rgb, reconstructed, clamp(skinW * p.smoothStrength, 0.0f, 0.90f));

    if (p.rednessEvening > 0.005f) {
        float redExcess = max(0.0f, result.r - max(result.g, result.b) * 1.16f);
        result.r -= redExcess * p.rednessEvening * skinW * 0.50f;
        result.g += redExcess * p.rednessEvening * skinW * 0.10f;
    }

    outTex.write(float4(max(result, float3(0.0f)), center.a), gid);
}

// MARK: - 9. Halo-Free Guided Optical Portrait Bokeh (Circular / ZEISS Biotar / ZEISS Sonnar)

struct FCPortraitBokehParams {
    float maxRadius;
    float refineStrength;
    uint bokehStyle; // 0 = Circular, 1 = ZEISS Biotar (swirl cat's-eye), 2 = ZEISS Sonnar (creamy highlight)
    float reserved;
};

kernel void fcPortraitOpticalBokeh(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::read> maskTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant FCPortraitBokehParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 center = inTex.read(gid);
    float rawFg = clamp(maskTex.read(gid).r, 0.0f, 1.0f);

    // Joint-bilateral RGB-guided edge refinement removes jagged hair/shoulder cutouts
    float refinedFg = rawFg;
    if (p.refineStrength > 0.01f && rawFg > 0.015f && rawFg < 0.985f) {
        float mSum = 0.0f;
        float wSum = 0.0f;
        for (int dy = -2; dy <= 2; dy++) {
            int sy = clamp(int(gid.y) + dy * 2, 0, int(h) - 1);
            for (int dx = -2; dx <= 2; dx++) {
                int sx = clamp(int(gid.x) + dx * 2, 0, int(w) - 1);
                float3 sc = inTex.read(uint2(sx, sy)).rgb;
                float sm = clamp(maskTex.read(uint2(sx, sy)).r, 0.0f, 1.0f);
                float3 cd = sc - center.rgb;
                float cw = exp(-dot(cd, cd) * 46.0f) * exp(-float(dx * dx + dy * dy) * 0.25f);
                mSum += sm * cw;
                wSum += cw;
            }
        }
        refinedFg = mix(rawFg, mSum / max(wSum, 1e-5f), clamp(p.refineStrength, 0.0f, 1.0f));
    }

    float fgAlpha = smoothstep(0.18f, 0.86f, refinedFg);
    if (fgAlpha >= 0.995f || p.maxRadius < 0.5f) {
        outTex.write(center, gid);
        return;
    }

    // Normalized radial coordinates for ZEISS Biotar cat's-eye optical swirl
    float2 uv = (float2(gid) / float2(float(w), float(h))) * 2.0f - 1.0f;
    float radialDist = clamp(length(uv), 0.0f, 1.414f);
    float2 radDir = (radialDist > 1e-4f) ? (uv / radialDist) : float2(1.0f, 0.0f);
    float2 tanDir = float2(-radDir.y, radDir.x);

    float3 bgSum = float3(0.0f);
    float bgWeightSum = 0.0f;
    const int tapCount = 36;
    const float goldenAngle = 2.39996323f;

    for (int i = 0; i < tapCount; i++) {
        float rNorm = sqrt((float(i) + 0.5f) / float(tapCount));
        float theta = float(i) * goldenAngle;
        float2 disk = float2(cos(theta), sin(theta)) * rNorm * p.maxRadius;

        if (p.bokehStyle == 1u) {
            // ZEISS Biotar: tangential cat's-eye compression increasing toward corners
            float radialScale = mix(1.0f, 0.42f, clamp(radialDist * 0.85f, 0.0f, 1.0f));
            float tangScale = mix(1.0f, 1.18f, clamp(radialDist * 0.75f, 0.0f, 1.0f));
            disk = radDir * (disk.x * radialScale) + tanDir * (disk.y * tangScale);
        }

        int sx = clamp(int(round(float(gid.x) + disk.x)), 0, int(w) - 1);
        int sy = clamp(int(round(float(gid.y) + disk.y)), 0, int(h) - 1);
        float sFg = clamp(maskTex.read(uint2(sx, sy)).r, 0.0f, 1.0f);
        // Premultiplied background-only weight eliminates foreground edge bleed/halos!
        float sBg = 1.0f - smoothstep(0.10f, 0.62f, sFg);
        float tapW = sBg * sBg;

        if (tapW > 1e-4f) {
            float3 sRGB = inTex.read(uint2(sx, sy)).rgb;
            if (p.bokehStyle == 2u) {
                // ZEISS Sonnar: creamy Gaussian falloff + specular bokeh ball bloom
                float gauss = exp(-rNorm * rNorm * 1.4f);
                float spec = 1.0f + smoothstep(0.65f, 1.6f, fcLuma(sRGB)) * 1.6f;
                tapW *= gauss * spec;
            }
            bgSum += sRGB * tapW;
            bgWeightSum += tapW;
        }
    }

    float3 blurredBg = (bgWeightSum > 0.01f) ? (bgSum / bgWeightSum) : center.rgb;
    float3 outRGB = mix(blurredBg, center.rgb, fgAlpha);
    outTex.write(float4(outRGB, center.a), gid);
}

// MARK: - 10. Organic Midtone Film Grain & Soft Highlight Glow

struct FCGrainGlowParams {
    float grainStrength;
    float glowStrength;
    float seed;
    float reserved;
};

kernel void fcFilmGrainAndGlow(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant FCGrainGlowParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 px = inTex.read(gid);
    float3 c = px.rgb;

    if (p.glowStrength > 0.005f) {
        float3 bloom = float3(0.0f);
        for (int dy = -2; dy <= 2; dy++) {
            int sy = clamp(int(gid.y) + dy * 4, 0, int(h) - 1);
            for (int dx = -2; dx <= 2; dx++) {
                int sx = clamp(int(gid.x) + dx * 4, 0, int(w) - 1);
                float3 s = inTex.read(uint2(sx, sy)).rgb;
                float ex = smoothstep(0.55f, 1.2f, fcLuma(s));
                bloom += s * ex;
            }
        }
        bloom /= 25.0f;
        c += bloom * float3(1.0f, 0.93f, 0.84f) * p.glowStrength * 0.42f;
    }

    if (p.grainStrength > 0.005f) {
        float2 cell = floor(float2(gid) / 1.5f);
        float n = fcHash21(cell + p.seed) + fcHash21(cell * 1.7f + p.seed + 5.1f) - 1.0f;
        float lum = clamp(fcLuma(c), 0.0f, 1.0f);
        float midW = 4.0f * lum * (1.0f - lum) + 0.18f;
        c = max(c + float3(n * p.grainStrength * 0.055f * midW), float3(0.0f));
    }

    outTex.write(float4(c, px.a), gid);
}
