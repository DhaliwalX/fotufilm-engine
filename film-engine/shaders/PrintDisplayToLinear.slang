// PrintDisplayToLinear.slang — Compute unfused equivalent of FusedPrintDisplayFrag for spatial OutputEffects.
// Canonical bindings: buffer(0) Uniform, buffer(1) PrintHdCurve256,
//                     texture(0) DevelopedFilmU16, texture(1) FilmToRecvLut3D, texture(2) PrintToXyzLut3D, texture(3) WTexture2D<float4>.

#include "common/print_media.slang"

[[vk::binding(0, 0)]] ConstantBuffer<FusedPrintParams>       gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gPrintHdCurve;
[[vk::binding(2, 0)]] Texture2D<uint4>                       gDevelopedFilm;
[[vk::binding(3, 0)]] Texture3D<float4>                      gFilmToRecvLut;
[[vk::binding(4, 0)]] Texture3D<float4>                      gPrintToXyzLut;
[[vk::binding(5, 0)]] [format("rgba32f")] WTexture2D<float4> gLinearOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void printDisplayToLinear(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float4 d = unpackDensityUint16(gDevelopedFilm.Load(int3(int(tid.x), int(tid.y), 0)));
    float3 rec2020 = evalPrintColorWithGH(d, gParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut);
    rec2020 = applyPointwiseOutputGrade(rec2020, gParams.grade);
    gLinearOut.Store(tid.xy, float4(rec2020, 1.0f));
}
