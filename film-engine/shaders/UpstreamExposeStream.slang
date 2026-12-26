// UpstreamExposeStream.slang — Fast 4K60 streaming UpstreamExpose:
//   - Hardware bilinear FP16 3x97x97 Exposure LUT lookup (1 TMU sample vs 4 FP32 .Load()s)
//   - Fused in-workgroup 2x2 or 4x4 halation base reduction (writes gHaloBaseOut with ZERO extra DRAM reads!)
//   - Optional direct bi-planar YCbCr camera plane ingest (-DFILM_YCBCR_INPUT) eliminating the intermediate
//     full-res RGBA16F scene texture (~133 MB DRAM traffic saved per 4K frame!).
//
// Built three times via manifest.json:
//   upstream_expose_stream       (entry upstreamExposeStream):      RGBA16F scene input
//   upstream_expose_stream_ycbcr (entry upstreamExposeStreamYCbCr): direct YCbCr luma+chroma input
//   upstream_expose_bake         (entry upstreamExposeBake):        the YCbCr chain as one 3D table
//
// Canonical bindings (non-YCbCr):
//   buffers:  0=Uniform
//   textures: 0=SceneIn, 1=ExposureLutF16, 2=ExposureOut(rgba16f), 3=HaloBaseOut(rgba16f), 4=HalfOut(rgba16f)
//   samplers: 0=LinearClampSampler
//
// Canonical bindings (FILM_YCBCR_INPUT):
//   buffers:  0=Uniform
//   textures: 0=LumaIn, 1=ChromaIn, 2=ExposureLutF16, 3=ExposureOut(rgba16f), 4=HaloBaseOut(rgba16f), 5=HalfOut(rgba16f)
//   samplers: 0=LinearClampSampler

#include "common/spectral_math.slang"

struct UpstreamExposeStreamParams {
    uint   width;
    uint   height;
    uint   lut_grid_n;      // 97
    int    roi_offset_x;
    int    roi_offset_y;
    uint   scene_width;
    uint   scene_height;
    float  exposure_gain;   // 2^exposure_ev
    uint   halo_stride;     // 1 (disabled), 2, or 4
    float  wb_r;
    float  wb_g;
    float  wb_b;
    float  camera_preflash;
    float  hdr_headroom;
    float  hdr_range;
    float  hdr_rolloff;
    float4 gate_rect;
    float4 gate_geom;       // x = gate_radius_px (<0 off), y = gate_corner_px, z = scene_tone_key, w = gate_tooth_px
    float4 scene_creative;  // x = highlights, y = shadows, z = sat_offset, w = vibrance
    uint   halo_base_w;
    uint   halo_base_h;
    uint   half_w;
    uint   half_h;
    uint   lut_albedo_slices; // <= 1 => legacy 2D; >= 3 => RPR3 3D relative-ceiling LUT
    uint   input_domain_mode; // 0 = Rec.2020 -> AP0-D65 (Tier 1A); 1 = Camera-Linear direct; 2 = Rec.2020 -> Camera-Linear (Tier 1B)
    float  lut_ceil_soft_band;
    float  lut_pad0;
    float4 luma_weights;
    float4 rec2020_to_cam_r0;
    float4 rec2020_to_cam_r1;
    float4 rec2020_to_cam_r2;
#ifdef FILM_YCBCR_INPUT
    uint   ycbcr_mode;      // 0 = 10-bit x420 (BT.2020 video range + HLG/AppleLog), 1 = 8-bit NV12 (BT.709 + sRGB)
    uint   ycbcr_source_a;  // x420: 0=HLG, 1=AppleLog; NV12: 0=video range, 1=full range
    uint   ycbcr_luma_w;    // Native luma plane width (if > width, performs 4-tap stratified downsample)
    uint   ycbcr_luma_h;    // Native luma plane height
    float4 ycbcr_scale_chroma_gain; // x = scene_scale, y = chroma_offset_x, z = chroma_offset_y, w = input_gain
    float4 ycbcr_mat_row0;  // Recorded primaries -> linear Rec.2020 working space (row 0)
    float4 ycbcr_mat_row1;  // Row 1
    float4 ycbcr_mat_row2;  // Row 2
#endif
};

[[vk::binding(0, 0)]] ConstantBuffer<UpstreamExposeStreamParams> gParams;
#ifdef FILM_EXPOSE_BAKE
struct ExposeBakeParams {
    uint4  size;  // xyz = nodes along luma, Cb, Cr
    float4 range; // x, y = first and last luma sample, z, w = first and last chroma sample
};
[[vk::binding(1, 0)]] ConstantBuffer<ExposeBakeParams>           gBake;
[[vk::binding(2, 0)]] Texture3D<float4>                          gExposureLut;
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture3D<float4>     gBakedOut;
[[vk::binding(4, 0)]] SamplerState                               gLinearSampler;
#elif defined(FILM_YCBCR_INPUT)
[[vk::binding(1, 0)]] Texture2D<float4>                          gLumaIn;
[[vk::binding(2, 0)]] Texture2D<float4>                          gChromaIn;
[[vk::binding(3, 0)]] Texture3D<float4>                          gExposureLut;
[[vk::binding(4, 0)]] [format("rgba16f")] WTexture2D<float4>     gExposureOut;
[[vk::binding(5, 0)]] [format("rgba16f")] WTexture2D<float4>     gHaloBaseOut;
[[vk::binding(6, 0)]] [format("rgba16f")] WTexture2D<float4>     gHalfOut;
[[vk::binding(7, 0)]] SamplerState                               gLinearSampler;
#else
[[vk::binding(1, 0)]] Texture2D<float4>                          gSceneIn;
[[vk::binding(2, 0)]] Texture3D<float4>                          gExposureLut;
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture2D<float4>     gExposureOut;
[[vk::binding(4, 0)]] [format("rgba16f")] WTexture2D<float4>     gHaloBaseOut;
[[vk::binding(5, 0)]] [format("rgba16f")] WTexture2D<float4>     gHalfOut;
[[vk::binding(6, 0)]] SamplerState                               gLinearSampler;
#endif

#ifndef FILM_EXPOSE_BAKE
groupshared float4 sHaloAccum[256]; // 4 KB: rgb = exposed, w = valid (1 or 0)
#endif

#ifdef FILM_YCBCR_INPUT
float decodeHlgSceneLight(float signal)
{
    const float a = 0.17883277f;
    const float b = 0.28466892f;
    const float c = 0.55991073f;
    const float invALn2 = 1.4426950409f / a;
    float enc = clamp(signal, 0.0f, 1.0f);
    return (enc <= 0.5f) ? (enc * enc * (1.0f / 3.0f)) : ((exp2((enc - c) * invALn2) + b) * (1.0f / 12.0f));
}

float srgbToLinearFast(float c)
{
    c = clamp(c, 0.0f, 1.0f);
    return (c <= 0.04045f) ? (c * (1.0f / 12.92f)) : exp2(log2((c + 0.055f) * (1.0f / 1.055f)) * 2.4f);
}

float decodeAppleLogSceneLight(float code)
{
    float v = clamp(code, 0.0f, 1.0f);
    if (v >= 0.20855531595f) return exp2((v - 0.69336945f) * (1.0f / 0.08550479f)) - 0.00964052f;
    return sqrt(v * (1.0f / 47.28711236f)) - 0.05641088f;
}

// Linear Rec.2020 of one camera code value; y and c are plane samples in [0, 1].
float3 decodeYCbCrCodes(float ySample, float2 cSample)
{
    if (gParams.ycbcr_mode == 0u) {
        // 10-bit video-range BT.2020 YCbCr left-justified in r16Unorm / rg16Unorm (x420)
        const float toCode = 65535.0f / 64.0f;
        float y10 = ySample * toCode;
        float2 c10 = cSample * toCode;
        float y = (y10 - 64.0f) * (1.0f / 876.0f);
        float u = (c10.x - 512.0f) * (1.0f / 896.0f);
        float v = (c10.y - 512.0f) * (1.0f / 896.0f);
        float3 sig = float3(
            y + 1.4746f * v,
            y - 0.164553f * u - 0.571353f * v,
            y + 1.8814f * u
        );
        float3 rec;
        if (gParams.ycbcr_source_a == 0u) {
            rec = float3(decodeHlgSceneLight(sig.x), decodeHlgSceneLight(sig.y), decodeHlgSceneLight(sig.z));
        } else {
            rec = float3(decodeAppleLogSceneLight(sig.x), decodeAppleLogSceneLight(sig.y), decodeAppleLogSceneLight(sig.z));
        }
        rec = max(rec, float3(0.0f));
        float3 lin = float3(
            dot(gParams.ycbcr_mat_row0.xyz, rec),
            dot(gParams.ycbcr_mat_row1.xyz, rec),
            dot(gParams.ycbcr_mat_row2.xyz, rec)
        );
        return max(lin, float3(0.0f)) * gParams.ycbcr_scale_chroma_gain.x;
    } else {
        // 8-bit BT.709 YCbCr (NV12) + sRGB EOTF + primaries matrix -> linear Rec.2020
        float yCode = ySample * 255.0f;
        float2 cCode = cSample * 255.0f;
        bool fullRange = (gParams.ycbcr_source_a != 0u);
        float y = fullRange ? (yCode * (1.0f / 255.0f)) : ((yCode - 16.0f) * (1.0f / 219.0f));
        float invC = fullRange ? (1.0f / 255.0f) : (1.0f / 224.0f);
        float u = (cCode.x - 128.0f) * invC;
        float v = (cCode.y - 128.0f) * invC;
        float3 sig = float3(
            y + 1.5748f * v,
            y - 0.187324f * u - 0.468124f * v,
            y + 1.8556f * u
        );
        float3 linSrc = float3(
            srgbToLinearFast(sig.x),
            srgbToLinearFast(sig.y),
            srgbToLinearFast(sig.z)
        );
        float3 lin = float3(
            dot(gParams.ycbcr_mat_row0.xyz, linSrc),
            dot(gParams.ycbcr_mat_row1.xyz, linSrc),
            dot(gParams.ycbcr_mat_row2.xyz, linSrc)
        );
        return max(lin, float3(0.0f));
    }
}

#ifndef FILM_EXPOSE_BAKE
float3 decodeYCbCrSample(float2 uv, int2 lumaPx, bool exactLuma)
{
    float ySample = exactLuma
        ? gLumaIn.Load(int3(lumaPx.x, lumaPx.y, 0)).x
        : gLumaIn.SampleLevel(gLinearSampler, uv, 0.0f).x;
    float2 cSample = gChromaIn.SampleLevel(gLinearSampler, uv + gParams.ycbcr_scale_chroma_gain.yz, 0.0f).xy;
    return decodeYCbCrCodes(ySample, cSample);
}

float3 loadSceneRec2020(uint2 px)
{
    float2 invExt = float2(1.0f / float(gParams.width), 1.0f / float(gParams.height));
    float2 center = (float2(float(px.x), float(px.y)) + float2(0.5f)) * invExt;
    float3 scene;
    if (gParams.ycbcr_luma_w <= gParams.width || gParams.ycbcr_luma_h <= gParams.height) {
        bool exactLuma = (gParams.ycbcr_luma_w == gParams.width && gParams.ycbcr_luma_h == gParams.height);
        scene = decodeYCbCrSample(center, int2(int(px.x), int(px.y)), exactLuma);
    } else {
        float2 q = 0.25f * invExt;
        scene = 0.25f * (
            decodeYCbCrSample(center + float2(-q.x, -q.y), int2(0, 0), false) +
            decodeYCbCrSample(center + float2( q.x, -q.y), int2(0, 0), false) +
            decodeYCbCrSample(center + float2(-q.x,  q.y), int2(0, 0), false) +
            decodeYCbCrSample(center + float2( q.x,  q.y), int2(0, 0), false)
        );
    }
    return scene * gParams.ycbcr_scale_chroma_gain.w;
}
#endif // !FILM_EXPOSE_BAKE
#endif

// Layer exposure of linear Rec.2020 scene light behind a gate that passes `gatePass` of it.
float3 exposeRec2020(float3 rec2020, float gatePass)
{
    // 1. Continuous scene-referred HDR highlight range compression
    float keptHeadroom = 1.0f;
    if (gParams.hdr_headroom > 1.0f) {
        float rClamp = clamp(gParams.hdr_range, 0.0f, 1.0f);
        if (rClamp >= 0.9999f) {
            keptHeadroom = gParams.hdr_headroom;
        } else {
            const float kKnee = 0.75f;
            keptHeadroom = exp2(rClamp * log2(gParams.hdr_headroom));
            float fullStops = log2(gParams.hdr_headroom / kKnee);
            float keptStops = log2(keptHeadroom / kKnee);
            float curvature = (fullStops > keptStops && keptStops > 0.0f)
                ? ((fullStops - keptStops) / (fullStops * keptStops))
                : 0.0f;
            float srcPeak = max(rec2020.x, max(rec2020.y, rec2020.z));
            if (curvature > 0.0f && srcPeak > kKnee) {
                float over = log2(srcPeak / kKnee);
                float rangeEv = over / (1.0f + curvature * over) - over;
                rec2020 *= exp2(rangeEv);
            }
        }
    }

    // 2. White balance
    float3 wb = float3(
        (gParams.wb_r > 0.0f) ? gParams.wb_r : 1.0f,
        (gParams.wb_g > 0.0f) ? gParams.wb_g : 1.0f,
        (gParams.wb_b > 0.0f) ? gParams.wb_b : 1.0f
    );
    rec2020 *= wb;

    // 3. Pre-emulsion creative scene shaping
    float effHighlights = gParams.scene_creative.x;
    if (keptHeadroom > 1.0f && gParams.hdr_rolloff > 0.0f) {
        const float kDiffuseWhiteStops = 2.4739312f;
        float topStops = kDiffuseWhiteStops + log2(keptHeadroom);
        float tTop = clamp(topStops * (1.0f / 6.0f), 0.0f, 1.0f);
        float maskTop = tTop * tTop * (3.0f - 2.0f * tTop);
        float excess = max(log2(keptHeadroom), 0.0f);
        float hdrHold = -min(1.0f, excess / max(3.0f * maskTop, 1e-3f));
        effHighlights = clamp(effHighlights + clamp(gParams.hdr_rolloff, 0.0f, 2.0f) * hdrHold, -1.0f, 1.0f);
    }
    float3 lumaW = (gParams.luma_weights.x + gParams.luma_weights.y + gParams.luma_weights.z > 1e-5f)
        ? gParams.luma_weights.xyz
        : float3(0.2627002120f, 0.6779980715f, 0.0593017165f);
    float effShadows = gParams.scene_creative.y;
    float toneEv = 0.0f;
    if (abs(effHighlights) > 1e-5f || abs(effShadows) > 1e-5f) {
        float metered = dot(rec2020, lumaW)
                      * gParams.exposure_gain * (1.0f / 0.18f);
        float shadowMetered = sceneShadowMeter(rec2020, lumaW)
                            * gParams.exposure_gain * (1.0f / 0.18f);
        float stops = log2(max(metered, 1e-6f)) - gParams.gate_geom.z;
        float shadowStops = log2(max(shadowMetered, 1e-6f)) - gParams.gate_geom.z;
        float hi = clamp(stops * (1.0f / 6.0f), 0.0f, 1.0f);
        float lo = clamp(-shadowStops * (1.0f / 6.0f), 0.0f, 1.0f);
        float hiMask = hi * hi * (3.0f - 2.0f * hi);
        float loMask = lo * lo * (3.0f - 2.0f * lo);
        toneEv = 3.0f * (effHighlights * hiMask + effShadows * loMask);
        rec2020 *= exp2(toneEv);
    }
    float satOffset = gParams.scene_creative.z;
    float vib = gParams.scene_creative.w;
    if (abs(satOffset) > 1e-5f || abs(vib) > 1e-5f) {
        float luma = dot(rec2020, lumaW);
        float peakC = max(rec2020.x, max(rec2020.y, rec2020.z));
        float minC  = min(rec2020.x, min(rec2020.y, rec2020.z));
        float colourfulness = clamp((peakC - minC) / max(peakC, 1e-6f), 0.0f, 1.0f);
        float chroma = max(1.0f + satOffset, 0.0f) * (1.0f + vib * (1.0f - colourfulness));
        rec2020 = float3(luma) + chroma * (rec2020 - float3(luma));
    }

    float preflash = max(gParams.camera_preflash, 0.0f) * gatePass;
    float y = dot(rec2020, lumaW);
    if (y <= 0.0f) {
        return float3(preflash);
    }

    float3 d;
    float yLut = y;
    if (gParams.input_domain_mode == 0u) {
        d = rec2020ToAP0D65(rec2020);
    } else if (gParams.input_domain_mode == 1u) {
        d = rec2020;
    } else {
        d = float3(
            dot(gParams.rec2020_to_cam_r0.xyz, rec2020),
            dot(gParams.rec2020_to_cam_r1.xyz, rec2020),
            dot(gParams.rec2020_to_cam_r2.xyz, rec2020)
        );
        float3 camLumaW = float3(gParams.rec2020_to_cam_r0.w, gParams.rec2020_to_cam_r1.w, gParams.rec2020_to_cam_r2.w);
        yLut = dot(d, camLumaW);
        if (yLut <= 0.0f) {
            return float3(preflash);
        }
    }
    float3 w = d;
    if (d.x < 0.0f || d.y < 0.0f || d.z < 0.0f) {
        float tr = (d.x < 0.0f) ? (yLut / (yLut - d.x)) : 1.0f;
        float tg = (d.y < 0.0f) ? (yLut / (yLut - d.y)) : 1.0f;
        float tb = (d.z < 0.0f) ? (yLut / (yLut - d.z)) : 1.0f;
        float sWalk = min(tr, min(tg, tb));
        w = max(float3(yLut) + sWalk * (d - float3(yLut)), float3(0.0f));
    }

    float radiance = max(w.x, max(w.y, w.z));
    if (radiance <= 1e-12f) {
        return float3(preflash);
    }

    float3 domUnit = w / radiance;
    // The table's brightness axis asks what the light is: a surface, or a source brighter than any
    // surface of its colour can be. That is a fact about the scene, so it is read at the luminance the
    // scene had before Highlights and Shadows; those, like exposure_gain, only scale the exposure.
    float yScene = yLut * exp2(-toneEv);
    float3 unitExp;
    if (gParams.lut_albedo_slices >= 3u) {
        float softBand = (gParams.lut_ceil_soft_band > 1e-5f) ? gParams.lut_ceil_soft_band : 0.16f;
        unitExp = sampleExposureLUT3DFast(gExposureLut, gLinearSampler, domUnit, yScene, int(gParams.lut_grid_n),
                                          int(gParams.lut_albedo_slices), softBand);
    } else {
        unitExp = sampleExposureLUT3x97Fast(gExposureLut, gLinearSampler, domUnit, int(gParams.lut_grid_n));
    }
    float scale = (radiance * gParams.exposure_gain) * (1.0f / 0.18f);
    float3 exposed = unitExp * (scale * gatePass) + float3(preflash);
    return clamp(exposed, float3(0.0f), float3(65000.0f));
}

#ifdef FILM_EXPOSE_BAKE
// Exposure as a function of the camera's code value alone, for upstream_expose_baked: node (0,0,0) is
// (y_lo, c_lo, c_lo) and the last node (y_hi, c_hi, c_hi). Stored as a square root, which is close to
// linear in the code for both halves of HLG, so the trilinear read-back stays accurate.
[shader("compute")]
[numthreads(4, 4, 4)]
void upstreamExposeBake(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gBake.size.x || tid.y >= gBake.size.y || tid.z >= gBake.size.z) return;
    float3 t = float3(tid) / float3(gBake.size.xyz - uint3(1u));
    float y = lerp(gBake.range.x, gBake.range.y, t.x);
    float2 c = lerp(float2(gBake.range.z), float2(gBake.range.w), t.yz);
    float3 rec2020 = decodeYCbCrCodes(y, c) * gParams.ycbcr_scale_chroma_gain.w;
    gBakedOut.Store(tid, float4(sqrt(exposeRec2020(rec2020, 1.0f)), 1.0f));
}
#else
float3 evaluateExposurePixel(uint2 px)
{
    int gx = int(px.x) + gParams.roi_offset_x;
    int gy = int(px.y) + gParams.roi_offset_y;
    float gatePass = evalGateTransmission(float(gx), float(gy), gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y, gParams.gate_geom.w);
    if (gatePass <= 0.0f) {
        return float3(0.0f);
    }

#ifdef FILM_YCBCR_INPUT
    float3 rec2020 = loadSceneRec2020(px);
#else
    int sx = clamp(gx, 0, int(gParams.scene_width) - 1);
    int sy = clamp(gy, 0, int(gParams.scene_height) - 1);
    float3 rec2020 = gSceneIn.Load(int3(sx, sy, 0)).xyz;
#endif
    return exposeRec2020(rec2020, gatePass);
}

#ifdef FILM_YCBCR_INPUT
[shader("compute")]
[numthreads(16, 16, 1)]
void upstreamExposeStreamYCbCr(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID)
#else
[shader("compute")]
[numthreads(16, 16, 1)]
void upstreamExposeStream(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID)
#endif
{
    bool inBounds = (tid.x < gParams.width && tid.y < gParams.height);
    float3 exposed = float3(0.0f);
    if (inBounds) {
        exposed = evaluateExposurePixel(tid.xy);
        gExposureOut.Store(tid.xy, float4(exposed, 1.0f));
    }

    // Fused in-workgroup 2x2 half-res (for half-res DIR!) and 2x2/4x4 halation base reductions
    // with ZERO extra DRAM reads!
    uint stride = gParams.halo_stride;
    bool writeHalo = (stride == 2u || stride == 4u);
    bool writeHalf = (gParams.half_w > 0u && gParams.half_h > 0u);
    if (writeHalo || writeHalf) {
        uint lidx = ltid.y * 16u + ltid.x;
        sHaloAccum[lidx] = float4(exposed, inBounds ? 1.0f : 0.0f);
        GroupMemoryBarrierWithGroupSync();

        if (writeHalf || stride == 2u) {
            if ((ltid.x & 1u) == 0u && (ltid.y & 1u) == 0u) {
                uint hx = gid.x * 8u + (ltid.x >> 1u);
                uint hy = gid.y * 8u + (ltid.y >> 1u);
                float4 s = sHaloAccum[lidx]
                         + sHaloAccum[lidx + 1u]
                         + sHaloAccum[lidx + 16u]
                         + sHaloAccum[lidx + 17u];
                float3 avg = s.xyz / max(s.w, 1.0f);
                if (writeHalf && hx < gParams.half_w && hy < gParams.half_h) {
                    gHalfOut.Store(uint2(hx, hy), float4(avg, 1.0f));
                }
                if (stride == 2u && hx < gParams.halo_base_w && hy < gParams.halo_base_h) {
                    gHaloBaseOut.Store(uint2(hx, hy), float4(avg, 1.0f));
                }
            }
        }
        if (stride == 4u) {
            if ((ltid.x & 3u) == 0u && (ltid.y & 3u) == 0u) {
                uint hx = gid.x * 4u + (ltid.x >> 2u);
                uint hy = gid.y * 4u + (ltid.y >> 2u);
                if (hx < gParams.halo_base_w && hy < gParams.halo_base_h) {
                    float4 s = float4(0.0f);
                    for (uint dy = 0u; dy < 4u; ++dy) {
                        uint row = (ltid.y + dy) * 16u + ltid.x;
                        s += sHaloAccum[row] + sHaloAccum[row + 1u] + sHaloAccum[row + 2u] + sHaloAccum[row + 3u];
                    }
                    float3 avg = s.xyz / max(s.w, 1.0f);
                    gHaloBaseOut.Store(uint2(hx, hy), float4(avg, 1.0f));
                }
            }
        }
    }
}
#endif // FILM_EXPOSE_BAKE
