// StreamDeliverMediumFrag.slang — second half of a table-driven stream whose print, paper or scan has
// an MTF of its own: streamDeliverBakedFrag has drawn film density as a share of the nominal D-max;
// this blurs it as MediumMtfDensity2D does and prints it. The separable kernel arrives as bilinear
// taps that put the same weight on every texel.
//
// The print chain runs per pixel, not from the table of StreamBakeDeliver: only streams below 4K come
// here, they have the time, and they are held to 2/255 of a still, which the table misses where a hard
// edge crosses the corners that clipping and gamut limits leave in the output.
//
// Canonical bindings:
//   buffers:  0=Uniform, 1=FusedPrintParams, 2=PrintHd
//   textures: 0=Density, 1=FilmToRecvLut, 2=PrintToXyzLut, 3=GamutHull
//   samplers: 0=LinearClamp

#define FILM_STREAM_FAST_LUT 1
#define FILM_LINEAR_SAMPLER_BINDING 7
#include "common/print_media.slang"

struct StreamDeliverMediumParams {
    float4 inv_size;      // xy = 1 / frame size, z = taps per axis, w = 1 for monochrome
    float4 taps[5];       // x = distance in pixels, y = weight
};

[[vk::binding(0, 0)]] ConstantBuffer<StreamDeliverMediumParams> gMedium;
[[vk::binding(1, 0)]] ConstantBuffer<FusedPrintParams>          gOutParams;
[[vk::binding(2, 0)]] StructuredBuffer<float4>                  gPrintHdCurve;
[[vk::binding(3, 0)]] Texture2D<float4>                         gDensity;
[[vk::binding(4, 0)]] Texture3D<float4>                         gFilmToRecvLut;
[[vk::binding(5, 0)]] Texture3D<float4>                         gPrintToXyzLut;
[[vk::binding(6, 0)]] Texture2D<float4>                         gGamutHull;

[shader("fragment")]
float4 streamDeliverMediumFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint n = min(uint(gMedium.inv_size.z), 5u);
    float3 u = float3(0.0f);
    for (uint j = 0u; j < n; ++j) {
        float3 row = float3(0.0f);
        for (uint i = 0u; i < n; ++i) {
            float2 p = svPos.xy + float2(gMedium.taps[i].x, gMedium.taps[j].x);
            row += gDensity.SampleLevel(gLinearClampSampler, p * gMedium.inv_size.xy, 0.0f).xyz * gMedium.taps[i].y;
        }
        u += row * gMedium.taps[j].y;
    }
    float3 lin = (gMedium.inv_size.w > 0.5f)
        ? evalPrintMonoWithGH(u.x * gOutParams.src_d_max.x, gOutParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut)
        : evalPrintColorWithGH(float4(u * gOutParams.src_d_max.xyz, 0.0f), gOutParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut);
    lin = applyPointwiseOutputGrade(lin, gOutParams.grade);
    return float4(applyDisplayTransform(lin, gOutParams.display, uint2(svPos.xy), gGamutHull), 1.0f);
}
