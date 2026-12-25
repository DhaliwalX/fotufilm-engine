// ScanDenoiseDensityU16.slang — Luminance- and chroma-guided density-space à-trous joint-bilateral
// denoiser for scanned colour negatives (RGBA16Uint canonical Vogel analytical net densities).
// Uses a 5-tap median opponent-chroma center guide to eliminate single-pixel dye/sensor speckles
// while preserving sharp isoluminant colour edges, luminance detail, and opaque/bare-light bounds.
// Canonical bindings: buffer(0) Uniform,
//                     texture(0) DensityIn (rgba16ui), texture(1) WTexture2D<uint4> DensityOut.

#include "common/spectral_math.slang"

struct ScanDenoiseParams {
    uint  width;
    uint  height;
    uint  step_px;          // Consecutive power-of-2 à-trous stride (1, 2, 4, 8, 16)
    uint  flags;            // bit 0: apply_luma, bit 1: is_final_pass (clear alpha flag to 0)
    float chroma_strength;  // [0..1] Color Noise slider
    float luma_strength;    // [0..1] Grain Smoothing slider
    float detail_preserve;  // [0..1] Detail Preservation (0.5 = balanced, 1 = tightest edges)
    float pass_luma_scale;  // Octave sigma decay for luma passes
    float chroma_blend;     // Per-pass chroma blend weight (chroma * octave_weight)
    float luma_blend;       // Per-pass luma blend weight (luma_curve * octave_weight)
    float opaque_limit;     // Unused for color (explicit alpha flag < -0.10 guards holder/bare light)
    float chroma_width;     // Multiplies the colour limits; wide on the first octave, narrower after
};

[[vk::binding(0, 0)]] ConstantBuffer<ScanDenoiseParams>       gParams;
[[vk::binding(1, 0)]] Texture2D<uint4>                        gDensityIn;
[[vk::binding(2, 0)]] [format("rgba16ui")] WTexture2D<uint4>  gDensityOut;

float median5(float a, float b, float c, float d, float e)
{
    float t;
    if (a > b) { t = a; a = b; b = t; }
    if (c > d) { t = c; c = d; d = t; }
    if (a > c) { t = a; a = c; c = t; t = b; b = d; d = t; }
    if (b > e) { t = b; b = e; e = t; }
    return (b < c) ? min(e, c) : min(b, d);
}

[shader("compute")]
[numthreads(16, 16, 1)]
void scanDenoiseDensityU16(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    uint4 centerRaw = gDensityIn.Load(int3(int(tid.x), int(tid.y), 0));
    float4 centerF = unpackDensityUint16(centerRaw);
    float3 d0 = centerF.xyz;
    bool isFinal = (gParams.flags & 2u) != 0u;
    float outAlpha = isFinal ? 0.0f : centerF.w;

    float cBlend = clamp(gParams.chroma_blend, 0.0f, 1.0f);
    float lBlend = ((gParams.flags & 1u) != 0u) ? clamp(gParams.luma_blend, 0.0f, 1.0f) : 0.0f;

    // Invalid pixel (opaque holder or bare light, flagged in alpha < -0.10 by ScanUnmixColorU16)
    // passes through untouched; final pass clears alpha back to 0.0 so downstream print never sees it.
    if (centerF.w < -0.10f || (cBlend <= 0.001f && lBlend <= 0.001f)) {
        gDensityOut.Store(tid.xy, isFinal ? packDensityUint16(float4(d0, 0.0f)) : centerRaw);
        return;
    }

    // Invertible achromatic luminance + opponent chroma transform in analytical density space:
    //   Y = 0.28 C + 0.56 M + 0.16 Y_dye
    //   u = C - M
    //   v = Y_dye - M
    float y0 = 0.28f * d0.x + 0.56f * d0.y + 0.16f * d0.z;
    float u0 = d0.x - d0.y;
    float v0 = d0.z - d0.y;

    float chroma = clamp(gParams.chroma_strength, 0.0f, 1.0f);
    float luma   = clamp(gParams.luma_strength, 0.0f, 1.0f);
    float detail = clamp(gParams.detail_preserve, 0.0f, 1.0f);
    float detailMult = exp2((0.5f - detail) * 2.0f); // 2.0 at 0%, 1.0 at 50%, 0.5 at 100%

    // Physical density-dependent SNR boost: both thin shadows (grain clumping / underexposure)
    // and dense highlights (scanner read/shot noise through dense negative + orange mask).
    float shadowBoost = 1.0f - smoothstep(0.05f, 0.48f, y0);
    float denseBoost  = smoothstep(1.45f, 2.45f, y0);
    float snrC = 1.0f + 0.70f * shadowBoost + 0.55f * denseBoost;
    float snrL = 1.0f + 0.50f * shadowBoost + 0.35f * denseBoost;

    float cCurve = sqrt(chroma);
    float lCurve = sqrt(luma);
    float sigmaYGuide = (0.065f + 0.085f * cCurve) * detailMult;
    float sigmaU      = (0.055f + 0.125f * cCurve) * detailMult * snrC * gParams.chroma_width;
    float sigmaV      = (0.070f + 0.165f * cCurve) * detailMult * snrC * gParams.chroma_width;
    float sigmaY      = (0.028f + 0.068f * lCurve) * detailMult * snrL * max(gParams.pass_luma_scale, 0.35f);

    float inv2Guide = 0.5f / (sigmaYGuide * sigmaYGuide);
    float inv2U     = 0.5f / (sigmaU * sigmaU);
    float inv2V     = 0.5f / (sigmaV * sigmaV);
    float inv2Y     = 0.5f / (sigmaY * sigmaY);

    int w = int(gParams.width);
    int h = int(gParams.height);
    int stride = max(int(gParams.step_px), 1);

    // 5-tap median (center, N, S, E, W) chroma reference eliminates single-pixel color speckles
    // even at modest strengths. Only the one-pixel octave uses it (flag 4): further apart, the
    // four neighbours outvote a small coloured detail and bleed its surroundings into it.
    float uRef = u0;
    float vRef = v0;
    if (cBlend > 0.001f && (gParams.flags & 4u) != 0u) {
        int xL = clamp(int(tid.x) - stride, 0, w - 1);
        int xR = clamp(int(tid.x) + stride, 0, w - 1);
        int yU = clamp(int(tid.y) - stride, 0, h - 1);
        int yD = clamp(int(tid.y) + stride, 0, h - 1);
        float4 fN = unpackDensityUint16(gDensityIn.Load(int3(int(tid.x), yU, 0)));
        float4 fS = unpackDensityUint16(gDensityIn.Load(int3(int(tid.x), yD, 0)));
        float4 fW = unpackDensityUint16(gDensityIn.Load(int3(xL, int(tid.y), 0)));
        float4 fE = unpackDensityUint16(gDensityIn.Load(int3(xR, int(tid.y), 0)));
        float uN = (fN.w >= -0.10f) ? (fN.x - fN.y) : u0;
        float uS = (fS.w >= -0.10f) ? (fS.x - fS.y) : u0;
        float uW = (fW.w >= -0.10f) ? (fW.x - fW.y) : u0;
        float uE = (fE.w >= -0.10f) ? (fE.x - fE.y) : u0;
        float vN = (fN.w >= -0.10f) ? (fN.z - fN.y) : v0;
        float vS = (fS.w >= -0.10f) ? (fS.z - fS.y) : v0;
        float vW = (fW.w >= -0.10f) ? (fW.z - fW.y) : v0;
        float vE = (fE.w >= -0.10f) ? (fE.z - fE.y) : v0;
        uRef = median5(u0, uN, uS, uW, uE);
        vRef = median5(v0, vN, vS, vW, vE);
    }

    float sumU = 0.0f;
    float sumV = 0.0f;
    float wSumC = 0.0f;
    float sumY = 0.0f;
    float wSumL = 0.0f;

    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        int ny = clamp(int(tid.y) + dy * stride, 0, h - 1);
        float wy = (dy == 0) ? 0.5f : 0.25f;
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            int nx = clamp(int(tid.x) + dx * stride, 0, w - 1);
            float wSp = wy * ((dx == 0) ? 0.5f : 0.25f);

            float4 dn4 = unpackDensityUint16(gDensityIn.Load(int3(nx, ny, 0)));
            if (dn4.w < -0.10f) continue;
            float3 dn = dn4.xyz;

            float yn = 0.28f * dn.x + 0.56f * dn.y + 0.16f * dn.z;
            float dY = yn - y0;

            if (cBlend > 0.001f) {
                float un = dn.x - dn.y;
                float vn = dn.z - dn.y;
                float du = un - uRef;
                float dv = vn - vRef;
                float wc = wSp * exp(-(dY * dY * inv2Guide + du * du * inv2U + dv * dv * inv2V));
                sumU += wc * un;
                sumV += wc * vn;
                wSumC += wc;
            }
            if (lBlend > 0.001f) {
                float wl = wSp * exp(-(dY * dY * inv2Y));
                sumY += wl * yn;
                wSumL += wl;
            }
        }
    }

    float yOut = (lBlend > 0.001f && wSumL > 1e-6f) ? lerp(y0, sumY / wSumL, lBlend) : y0;
    float uOut = (cBlend > 0.001f && wSumC > 1e-6f) ? lerp(u0, sumU / wSumC, cBlend) : u0;
    float vOut = (cBlend > 0.001f && wSumC > 1e-6f) ? lerp(v0, sumV / wSumC, cBlend) : v0;

    float mOut = yOut - 0.28f * uOut - 0.16f * vOut;
    float3 dOut = float3(mOut + uOut, mOut, mOut + vOut);
    gDensityOut.Store(tid.xy, packDensityUint16(float4(dOut, outAlpha)));
}
