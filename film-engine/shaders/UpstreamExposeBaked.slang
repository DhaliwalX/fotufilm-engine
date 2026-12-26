// UpstreamExposeBaked.slang — bi-planar YCbCr camera planes to layer exposure through the table
// upstream_expose_bake builds. The table holds the whole pointwise chain (transfer function, matrix,
// HDR range, white balance, scene tone, spectral exposure), so this pass is a lookup per pixel.
//
// Each thread exposes a 2x2 block: one luma gather and four chroma reads. The block average is the
// half-size exposure, and four of those make the quarter-size one.
//
// Requires the luma plane at the stream's size, and a size divisible by 4 (stride 4) or 2.
// Canonical bindings:
//   buffers:  0=Uniform
//   textures: 0=LumaIn, 1=ChromaIn, 2=BakedExposure3D, 3=ExposureOut, 4=HaloBaseOut, 5=HalfOut
//   samplers: 0=LinearClampSampler
// ExposureOut only needs a colour format that holds linear light: Metal binds RGB9E5 here.

#include "common/spectral_math.slang"
#include "common/precision.slang"

struct ExposeBakedParams {
    uint   width;
    uint   height;
    uint   halo_stride;    // 0 = no reduced halation source, 2 or 4
    uint   write_half;     // 0 or 1
    float4 inv_size;       // xy = 1 / luma size, zw = chroma siting offset
    float4 code_to_table;  // luma scale, luma bias, chroma scale, chroma bias
    float4 gate_rect;
    float4 gate_geom;      // x = gate_radius_px (< 0 off), y = gate_corner_px, w = gate_tooth_px
};

[[vk::binding(0, 0)]] ConstantBuffer<ExposeBakedParams>      gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gLumaIn;
[[vk::binding(2, 0)]] Texture2D<float4>                      gChromaIn;
[[vk::binding(3, 0)]] Texture3D<float4>                      gBakedExposure;
[[vk::binding(4, 0)]] [format("rgba16f")] WTexture2D<float4> gExposureOut;
[[vk::binding(5, 0)]] [format("rgba16f")] WTexture2D<float4> gHaloBaseOut;
[[vk::binding(6, 0)]] [format("rgba16f")] WTexture2D<float4> gHalfOut;
[[vk::binding(7, 0)]] SamplerState                           gLinearSampler;

groupshared float3 sHalf[64];

float3 exposeCode(float luma, float2 uv)
{
    float2 c = gChromaIn.SampleLevel(gLinearSampler, uv + gParams.inv_size.zw, 0.0f).xy;
    float3 coord = float3(luma, c.x, c.y) * gParams.code_to_table.xzz + gParams.code_to_table.yww;
    float3 root = gBakedExposure.SampleLevel(gLinearSampler, coord, 0.0f).xyz;
    return root * root;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void upstreamExposeBaked(uint3 tid : SV_DispatchThreadID, uint3 ltid : SV_GroupThreadID)
{
    uint2 p = tid.xy * 2u;
    bool inBounds = (p.x < gParams.width && p.y < gParams.height);
    float3 mean = float3(0.0f);
    if (inBounds) {
        float2 corner = float2(p) + float2(1.0f);
        float2 inv = gParams.inv_size.xy;
        // Gather order: (0,1), (1,1), (1,0), (0,0).
        float4 y = gLumaIn.Gather(gLinearSampler, corner * inv);
        float3 e00 = exposeCode(y.w, (corner + float2(-0.5f, -0.5f)) * inv);
        float3 e10 = exposeCode(y.z, (corner + float2( 0.5f, -0.5f)) * inv);
        float3 e01 = exposeCode(y.x, (corner + float2(-0.5f,  0.5f)) * inv);
        float3 e11 = exposeCode(y.y, (corner + float2( 0.5f,  0.5f)) * inv);
        if (gParams.gate_geom.x >= 0.0f) {
            e00 *= evalGateTransmission(float(p.x),      float(p.y),      gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y, gParams.gate_geom.w);
            e10 *= evalGateTransmission(float(p.x + 1u), float(p.y),      gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y, gParams.gate_geom.w);
            e01 *= evalGateTransmission(float(p.x),      float(p.y + 1u), gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y, gParams.gate_geom.w);
            e11 *= evalGateTransmission(float(p.x + 1u), float(p.y + 1u), gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y, gParams.gate_geom.w);
        }
        gExposureOut.Store(p,                float4(e00, 1.0f));
        gExposureOut.Store(p + uint2(1u, 0u), float4(e10, 1.0f));
        gExposureOut.Store(p + uint2(0u, 1u), float4(e01, 1.0f));
        gExposureOut.Store(p + uint2(1u, 1u), float4(e11, 1.0f));
        mean = 0.25f * (e00 + e10 + e01 + e11);
        if (gParams.write_half != 0u) gHalfOut.Store(tid.xy, float4(mean, 1.0f));
        if (gParams.halo_stride == 2u) gHaloBaseOut.Store(tid.xy, float4(mean, 1.0f));
    }

    if (gParams.halo_stride == 4u) {
        uint i = ltid.y * 8u + ltid.x;
        sHalf[i] = mean;
        GroupMemoryBarrierWithGroupSync();
        if (inBounds && (ltid.x & 1u) == 0u && (ltid.y & 1u) == 0u) {
            float3 q = 0.25f * (sHalf[i] + sHalf[i + 1u] + sHalf[i + 8u] + sHalf[i + 9u]);
            gHaloBaseOut.Store(tid.xy >> uint2(1u), float4(q, 1.0f));
        }
    }
}
