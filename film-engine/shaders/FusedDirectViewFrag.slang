// FusedDirectViewFrag.slang — Single-pass fragment delivery: Color RGBA16Uint DevelopedFilm
// -> CIE XYZ Log View LUT -> uniform-branched OutputGrade -> FilmDisplay.
// Canonical bindings: buffer(0) Uniform, texture(0) DevelopedFilmU16, texture(1) ViewLut3D, texture(2) GamutHull2D.

#include "common/output_media.slang"

[[vk::binding(0, 0)]] ConstantBuffer<DirectViewParams> gParams;
[[vk::binding(1, 0)]] Texture2D<uint4>                 gDevelopedFilm;
[[vk::binding(2, 0)]] Texture3D<float4>                gViewLut;
[[vk::binding(3, 0)]] Texture2D<float4>                gGamutHull;

[shader("fragment")]
float4 fusedDirectViewFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gParams.width || px.y >= gParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float4 d = unpackDensityUint16(gDevelopedFilm.Load(int3(int(px.x), int(px.y), 0)));
    float3 lin = evaluateDirectViewLinear(d, gViewLut, gParams);
    lin = applyPointwiseOutputGrade(lin, gParams.grade);
    float3 disp = applyDisplayTransform(lin, gParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
