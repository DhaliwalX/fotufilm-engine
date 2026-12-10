// PrintDevelopU16.slang — Develops linear print/paper exposure H (RGBA32Float) through H&D curves
// into canonical exact-zero RGBA16Uint DevelopedFilm (for Optical Intermediates, Spatial Release Print,
// RA-4 Color Paper, and 2-component additive Split-Grade VC B&W Paper!).
// Canonical bindings: buffer(0) Uniform, buffer(1) HdCurve256, texture(0) LinearExpIn, texture(1) WTexture2D<uint4>.

#include "common/spectral_math.slang"
#include "common/print_tone.slang"

struct PrintDevelopParams {
    uint   width;
    uint   height;
    uint   curve_n;       // 256
    uint   mode;          // 0 = 3-channel color print/intermediate/RA-4, 1 = 2-component additive VC B&W mono
    float  logh_min;
    float  logh_max;
    uint   frame_seed;
    float  grain_sigma48; // Optional print-stock grain for spatial cinema release / optical intermediates
    float4 grain_geom;    // x = px_per_mm_x, y = px_per_mm_y, z = clump_radius_mm, w = luma_corr_share (rho)
    uint   origin_x;      // Global ROI/tile X offset for tile-invariant print grain
    uint   origin_y;
    uint   full_width;    // Full frame width for global seed indexing
    uint   full_height;
    uint4  flags_and_pad; // x = is_final_print_generation (1 => shape logH, 0 => optical intermediate unshaped!)
    PrintToneParams tone; // 80 B Stage 1 print log-exposure shaping (applied with applyShift = false!)
};

[[vk::binding(0, 0)]] ConstantBuffer<PrintDevelopParams>     gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gPrintHdCurve; // xyz = R,G,B (mode 0) or xy = soft,hard (mode 1)
[[vk::binding(2, 0)]] Texture2D<float4>                      gLinearExpIn;
[[vk::binding(3, 0)]] [format("rgba16ui")] WTexture2D<uint4> gDevelopedOut;

float3 evalCurve3(float3 logH)
{
    float span = max(gParams.logh_max - gParams.logh_min, 1e-6f);
    float3 t = clamp((logH - float3(gParams.logh_min)) / span, float3(0.0f), float3(1.0f)) * float(gParams.curve_n - 1u);
    int3 i0 = min(int3(floor(t)), int3(int(gParams.curve_n) - 2));
    float3 f = t - float3(i0);
    return float3(
        lerp(gPrintHdCurve[i0.x].x, gPrintHdCurve[i0.x + 1].x, f.x),
        lerp(gPrintHdCurve[i0.y].y, gPrintHdCurve[i0.y + 1].y, f.y),
        lerp(gPrintHdCurve[i0.z].z, gPrintHdCurve[i0.z + 1].z, f.z)
    );
}

[shader("compute")]
[numthreads(16, 16, 1)]
void printDevelopU16(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float4 H = gLinearExpIn.Load(int3(int(tid.x), int(tid.y), 0));
    float3 logH = log(max(H.xyz, float3(1e-12f))) * kInvLn10;
    if (gParams.mode == 0u && gParams.flags_and_pad.x != 0u) {
        // Final-generation release print ONLY (never shapes IP/IN optical intermediates).
        // Shift was already applied in PrintExposeColor prior to MTF blur, so applyShift = false.
        logH = shapePrintLogExposureCurve(logH, gParams.tone, false, 0.0f);
    }
    float3 dCurve = evalCurve3(logH);

    float4 dOut = float4(0.0f);
    if (gParams.mode == 1u) {
        // Multi-component VC B&W paper: additive silver density across emulsion components (soft + hard)
        float dSilver = dCurve.x + dCurve.y;
        dOut = float4(dSilver, 0.0f, 0.0f, 0.0f);
    } else {
        float3 d = dCurve;
        if (gParams.grain_sigma48 > 0.0f) {
            const float kA48 = 3.14159265359f * 0.024f * 0.024f;
            float pxArea = 1.0f / max(gParams.grain_geom.x * gParams.grain_geom.y, 1.0f);
            float scale = sqrt(kA48 / max(pxArea, 1e-9f));
            float rho = clamp(gParams.grain_geom.w, 0.0f, 0.999f);
            uint gx = tid.x + gParams.origin_x;
            uint gy = tid.y + gParams.origin_y;
            uint strideW = max(gParams.full_width, gParams.width);
            uint key = gy * strideW + gx;
            uint s = key * 1664525u + gParams.frame_seed * 1013904223u + 0xA5A5A5A5u;
            float2 g01 = hashToGauss2(s ^ 0x13579BDFu, s ^ 0x2468ACE0u);
            float2 g23 = hashToGauss2(s ^ 0x369CF258u, s ^ 0x48C0E173u);
            float3 z = float3(sqrt(rho) * g01.x) + sqrt(max(1.0f - rho, 0.0f)) * float3(g01.y, g23.x, g23.y);
            d += gParams.grain_sigma48 * sqrt(max(d, float3(0.01f))) * scale * z;
        }
        dOut = float4(d, 0.0f);
    }

    gDevelopedOut.Store(tid.xy, packDensityUint16(dOut));
}
