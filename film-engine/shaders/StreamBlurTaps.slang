// StreamBlurTaps.slang — one axis of a separable Gaussian whose width differs per layer, up to two texels
// a tap. For the scatter tiers and DIR's diffusion on tiled mobile GPUs, where a threadgroup-memory
// blur costs several times the texture reads it saves.
// Canonical bindings: buffer 0=Uniform; textures 0=Src, 1=Dst; sampler 0=LinearClamp

#include "common/precision.slang"

struct StreamTapBlurParams {
    uint   width;
    uint   height;
    uint   pairs;
    uint   pad0;
    float4 step_uv;     // xy = one texel along the axis, zw = 1 / size
    float4 centre;      // xyz = centre weight
    float4 taps[32];    // xyz = weight of each of the two taps, w = distance in texels
};

[[vk::binding(0, 0)]] ConstantBuffer<StreamTapBlurParams>    gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gSrc;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture2D<float4> gDst;
[[vk::binding(3, 0)]] SamplerState                           gLinearSampler;

[shader("compute")]
[numthreads(8, 8, 1)]
void streamBlurTaps(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float2 uv = (float2(tid.xy) + float2(0.5f)) * gParams.step_uv.zw;
    hfloat3 acc = hfloat3(gSrc.SampleLevel(gLinearSampler, uv, 0.0f).xyz) * hfloat3(gParams.centre.xyz);
    uint pairs = min(gParams.pairs, 32u);
    for (uint i = 0u; i < pairs; ++i) {
        float4 t = gParams.taps[i];
        float2 o = gParams.step_uv.xy * t.w;
        // Weighted before they are added: two exposures near the top of the range overflow a half.
        acc += hfloat3(gSrc.SampleLevel(gLinearSampler, uv + o, 0.0f).xyz) * hfloat3(t.xyz);
        acc += hfloat3(gSrc.SampleLevel(gLinearSampler, uv - o, 0.0f).xyz) * hfloat3(t.xyz);
    }
    gDst.Store(tid.xy, float4(float3(acc), 1.0f));
}
