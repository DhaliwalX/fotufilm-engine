// DevelopPreDir.slang — Combines fine MTF exposure + global halation pyramid -> log10(H)
// -> raw H&D analytical densities for spatial DIR adjacency blur.
// Canonical bindings: buffer(0) Uniform, buffer(1) HdCurveBuf,
//                     texture(0) MtfExposure, texture(1) HaloPyramid, texture(2) WTexture2D<float4>.

#include "common/spectral_math.slang"

struct DevelopPreDirParams {
    uint   width;
    uint   height;
    uint   full_width;
    uint   full_height;
    int    tile_origin_x; // Global X of pixel (0,0) of this tile buffer (may be negative for apron!)
    int    tile_origin_y; // Global Y of pixel (0,0) of this tile buffer
    uint   halo_width;
    uint   halo_height;
    uint   curve_n;       // 256
    uint   polarity;      // 0 = Negative, 1 = Positive
    float  logh_min;
    float  logh_max;
    float4 halo_weights;  // Per-channel halation scatter blend fraction [R, G, B, 0]
    float4 dmax_inv;      // xyz = 1 / max(dMax[0..2], 1e-6)
    float4 dir_kappa;     // xyz = QDI-Hill release kappa (1.0 = linear)
    float4 dir_gamma;     // xyz = QDI-Hill release exponent gamma (1.0 = linear, 2.0 = midtone-peaked)
};

[[vk::binding(0, 0)]] ConstantBuffer<DevelopPreDirParams>    gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gHdCurve; // [curve_n] xyz = R,G,B analytical net D
[[vk::binding(2, 0)]] Texture2D<float4>                      gMtfExposure;
[[vk::binding(3, 0)]] Texture2D<float4>                      gHaloPyramid;
[[vk::binding(4, 0)]] [format("rgba16f")] WTexture2D<float4> gPreDirOut;

groupshared float3 sHdCurve[256];

float3 sampleBilinearTex2D(Texture2D<float4> tex, float2 uv, uint w, uint h)
{
    float2 p = uv * float2(float(w), float(h)) - float2(0.5f);
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    int2 c0 = clamp(i0, int2(0), int2(int(w) - 1, int(h) - 1));
    int2 c1 = clamp(i0 + int2(1), int2(0), int2(int(w) - 1, int(h) - 1));

    float3 s00 = tex.Load(int3(c0.x, c0.y, 0)).xyz;
    float3 s10 = tex.Load(int3(c1.x, c0.y, 0)).xyz;
    float3 s01 = tex.Load(int3(c0.x, c1.y, 0)).xyz;
    float3 s11 = tex.Load(int3(c1.x, c1.y, 0)).xyz;
    return lerp(lerp(s00, s10, f.x), lerp(s01, s11, f.x), f.y);
}

float3 evalHdCurve(float3 logH)
{
    float span = max(gParams.logh_max - gParams.logh_min, 1e-6f);
    float3 t = clamp((logH - float3(gParams.logh_min)) / span, float3(0.0f), float3(1.0f)) * float(gParams.curve_n - 1u);
    int3 i0 = min(int3(floor(t)), int3(int(gParams.curve_n) - 2));
    float3 f = t - float3(i0);

    float r = lerp(sHdCurve[i0.x].x, sHdCurve[i0.x + 1].x, f.x);
    float g = lerp(sHdCurve[i0.y].y, sHdCurve[i0.y + 1].y, f.y);
    float b = lerp(sHdCurve[i0.z].z, sHdCurve[i0.z + 1].z, f.z);
    return float3(r, g, b);
}

float3 evalHillRelease(float3 a, float3 k, float3 g)
{
    float3 ac = clamp(a, float3(0.0f), float3(1.0f));
    float3 om = float3(1.0f) - ac;
    if (abs(g.x - 1.0f) < 1e-4f && abs(g.y - 1.0f) < 1e-4f && abs(g.z - 1.0f) < 1e-4f) {
        return ac / max(ac + k * om, float3(1e-8f));
    }
    if (abs(g.x - 2.0f) < 1e-4f && abs(g.y - 2.0f) < 1e-4f && abs(g.z - 2.0f) < 1e-4f) {
        float3 rel = ac * ac;
        float3 ret = om * om;
        return rel / max(rel + k * ret, float3(1e-8f));
    }
    float3 rel = select(ac > float3(0.0f), pow(max(ac, float3(1e-7f)), g), float3(0.0f));
    float3 ret = select(om > float3(0.0f), pow(max(om, float3(1e-7f)), g), float3(0.0f));
    return rel / max(rel + k * ret, float3(1e-8f));
}

[shader("compute")]
[numthreads(16, 16, 1)]
void developPreDir(uint3 tid : SV_DispatchThreadID, uint gIdx : SV_GroupIndex)
{
    if (gIdx < gParams.curve_n) {
        sHdCurve[gIdx] = gHdCurve[gIdx].xyz;
    }
    GroupMemoryBarrierWithGroupSync();

    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float3 fineE = gMtfExposure.Load(int3(int(tid.x), int(tid.y), 0)).xyz;
    float gx = float(int(tid.x) + gParams.tile_origin_x);
    float gy = float(int(tid.y) + gParams.tile_origin_y);
    float2 fullUv = (float2(gx, gy) + float2(0.5f)) / float2(float(gParams.full_width), float(gParams.full_height));
    float3 haloE = sampleBilinearTex2D(gHaloPyramid, fullUv, gParams.halo_width, gParams.halo_height);

    // Energy-conserving halation blend: (1 - w)*fine + w*halo (preserves total integrated energy)
    float3 hw = clamp(gParams.halo_weights.xyz, float3(0.0f), float3(0.85f));
    float3 totalE = lerp(fineE, haloE, hw);
    float3 logH = log(max(totalE, float3(1e-6f))) * kInvLn10;
    float3 dRaw = evalHdCurve(logH);
    float3 aRaw = (gParams.polarity != 0u)
        ? clamp(float3(1.0f) - dRaw * gParams.dmax_inv.xyz, float3(0.0f), float3(1.0f))
        : clamp(dRaw * gParams.dmax_inv.xyz, float3(0.0f), float3(1.0f));
    float3 k = max(gParams.dir_kappa.xyz, float3(1e-6f));
    float3 g = max(gParams.dir_gamma.xyz, float3(0.1f));
    float3 rRaw = evalHillRelease(aRaw, k, g);

    // Store normalized QDI-Hill released inhibitor concentration in .xyz and green logH in .w
    gPreDirOut.Store(tid.xy, float4(rRaw, logH.y));
}
