// FusedPrintDisplayFrag.slang — Single-pass Fast Colorimetric Release Print (Vision 2383) & Fast RA-4 Paper:
// DevelopedFilm (RGBA16Uint) -> FilmToReceiverLUT -> Print/Paper H&D -> PrintToXYZLUT -> OutputGrade -> FilmDisplay.
// Includes adaptive Cholesky 6-point 3D Gauss-Hermite preview parity (0 ms overhead when inactive!).
// Canonical bindings: buffer(0) Uniform, buffer(1) PrintHdCurve256,
//                     texture(0) DevelopedFilmU16, texture(1) FilmToRecvLut3D, texture(2) PrintToXyzLut3D.

#include "common/spectral_math.slang"

struct FusedPrintParams {
    uint   width;
    uint   height;
    uint   lut_dim;            // 33
    uint   curve_n;            // 256
    float  logh_min;
    float  logh_max;
    uint   enable_cholesky_gh; // 0 = off (1:1 export or DeltaSigma < 0.02 D), 1 = 6-pt Cholesky 3D GH
    float  luma_corr_share;    // rho in [0, 1)
    float4 src_d_max;          // xyz = source FilmMaterial nominal_dmax[0..2]
    float4 print_d_max;        // xyz = print/paper nominal_dmax[0..2]
    float4 silver_recv_attn;   // xyz = per-unit-silver log10 receiver attenuation
    float4 logh_shift;         // xyz = user timing / printer lights / dichroic filter log10(H) offset, w = preflash
    float4 viewing_flare;      // x = flare, y = pad, z = pad, w = pad
    float4 missing_var[16];    // Per-channel missing sub-pixel grain variance Delta sigma^2_k(D) over [0, src_d_max]
    OutputGradeParams grade;
    DisplayParams     display;
};

[[vk::binding(0, 0)]] ConstantBuffer<FusedPrintParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>         gPrintHdCurve;
[[vk::binding(2, 0)]] Texture2D<uint4>                 gDevelopedFilm;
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

float3 evalSinglePrintPointRec2020(float3 dFilm, float silverD)
{
    float3 uvw1 = clamp(dFilm / max(gParams.src_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    float3 logH = sampleLut3DTetrahedral(gFilmToRecvLut, uvw1, int(gParams.lut_dim)).xyz;
    if (silverD > 0.0f) {
        logH -= silverD * gParams.silver_recv_attn.xyz;
    }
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
        // PrintDetail dodge/burn in print receiver log10(H) domain:
        // neg-working print (+1): higher logH prints darker (black > 0, highlights < 0);
        // pos-working print (-1, e.g. Ilfochrome): lower logH prints darker.
        float signDir = (gParams.viewing_flare.w < 0.0f) ? -1.0f : 1.0f;
        float3 baseLH = gFilmToRecvLut.Load(int4(0, 0, 0, 0)).xyz + gParams.logh_shift.xyz;
        float3 maxLH  = gFilmToRecvLut.Load(int4(int(gParams.lut_dim) - 1, int(gParams.lut_dim) - 1, int(gParams.lut_dim) - 1, 0)).xyz + gParams.logh_shift.xyz;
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

float3 lookupMissingSigma(float3 dFilm)
{
    float3 u = clamp(dFilm / max(gParams.src_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f)) * 15.0f;
    int3 i0 = min(int3(floor(u)), int3(14));
    float3 f = u - float3(i0);
    float vr = lerp(gParams.missing_var[i0.x].x, gParams.missing_var[i0.x + 1].x, f.x);
    float vg = lerp(gParams.missing_var[i0.y].y, gParams.missing_var[i0.y + 1].y, f.y);
    float vb = lerp(gParams.missing_var[i0.z].z, gParams.missing_var[i0.z + 1].z, f.z);
    return sqrt(max(float3(vr, vg, vb), float3(0.0f)));
}

[shader("fragment")]
float4 fusedPrintDisplayFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gParams.width || px.y >= gParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float4 d = unpackDensityUint16(gDevelopedFilm.Load(int3(int(px.x), int(px.y), 0)));
    float3 rec2020;

    if (gParams.enable_cholesky_gh == 0u) {
        rec2020 = evalSinglePrintPointRec2020(d.xyz, d.w);
    } else {
        // Degree-3 6-point 3D Gauss-Hermite cubature along covariance Cholesky columns L (d +/- sqrt(3) * L_c)
        float3 sig = lookupMissingSigma(d.xyz);
        float rho = clamp(gParams.luma_corr_share, 0.0f, 0.99f);
        float l00 = 1.0f;
        float l10 = rho;
        float l11 = sqrt(max(1.0f - rho * rho, 1e-6f));
        float l20 = rho;
        float l21 = (rho - rho * rho) / l11;
        float l22 = sqrt(max(1.0f - l20 * l20 - l21 * l21, 1e-6f));

        const float s3 = 1.73205080757f;
        float3 col0 = s3 * float3(sig.x * l00, sig.y * l10, sig.z * l20);
        float3 col1 = s3 * float3(0.0f,        sig.y * l11, sig.z * l21);
        float3 col2 = s3 * float3(0.0f,        0.0f,        sig.z * l22);

        rec2020 = (
            evalSinglePrintPointRec2020(d.xyz + col0, d.w) +
            evalSinglePrintPointRec2020(d.xyz - col0, d.w) +
            evalSinglePrintPointRec2020(d.xyz + col1, d.w) +
            evalSinglePrintPointRec2020(d.xyz - col1, d.w) +
            evalSinglePrintPointRec2020(d.xyz + col2, d.w) +
            evalSinglePrintPointRec2020(d.xyz - col2, d.w)
        ) * (1.0f / 6.0f);
    }

    rec2020 = applyPointwiseOutputGrade(rec2020, gParams.grade);
    float3 disp = applyDisplayTransform(rec2020, gParams.display, px);
    return float4(disp, 1.0f);
}
