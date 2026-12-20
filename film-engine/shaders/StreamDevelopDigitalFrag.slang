// StreamDevelopDigitalFrag.slang — Single-pass 4K60 Color Develop + DigitalOutput + OutputGrade + Display!
// Eliminates intermediate 66 MB RGBA16Uint DevelopedFilm DRAM write+read and uses FP16 hardware-trilinear 3D LUTs.
// Canonical bindings:
//   buffers:  0=DevParams, 1=OutParams, 2=FilmHd512, 3=GrainTable64
//   textures: 0=MtfExposure, 1=HaloPyramid, 2=DirBlurred, 3=GrainAtlas3D, 4=ReceiverLutF16, 5=GamutHull2D
//   samplers: 0=LinearClampSampler, 1=GrainSampler

#define FILM_STREAM_FAST_LUT 1
#ifdef FILM_STREAM_FAST_ONLY
#define FILM_LINEAR_SAMPLER_BINDING 8
#else
#define FILM_LINEAR_SAMPLER_BINDING 10
#endif
#include "common/output_media.slang"
#include "common/stream_develop.slang"

[[vk::binding(0, 0)]]  ConstantBuffer<StreamDevelopParams> gDevParams;
[[vk::binding(1, 0)]]  ConstantBuffer<DigitalOutputParams> gOutParams;
[[vk::binding(2, 0)]]  StructuredBuffer<float4>            gFilmHd;
#ifdef FILM_STREAM_FAST_ONLY
[[vk::binding(3, 0)]]  Texture2D<float4>                   gMtfExposure;
[[vk::binding(4, 0)]]  Texture2D<float4>                   gHaloPyramid;
[[vk::binding(5, 0)]]  Texture2D<float4>                   gDirBlurred;
[[vk::binding(6, 0)]]  Texture3D<float4>                   gReceiverLut;
[[vk::binding(7, 0)]]  Texture2D<float4>                   gGamutHull;
// binding 8 = gLinearClampSampler (declared in spectral_math.slang)

[shader("fragment")]
float4 streamDevelopDigitalFastFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gOutParams.width || px.y >= gOutParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float4 d = evalStreamDevelopColorFast(px, gDevParams, gFilmHd,
                                          gMtfExposure, gHaloPyramid, gDirBlurred,
                                          gLinearClampSampler);
    float3 lin = evaluateDigitalOutputFastLutOnly(d, gReceiverLut, gFilmHd, gOutParams);
    lin = applyPointwiseOutputGrade(lin, gOutParams.grade);
    float3 disp = applyDisplayTransform(lin, gOutParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
#elif defined(FILM_STREAM_FAST_GRAIN)
[[vk::binding(3, 0)]]  StructuredBuffer<float4>            gGrainTable;
[[vk::binding(4, 0)]]  Texture2D<float4>                   gMtfExposure;
[[vk::binding(5, 0)]]  Texture2D<float4>                   gHaloPyramid;
[[vk::binding(6, 0)]]  Texture2D<float4>                   gDirBlurred;
[[vk::binding(7, 0)]]  Texture3D<float4>                   gGrainAtlas;
[[vk::binding(8, 0)]]  Texture3D<float4>                   gReceiverLut;
[[vk::binding(9, 0)]]  Texture2D<float4>                   gGamutHull;
// binding 10 = gLinearClampSampler (declared in spectral_math.slang)
[[vk::binding(11, 0)]] SamplerState                        gGrainSampler;

[shader("fragment")]
float4 streamDevelopDigitalGrainFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gOutParams.width || px.y >= gOutParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float4 d = evalStreamDevelopColorFastGrain(px, gDevParams, gFilmHd, gGrainTable,
                                               gMtfExposure, gHaloPyramid, gDirBlurred, gGrainAtlas,
                                               gLinearClampSampler, gGrainSampler);
    float3 lin = evaluateDigitalOutputFastLutOnly(d, gReceiverLut, gFilmHd, gOutParams);
    lin = applyPointwiseOutputGrade(lin, gOutParams.grade);
    float3 disp = applyDisplayTransform(lin, gOutParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
#else
[[vk::binding(3, 0)]]  StructuredBuffer<float4>            gGrainTable;
[[vk::binding(4, 0)]]  Texture2D<float4>                   gMtfExposure;
[[vk::binding(5, 0)]]  Texture2D<float4>                   gHaloPyramid;
[[vk::binding(6, 0)]]  Texture2D<float4>                   gDirBlurred;
[[vk::binding(7, 0)]]  Texture3D<float4>                   gGrainAtlas;
[[vk::binding(8, 0)]]  Texture3D<float4>                   gReceiverLut;
[[vk::binding(9, 0)]]  Texture2D<float4>                   gGamutHull;
// binding 10 = gLinearClampSampler (declared in spectral_math.slang)
[[vk::binding(11, 0)]] SamplerState                        gGrainSampler;

[shader("fragment")]
float4 streamDevelopDigitalFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gOutParams.width || px.y >= gOutParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float4 d = evalStreamDevelopColor(px, gDevParams, gFilmHd, gGrainTable,
                                      gMtfExposure, gHaloPyramid, gDirBlurred, gGrainAtlas,
                                      gLinearClampSampler, gGrainSampler);
    float3 lin = evaluateDigitalOutputLinearStream(d, gReceiverLut, gFilmHd, gOutParams);
    if (int(round(gOutParams.hdr_and_gh.w)) == 4) {
        return float4(lin, 1.0f);
    }
    lin = applyPointwiseOutputGrade(lin, gOutParams.grade);
    float3 disp = applyDisplayTransform(lin, gOutParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
#endif
