// StreamDevelopDirectViewMonoFrag.slang — Single-pass 4K60 MonoSilver Develop + DirectView + Display!
// Canonical bindings:
//   buffers:  0=DevParams, 1=OutParams, 2=FilmHd256, 3=GrainTable64
//   textures: 0=MtfExposure, 1=HaloPyramid, 2=GrainAtlas3D, 3=ViewLutF16, 4=GamutHull2D
//   samplers: 0=LinearClampSampler, 1=GrainSampler

#define FILM_STREAM_FAST_LUT 1
#define FILM_LINEAR_SAMPLER_BINDING 9
#include "common/output_media.slang"
#include "common/stream_develop.slang"

[[vk::binding(0, 0)]]  ConstantBuffer<StreamDevelopParams> gDevParams;
[[vk::binding(1, 0)]]  ConstantBuffer<DirectViewParams>    gOutParams;
[[vk::binding(2, 0)]]  StructuredBuffer<float4>            gFilmHd;
[[vk::binding(3, 0)]]  StructuredBuffer<float4>            gGrainTable;
[[vk::binding(4, 0)]]  Texture2D<float4>                   gMtfExposure;
[[vk::binding(5, 0)]]  Texture2D<float4>                   gHaloPyramid;
[[vk::binding(6, 0)]]  Texture3D<float4>                   gGrainAtlas;
[[vk::binding(7, 0)]]  Texture3D<float4>                   gViewLut;
[[vk::binding(8, 0)]]  Texture2D<float4>                   gGamutHull;
// binding 9 = gLinearClampSampler (declared in spectral_math.slang)
[[vk::binding(10, 0)]] SamplerState                        gGrainSampler;

[shader("fragment")]
float4 streamDevelopDirectViewMonoFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gOutParams.width || px.y >= gOutParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);
    float dm = evalStreamDevelopMono(px, gDevParams, gFilmHd, gGrainTable,
                                     gMtfExposure, gHaloPyramid, gGrainAtlas,
                                     gLinearClampSampler, gGrainSampler);
    float3 lin = evaluateDirectViewLinear(float4(dm, 0.0f, 0.0f, 0.0f), gViewLut, gOutParams);
    lin = applyPointwiseOutputGrade(lin, gOutParams.grade);
    float3 disp = applyDisplayTransform(lin, gOutParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
