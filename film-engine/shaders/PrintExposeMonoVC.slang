// PrintExposeMonoVC.slang — MonoSilver R32Float DevelopedFilm -> Linear multi-component VC paper exposure
// outputs H_soft (channel .x) and H_hard (channel .y) in linear light so split-grade passes sum linearly BEFORE H&D!
// Canonical bindings: buffer(0) Uniform, texture(0) DevelopedMonoR32F, texture(1) FilmToRecvLut3D, texture(2) WTexture2D<float4>.

#include "common/spectral_math.slang"

struct PrintExposeMonoVCParams {
    uint   width;
    uint   height;
    uint   lut_dim;          // 33
    float  d_max_mono;       // source mono nominal_dmax[0]
    float4 logh_shift;       // x = soft logH shift, y = hard logH shift, z = unused, w = preflash linear H
};

[[vk::binding(0, 0)]] ConstantBuffer<PrintExposeMonoVCParams> gParams;
[[vk::binding(1, 0)]] Texture2D<float>                        gDevelopedMono;
[[vk::binding(2, 0)]] Texture3D<float4>                       gFilmToVcLut; // .x = logH_soft, .y = logH_hard
[[vk::binding(3, 0)]] [format("rgba32f")] WTexture2D<float4>  gLinearExpOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void printExposeMonoVC(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float d = gDevelopedMono.Load(int3(int(tid.x), int(tid.y), 0));
    float u = clamp(d / max(gParams.d_max_mono, 1e-4f), 0.0f, 1.0f);
    float2 logH = sampleLut3DTetrahedral(gFilmToVcLut, float3(u, 0.0f, 0.0f), int(gParams.lut_dim)).xy;
    logH += gParams.logh_shift.xy;
    float2 H = exp(clamp(logH, float2(-12.0f), float2(12.0f)) * kLn10) + float2(gParams.logh_shift.w);
    gLinearExpOut.Store(tid.xy, float4(H.x, H.y, 0.0f, 1.0f));
}
