// StreamBakeRelease.slang — coupler release per layer as a function of that layer's log10 exposure:
// the film curve followed by the release law, both of DevelopPreDir. Rebuilt when either changes.
// Canonical bindings: buffers 0=Uniform, 1=FilmHd; texture 0=Out (rgba16f)

#include "common/spectral_math.slang"
#include "common/stream_develop.slang"

struct BakeReleaseParams {
    uint   width;
    uint   curve_n;
    uint   polarity;   // 1 = reversal
    float  logh_min;
    float4 dmax_inv;   // xyz, w = logh_max
    float4 dir_kappa;
    float4 dir_gamma;
};

[[vk::binding(0, 0)]] ConstantBuffer<BakeReleaseParams>      gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gFilmHd;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture2D<float4> gOut;

[shader("compute")]
[numthreads(64, 1, 1)]
void streamBakeRelease(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width) return;
    float logH = lerp(gParams.logh_min, gParams.dmax_inv.w, float(tid.x) / float(gParams.width - 1u));
    float3 d = evalStreamCurveTable(gFilmHd, 0u, float3(logH), gParams.logh_min, gParams.dmax_inv.w, gParams.curve_n);
    float3 a = clamp(d * gParams.dmax_inv.xyz, float3(0.0f), float3(1.0f));
    if (gParams.polarity != 0u) a = float3(1.0f) - a;
    float3 k = max(gParams.dir_kappa.xyz, float3(1e-6f));
    float3 g = max(gParams.dir_gamma.xyz, float3(0.1f));
    float3 rel = select(a > float3(0.0f), pow(max(a, float3(1e-7f)), g), float3(0.0f));
    float3 om = float3(1.0f) - a;
    float3 ret = select(om > float3(0.0f), pow(max(om, float3(1e-7f)), g), float3(0.0f));
    gOut.Store(uint2(tid.x, 0u), float4(rel / max(rel + k * ret, float3(1e-8f)), 1.0f));
}
