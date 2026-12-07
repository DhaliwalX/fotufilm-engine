// PrintExposeColor.slang — DevelopedFilm (RGBA16Uint) -> Linear print/paper exposure H (RGBA32Float).
// Used by Spatial Release Print (MTF+Halation+Grain), Multi-Generation Optical Intermediates, and split-grade color.
// Canonical bindings: buffer(0) Uniform, texture(0) DevelopedFilmU16, texture(1) FilmToRecvLut3D, texture(2) WTexture2D<float4>.

#include "common/spectral_math.slang"

struct PrintExposeParams {
    uint   width;
    uint   height;
    uint   lut_dim;          // 33
    uint   pad0;
    float4 d_max;            // xyz = source FilmMaterial nominal_dmax[0..2]
    float4 silver_recv_attn; // xyz = per-unit-silver log10 receiver attenuation
    float4 logh_shift;       // xyz = user timing / printer lights / dichroic filter log10(H) offset, w = preflash linear H
};

[[vk::binding(0, 0)]] ConstantBuffer<PrintExposeParams>     gParams;
[[vk::binding(1, 0)]] Texture2D<uint4>                      gDevelopedFilm;
[[vk::binding(2, 0)]] Texture3D<float4>                     gFilmToRecvLut;
[[vk::binding(3, 0)]] [format("rgba32f")] WTexture2D<float4> gLinearExpOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void printExposeColor(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float4 d = unpackDensityUint16(gDevelopedFilm.Load(int3(int(tid.x), int(tid.y), 0)));
    float3 uvw = clamp(d.xyz / max(gParams.d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    float3 logH = sampleLut3DTetrahedral(gFilmToRecvLut, uvw, int(gParams.lut_dim)).xyz;
    if (d.w > 0.0f) {
        logH -= d.w * gParams.silver_recv_attn.xyz;
    }
    logH += gParams.logh_shift.xyz;
    float3 H = exp(clamp(logH, float3(-12.0f), float3(12.0f)) * kLn10) + float3(gParams.logh_shift.w);
    gLinearExpOut.Store(tid.xy, float4(H, 1.0f));
}
