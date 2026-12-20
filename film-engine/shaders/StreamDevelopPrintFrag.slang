// StreamDevelopPrintFrag.slang — Single-pass 4K60 Color Develop + Print/Paper/Scan + OutputGrade + Display!
// Canonical bindings:
//   buffers:  0=DevParams, 1=OutParams, 2=FilmHd512, 3=GrainTable64, 4=PrintHd256
//   textures: 0=MtfExposure, 1=HaloPyramid, 2=DirBlurred, 3=GrainAtlas3D, 4=FilmToRecvF16, 5=PrintToXyzF16, 6=GamutHull2D
//   samplers: 0=LinearClampSampler, 1=GrainSampler

#define FILM_STREAM_FAST_LUT 1
#ifdef FILM_STREAM_FAST_ONLY
#define FILM_LINEAR_SAMPLER_BINDING 10
#else
#define FILM_LINEAR_SAMPLER_BINDING 12
#endif
#include "common/print_media.slang"
#include "common/stream_develop.slang"

[[vk::binding(0, 0)]]  ConstantBuffer<StreamDevelopParams> gDevParams;
[[vk::binding(1, 0)]]  ConstantBuffer<FusedPrintParams>    gOutParams;
[[vk::binding(2, 0)]]  StructuredBuffer<float4>            gFilmHd;
#ifdef FILM_STREAM_FAST_ONLY
[[vk::binding(3, 0)]]  StructuredBuffer<float4>            gPrintHdCurve;
[[vk::binding(4, 0)]]  Texture2D<float4>                   gMtfExposure;
[[vk::binding(5, 0)]]  Texture2D<float4>                   gHaloPyramid;
[[vk::binding(6, 0)]]  Texture2D<float4>                   gDirBlurred;
[[vk::binding(7, 0)]]  Texture3D<float4>                   gFilmToRecvLut;
[[vk::binding(8, 0)]]  Texture3D<float4>                   gPrintToXyzLut;
[[vk::binding(9, 0)]]  Texture2D<float4>                   gGamutHull;
// binding 10 = gLinearClampSampler (declared in spectral_math.slang)

[shader("fragment")]
float4 streamDevelopPrintFastFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gOutParams.width || px.y >= gOutParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float4 d = evalStreamDevelopColorFast(px, gDevParams, gFilmHd,
                                          gMtfExposure, gHaloPyramid, gDirBlurred,
                                          gLinearClampSampler);
    float3 rec2020 = evalSinglePrintPointRec2020Shared(d.xyz, d.w, gOutParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut);
    rec2020 = applyPointwiseOutputGrade(rec2020, gOutParams.grade);
    float3 disp = applyDisplayTransform(rec2020, gOutParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
#elif defined(FILM_STREAM_FAST_GRAIN)
[[vk::binding(3, 0)]]  StructuredBuffer<float4>            gGrainTable;
[[vk::binding(4, 0)]]  StructuredBuffer<float4>            gPrintHdCurve;
[[vk::binding(5, 0)]]  Texture2D<float4>                   gMtfExposure;
[[vk::binding(6, 0)]]  Texture2D<float4>                   gHaloPyramid;
[[vk::binding(7, 0)]]  Texture2D<float4>                   gDirBlurred;
[[vk::binding(8, 0)]]  Texture3D<float4>                   gGrainAtlas;
[[vk::binding(9, 0)]]  Texture3D<float4>                   gFilmToRecvLut;
[[vk::binding(10, 0)]] Texture3D<float4>                   gPrintToXyzLut;
[[vk::binding(11, 0)]] Texture2D<float4>                   gGamutHull;
// binding 12 = gLinearClampSampler (declared in spectral_math.slang)
[[vk::binding(13, 0)]] SamplerState                        gGrainSampler;

[shader("fragment")]
float4 streamDevelopPrintGrainFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gOutParams.width || px.y >= gOutParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float4 d = evalStreamDevelopColorFastGrain(px, gDevParams, gFilmHd, gGrainTable,
                                               gMtfExposure, gHaloPyramid, gDirBlurred, gGrainAtlas,
                                               gLinearClampSampler, gGrainSampler);
    float3 rec2020 = evalSinglePrintPointRec2020Shared(d.xyz, d.w, gOutParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut);
    rec2020 = applyPointwiseOutputGrade(rec2020, gOutParams.grade);
    float3 disp = applyDisplayTransform(rec2020, gOutParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
#else
[[vk::binding(3, 0)]]  StructuredBuffer<float4>            gGrainTable;
[[vk::binding(4, 0)]]  StructuredBuffer<float4>            gPrintHdCurve;
[[vk::binding(5, 0)]]  Texture2D<float4>                   gMtfExposure;
[[vk::binding(6, 0)]]  Texture2D<float4>                   gHaloPyramid;
[[vk::binding(7, 0)]]  Texture2D<float4>                   gDirBlurred;
[[vk::binding(8, 0)]]  Texture3D<float4>                   gGrainAtlas;
[[vk::binding(9, 0)]]  Texture3D<float4>                   gFilmToRecvLut;
[[vk::binding(10, 0)]] Texture3D<float4>                   gPrintToXyzLut;
[[vk::binding(11, 0)]] Texture2D<float4>                   gGamutHull;
// binding 12 = gLinearClampSampler (declared in spectral_math.slang)
[[vk::binding(13, 0)]] SamplerState                        gGrainSampler;

[shader("fragment")]
float4 streamDevelopPrintFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gOutParams.width || px.y >= gOutParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float4 d = evalStreamDevelopColor(px, gDevParams, gFilmHd, gGrainTable,
                                      gMtfExposure, gHaloPyramid, gDirBlurred, gGrainAtlas,
                                      gLinearClampSampler, gGrainSampler);
    float3 rec2020 = evalPrintColorWithGH(d, gOutParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut);
    rec2020 = applyPointwiseOutputGrade(rec2020, gOutParams.grade);
    float3 disp = applyDisplayTransform(rec2020, gOutParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
#endif
