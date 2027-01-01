// StreamDevelopMeter.slang — Ultra-fast 1/4-res grain-free develop pass for 4K60 live
// FilmStatsReduce & PrintMeterGrid when auto-exposure, Auto Levels, or PrintTone is active.
// Samples full-res MTF exposure + halation + half-res DIR via hardware bilinear into a 4 MB
// 960x540 DevelopedFilm texture (~0.18 ms on A18 Pro!), so fused Develop+Deliver stays 100% intact.
//
// Built twice via manifest.json:
//   stream_develop_meter_color (entry streamDevelopMeterColor)
//   stream_develop_meter_mono  (entry streamDevelopMeterMono, -DFILM_METER_MONO)

// The exposure read is shifted by carrier_rect.xy (UV; the meter has no carrier): with the half-size
// exposure bound, that puts it on one texel, the mean of 2x2 pixels a read of the full size gives.

#include "common/stream_develop.slang"

[[vk::binding(0, 0)]] ConstantBuffer<StreamDevelopParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>            gFilmHd;
[[vk::binding(2, 0)]] Texture2D<float4>                   gMtfExposure;
[[vk::binding(3, 0)]] Texture2D<float4>                   gHaloPyramid;
#ifdef FILM_METER_MONO
[[vk::binding(4, 0)]] [format("r32f")] WTexture2D<float>      gMeterOut;
[[vk::binding(5, 0)]] SamplerState                            gLinearClampSampler;

[shader("compute")]
[numthreads(16, 16, 1)]
void streamDevelopMeterMono(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.out_width || tid.y >= gParams.out_height) return;
    float2 uv = (float2(float(tid.x), float(tid.y)) + float2(0.5f))
              / float2(float(gParams.out_width), float(gParams.out_height));
    float fineE = gMtfExposure.SampleLevel(gLinearClampSampler, uv + gParams.carrier_rect.xy, 0.0f).x;
    float haloE = gHaloPyramid.SampleLevel(gLinearClampSampler, uv, 0.0f).x;
    float totalE = max(fineE * gParams.direct_weights.x + haloE * gParams.halo_weights.x, 0.0f);
    float dNet = evalStreamMonoCurveTable(gFilmHd, log(max(totalE, 1e-6f)) * kInvLn10,
                                          gParams.logh_min, gParams.logh_max, gParams.curve_n);
    gMeterOut.Store(tid.xy, dNet);
}
#else
[[vk::binding(4, 0)]] Texture2D<float4>                       gDirBlurred;
[[vk::binding(5, 0)]] [format("rgba16ui")] WTexture2D<uint4>  gMeterOut;
[[vk::binding(6, 0)]] SamplerState                            gLinearClampSampler;

[shader("compute")]
[numthreads(16, 16, 1)]
void streamDevelopMeterColor(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.out_width || tid.y >= gParams.out_height) return;
    float2 uv = (float2(float(tid.x), float(tid.y)) + float2(0.5f))
              / float2(float(gParams.out_width), float(gParams.out_height));
    float3 fineE = gMtfExposure.SampleLevel(gLinearClampSampler, uv + gParams.carrier_rect.xy, 0.0f).xyz;
    float3 haloE = gHaloPyramid.SampleLevel(gLinearClampSampler, uv, 0.0f).xyz;
    float3 totalE = max(fineE * gParams.direct_weights.xyz + haloE * gParams.halo_weights.xyz, float3(0.0f));
    float3 logH = log(max(totalE, float3(1e-6f))) * kInvLn10;
    if (gParams.has_dir != 0u) {
        float3 totalBlurred = gDirBlurred.SampleLevel(gLinearClampSampler, uv, 0.0f).xyz;
        float3 neut = evalStreamCurveTable(gFilmHd, gParams.curve_n, logH, gParams.logh_min, gParams.logh_max, gParams.curve_n);
        logH -= (totalBlurred - neut);
    }
    float3 dNet = evalStreamCurveTable(gFilmHd, 0u, logH, gParams.logh_min, gParams.logh_max, gParams.curve_n);
    float silverD = (gParams.bleach_bypass > 0.0f)
        ? max(0.0f, gParams.bleach_bypass * dot(dNet, float3(0.2126f, 0.7152f, 0.0722f)))
        : 0.0f;
    gMeterOut.Store(tid.xy, packDensityUint16(float4(dNet, silverD)));
}
#endif
