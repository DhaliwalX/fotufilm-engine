// DevelopFinalizeEmulsionMonoR32F.slang — Finalize MonoSilver DevelopedFilm into core-baseline R32Float
// using Vogel's Physical Micro-Emulsion Opaque Silver Grain (GPU-synthesized filamentary/tabular Boolean
// silver grains + 3D depth-stratified half-coats + hexagonal continuous-rotation Voronoi tiling +
// exact transmittance-averaged aperture + Cornish-Fisher skewness preservation!).
//
// Canonical bindings:
//   buffers:  0=Uniform, 1=HdCurveBuf, 2=GrainTableBuf
//   textures: 0=MtfExposure, 1=HaloPyramid, 2=GrainAtlas3D, 3=DevelopedMonoOut (r32f)
//   samplers: 0=GrainSampler (linear, repeat XY)

#include "common/spectral_math.slang"
#include "common/emulsion_grain.slang"

struct DevelopFinalizeEmulsionMonoParams {
    uint   out_width;
    uint   out_height;
    uint   full_width;
    uint   full_height;
    uint   roi_x;
    uint   roi_y;
    uint   apron_x;
    uint   apron_y;
    uint   halo_width;
    uint   halo_height;
    uint   curve_n;
    uint   frame_seed;
    float  logh_min;
    float  logh_max;
    float  halo_weight;
    uint   dst_offset_x;
    uint   dst_offset_y;
    uint   grain_origin_x; // Added to a pixel's place for the grain, for an input that is part of the frame
    uint   grain_origin_y;
    float  direct_weight;
    float4 carrier_rect;
    float4 carrier_geom;
    EmulsionGrainParams grain;
};

[[vk::binding(0, 0)]] ConstantBuffer<DevelopFinalizeEmulsionMonoParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>                          gHdCurve;
[[vk::binding(2, 0)]] StructuredBuffer<float4>                          gGrainTable;
[[vk::binding(3, 0)]] Texture2D<float4>                                 gMtfExposure;
[[vk::binding(4, 0)]] Texture2D<float4>                                 gHaloPyramid;
[[vk::binding(5, 0)]] Texture3D<float4>                                 gGrainAtlas;
[[vk::binding(6, 0)]] [format("r32f")] WTexture2D<float>                gDevelopedMonoOut;
[[vk::binding(7, 0)]] SamplerState                                      gGrainSampler;

groupshared float  sHdCurve[256];
groupshared float4 sGrainTable[16];

float sampleHaloMonoEm(Texture2D<float4> tex, float2 uv, uint w, uint h)
{
    float2 p = uv * float2(float(w), float(h)) - float2(0.5f);
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    int2 c0 = clamp(i0, int2(0), int2(int(w) - 1, int(h) - 1));
    int2 c1 = clamp(i0 + int2(1), int2(0), int2(int(w) - 1, int(h) - 1));
    float s00 = tex.Load(int3(c0.x, c0.y, 0)).x;
    float s10 = tex.Load(int3(c1.x, c0.y, 0)).x;
    float s01 = tex.Load(int3(c0.x, c1.y, 0)).x;
    float s11 = tex.Load(int3(c1.x, c1.y, 0)).x;
    return lerp(lerp(s00, s10, f.x), lerp(s01, s11, f.x), f.y);
}

float evalMonoCurveEm(float logH)
{
    float span = max(gParams.logh_max - gParams.logh_min, 1e-6f);
    float t = clamp((logH - gParams.logh_min) / span, 0.0f, 1.0f) * float(gParams.curve_n - 1u);
    int i0 = min(int(floor(t)), int(gParams.curve_n) - 2);
    float f = t - float(i0);
    return lerp(sHdCurve[i0], sHdCurve[i0 + 1], f);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void developFinalizeEmulsionMonoR32F(uint3 tid : SV_DispatchThreadID, uint gIdx : SV_GroupIndex)
{
    for (uint i = gIdx; i < gParams.curve_n; i += 64u) {
        sHdCurve[i] = gHdCurve[i].x;
    }
    if (gIdx < 16u) {
        sGrainTable[gIdx] = gGrainTable[gIdx];
    }
    GroupMemoryBarrierWithGroupSync();

    if (tid.x >= gParams.out_width || tid.y >= gParams.out_height) return;

    int tx = int(tid.x + gParams.apron_x);
    int ty = int(tid.y + gParams.apron_y);
    uint gx = tid.x + gParams.roi_x;
    uint gy = tid.y + gParams.roi_y;

    float fineE = gMtfExposure.Load(int3(tx, ty, 0)).x;
    float2 fullUv = (float2(float(gx), float(gy)) + float2(0.5f))
                  / float2(float(gParams.full_width), float(gParams.full_height));
    float haloE = sampleHaloMonoEm(gHaloPyramid, fullUv, gParams.halo_width, gParams.halo_height);
    float totalE = max(fineE * gParams.direct_weight + haloE * gParams.halo_weight, 0.0f);
    float dNet = evalMonoCurveEm(log(max(totalE, 1e-6f)) * kInvLn10);

    if (gParams.grain.flags.x != 0u && gParams.grain.d_max_and_scale.w > 0.0f) {
        float2 pxPerMM = max(gParams.grain.geom.xy, float2(1.0f));
        float sizeScale = max(gParams.grain.geom.z, 0.25f);
        float2 filmMM = ((float2(float(gx + gParams.grain_origin_x), float(gy + gParams.grain_origin_y)) + float2(0.5f)) / pxPerMM) / sizeScale;
        bool isoRot = (gParams.grain.flags.y != 0u);
        uint seed = gParams.grain.flags.z;

        float t = emulsionDensityToLevelT(dNet, gParams.grain.d_max_and_scale.x);
        uint kIdx = min(uint(floor(t)), 14u);
        float w = clamp(t - float(kIdx), 0.0f, 1.0f);
        float4 tab0 = sGrainTable[kIdx];
        float4 tab1 = sGrainTable[kIdx + 1u];
        float u = sampleEmulsionRecordUnit(gGrainAtlas, gGrainSampler, filmMM, 0u, t, w, tab0.y, lerp(tab0.z, tab1.z, w), seed, isoRot, true);
        float omw = 1.0f - w;
        float rhoCl = clamp(tab0.y, -0.5f, 1.0f);
        float keptVar = omw * omw + w * w + 2.0f * w * omw * rhoCl;
        float rBlendSq = omw * omw * tab0.w * tab0.w + w * w * tab1.w * tab1.w + 2.0f * w * omw * tab0.w * tab1.w * rhoCl;
        float rEff = sqrt(max(rBlendSq, 0.0f)) * rsqrt(max(keptVar, 0.05f));
        float tgtG = lerp(tab0.x * tab0.w, tab1.x * tab1.w, w);
        float sig = (rEff > 1e-5f) ? (tgtG / rEff) : lerp(tab0.x, tab1.x, w);
        dNet += u * sig * gParams.grain.d_max_and_scale.w * gParams.grain.layer_scale_and_coarse.w;
    }

    float carrierD = evalCarrierDensity(float(gx), float(gy), gParams.carrier_rect, gParams.carrier_geom);
    if (carrierD > 0.0f) {
        dNet += carrierD;
    }

    gDevelopedMonoOut.Store(uint2(tid.x + gParams.dst_offset_x, tid.y + gParams.dst_offset_y), dNet);
}
