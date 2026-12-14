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
    float4 sample_bounds;    // x = min_sample_g, y = max_sample_g, z = opaque_density, w = use_sample_bounds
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
    // Direct pass-through mode for host-calibrated net silver density (pad0 == 1).
    if (gParams.pad0 == 1u) {
        gDevelopedMonoOut.Store(tid.xy, rgb.x);
        return;
    }
    if (gParams.pad0 == 2u) {
        rgb = srgbToLinearRec2020(rgb);
    }
    float raw = dot(rgb, gParams.luma_and_callier.xyz);
    float net = raw * gParams.flat_and_flare.x - gParams.flat_and_flare.y;
    if (gParams.sample_bounds.w > 0.5f) {
        bool tooDark = !(net > gParams.sample_bounds.x);
        bool tooBright = !(net < gParams.sample_bounds.y) || !(net > -1e30f);
        if (tooDark || tooBright) {
            // When denoise runs next (pad1 != 0), encode bare-light as -10.0 sentinel so the
            // denoiser excludes it from neighbor weights (reset back to 0.0 on the final pass).
            float bareVal = (gParams.pad1 != 0u) ? -10.0f : 0.0f;
            gDevelopedMonoOut.Store(tid.xy, (tooDark && !tooBright) ? gParams.sample_bounds.z : bareVal);
            return;
        }
    }
    float corr = max(net, 1e-6f);
    float ref  = max(gParams.flat_and_flare.z - gParams.flat_and_flare.y, 1e-5f);
    float dRawNet = -log(clamp(corr / ref, 1e-6f, 16.0f)) * kInvLn10 - gParams.flat_and_flare.w;

    float dAnal = 0.0f;
    if (dRawNet < 0.0f) {
        float slope0 = (gMonoUnmixLut[1] - gMonoUnmixLut[0]) * float(gParams.lut_n - 1u) / max(gParams.lut_d_max, 1e-4f);
        dAnal = (gMonoUnmixLut[0] + dRawNet * slope0) * gParams.luma_and_callier.w;
    } else if (dRawNet > gParams.lut_d_max) {
        int last = int(gParams.lut_n) - 1;
        float slope1 = (gMonoUnmixLut[last] - gMonoUnmixLut[last - 1]) * float(gParams.lut_n - 1u) / max(gParams.lut_d_max, 1e-4f);
        dAnal = (gMonoUnmixLut[last] + (dRawNet - gParams.lut_d_max) * slope1) * gParams.luma_and_callier.w;
    } else {
        float t = clamp(dRawNet / max(gParams.lut_d_max, 1e-4f), 0.0f, 1.0f) * float(gParams.lut_n - 1u);
        int i0 = min(int(floor(t)), int(gParams.lut_n) - 2);
        float f = t - float(i0);
        dAnal = lerp(gMonoUnmixLut[i0], gMonoUnmixLut[i0 + 1], f) * gParams.luma_and_callier.w;
    }
    gDevelopedMonoOut.Store(tid.xy, dAnal);
}
