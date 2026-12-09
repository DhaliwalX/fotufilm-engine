// FusedPrintDisplayMonoFrag.slang — Single-pass Fast Colorimetric Release Print & Color Paper for MonoSilver film:
// DevelopedFilm (R32Float) -> FilmToReceiverLUT -> Print/Paper H&D -> PrintToXYZLUT -> OutputGrade -> FilmDisplay.
// Includes adaptive 1D 3-point Gauss-Hermite preview parity (0 ms overhead when inactive!).
// Canonical bindings: buffer(0) Uniform, buffer(1) PrintHdCurve256,
//                     texture(0) DevelopedFilmR32F, texture(1) FilmToRecvLut3D, texture(2) PrintToXyzLut3D.

#include "common/spectral_math.slang"

struct FusedPrintParams {
    uint   width;
    uint   height;
    uint   lut_dim;            // 33
    uint   curve_n;            // 256
    float  logh_min;
    float  logh_max;
    uint   enable_cholesky_gh; // 0 = off (1:1 export or DeltaSigma < 0.02 D), 1 = 1D 3-pt GH
    float  luma_corr_share;    // unused for 1D mono
    float4 src_d_max;          // x = source MonoSilver nominal_dmax[0]
    float4 print_d_max;        // xyz = print/paper nominal_dmax[0..2]
    float4 silver_recv_attn;   // unused for MonoSilver (silver already in unit_dyes[0])
    float4 logh_shift;         // xyz = user timing / printer lights / dichroic filter log10(H) offset, w = preflash
    float4 viewing_flare;      // x = flare, y = pad, z = pad, w = pad
    float4 missing_var[16];    // Per-channel missing sub-pixel grain variance Delta sigma^2_0(D) over [0, src_d_max.x]
    OutputGradeParams grade;
    DisplayParams     display;
};

[[vk::binding(0, 0)]] ConstantBuffer<FusedPrintParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>         gPrintHdCurve;
[[vk::binding(2, 0)]] Texture2D<float>                 gDevelopedMono;
[[vk::binding(3, 0)]] Texture3D<float4>                gFilmToRecvLut;
[[vk::binding(4, 0)]] Texture3D<float4>                gPrintToXyzLut;

float3 evalPrintHd(float3 logH)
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

float3 evalSinglePrintMonoPointRec2020(float dMono)
{
    float u = clamp(dMono / max(gParams.src_d_max.x, 1e-4f), 0.0f, 1.0f);
    float3 logH = sampleLut3DTetrahedral(gFilmToRecvLut, float3(u, 0.0f, 0.0f), int(gParams.lut_dim)).xyz;
    logH += gParams.logh_shift.xyz;
    float midBase = gParams.silver_recv_attn.w;
    if (gParams.logh_shift.w > 0.0f) {
        float preflashAbs = gParams.logh_shift.w * exp(clamp(midBase, -6.0f, 6.0f) * kLn10);
        float3 H = exp(clamp(logH, float3(-12.0f), float3(12.0f)) * kLn10) + float3(preflashAbs);
        logH = log(max(H, float3(1e-12f))) * kInvLn10;
    }

    float shDet = gParams.viewing_flare.y;
    float hiDet = gParams.viewing_flare.z;
    if (shDet > 1e-5f || hiDet > 1e-5f) {
        float signDir = (gParams.viewing_flare.w < 0.0f) ? -1.0f : 1.0f;
        float3 baseLH = gFilmToRecvLut.Load(int4(0, 0, 0, 0)).xyz + gParams.logh_shift.xyz;
        float3 maxLH  = gFilmToRecvLut.Load(int4(int(gParams.lut_dim) - 1, 0, 0, 0)).xyz + gParams.logh_shift.xyz;
        float3 blackLH = (signDir > 0.0f) ? baseLH : maxLH;
        float at = dot(logH, float3(0.25f, 0.65f, 0.10f)) * signDir;
        float blackAt = dot(blackLH, float3(0.25f, 0.65f, 0.10f)) * signDir;
        float midAt = (midBase + dot(gParams.logh_shift.xyz, float3(0.25f, 0.65f, 0.10f))) * signDir;
        float hold = evalPrintDetailHold(at, midAt, max(blackAt, midAt + 0.60f),
                                         midAt - 0.30103f, midAt - 0.70f, shDet, hiDet);
        logH -= float3(signDir * hold);
    }

    float3 dPrint = evalPrintHd(logH);
    float3 uvw2 = clamp(dPrint / max(gParams.print_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    if (gParams.src_d_max.w > 0.5f) {
        return sampleLut3DTetrahedral(gPrintToXyzLut, uvw2, int(gParams.lut_dim)).xyz;
    }
    float3 logXYZ = sampleLut3DTetrahedral(gPrintToXyzLut, uvw2, int(gParams.lut_dim)).xyz;
    float3 xyz = exp(logXYZ * kLn10);
    if (gParams.viewing_flare.x > 0.0f) {
        float fl = clamp(gParams.viewing_flare.x, 0.0f, 0.25f);
        xyz = xyz * (1.0f - fl) + float3(0.95045593f, 1.0f, 1.08905775f) * fl;
    }
    return xyzToRec2020(xyz);
}

float lookupMissingSigmaMono(float dMono)
{
    float u = clamp(dMono / max(gParams.src_d_max.x, 1e-4f), 0.0f, 1.0f) * 15.0f;
    int i0 = min(int(floor(u)), 14);
    float f = u - float(i0);
    float v = lerp(gParams.missing_var[i0].x, gParams.missing_var[i0 + 1].x, f);
    return sqrt(max(v, 0.0f));
}

[shader("fragment")]
float4 fusedPrintDisplayMonoFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gParams.width || px.y >= gParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float dm = gDevelopedMono.Load(int3(int(px.x), int(px.y), 0));
    float3 rec2020;

    if (gParams.enable_cholesky_gh == 0u) {
        rec2020 = evalSinglePrintMonoPointRec2020(dm);
    } else {
        float sig = lookupMissingSigmaMono(dm);
        float s3 = 1.73205080757f * sig;
        float3 c0 = evalSinglePrintMonoPointRec2020(dm);
        float3 cp = evalSinglePrintMonoPointRec2020(dm + s3);
        float3 cm = evalSinglePrintMonoPointRec2020(dm - s3);
        rec2020 = (4.0f * c0 + cp + cm) * (1.0f / 6.0f);
    }

    rec2020 = applyPointwiseOutputGrade(rec2020, gParams.grade);
    float3 disp = applyDisplayTransform(rec2020, gParams.display, px);
    return float4(disp, 1.0f);
}
