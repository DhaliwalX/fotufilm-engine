// PrintDisplayMonoToLinear.slang — Compute unfused equivalent of FusedPrintDisplayMonoFrag for spatial OutputEffects.
// Canonical bindings: buffer(0) Uniform, buffer(1) PrintHdCurve256,
//                     texture(0) DevelopedFilmR32F, texture(1) FilmToRecvLut3D, texture(2) PrintToXyzLut3D, texture(3) WTexture2D<float4>.

#include "common/print_media.slang"

[[vk::binding(0, 0)]] ConstantBuffer<FusedPrintParams>       gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gPrintHdCurve;
[[vk::binding(2, 0)]] Texture2D<float>                       gDevelopedMono;
[[vk::binding(3, 0)]] Texture3D<float4>                      gFilmToRecvLut;
[[vk::binding(4, 0)]] Texture3D<float4>                      gPrintToXyzLut;
[[vk::binding(5, 0)]] [format("rgba32f")] WTexture2D<float4> gLinearOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void printDisplayMonoToLinear(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float dm = gDevelopedMono.Load(int3(int(tid.x), int(tid.y), 0));
    float3 rec2020 = evalPrintMonoWithGH(dm, gParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut);
    rec2020 = applyPointwiseOutputGrade(rec2020, gParams.grade);
    gLinearOut.Store(tid.xy, float4(rec2020, 1.0f));
}
