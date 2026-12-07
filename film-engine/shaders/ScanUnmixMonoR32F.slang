// ScanUnmixMonoR32F.slang — FilmScanner upstream producer (Monochrome B&W Silver -> R32Float DevelopedFilm).
// FlatField -> StrayLightSubtract -> BaseAnchor -> CallierNormalize -> 1D Nonlinear Broadband Silver Unmix.
// Canonical bindings: buffer(0) Uniform, buffer(1) MonoUnmixLut256, texture(0) ScanLinearIn, texture(1) WTexture2D<float>.

#include "common/spectral_math.slang"

struct ScanUnmixMonoParams {
    uint   width;
    uint   height;
    uint   lut_n;            // 256
    float  lut_d_max;        // Max raw scanner density in 1D unmix table
    float4 flat_and_flare;   // x = flat_field_gain, y = stray_light, z = clear_base_ref, w = base_density_sub
    float4 luma_and_callier; // xyz = RGB->mono channel weights, w = inv_callier_q
    uint   roi_x;
    uint   roi_y;
    uint   pad0;
    uint   pad1;
};

[[vk::binding(0, 0)]] ConstantBuffer<ScanUnmixMonoParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float>             gMonoUnmixLut;
[[vk::binding(2, 0)]] Texture2D<float4>                   gScanLinearIn;
[[vk::binding(3, 0)]] [format("r32f")] WTexture2D<float>  gDevelopedMonoOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void scanUnmixMonoR32F(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float3 rgb = gScanLinearIn.Load(int3(int(tid.x + gParams.roi_x), int(tid.y + gParams.roi_y), 0)).xyz;
    // Direct pass-through mode for host-calibrated net silver density (e.g. ApproximateNegativeScan).
    if (gParams.pad0 == 1u) {
        gDevelopedMonoOut.Store(tid.xy, rgb.x);
        return;
    }
    float raw = dot(rgb, gParams.luma_and_callier.xyz);
    float corr = max(raw * gParams.flat_and_flare.x - gParams.flat_and_flare.y, 1e-6f);
    float ref  = max(gParams.flat_and_flare.z - gParams.flat_and_flare.y, 1e-5f);
    float dRawNet = -log(clamp(corr / ref, 1e-6f, 4.0f)) * kInvLn10 - gParams.flat_and_flare.w;

    float dAnal = 0.0f;
    if (dRawNet < 0.0f) {
        float slope0 = (gMonoUnmixLut[1] - gMonoUnmixLut[0]) * float(gParams.lut_n - 1u) / max(gParams.lut_d_max, 1e-4f);
        dAnal = (gMonoUnmixLut[0] + dRawNet * slope0) * gParams.luma_and_callier.w;
    } else {
        float t = clamp(dRawNet / max(gParams.lut_d_max, 1e-4f), 0.0f, 1.0f) * float(gParams.lut_n - 1u);
        int i0 = min(int(floor(t)), int(gParams.lut_n) - 2);
        float f = t - float(i0);
        dAnal = lerp(gMonoUnmixLut[i0], gMonoUnmixLut[i0 + 1], f) * gParams.luma_and_callier.w;
    }
    gDevelopedMonoOut.Store(tid.xy, dAnal);
}
