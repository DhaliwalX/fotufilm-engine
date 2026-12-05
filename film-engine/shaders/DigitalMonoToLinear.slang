// DigitalMonoToLinear.slang — Unfused MonoSilver R32Float DigitalOutput + OutputGrade -> RGBA32Float OutputLinear.
// Canonical bindings: buffer(0) Uniform, texture(0) DevelopedMonoR32F, texture(1) ReceiverLut3D, texture(2) WTexture2D<float4>.

#include "common/output_media.slang"

[[vk::binding(0, 0)]] ConstantBuffer<DigitalOutputParams>   gParams;
[[vk::binding(1, 0)]] Texture2D<float>                      gDevelopedMono;
[[vk::binding(2, 0)]] Texture3D<float4>                     gReceiverLut;
[[vk::binding(3, 0)]] [format("rgba32f")] WTexture2D<float4> gLinearOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void digitalMonoToLinear(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float d = gDevelopedMono.Load(int3(int(tid.x), int(tid.y), 0));
    float3 lin = evaluateDigitalOutputLinear(float4(d, d, d, 0.0f), gReceiverLut, gParams);
    if (int(round(gParams.hdr_and_gh.w)) != 4) {
        lin = applyPointwiseOutputGrade(lin, gParams.grade);
    }
    gLinearOut.Store(tid.xy, float4(lin, 1.0f));
}
