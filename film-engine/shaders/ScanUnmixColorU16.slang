// ScanUnmixColorU16.slang — FilmScanner upstream producer (Color):
// FlatField -> StrayLightSubtract -> HolderBounds -> BaseAnchor -> SpectralDyeUnmix
// (exact 33^3 signed-lobe nonlinear broadband Beer-Lambert unmix LUT + smooth linear continuation)
// -> RecordGains -> 65-Sample Curve Exposure Balance -> DyePeakScale -> CallierNormalize
// Emits canonical exact-zero RGBA16Uint DevelopedFilm indistinguishable from FilmSimulator!
// Canonical bindings: buffer(0) Uniform,
//                     texture(0) ScanLinearIn, texture(1) UnmixLut3D, texture(2) WTexture2D<uint4>.

#include "common/spectral_math.slang"

struct ScanUnmixColorParams {
    uint   width;
    uint   height;
    uint   lut_dim;            // 33
    uint   use_lut_unmix;      // 2 = precalibrated pass-through, 1 = 33^3 nonlinear LUT, 0 = linear 3x3 only
    float4 flat_field_gain;    // xyz = per-channel flat-field scalar multiplier (1.0 = uniform)
    float4 stray_light_rgb;    // xyz = solved holder/gate flare to subtract
    float4 clear_base_rgb;     // xyz = reference linear transmission of clear film base+mask (or backlight)
    float4 base_density_sub;   // xyz = base integral density to subtract when anchored to clear backlight (0 if rebate anchored)
    float4 inv_callier_q;      // xyz = 1 / (1 + alpha_scan * (Q_k - 1)), w = color_separation [0..1]
    float4 lut_d_max;          // xyz = upper raw net scan density bound of 33^3 unmix LUT, w = unmix_density_scale
    float4 unmix_mat_row0;     // Regularized/own 3x3 linear matrix row 0, w = uniform_separation_blend (0 or 1)
    float4 unmix_mat_row1;
    float4 unmix_mat_row2;
    float4 extrap_mat_row0;    // Full tangent 3x3 unmix matrix for < 0 and > lut_d_max continuation
    float4 extrap_mat_row1;
    float4 extrap_mat_row2;
    float4 record_gains;       // xyz = per-record gains, w = has_balance_lut (0 or 1)
    float4 dye_peaks_scale;    // xyz = Halide->Vogel dye peak scale, w = balance_max_d (4.0)
    float4 min_sample_rgb;     // xyz = lower usable sample bound (net of flare), w = use_sample_bounds (0 or 1)
    float4 max_sample_rgb;     // xyz = upper usable sample bound (net of flare), w = opaque_density (4.0)
    uint   roi_x;              // Source ROI origin X in gScanLinearIn
    uint   roi_y;              // Source ROI origin Y in gScanLinearIn
    uint   input_transfer;     // 0 = linear Rec.2020 (RGBA32F), 1 = sRGB-encoded (RGBA8Unorm -> linear Rec.2020)
    uint   pad1;
    float4 balance_lut[65];    // xyz = per-record curve-based exposure balance delta over [0, balance_max_d]
};

[[vk::binding(0, 0)]] ConstantBuffer<ScanUnmixColorParams>   gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gScanLinearIn;
[[vk::binding(2, 0)]] Texture3D<float4>                      gUnmixLut;
[[vk::binding(3, 0)]] [format("rgba16ui")] WTexture2D<uint4> gDevelopedOut;

float evalBalanceChannel(float readVal, int ch)
{
    float maxD = max(gParams.dye_peaks_scale.w, 1e-4f);
    float pos = clamp(readVal / maxD, 0.0f, 1.0f) * 64.0f;
    int idx = min(int(floor(pos)), 63);
    float frac = pos - float(idx);
    float v0 = (ch == 0) ? gParams.balance_lut[idx].x : ((ch == 1) ? gParams.balance_lut[idx].y : gParams.balance_lut[idx].z);
    float v1 = (ch == 0) ? gParams.balance_lut[idx + 1].x : ((ch == 1) ? gParams.balance_lut[idx + 1].y : gParams.balance_lut[idx + 1].z);
    return lerp(v0, v1, frac);
}

[shader("compute")]
[numthreads(16, 16, 1)]
void scanUnmixColorU16(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float3 raw = gScanLinearIn.Load(int3(int(tid.x + gParams.roi_x), int(tid.y + gParams.roi_y), 0)).xyz;
    // Direct pass-through mode for host-calibrated net analytical densities.
    if (gParams.use_lut_unmix == 2u) {
        gDevelopedOut.Store(tid.xy, packDensityUint16(float4(raw * gParams.dye_peaks_scale.xyz, 0.0f)));
        return;
    }
    if (gParams.input_transfer == 1u) {
        raw = srgbToLinearRec2020(raw);
    }

    // 1. FlatField + 2. StrayLightSubtract
    float3 net = raw * gParams.flat_field_gain.xyz - gParams.stray_light_rgb.xyz;

    // 2b. Optional sample validity bounds (opaque holder -> opaque_density white; bare light -> 0 base).
    // An opaque film holder blocks all three channels simultaneously; requiring all three channels
    // (`&&`) prevents bright blue skies or saturated highlights on orange-masked negative film
    // (where one dye channel can exceed the 3-channel holder limit while the other two remain
    // well-exposed) from being misclassified as 4.0 D opaque white speckles.
    if (gParams.min_sample_rgb.w > 0.5f) {
        bool tooDark = !(net.x > gParams.min_sample_rgb.x)
                    && !(net.y > gParams.min_sample_rgb.y)
                    && !(net.z > gParams.min_sample_rgb.z);
        bool tooBright = !(net.x < gParams.max_sample_rgb.x)
                      || !(net.y < gParams.max_sample_rgb.y)
                      || !(net.z < gParams.max_sample_rgb.z)
                      || !(net.x > -1e30f) || !(net.y > -1e30f) || !(net.z > -1e30f);
        if (tooDark || tooBright) {
            float3 outD = (tooDark && !tooBright)
                ? (float3(gParams.max_sample_rgb.w) * gParams.dye_peaks_scale.xyz)
                : float3(0.0f);
            // When denoise runs next, unmix_mat_row1.w > 0.5 signals packing an explicit invalid
            // flag (-0.25) in alpha so ScanDenoiseDensityU16 excludes holder & bare-light pixels
            // independently of dye_peaks or negative unmix densities (cleared to 0 on final pass).
            float invalidAlpha = (gParams.unmix_mat_row1.w > 0.5f) ? -0.25f : 0.0f;
            gDevelopedOut.Store(tid.xy, packDensityUint16(float4(outD, invalidAlpha)));
            return;
        }
    }

    float3 corr = max(net, float3(1e-6f));
    // 3. BaseAnchor -> net raw scanner density above clear base/mask
    float3 ref = max(gParams.clear_base_rgb.xyz - gParams.stray_light_rgb.xyz, float3(1e-5f));
    float3 dRawNet = -log(clamp(corr / ref, float3(1e-6f), float3(16.0f))) * kInvLn10 - gParams.base_density_sub.xyz;

    // 4. SpectralDyeUnmix
    float3 dLin = float3(
        dot(gParams.unmix_mat_row0.xyz, dRawNet),
        dot(gParams.unmix_mat_row1.xyz, dRawNet),
        dot(gParams.unmix_mat_row2.xyz, dRawNet)
    );

    float3 read;
    if (gParams.use_lut_unmix != 0u) {
        // Exact 33^3 signed-lobe nonlinear broadband Beer-Lambert unmix LUT (in Vogel analytical units)
        // with smooth tangent linear continuation both below 0 D and above lut_d_max!
        float3 dClamped = clamp(dRawNet, float3(0.0f), gParams.lut_d_max.xyz);
        float3 dRem = dRawNet - dClamped;
        float3 uvw = dClamped / max(gParams.lut_d_max.xyz, float3(1e-4f));
        float3 dLut = sampleLut3DTetrahedral(gUnmixLut, uvw, int(gParams.lut_dim)).xyz;
        dLut += float3(
            dot(gParams.extrap_mat_row0.xyz, dRem),
            dot(gParams.extrap_mat_row1.xyz, dRem),
            dot(gParams.extrap_mat_row2.xyz, dRem)
        );

        float sep = clamp(gParams.inv_callier_q.w, 0.0f, 1.0f);
        float maxD = max(dRawNet.x, max(dRawNet.y, dRawNet.z));
        float highD = clamp((maxD - 1.6f) / 1.2f, 0.0f, 1.0f);
        float effSep = (gParams.unmix_mat_row0.w > 0.5f) ? sep : lerp(1.0f, sep, highD);
        float3 dAnalRaw = lerp(dLin, dLut, effSep);

        // Convert Vogel analytical density to caller/Halide record density units and apply strength scale.
        read = (dAnalRaw * gParams.lut_d_max.w) / max(gParams.dye_peaks_scale.xyz, float3(1e-6f));
    } else {
        // Linear 3x3 unmix mode: unmix_mat is already in caller/Halide record density units.
        read = dLin * gParams.lut_d_max.w;
    }

    // 5. Per-record gains + optional 65-sample curve-based exposure color balance LUT
    float3 dNetCaller = gParams.record_gains.xyz * read;
    if (gParams.record_gains.w > 0.5f) {
        dNetCaller += float3(
            evalBalanceChannel(read.x, 0),
            evalBalanceChannel(read.y, 1),
            evalBalanceChannel(read.z, 2)
        );
    }

    // 6. Convert to canonical Vogel unit-peak analytical density & CallierNormalize (alpha = 0)
    float3 dAnal = dNetCaller * gParams.dye_peaks_scale.xyz * gParams.inv_callier_q.xyz;
    gDevelopedOut.Store(tid.xy, packDensityUint16(float4(dAnal, 0.0f)));
}
