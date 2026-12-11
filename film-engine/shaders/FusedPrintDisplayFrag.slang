// FusedPrintDisplayFrag.slang — Single-pass Fast Colorimetric Release Print (Vision 2383) & Fast RA-4 Paper:
// DevelopedFilm (RGBA16Uint) -> FilmToReceiverLUT -> Stage 1 PrintTone -> Print/Paper H&D -> PrintToXYZLUT
// -> Per-Component Affine XYZ BPC -> OutputGrade -> Stage 2 Display Delivery.
// Canonical bindings: buffer(0) Uniform, buffer(1) PrintHdCurve256,
//                     texture(0) DevelopedFilmU16, texture(1) FilmToRecvLut3D, texture(2) PrintToXyzLut3D, texture(3) GamutHull2D.

#include "common/print_media.slang"

[[vk::binding(0, 0)]] ConstantBuffer<FusedPrintParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>         gPrintHdCurve;
[[vk::binding(2, 0)]] Texture2D<uint4>                 gDevelopedFilm;
[[vk::binding(3, 0)]] Texture3D<float4>                gFilmToRecvLut;
[[vk::binding(4, 0)]] Texture3D<float4>                gPrintToXyzLut;
[[vk::binding(5, 0)]] Texture2D<float4>                gGamutHull;

[shader("fragment")]
float4 fusedPrintDisplayFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gParams.width || px.y >= gParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float4 d = unpackDensityUint16(gDevelopedFilm.Load(int3(int(px.x), int(px.y), 0)));
    float3 rec2020 = evalPrintColorWithGH(d, gParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut);
    rec2020 = applyPointwiseOutputGrade(rec2020, gParams.grade);
    float3 disp = applyDisplayTransform(rec2020, gParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
