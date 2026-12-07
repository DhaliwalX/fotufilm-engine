// DirectViewMonoToLinear.slang — Unfused MonoSilver R32Float DirectView + OutputGrade -> RGBA32Float OutputLinear.
// Canonical bindings: buffer(0) Uniform, texture(0) DevelopedMonoR32F, texture(1) ViewLut3D, texture(2) WTexture2D<float4>.

#include "common/output_media.slang"

[[vk::binding(0, 0)]] ConstantBuffer<DirectViewParams>      gParams;
[[vk::binding(1, 0)]] Texture2D<float>                      gDevelopedMono;
[[vk::binding(2, 0)]] Texture3D<float4>                     gViewLut;
[[vk::binding(3, 0)]] [format("rgba32f")] WTexture2D<float4> gLinearOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void directViewMonoToLinear(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float d = gDevelopedMono.Load(int3(int(tid.x), int(tid.y), 0));
    float3 lin = evaluateDirectViewLinear(float4(d, d, d, 0.0f), gViewLut, gParams);
    lin = applyPointwiseOutputGrade(lin, gParams.grade);
    gLinearOut.Store(tid.xy, float4(lin, 1.0f));
}
