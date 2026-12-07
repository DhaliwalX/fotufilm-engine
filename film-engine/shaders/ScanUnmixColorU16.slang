// ScanUnmixColorU16.slang — FilmScanner upstream producer (Color):
// FlatField -> StrayLightSubtract -> BaseAnchor -> CallierNormalize -> SpectralDyeUnmix
// (blending exact 33^3 nonlinear broadband unmix LUT with regularized linear matrix via color_separation!)
// Emits canonical exact-zero RGBA16Uint DevelopedFilm indistinguishable from FilmSimulator!
// Canonical bindings: buffer(0) Uniform,
//                     texture(0) ScanLinearIn, texture(1) UnmixLut3D, texture(2) WTexture2D<uint4>.

#include "common/spectral_math.slang"

struct ScanUnmixColorParams {
    uint   width;
    uint   height;
    uint   lut_dim;            // 33
    uint   use_lut_unmix;      // 1 = use 33^3 nonlinear broadband unmix LUT, 0 = linear 3x3 only
    float4 flat_field_gain;    // xyz = per-channel flat-field scalar multiplier (1.0 = uniform)
    float4 stray_light_rgb;    // xyz = solved holder/gate flare to subtract
    float4 clear_base_rgb;     // xyz = reference linear transmission of clear film base+mask (or backlight)
    float4 base_density_sub;   // xyz = base integral density to subtract when anchored to clear backlight (0 if rebate anchored)
    float4 inv_callier_q;      // xyz = 1 / (1 + alpha_scan * (Q_k - 1)), w = color_separation [0..1]
    float4 lut_d_max;          // xyz = upper raw net scan density bound of 33^3 unmix LUT
    float4 unmix_mat_row0;     // Regularized 3x3 linear unmix fallback / noise-stabilized matrix
    float4 unmix_mat_row1;
    float4 unmix_mat_row2;
    uint   roi_x;              // Source ROI origin X in gScanLinearIn
    uint   roi_y;              // Source ROI origin Y in gScanLinearIn
    uint   pad0;
    uint   pad1;
};

[[vk::binding(0, 0)]] ConstantBuffer<ScanUnmixColorParams>   gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gScanLinearIn;
[[vk::binding(2, 0)]] Texture3D<float4>                      gUnmixLut;
[[vk::binding(3, 0)]] [format("rgba16ui")] WTexture2D<uint4> gDevelopedOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void scanUnmixColorU16(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float3 raw = gScanLinearIn.Load(int3(int(tid.x + gParams.roi_x), int(tid.y + gParams.roi_y), 0)).xyz;
    // Direct pass-through mode for host-calibrated net analytical densities (e.g. ApproximateNegativeScan).
    if (gParams.use_lut_unmix == 2u) {
        gDevelopedOut.Store(tid.xy, packDensityUint16(float4(raw, 0.0f)));
        return;
    }
    // 1. FlatField + 2. StrayLightSubtract
    float3 corr = max(raw * gParams.flat_field_gain.xyz - gParams.stray_light_rgb.xyz, float3(1e-6f));
    // 3. BaseAnchor -> net raw scanner density above clear base/mask
    float3 ref = max(gParams.clear_base_rgb.xyz - gParams.stray_light_rgb.xyz, float3(1e-5f));
    float3 dRawNet = -log(clamp(corr / ref, float3(1e-6f), float3(4.0f))) * kInvLn10 - gParams.base_density_sub.xyz;

    // 4. SpectralDyeUnmix (regularized linear matrix + exact nonlinear 33^3 broadband unmix LUT)
    float3 dLin = float3(
        dot(gParams.unmix_mat_row0.xyz, dRawNet),
        dot(gParams.unmix_mat_row1.xyz, dRawNet),
        dot(gParams.unmix_mat_row2.xyz, dRawNet)
    );
    float3 dAnal = dLin;
    if (gParams.use_lut_unmix != 0u) {
        // Preserve signed sub-base excursions (< 0 D) via linear continuation so Dmin has zero positive bias!
        float3 dPos = max(dRawNet, float3(0.0f));
        float3 dNeg = min(dRawNet, float3(0.0f));
        float3 uvw = clamp(dPos / max(gParams.lut_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
        float3 dLut = sampleLut3DTetrahedral(gUnmixLut, uvw, int(gParams.lut_dim)).xyz;
        float3 dNegAnal = float3(
            dot(gParams.unmix_mat_row0.xyz, dNeg),
            dot(gParams.unmix_mat_row1.xyz, dNeg),
            dot(gParams.unmix_mat_row2.xyz, dNeg)
        );
        dLut += dNegAnal;

        // Density-adaptive color_separation: exact unmix (blend=1.0) in clean tones (<= 1.6 D),
        // smoothly blending toward noise-stabilized linear unmix only in dense shadows (1.6 .. 2.8 D).
        float sep = clamp(gParams.inv_callier_q.w, 0.0f, 1.0f);
        float maxD = max(dRawNet.x, max(dRawNet.y, dRawNet.z));
        float highD = clamp((maxD - 1.6f) / 1.2f, 0.0f, 1.0f);
        float effSep = lerp(1.0f, sep, highD);
        dAnal = lerp(dLin, dLut, effSep);
    }

    // 5. CallierNormalize back to diffuse analytical density (alpha = 0)
    dAnal *= gParams.inv_callier_q.xyz;
    gDevelopedOut.Store(tid.xy, packDensityUint16(float4(dAnal, 0.0f)));
}
