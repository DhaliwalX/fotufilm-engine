// PrintCalibProbe.slang — 256-sample neutral log10(H) GPU calibration probe through the real active
// Print/Paper 1D H&D curve + 33^3 PrintToXYZLUT (automatically capturing substrate, surface glare,
// viewing lamp, LAD white adaptation, and Status-A unmixing!).
// Canonical bindings: buffer(0) Uniform, buffer(1) PrintHdCurve256, buffer(2) RWProbeOut256, texture(0) PrintToXyzLut3D.

#include "common/spectral_math.slang"

struct PrintCalibProbeParams {
    uint   curve_n;       // 256
    uint   lut_dim;       // 33
    float  logh_min;
    float  logh_max;
    float4 print_d_max;   // xyz = print/paper nominal_dmax[0..2], w = is_linear_rec2020 (>0.5 => LabScan/Telecine)
    float4 viewing_flare; // x = transmission viewing flare, yzw = pad
};

[[vk::binding(0, 0)]] ConstantBuffer<PrintCalibProbeParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>              gPrintHdCurve;
[[vk::binding(2, 0)]] RWStructuredBuffer<float4>            gProbeOut;
[[vk::binding(3, 0)]] Texture3D<float4>                     gPrintToXyzLut;

[shader("compute")]
[numthreads(256, 1, 1)]
void printCalibProbe(uint3 tid : SV_DispatchThreadID)
{
    uint idx = tid.x;
    if (idx >= 256u) return;

    float u = float(idx) / 255.0f;
    float logH = lerp(gParams.logh_min, gParams.logh_max, u);

    float span = max(gParams.logh_max - gParams.logh_min, 1e-6f);
    float t = clamp((logH - gParams.logh_min) / span, 0.0f, 1.0f) * float(gParams.curve_n - 1u);
    int i0 = min(int(floor(t)), int(gParams.curve_n) - 2);
    float f = t - float(i0);
    float3 dPrint = float3(
        lerp(gPrintHdCurve[i0].x, gPrintHdCurve[i0 + 1].x, f),
        lerp(gPrintHdCurve[i0].y, gPrintHdCurve[i0 + 1].y, f),
        lerp(gPrintHdCurve[i0].z, gPrintHdCurve[i0 + 1].z, f)
    );

    float3 uvw = clamp(dPrint / max(gParams.print_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    float3 xyz;
    if (gParams.print_d_max.w > 0.5f) {
        float3 rec2020 = sampleLut3DTetrahedral(gPrintToXyzLut, uvw, int(gParams.lut_dim)).xyz;
        xyz = rec2020ToXYZ(rec2020);
    } else {
        float3 logXYZ = sampleLut3DTetrahedral(gPrintToXyzLut, uvw, int(gParams.lut_dim)).xyz;
        xyz = exp(logXYZ * kLn10);
        // Write pre-flare XYZ so CPU builds exact pre-flare BPC anchors while applying viewing_flare
        // analytically to Y when solving k_mid/k_white/k_black (matches print_media.slang order!).
    }
    gProbeOut[idx] = float4(xyz, logH);
}
