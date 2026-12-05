// DirectViewToLinear.slang — Unfused DirectView + pointwise OutputGrade -> RGBA32Float OutputLinear
// (used when spatial OutputEffects is enabled or linear Rec.2020 readback is requested).
// Canonical bindings: buffer(0) Uniform, texture(0) DevelopedFilmU16, texture(1) ViewLut3D, texture(2) WTexture2D<float4>.

#include "common/output_media.slang"

[[vk::binding(0, 0)]] ConstantBuffer<DirectViewParams>      gParams;
[[vk::binding(1, 0)]] Texture2D<uint4>                      gDevelopedFilm;
[[vk::binding(2, 0)]] Texture3D<float4>                     gViewLut;
[[vk::binding(3, 0)]] [format("rgba32f")] WTexture2D<float4> gLinearOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void directViewToLinear(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float4 d = unpackDensityUint16(gDevelopedFilm.Load(int3(int(tid.x), int(tid.y), 0)));
    float3 lin = evaluateDirectViewLinear(d, gViewLut, gParams);
    lin = applyPointwiseOutputGrade(lin, gParams.grade);
    gLinearOut.Store(tid.xy, float4(lin, 1.0f));
}
