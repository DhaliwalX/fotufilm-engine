// StreamPreDirBaked.slang — DevelopPreDir for real-time streams with the release law read from
// StreamBakeRelease's table. For films without spectral donor layers.
// Canonical bindings: buffer 0=Uniform; textures 0=Exposure, 1=HaloPyramid, 2=Release, 3=Out (rgba16f); sampler 0=LinearClamp

#include "common/spectral_math.slang"
#include "common/precision.slang"

struct PreDirBakedParams {
    uint   width;
    uint   height;
    float  curve_scale;    // table x per log2 exposure
    float  curve_bias;
    float4 halo_weights;
    float4 direct_weights;
    float4 dir_row0;
    float4 dir_row1;
    float4 dir_row2;
};

[[vk::binding(0, 0)]] ConstantBuffer<PreDirBakedParams>      gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gExposure;
[[vk::binding(2, 0)]] Texture2D<float4>                      gHaloPyramid;
[[vk::binding(3, 0)]] Texture2D<float4>                      gRelease;
[[vk::binding(4, 0)]] [format("rgba16f")] WTexture2D<float4> gOut;
[[vk::binding(5, 0)]] SamplerState                           gLinearSampler;

[shader("compute")]
[numthreads(8, 8, 1)]
void streamPreDirBaked(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float2 uv = (float2(tid.xy) + float2(0.5f)) / float2(float(gParams.width), float(gParams.height));
    hfloat3 e = hfloat3(gExposure.Load(int3(int2(tid.xy), 0)).xyz);
    hfloat3 halo = hfloat3(gHaloPyramid.SampleLevel(gLinearSampler, uv, 0.0f).xyz);
    float3 totalE = max(float3(e) * gParams.direct_weights.xyz + float3(halo) * gParams.halo_weights.xyz, float3(1e-6f));
    float3 x = log2(totalE) * gParams.curve_scale
             + gParams.curve_bias;
    float3 r = float3(gRelease.SampleLevel(gLinearSampler, float2(x.x, 0.5f), 0.0f).x,
                      gRelease.SampleLevel(gLinearSampler, float2(x.y, 0.5f), 0.0f).y,
                      gRelease.SampleLevel(gLinearSampler, float2(x.z, 0.5f), 0.0f).z);
    gOut.Store(tid.xy, float4(dot(gParams.dir_row0.xyz, r), dot(gParams.dir_row1.xyz, r), dot(gParams.dir_row2.xyz, r), 1.0f));
}
