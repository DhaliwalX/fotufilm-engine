// Shared real-time 4K60 streaming film development helpers (Color & MonoSilver) for
// fused Develop+Deliver fragment pipelines and 1/4-res metering compute passes.
// Uses hardware bilinear sampling for halation & half-res DIR, CPU-precomputed 1D neutral DIR
// inhibition LUT (eliminates 9 H&D lookups + 9 pow() calls per pixel), and fast single-stratum
// physical micro-emulsion grain using the exact same pitch atlas as stills.

#pragma once

#include "spectral_math.slang"
#include "emulsion_grain.slang"

struct StreamDevelopParams {
    uint   out_width;
    uint   out_height;
    uint   curve_n;       // 256
    uint   has_dir;       // 0 or 1
    float  logh_min;
    float  logh_max;
    float  bleach_bypass;
    uint   frame_seed;
    float4 halo_weights;   // xyz = R, G, B scatter weight (mono uses .x)
    float4 direct_weights; // xyz = R, G, B direct weight (mono uses .x)
    float4 carrier_rect;
    float4 carrier_geom;
    float4 inline_mtf;    // xyz = per-channel blur blend, w = bilinear tap offset px (0 = pre-blurred texture)
    EmulsionGrainParams grain;
};

float3 evalStreamCurveTable(StructuredBuffer<float4> buf,
                            uint baseOff,
                            float3 logH,
                            float loghMin,
                            float loghMax,
                            uint curveN)
{
    float span = max(loghMax - loghMin, 1e-6f);
    float3 t = clamp((logH - float3(loghMin)) / span, float3(0.0f), float3(1.0f)) * float(curveN - 1u);
    int3 i0 = min(int3(floor(t)), int3(int(curveN) - 2));
    float3 f = t - float3(i0);
    return float3(
        lerp(buf[baseOff + uint(i0.x)].x, buf[baseOff + uint(i0.x + 1)].x, f.x),
        lerp(buf[baseOff + uint(i0.y)].y, buf[baseOff + uint(i0.y + 1)].y, f.y),
        lerp(buf[baseOff + uint(i0.z)].z, buf[baseOff + uint(i0.z + 1)].z, f.z)
    );
}

float evalStreamMonoCurveTable(StructuredBuffer<float4> buf,
                               float logH,
                               float loghMin,
                               float loghMax,
                               uint curveN)
{
    float span = max(loghMax - loghMin, 1e-6f);
    float t = clamp((logH - loghMin) / span, 0.0f, 1.0f) * float(curveN - 1u);
    int i0 = min(int(floor(t)), int(curveN) - 2);
    float f = t - float(i0);
    return lerp(buf[uint(i0)].x, buf[uint(i0 + 1)].x, f);
}

float4 evalStreamDevelopColor(uint2 px,
                              StreamDevelopParams p,
                              StructuredBuffer<float4> filmHd,
                              StructuredBuffer<float4> grainTable,
                              Texture2D<float4> mtfExposure,
                              Texture2D<float4> haloPyramid,
                              Texture2D<float4> dirBlurred,
                              Texture3D<float4> grainAtlas,
                              SamplerState linearClampSmp,
                              SamplerState grainSmp)
{
    float2 invDim = float2(1.0f / float(p.out_width), 1.0f / float(p.out_height));
    float2 uv = (float2(float(px.x), float(px.y)) + float2(0.5f)) * invDim;
    float3 fineE = mtfExposure.Load(int3(int(px.x), int(px.y), 0)).xyz;
    if (p.inline_mtf.w > 0.0f) {
        float2 off = float2(p.inline_mtf.w) * invDim;
        float3 b4 = 0.25f * (
            mtfExposure.SampleLevel(linearClampSmp, uv + float2(-off.x, -off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2( off.x, -off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2(-off.x,  off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2( off.x,  off.y), 0.0f).xyz
        );
        fineE = lerp(fineE, b4, p.inline_mtf.xyz);
    }
    float3 haloE = haloPyramid.SampleLevel(linearClampSmp, uv, 0.0f).xyz;
    float3 totalE = max(fineE * p.direct_weights.xyz + haloE * p.halo_weights.xyz, float3(0.0f));
    float3 logH = log2(max(totalE, float3(1e-6f))) * 0.3010299957f;

    if (p.has_dir != 0u) {
        float3 totalBlurred = dirBlurred.SampleLevel(linearClampSmp, uv, 0.0f).xyz;
        float3 neut = evalStreamCurveTable(filmHd, p.curve_n, logH, p.logh_min, p.logh_max, p.curve_n);
        logH -= (totalBlurred - neut);
    }

    float3 dNet = evalStreamCurveTable(filmHd, 0u, logH, p.logh_min, p.logh_max, p.curve_n);
    float3 grain = float3(0.0f);
    float silverGrain = 0.0f;

    if (p.grain.flags.x != 0u && p.grain.d_max_and_scale.w > 0.0f) {
        float2 pxPerMM = max(p.grain.geom.xy, float2(1.0f));
        float sizeScale = max(p.grain.geom.z, 0.25f);
        float2 filmMM = ((float2(float(px.x), float(px.y)) + float2(0.5f)) / pxPerMM) / sizeScale;
        bool isoRot = (p.grain.flags.y != 0u);
        uint seed = p.grain.flags.z;

        float3 levelT   = float3(0.0f);
        float3 skewHalf = float3(0.0f);
        float3 sigG     = float3(0.0f);
        float3 tgtG     = float3(0.0f);
        for (uint rec = 0u; rec < 3u; ++rec) {
            float dMax = p.grain.d_max_and_scale[rec];
            float t = emulsionDensityToLevelTFast(dNet[rec], dMax);
            uint kIdx = min(uint(floor(t)), 14u);
            float w = clamp(t - float(kIdx), 0.0f, 1.0f);
            float4 tab0 = grainTable[rec * 16u + kIdx];
            float4 tab1 = grainTable[rec * 16u + kIdx + 1u];
            levelT[rec]   = t;
            skewHalf[rec] = lerp(tab0.z, tab1.z, w);
            sigG[rec]     = lerp(tab0.x, tab1.x, w);
            tgtG[rec]     = lerp(tab0.x * tab0.w, tab1.x * tab1.w, w);
        }
        float3 sigW = sigG * p.grain.layer_scale_and_coarse.xyz;
        float wSum = sigW.x + sigW.y + sigW.z;
        float zEff = (wSum > 1e-6f) ? (dot(levelT, sigW) / wSum) : ((levelT.x + levelT.y + levelT.z) * 0.33333334f);
        uint kEff = min(uint(floor(zEff)), 14u);
        float wEff = clamp(zEff - float(kEff), 0.0f, 1.0f);
        float3 rEff = lerp(
            float3(grainTable[kEff].w, grainTable[16u + kEff].w, grainTable[32u + kEff].w),
            float3(grainTable[kEff + 1u].w, grainTable[16u + kEff + 1u].w, grainTable[32u + kEff + 1u].w),
            float3(wEff)
        );
        float3 unitG = sampleEmulsionRgbUnitStream(grainAtlas, grainSmp, px, filmMM, zEff, skewHalf, seed, isoRot);

        float rho = clamp(p.grain.geom.w, 0.0f, 0.999f);
        if (rho > 1e-4f) {
            float a = sqrt(max(1.0f - rho, 0.0f));
            float b = sqrt(1.0f + 2.0f * rho) - a;
            float meanU = (unitG.x + unitG.y + unitG.z) * 0.33333334f;
            unitG = a * unitG + float3(b * meanU);
            float cSelf = a + b * 0.33333334f;
            float cOther = b * 0.33333334f;
            float3 r2 = rEff * rEff;
            float3 c48 = lerp(grainTable[64u + kEff].xyz, grainTable[64u + kEff + 1u].xyz, wEff);
            float covRG = c48.x * rEff.x * rEff.y;
            float covGB = c48.y * rEff.y * rEff.z;
            float covRB = c48.z * rEff.x * rEff.z;
            float vR = cSelf * cSelf * r2.x + cOther * cOther * (r2.y + r2.z + 2.0f * covGB) + 2.0f * cSelf * cOther * (covRG + covRB);
            float vG = cSelf * cSelf * r2.y + cOther * cOther * (r2.x + r2.z + 2.0f * covRB) + 2.0f * cSelf * cOther * (covRG + covGB);
            float vB = cSelf * cSelf * r2.z + cOther * cOther * (r2.x + r2.y + 2.0f * covRG) + 2.0f * cSelf * cOther * (covGB + covRB);
            rEff = sqrt(max(float3(vR, vG, vB), float3(0.0f)));
        }
        sigG = float3(
            (rEff.x > 1e-5f) ? (tgtG.x / rEff.x) : sigG.x,
            (rEff.y > 1e-5f) ? (tgtG.y / rEff.y) : sigG.y,
            (rEff.z > 1e-5f) ? (tgtG.z / rEff.z) : sigG.z
        );

        float scale = p.grain.d_max_and_scale.w * p.grain.layer_scale_and_coarse.w;
        grain = unitG * sigG * p.grain.layer_scale_and_coarse.xyz * scale;

        if (p.bleach_bypass > 0.0f && p.grain.flags.w != 0u) {
            float lumaD = max(0.0f, dot(dNet, float3(0.2126f, 0.7152f, 0.0722f)));
            float tS = emulsionDensityToLevelTFast(lumaD, p.grain.d_max_and_scale.y);
            uint kS = min(uint(floor(tS)), 14u);
            float wS = clamp(tS - float(kS), 0.0f, 1.0f);
            float4 tabS0 = grainTable[48u + kS];
            float4 tabS1 = grainTable[48u + kS + 1u];
            float uS = sampleEmulsionRecordUnitStream(grainAtlas, grainSmp, px, filmMM, 3u, tS, lerp(tabS0.z, tabS1.z, wS), seed ^ 0x511AE4u, isoRot);
            silverGrain = uS * lerp(tabS0.x, tabS1.x, wS) * scale;
        }
    }

    float3 dFinal = dNet + grain;
    float carrierD = evalCarrierDensity(float(px.x), float(px.y), p.carrier_rect, p.carrier_geom);
    if (carrierD > 0.0f) {
        dFinal += float3(carrierD);
    }

    float silverD = 0.0f;
    if (p.bleach_bypass > 0.0f) {
        silverD = max(0.0f, p.bleach_bypass * (dot(dFinal, float3(0.2126f, 0.7152f, 0.0722f)) + silverGrain));
    }
    return clamp(float4(dFinal, silverD), float4(-0.34f, -0.34f, -0.34f, 0.0f), float4(4.76f, 4.76f, 4.76f, 4.76f));
}

// Lean no-grain, no-carrier color development for 4K60 specialized fragment pipelines (minimum VGPRs).
float4 evalStreamDevelopColorFast(uint2 px,
                                  StreamDevelopParams p,
                                  StructuredBuffer<float4> filmHd,
                                  Texture2D<float4> mtfExposure,
                                  Texture2D<float4> haloPyramid,
                                  Texture2D<float4> dirBlurred,
                                  SamplerState linearClampSmp)
{
    float2 invDim = float2(1.0f / float(p.out_width), 1.0f / float(p.out_height));
    float2 uv = (float2(float(px.x), float(px.y)) + float2(0.5f)) * invDim;
    float3 fineE = mtfExposure.Load(int3(int(px.x), int(px.y), 0)).xyz;
    if (p.inline_mtf.w > 0.0f) {
        float2 off = float2(p.inline_mtf.w) * invDim;
        float3 b4 = 0.25f * (
            mtfExposure.SampleLevel(linearClampSmp, uv + float2(-off.x, -off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2( off.x, -off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2(-off.x,  off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2( off.x,  off.y), 0.0f).xyz
        );
        fineE = lerp(fineE, b4, p.inline_mtf.xyz);
    }
    float3 haloE = haloPyramid.SampleLevel(linearClampSmp, uv, 0.0f).xyz;
    float3 totalE = max(fineE * p.direct_weights.xyz + haloE * p.halo_weights.xyz, float3(0.0f));
    float3 logH = log2(max(totalE, float3(1e-6f))) * 0.3010299957f;

    if (p.has_dir != 0u) {
        float3 totalBlurred = dirBlurred.SampleLevel(linearClampSmp, uv, 0.0f).xyz;
        float3 neut = evalStreamCurveTable(filmHd, p.curve_n, logH, p.logh_min, p.logh_max, p.curve_n);
        logH -= (totalBlurred - neut);
    }

    float3 dNet = evalStreamCurveTable(filmHd, 0u, logH, p.logh_min, p.logh_max, p.curve_n);
    float silverD = (p.bleach_bypass > 0.0f)
        ? max(0.0f, p.bleach_bypass * dot(dNet, float3(0.2126f, 0.7152f, 0.0722f)))
        : 0.0f;
    return clamp(float4(dNet, silverD), float4(-0.34f, -0.34f, -0.34f, 0.0f), float4(4.76f, 4.76f, 4.76f, 4.76f));
}

// Lean grain-enabled color development for 4K60 specialized fragment pipelines (no carrier or
// bleach-silver grain bloat -> low VGPR footprint and high GPU occupancy with full physical grain).
float4 evalStreamDevelopColorFastGrain(uint2 px,
                                       StreamDevelopParams p,
                                       StructuredBuffer<float4> filmHd,
                                       StructuredBuffer<float4> grainTable,
                                       Texture2D<float4> mtfExposure,
                                       Texture2D<float4> haloPyramid,
                                       Texture2D<float4> dirBlurred,
                                       Texture3D<float4> grainAtlas,
                                       SamplerState linearClampSmp,
                                       SamplerState grainSmp)
{
    float2 invDim = float2(1.0f / float(p.out_width), 1.0f / float(p.out_height));
    float2 uv = (float2(float(px.x), float(px.y)) + float2(0.5f)) * invDim;
    float3 fineE = mtfExposure.Load(int3(int(px.x), int(px.y), 0)).xyz;
    if (p.inline_mtf.w > 0.0f) {
        float2 off = float2(p.inline_mtf.w) * invDim;
        float3 b4 = 0.25f * (
            mtfExposure.SampleLevel(linearClampSmp, uv + float2(-off.x, -off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2( off.x, -off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2(-off.x,  off.y), 0.0f).xyz +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2( off.x,  off.y), 0.0f).xyz
        );
        fineE = lerp(fineE, b4, p.inline_mtf.xyz);
    }
    float3 haloE = haloPyramid.SampleLevel(linearClampSmp, uv, 0.0f).xyz;
    float3 totalE = max(fineE * p.direct_weights.xyz + haloE * p.halo_weights.xyz, float3(0.0f));
    float3 logH = log2(max(totalE, float3(1e-6f))) * 0.3010299957f;

    if (p.has_dir != 0u) {
        float3 totalBlurred = dirBlurred.SampleLevel(linearClampSmp, uv, 0.0f).xyz;
        float3 neut = evalStreamCurveTable(filmHd, p.curve_n, logH, p.logh_min, p.logh_max, p.curve_n);
        logH -= (totalBlurred - neut);
    }

    float3 dNet = evalStreamCurveTable(filmHd, 0u, logH, p.logh_min, p.logh_max, p.curve_n);

    float2 pxPerMM = max(p.grain.geom.xy, float2(1.0f));
    float sizeScale = max(p.grain.geom.z, 0.25f);
    float2 filmMM = ((float2(float(px.x), float(px.y)) + float2(0.5f)) / pxPerMM) / sizeScale;
    bool isoRot = (p.grain.flags.y != 0u);
    uint seed = p.grain.flags.z;

    float tR = emulsionDensityToLevelTFast(dNet.x, p.grain.d_max_and_scale.x);
    float tG = emulsionDensityToLevelTFast(dNet.y, p.grain.d_max_and_scale.y);
    float tB = emulsionDensityToLevelTFast(dNet.z, p.grain.d_max_and_scale.z);
    uint kR = min(uint(floor(tR)), 14u); float wR = clamp(tR - float(kR), 0.0f, 1.0f);
    uint kG = min(uint(floor(tG)), 14u); float wG = clamp(tG - float(kG), 0.0f, 1.0f);
    uint kB = min(uint(floor(tB)), 14u); float wB = clamp(tB - float(kB), 0.0f, 1.0f);

    float4 r0 = grainTable[kR];       float4 r1 = grainTable[kR + 1u];
    float4 g0 = grainTable[16u + kG]; float4 g1 = grainTable[17u + kG];
    float4 b0 = grainTable[32u + kB]; float4 b1 = grainTable[33u + kB];

    float3 levelT   = float3(tR, tG, tB);
    float3 skewHalf = float3(lerp(r0.z, r1.z, wR), lerp(g0.z, g1.z, wG), lerp(b0.z, b1.z, wB));
    float3 sigG     = float3(lerp(r0.x, r1.x, wR), lerp(g0.x, g1.x, wG), lerp(b0.x, b1.x, wB));
    float3 tgtG     = float3(lerp(r0.x * r0.w, r1.x * r1.w, wR),
                             lerp(g0.x * g0.w, g1.x * g1.w, wG),
                             lerp(b0.x * b0.w, b1.x * b1.w, wB));

    float3 sigW = sigG * p.grain.layer_scale_and_coarse.xyz;
    float wSum = sigW.x + sigW.y + sigW.z;
    float zEff = (wSum > 1e-6f) ? (dot(levelT, sigW) / wSum) : ((tR + tG + tB) * 0.33333334f);
    uint kEff = min(uint(floor(zEff)), 14u);
    float wEff = clamp(zEff - float(kEff), 0.0f, 1.0f);
    float3 rEff = lerp(
        float3(grainTable[kEff].w, grainTable[16u + kEff].w, grainTable[32u + kEff].w),
        float3(grainTable[kEff + 1u].w, grainTable[17u + kEff].w, grainTable[33u + kEff].w),
        float3(wEff)
    );
    sigG = float3(
        (rEff.x > 1e-5f) ? (tgtG.x / rEff.x) : sigG.x,
        (rEff.y > 1e-5f) ? (tgtG.y / rEff.y) : sigG.y,
        (rEff.z > 1e-5f) ? (tgtG.z / rEff.z) : sigG.z
    );
    float3 unitG = sampleEmulsionRgbUnitStream(grainAtlas, grainSmp, px, filmMM, zEff, skewHalf, seed, isoRot);

    float rho = clamp(p.grain.geom.w, 0.0f, 0.999f);
    if (rho > 1e-4f) {
        float a = sqrt(max(1.0f - rho, 0.0f));
        float b = sqrt(1.0f + 2.0f * rho) - a;
        float meanU = (unitG.x + unitG.y + unitG.z) * 0.33333334f;
        unitG = a * unitG + float3(b * meanU);
    }

    float scale = p.grain.d_max_and_scale.w * p.grain.layer_scale_and_coarse.w;
    float3 dFinal = dNet + unitG * sigG * p.grain.layer_scale_and_coarse.xyz * scale;
    float silverD = (p.bleach_bypass > 0.0f)
        ? max(0.0f, p.bleach_bypass * dot(dFinal, float3(0.2126f, 0.7152f, 0.0722f)))
        : 0.0f;
    return clamp(float4(dFinal, silverD), float4(-0.34f, -0.34f, -0.34f, 0.0f), float4(4.76f, 4.76f, 4.76f, 4.76f));
}

float evalStreamDevelopMono(uint2 px,
                            StreamDevelopParams p,
                            StructuredBuffer<float4> filmHd,
                            StructuredBuffer<float4> grainTable,
                            Texture2D<float4> mtfExposure,
                            Texture2D<float4> haloPyramid,
                            Texture3D<float4> grainAtlas,
                            SamplerState linearClampSmp,
                            SamplerState grainSmp)
{
    float2 invDim = float2(1.0f / float(p.out_width), 1.0f / float(p.out_height));
    float2 uv = (float2(float(px.x), float(px.y)) + float2(0.5f)) * invDim;
    float fineE = mtfExposure.Load(int3(int(px.x), int(px.y), 0)).x;
    if (p.inline_mtf.w > 0.0f) {
        float2 off = float2(p.inline_mtf.w) * invDim;
        float b4 = 0.25f * (
            mtfExposure.SampleLevel(linearClampSmp, uv + float2(-off.x, -off.y), 0.0f).x +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2( off.x, -off.y), 0.0f).x +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2(-off.x,  off.y), 0.0f).x +
            mtfExposure.SampleLevel(linearClampSmp, uv + float2( off.x,  off.y), 0.0f).x
        );
        fineE = lerp(fineE, b4, p.inline_mtf.x);
    }
    float haloE = haloPyramid.SampleLevel(linearClampSmp, uv, 0.0f).x;
    float totalE = max(fineE * p.direct_weights.x + haloE * p.halo_weights.x, 0.0f);
    float dNet = evalStreamMonoCurveTable(filmHd, log2(max(totalE, 1e-6f)) * 0.3010299957f, p.logh_min, p.logh_max, p.curve_n);

    if (p.grain.flags.x != 0u && p.grain.d_max_and_scale.w > 0.0f) {
        float2 pxPerMM = max(p.grain.geom.xy, float2(1.0f));
        float sizeScale = max(p.grain.geom.z, 0.25f);
        float2 filmMM = ((float2(float(px.x), float(px.y)) + float2(0.5f)) / pxPerMM) / sizeScale;
        bool isoRot = (p.grain.flags.y != 0u);
        uint seed = p.grain.flags.z;

        float t = emulsionDensityToLevelTFast(dNet, p.grain.d_max_and_scale.x);
        uint kIdx = min(uint(floor(t)), 14u);
        float w = clamp(t - float(kIdx), 0.0f, 1.0f);
        float4 tab0 = grainTable[kIdx];
        float4 tab1 = grainTable[kIdx + 1u];
        float u = sampleEmulsionRecordUnitStream(grainAtlas, grainSmp, px, filmMM, 0u, t, lerp(tab0.z, tab1.z, w), seed, isoRot, true);
        float sig = lerp(tab0.x, tab1.x, w);
        dNet += u * sig * p.grain.d_max_and_scale.w * p.grain.layer_scale_and_coarse.w;
    }

    float carrierD = evalCarrierDensity(float(px.x), float(px.y), p.carrier_rect, p.carrier_geom);
    if (carrierD > 0.0f) {
        dNet += carrierD;
    }
    return dNet;
}
