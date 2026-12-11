// FusedDigitalMonoFrag.slang — Single-pass fragment delivery: MonoSilver R32Float DevelopedFilm
// -> DigitalOutput (SDR/HDR) -> uniform-branched OutputGrade -> FilmDisplay.
// Canonical bindings: buffer(0) Uniform, texture(0) DevelopedFilmR32F, texture(1) ReceiverLut3D, texture(2) GamutHull2D.

#include "common/output_media.slang"

[[vk::binding(0, 0)]] ConstantBuffer<DigitalOutputParams> gParams;
[[vk::binding(1, 0)]] Texture2D<float>                    gDevelopedMono;
[[vk::binding(2, 0)]] Texture3D<float4>                   gReceiverLut;
[[vk::binding(3, 0)]] Texture2D<float4>                   gGamutHull;

[shader("fragment")]
float4 fusedDigitalMonoFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gParams.width || px.y >= gParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float dm = gDevelopedMono.Load(int3(int(px.x), int(px.y), 0));
    float3 lin = evaluateDigitalOutputLinear(float4(dm, 0.0f, 0.0f, 0.0f), gReceiverLut, gParams);
    if (int(round(gParams.hdr_and_gh.w)) == 4) {
        return float4(lin, 1.0f);
    }
    lin = applyPointwiseOutputGrade(lin, gParams.grade);
    float3 disp = applyDisplayTransform(lin, gParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
