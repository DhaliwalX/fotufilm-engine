// StreamBakeDeliver.slang — everything downstream of the developed film (print or paper or scan or
// screen, output grade, display delivery) as one table over film density. Nothing there depends on
// where a pixel is, so streamDeliverBakedFrag needs one read where the fused fragments run the chain.
// Built once per medium; runs again only when an output control or the metered print tone moves.
//
// Node i of n sits at density i / (n - 1) * the film's nominal D-max, which is where the chain clamps.
// Linear output is stored through deliverTableEncode (bake_size.w = 1), display-encoded output as it is.

#define FILM_STREAM_FAST_LUT 1
#define FILM_BAKE_KEEPS_NEGATIVE 1
#ifdef FILM_BAKE_PRINT
#define FILM_LINEAR_SAMPLER_BINDING 7
#include "common/print_media.slang"
#elif defined(FILM_BAKE_DIGITAL)
#define FILM_LINEAR_SAMPLER_BINDING 6
#include "common/output_media.slang"
#else
#define FILM_LINEAR_SAMPLER_BINDING 5
#include "common/output_media.slang"
#endif

struct BakeDeliverParams {
    uint4  size;     // xyz = nodes per layer (y = z = 1 for monochrome), w = 1: store through deliverTableEncode
    float4 film;     // x = bleach bypass, y = 1 for monochrome
};

[[vk::binding(0, 0)]] ConstantBuffer<BakeDeliverParams>      gBake;
#if defined(FILM_BAKE_PRINT)
[[vk::binding(1, 0)]] ConstantBuffer<FusedPrintParams>       gOutParams;
[[vk::binding(2, 0)]] StructuredBuffer<float4>               gPrintHdCurve;
[[vk::binding(3, 0)]] Texture3D<float4>                      gFilmToRecvLut;
[[vk::binding(4, 0)]] Texture3D<float4>                      gPrintToXyzLut;
[[vk::binding(5, 0)]] Texture2D<float4>                      gGamutHull;
[[vk::binding(6, 0)]] [format("rgba16f")] WTexture3D<float4> gOut;
#elif defined(FILM_BAKE_DIGITAL)
[[vk::binding(1, 0)]] ConstantBuffer<DigitalOutputParams>    gOutParams;
[[vk::binding(2, 0)]] StructuredBuffer<float4>               gFilmHd;
[[vk::binding(3, 0)]] Texture3D<float4>                      gMediumLut;
[[vk::binding(4, 0)]] Texture2D<float4>                      gGamutHull;
[[vk::binding(5, 0)]] [format("rgba16f")] WTexture3D<float4> gOut;
#else
[[vk::binding(1, 0)]] ConstantBuffer<DirectViewParams>       gOutParams;
[[vk::binding(2, 0)]] Texture3D<float4>                      gMediumLut;
[[vk::binding(3, 0)]] Texture2D<float4>                      gGamutHull;
[[vk::binding(4, 0)]] [format("rgba16f")] WTexture3D<float4> gOut;
#endif

[shader("compute")]
[numthreads(4, 4, 4)]
void streamBakeDeliver(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gBake.size.x || tid.y >= gBake.size.y || tid.z >= gBake.size.z) return;
    float3 t = float3(tid) / float3(max(gBake.size.xyz, uint3(2u)) - uint3(1u));
#if defined(FILM_BAKE_PRINT)
    float3 dMax = gOutParams.src_d_max.xyz;
#else
    float3 dMax = gOutParams.d_max.xyz;
#endif
    bool mono = gBake.film.y > 0.5f;
    float4 d = float4(t * dMax, 0.0f);
    if (!mono && gBake.film.x > 0.0f) {
        d.w = max(0.0f, gBake.film.x * dot(d.xyz, float3(0.2126f, 0.7152f, 0.0722f)));
    }
#if defined(FILM_BAKE_PRINT)
    float3 lin = mono
        ? evalPrintMonoWithGH(d.x, gOutParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut)
        : evalPrintColorWithGH(d, gOutParams, gPrintHdCurve, gFilmToRecvLut, gPrintToXyzLut);
#elif defined(FILM_BAKE_DIGITAL)
    float3 lin = evaluateDigitalOutputLinearStream(d, gMediumLut, gFilmHd, gOutParams);
#else
    float3 lin = evaluateDirectViewLinear(d, gMediumLut, gOutParams);
#endif
    lin = applyPointwiseOutputGrade(lin, gOutParams.grade);
    float3 c = applyDisplayTransform(lin, gOutParams.display, uint2(0u), gGamutHull);
    if (gBake.size.w != 0u) c = deliverTableEncode(c);
    gOut.Store(tid, float4(c, 1.0f));
}
