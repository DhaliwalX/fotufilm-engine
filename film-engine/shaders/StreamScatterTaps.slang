// StreamScatterTaps.slang — StreamScatterCombine for real-time streams on tiled mobile GPUs, with the
// near-turbidity blur as bilinear taps instead of a threadgroup-memory tile (its rows come blurred from
// StreamBlurTaps, its columns are done here), and DIR's quarter-size pre-pass folded in: it needs the same result averaged 2x2, which is at hand here and would
// otherwise be read back from a half-size texture.
//
// Canonical bindings:
//   buffers:  0=Uniform
//   textures: 0=TierA, 1=TurbWide, 2=HaloNear, 3=HaloBase, 4=TierB, 5=Release, 6=Out, 7=PreDirOut
//   samplers: 0=LinearClamp

#include "common/precision.slang"

struct StreamScatterTapsParams {
    uint   out_width;
    uint   out_height;
    uint   flags;          // 1 near turbidity, 2 wide turbidity, 4 near halo, 8 base halo, 16 return matrix, 32 pre-DIR
    uint   pad0;
    float4 tn_centre;      // xyz = weight per layer of the centre tap
    float4 tn_inner;       // xyz = weight per layer of each of the two inner taps, w = distance in tier A pixels
    float4 tn_outer;       // as tn_inner
    float4 w_turb_near;
    float4 w_turb_wide;
    float4 w_halo_near;
    float4 w_halo_base;
    float4 ret_row0;
    float4 ret_row1;
    float4 ret_row2;
    float4 halo_weights;   // as DevelopPreDir, xyz; w = table x per log2 exposure
    float4 direct_weights; // xyz = direct core weight per channel
    float4 dir_row0;       // w = table x at log2 exposure 0
    float4 dir_row1;
    float4 dir_row2;
};

[[vk::binding(0, 0)]] ConstantBuffer<StreamScatterTapsParams> gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                       gTierA;
[[vk::binding(2, 0)]] Texture2D<float4>                       gTurbWide;
[[vk::binding(3, 0)]] Texture2D<float4>                       gHaloNear;
[[vk::binding(4, 0)]] Texture2D<float4>                       gHaloBase;
[[vk::binding(5, 0)]] Texture2D<float4>                       gTierB;
[[vk::binding(6, 0)]] Texture2D<float4>                       gRelease;
[[vk::binding(7, 0)]] [format("rgba16f")] WTexture2D<float4>  gScatterOut;
[[vk::binding(8, 0)]] [format("rgba16f")] WTexture2D<float4>  gPreDirOut;
[[vk::binding(9, 0)]] SamplerState                            gLinearSampler;

groupshared hfloat3 sScatter[64];

hfloat3 tap(Texture2D<float4> t, float2 uv) { return hfloat3(t.SampleLevel(gLinearSampler, uv, 0.0f).xyz); }

hfloat3 returned(hfloat3 s)
{
    if ((gParams.flags & 16u) == 0u) return s;
    return hfloat3(dot(hfloat3(gParams.ret_row0.xyz), s), dot(hfloat3(gParams.ret_row1.xyz), s), dot(hfloat3(gParams.ret_row2.xyz), s));
}

[shader("compute")]
[numthreads(8, 8, 1)]
void streamScatterTaps(uint3 tid : SV_DispatchThreadID, uint3 ltid : SV_GroupThreadID)
{
    uint flags = gParams.flags;
    float2 inv = float2(1.0f) / float2(float(gParams.out_width), float(gParams.out_height));
    float2 uv = (float2(tid.xy) + float2(0.5f)) * inv;
    bool inBounds = (tid.x < gParams.out_width && tid.y < gParams.out_height);

    hfloat3 acc = hfloat3(0.0f);
    if (inBounds) {
        if ((flags & 1u) != 0u) {
            // Every product is weighted before it is added.
            float2 a = float2(0.0f, gParams.tn_inner.w * inv.y), b = float2(0.0f, gParams.tn_outer.w * inv.y);
            hfloat3 wa = hfloat3(gParams.tn_inner.xyz), wb = hfloat3(gParams.tn_outer.xyz);
            hfloat3 s = tap(gTierA, uv) * hfloat3(gParams.tn_centre.xyz);
            s += tap(gTierA, uv + a) * wa;
            s += tap(gTierA, uv - a) * wa;
            s += tap(gTierA, uv + b) * wb;
            s += tap(gTierA, uv - b) * wb;
            acc += hfloat3(gParams.w_turb_near.xyz) * s;
        }
        if ((flags & 2u) != 0u) acc += hfloat3(gParams.w_turb_wide.xyz) * tap(gTurbWide, uv);
        if ((flags & 4u) != 0u) acc += hfloat3(gParams.w_halo_near.xyz) * returned(tap(gHaloNear, uv));
        if ((flags & 8u) != 0u) acc += hfloat3(gParams.w_halo_base.xyz) * returned(tap(gHaloBase, uv));
        acc = max(acc, hfloat3(0.0f));
        gScatterOut.Store(tid.xy, float4(float3(acc), 1.0f));
    }

    if ((flags & 32u) != 0u) {
        uint i = ltid.y * 8u + ltid.x;
        sScatter[i] = acc;
        GroupMemoryBarrierWithGroupSync();
        if (inBounds && (ltid.x & 1u) == 0u && (ltid.y & 1u) == 0u) {
            const hfloat q = hfloat(0.25f);
            hfloat3 halo = sScatter[i] * q + sScatter[i + 1u] * q + sScatter[i + 8u] * q + sScatter[i + 9u] * q;
            uint2 p = tid.xy >> uint2(1u);
            hfloat3 e = hfloat3(gTierB.Load(int3(int2(p), 0)).xyz);
            float3 totalE = max(float3(e) * gParams.direct_weights.xyz + float3(halo) * gParams.halo_weights.xyz, float3(1e-6f));
            float3 x = log2(totalE) * gParams.halo_weights.w
                     + gParams.dir_row0.w;
            float3 r = float3(gRelease.SampleLevel(gLinearSampler, float2(x.x, 0.5f), 0.0f).x,
                              gRelease.SampleLevel(gLinearSampler, float2(x.y, 0.5f), 0.0f).y,
                              gRelease.SampleLevel(gLinearSampler, float2(x.z, 0.5f), 0.0f).z);
            gPreDirOut.Store(p, float4(dot(gParams.dir_row0.xyz, r), dot(gParams.dir_row1.xyz, r), dot(gParams.dir_row2.xyz, r), 1.0f));
        }
    }
}
