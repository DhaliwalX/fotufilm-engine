// Shared Single-Source Print Media Evaluation (Color & MonoSilver)
// Used identically by FusedPrintDisplayFrag, PrintDisplayToLinear,
// FusedPrintDisplayMonoFrag, and PrintDisplayMonoToLinear.
//
// Stage Order (matches Spatial Optical Print at zero blur!):
//   FilmToRecvLUT -> silver_recv_attn -> shift (auto + user) -> preflash
//   -> shapePrintLogExposure (or legacy PrintDetail when tone curve off)
//   -> Print H&D -> PrintToXYZ -> Per-Component Affine XYZ BPC -> viewing_flare -> Rec.2020.

#include "spectral_math.slang"
#include "viewing.slang"
#include "print_tone.slang"

struct FusedPrintParams {
    uint   width;
    uint   height;
    uint   lut_dim;            // 33
    uint   curve_n;            // 256
    float  logh_min;
    float  logh_max;
    uint   enable_cholesky_gh; // 0 = off, 1 = 6-pt Cholesky 3D GH (color) or 1D 3-pt GH (mono)
    float  luma_corr_share;    // rho in [0, 1)
    float4 src_d_max;          // xyz = source FilmMaterial nominal_dmax[0..2], w > 0.5 => linear Rec.2020 LUT (LabScan/Telecine)
    float4 print_d_max;        // xyz = print/paper nominal_dmax[0..2], w > 0.5 => variable-contrast paper (mono)
    float4 silver_recv_attn;   // xyz = per-unit-silver log10 receiver attenuation, w = paper midBase log10(H)
    float4 logh_shift;         // xyz = timing / printer lights / dichroic filter log10(H) offset, w = preflash
    float4 viewing_flare;      // x = transmission flare, y = shadow_detail, z = highlight_detail, w = sign_dir (+1/-1)
    float4 missing_var[16];    // Per-channel missing sub-pixel grain variance Delta sigma^2_k(D) over [0, src_d_max]
    uint4  full_and_roi;       // x = full_width, y = full_height, z = roi_x, w = roi_y (for tiled export & future Mode D)
    PrintToneParams   tone;    // 80 B Stage 1 print log-exposure shaping
    ViewingBpcParams  bpc;     // 48 B Per-component affine XYZ BPC (dye body only, preserves glare)
    OutputGradeParams grade;   // 192 B PrintFinish + OutputGrade
    DisplayParams     display; // 64 B Stage 2 Display Delivery
};

float3 evalPrintHdTable(StructuredBuffer<float4> hdCurve, float3 logH, float loghMin, float loghMax, uint curveN)
{
    float span = max(loghMax - loghMin, 1e-6f);
    float3 t = clamp((logH - float3(loghMin)) / span, float3(0.0f), float3(1.0f)) * float(curveN - 1u);
    int3 i0 = min(int3(floor(t)), int3(int(curveN) - 2));
    float3 f = t - float3(i0);
    return float3(
        lerp(hdCurve[i0.x].x, hdCurve[i0.x + 1].x, f.x),
        lerp(hdCurve[i0.y].y, hdCurve[i0.y + 1].y, f.y),
        lerp(hdCurve[i0.z].z, hdCurve[i0.z + 1].z, f.z)
    );
}

// True Extended Print Latitude for optical release prints (Vision 2383/2393/ETERNA-CP/5386/CP30),
// reflection papers (RA-4/VC B&W/Ilfochrome), and Lab Scan/Telecine:
// Preserves exact paper dye spectra, viewing lamp warmth, shadows, and 0.18 mid-grey contrast,
// while smoothly extending highlight latitude above 1.0 directly from the developed film density
// (`logHUnshaped`, captured before paper D-min compression).
float3 applyOpticalPrintExtendedLatitude(float3 rec2020, float3 logHUnshaped, FusedPrintParams p, bool toneActive, bool isMono, float hdrMask)
{
    if (p.display.delivery_intent != kDeliveryIntentHDR || p.display.hdr_headroom_stops <= 1e-4f || hdrMask <= 1e-4f) {
        return rec2020;
    }

    float3 chStops;
    float lumStops;
    if (toneActive) {
        float signDir = (p.tone.anchors.y < 0.0f) ? -1.0f : 1.0f;
        float kOrigin = p.tone.anchors.w;
        float kMid    = p.tone.anchors.z;
        float kPerStop = max(p.tone.hi_curve.w, 0.08f);
        chStops = (-signDir * (logHUnshaped - float3(kOrigin)) - float3(kMid)) / kPerStop;
    } else {
        float signDir = (p.viewing_flare.w < 0.0f) ? -1.0f : 1.0f;
        float midRef  = p.silver_recv_attn.w + dot(p.logh_shift.xyz, float3(0.25f, 0.65f, 0.10f));
        float kPerStop = 0.24f;
        chStops = -signDir * (logHUnshaped - float3(midRef)) / kPerStop;
    }
    lumStops = isMono ? chStops.x : dot(chStops, float3(0.25f, 0.65f, 0.10f));
    if (lumStops <= 0.50f) {
        return rec2020;
    }

    const float3 kLuma2020 = float3(0.2627002120f, 0.6779980715f, 0.0593017165f);
    float yPrint = max(dot(rec2020, kLuma2020), 1e-5f);
    float peakExt = exp2(clamp(p.display.hdr_headroom_stops, 0.0f, 5.0f)) * 2.0f;
    float specShift = clamp(p.display.hdr_specular_expand, -1.5f, 2.5f) * smoothstep(0.0f, 2.2f, lumStops);
    float effStops = max(lumStops + specShift, 0.0f);
    float roomLog2 = max(log2(peakExt / 0.18f), 1.5f);
    float filmLog2 = roomLog2 * stableGenPower(effStops / roomLog2, 4.0f);
    float yFilmHdr = 0.18f * exp2(filmLog2);

    float blendW = smoothstep(0.50f, 2.10f, lumStops) * hdrMask;
    float targetY = lerp(yPrint, max(yPrint, yFilmHdr), blendW);
    float3 outRgb = rec2020 * (targetY / yPrint);

    if (!isMono) {
        // Restore genuine film-emulsion highlight color separation (e.g. red halation, sky glow)
        // above where paper D-min compressed individual dye channels together.
        float sepW = smoothstep(1.40f, 3.20f, lumStops) * 0.35f * hdrMask;
        float3 chDiff = clamp(chStops - float3(lumStops), float3(-2.0f), float3(2.0f));
        float3 chBoost = exp2(chDiff * sepW);
        float3 tinted = outRgb * chBoost;
        float boostLum = max(dot(tinted, kLuma2020), 1e-5f);
        outRgb = tinted * (targetY / boostLum);
    }
    return max(outRgb, float3(0.0f));
}

float3 evalSinglePrintPointRec2020Shared(float3 dFilm,
                                         float silverD,
                                         FusedPrintParams p,
                                         StructuredBuffer<float4> hdCurve,
                                         Texture3D<float4> filmToRecvLut,
                                         Texture3D<float4> printToXyzLut)
{
    float3 uvw1 = clamp(dFilm / max(p.src_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    float3 logH = FILM_SAMPLE_LUT3D(filmToRecvLut, uvw1, int(p.lut_dim)).xyz;
    if (silverD > 0.0f) {
        logH -= silverD * p.silver_recv_attn.xyz;
    }
    logH += p.logh_shift.xyz;

    float midBase = p.silver_recv_attn.w;
    bool toneActive = ((p.tone.flags_and_pad.x & kPrintToneFlagCurve) != 0u) && (p.src_d_max.w <= 0.5f);

    // Order matches spatial path (Fable Q4): shift(auto+user) -> preflash -> shape/PrintDetail -> H&D!
    if (toneActive) {
        float signDir = (p.tone.anchors.y < 0.0f) ? -1.0f : 1.0f;
        logH += float3(-signDir * p.tone.anchors.x);
    }

    if (p.logh_shift.w > 0.0f) {
        float preflashAbs = p.logh_shift.w * exp(clamp(midBase, -6.0f, 6.0f) * kLn10);
        float3 H = exp(clamp(logH, float3(-12.0f), float3(12.0f)) * kLn10) + float3(preflashAbs);
        logH = log(max(H, float3(1e-12f))) * kInvLn10;
    }

    float3 logHUnshaped = logH;

    if (toneActive) {
        // Shift was already applied before preflash above, so pass applyShift = false!
        logH = shapePrintLogExposureCurve(logH, p.tone, false, 0.0f);
    } else {
        // Legacy PrintDetail dodge/burn (bit-exact legacy mode when Stage 1 tone mode is OFF!)
        float shDet = p.viewing_flare.y;
        float hiDet = p.viewing_flare.z;
        if (shDet > 1e-5f || hiDet > 1e-5f) {
            float signDir = (p.viewing_flare.w < 0.0f) ? -1.0f : 1.0f;
            float3 baseLH = filmToRecvLut.Load(int4(0, 0, 0, 0)).xyz + p.logh_shift.xyz;
            float3 maxLH  = filmToRecvLut.Load(int4(int(p.lut_dim) - 1, int(p.lut_dim) - 1, int(p.lut_dim) - 1, 0)).xyz + p.logh_shift.xyz;
            float3 blackLH = (signDir > 0.0f) ? baseLH : maxLH;
            float at = dot(logH, float3(0.25f, 0.65f, 0.10f)) * signDir;
            float blackAt = dot(blackLH, float3(0.25f, 0.65f, 0.10f)) * signDir;
            float midAt = (midBase + dot(p.logh_shift.xyz, float3(0.25f, 0.65f, 0.10f))) * signDir;
            float hold = evalPrintDetailHold(at, midAt, max(blackAt, midAt + 0.60f),
                                             midAt - 0.30103f, midAt - 0.70f, shDet, hiDet);
            logH -= float3(signDir * hold);
        }
    }

    float3 dPrint = evalPrintHdTable(hdCurve, logH, p.logh_min, p.logh_max, p.curve_n);
    float3 uvw2 = clamp(dPrint / max(p.print_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    // Opaque scan holders (`opaque_density`) and enlarger carriers (`carrierD`) exceed the
    // film's physical D-max across all channels and must stay anchored at SDR paper white.
    float opaqueExcess = min(dFilm.x - p.src_d_max.x, min(dFilm.y - p.src_d_max.y, dFilm.z - p.src_d_max.z));
    float hdrMask = 1.0f - smoothstep(0.25f, 0.55f, opaqueExcess);
    if (p.src_d_max.w > 0.5f) {
        // Lab Scan / Telecine: LUT outputs linear Rec.2020 directly; tone & BPC are disabled.
        float3 scanRec2020 = FILM_SAMPLE_LUT3D(printToXyzLut, uvw2, int(p.lut_dim)).xyz;
        return applyOpticalPrintExtendedLatitude(scanRec2020, logHUnshaped, p, false, false, hdrMask);
    }
    float3 logXYZ = FILM_SAMPLE_LUT3D(printToXyzLut, uvw2, int(p.lut_dim)).xyz;
    float3 xyz = exp(logXYZ * kLn10);
    xyz = applyViewingBpcXYZ(xyz, p.bpc);
    if (p.viewing_flare.x > 0.0f) {
        float fl = clamp(p.viewing_flare.x, 0.0f, 0.25f);
        xyz = xyz * (1.0f - fl) + float3(0.95045593f, 1.0f, 1.08905775f) * fl;
    }
    return applyOpticalPrintExtendedLatitude(xyzToRec2020(xyz), logHUnshaped, p, toneActive, false, hdrMask);
}

// Variable-contrast paper (print_d_max.w > 0.5): the film's light exposes the paper's soft (.x)
// and hard (.y) emulsions, their silver adds, and the paper is viewed like a developed VC print in
// the still path (PrintExposeMonoVC -> PrintDevelopU16 mode 1 -> DirectView). Preflash adds linear
// exposure as in PrintExposeMonoVC. Print tone does not shape VC paper.
float3 evalVcPaperPointRec2020Shared(float dMono,
                                     FusedPrintParams p,
                                     StructuredBuffer<float4> hdCurve,
                                     Texture3D<float4> filmToRecvLut,
                                     Texture3D<float4> printToXyzLut)
{
    float u = clamp(dMono / max(p.src_d_max.x, 1e-4f), 0.0f, 1.0f);
    float2 logH = FILM_SAMPLE_LUT3D(filmToRecvLut, float3(u, 0.0f, 0.0f), int(p.lut_dim)).xy;
    logH += p.logh_shift.xy;
    float2 H = exp(clamp(logH, float2(-12.0f), float2(12.0f)) * kLn10) + float2(max(p.logh_shift.w, 0.0f));
    logH = log(max(H, float2(1e-12f))) * kInvLn10;
    float3 dEmulsion = evalPrintHdTable(hdCurve, float3(logH, logH.y), p.logh_min, p.logh_max, p.curve_n);
    float dSilver = dEmulsion.x + dEmulsion.y;

    float uPaper = clamp(dSilver / max(p.print_d_max.x, 1e-4f), 0.0f, 1.0f);
    float3 logXYZ = FILM_SAMPLE_LUT3D(printToXyzLut, float3(uPaper, 0.0f, 0.0f), int(p.lut_dim)).xyz;
    float3 xyz = exp(logXYZ * kLn10);
    xyz = applyViewingBpcXYZ(xyz, p.bpc);
    if (p.viewing_flare.x > 0.0f) {
        float fl = clamp(p.viewing_flare.x, 0.0f, 0.25f);
        xyz = xyz * (1.0f - fl) + float3(0.95045593f, 1.0f, 1.08905775f) * fl;
    }
    float3 rec2020 = xyzToRec2020(xyz);

    // Shadow and highlight detail hold in the viewed density, as DirectView does for prints.
    float shDet = p.viewing_flare.y;
    float hiDet = p.viewing_flare.z;
    if (shDet > 1e-5f || hiDet > 1e-5f) {
        float lum = dot(rec2020, float3(0.2627002120f, 0.6779980715f, 0.0593017165f));
        float atD = -log(max(lum, 1e-6f)) * kInvLn10;
        const float viewGrey = 0.7447274949f; // -log10(0.18)
        int last = int(p.lut_dim) - 1;
        float3 lightXyz = exp(printToXyzLut.Load(int4(0, 0, 0, 0)).xyz * kLn10);
        float3 darkXyz  = exp(printToXyzLut.Load(int4(last, last, last, 0)).xyz * kLn10);
        float lightD = -log(max(lightXyz.y, 1e-6f)) * kInvLn10;
        float darkD  = -log(max(darkXyz.y, 1e-6f)) * kInvLn10;
        float hold = evalPrintDetailHold(atD, viewGrey, darkD, viewGrey - 0.30103f, lightD + 0.03f, shDet, hiDet);
        rec2020 *= exp(hold * kLn10);
    }
    return rec2020;
}

float3 evalSinglePrintMonoPointRec2020Shared(float dMono,
                                             FusedPrintParams p,
                                             StructuredBuffer<float4> hdCurve,
                                             Texture3D<float4> filmToRecvLut,
                                             Texture3D<float4> printToXyzLut)
{
    if (p.print_d_max.w > 0.5f) {
        return evalVcPaperPointRec2020Shared(dMono, p, hdCurve, filmToRecvLut, printToXyzLut);
    }
    float u = clamp(dMono / max(p.src_d_max.x, 1e-4f), 0.0f, 1.0f);
    float3 logH = FILM_SAMPLE_LUT3D(filmToRecvLut, float3(u, 0.0f, 0.0f), int(p.lut_dim)).xyz;
    logH += p.logh_shift.xyz;

    float midBase = p.silver_recv_attn.w;
    bool toneActive = ((p.tone.flags_and_pad.x & kPrintToneFlagCurve) != 0u) && (p.src_d_max.w <= 0.5f);

    if (toneActive) {
        float signDir = (p.tone.anchors.y < 0.0f) ? -1.0f : 1.0f;
        logH += float3(-signDir * p.tone.anchors.x);
    }

    if (p.logh_shift.w > 0.0f) {
        float preflashAbs = p.logh_shift.w * exp(clamp(midBase, -6.0f, 6.0f) * kLn10);
        float3 H = exp(clamp(logH, float3(-12.0f), float3(12.0f)) * kLn10) + float3(preflashAbs);
        logH = log(max(H, float3(1e-12f))) * kInvLn10;
    }

    float3 logHUnshaped = logH;

    if (toneActive) {
        logH = shapePrintLogExposureCurve(logH, p.tone, false, 0.0f);
    } else {
        float shDet = p.viewing_flare.y;
        float hiDet = p.viewing_flare.z;
        if (shDet > 1e-5f || hiDet > 1e-5f) {
            float signDir = (p.viewing_flare.w < 0.0f) ? -1.0f : 1.0f;
            float3 baseLH = filmToRecvLut.Load(int4(0, 0, 0, 0)).xyz + p.logh_shift.xyz;
            float3 maxLH  = filmToRecvLut.Load(int4(int(p.lut_dim) - 1, 0, 0, 0)).xyz + p.logh_shift.xyz;
            float3 blackLH = (signDir > 0.0f) ? baseLH : maxLH;
            float at = dot(logH, float3(0.25f, 0.65f, 0.10f)) * signDir;
            float blackAt = dot(blackLH, float3(0.25f, 0.65f, 0.10f)) * signDir;
            float midAt = (midBase + dot(p.logh_shift.xyz, float3(0.25f, 0.65f, 0.10f))) * signDir;
            float hold = evalPrintDetailHold(at, midAt, max(blackAt, midAt + 0.60f),
                                             midAt - 0.30103f, midAt - 0.70f, shDet, hiDet);
            logH -= float3(signDir * hold);
        }
    }

    float3 dPrint = evalPrintHdTable(hdCurve, logH, p.logh_min, p.logh_max, p.curve_n);
    float3 uvw2 = clamp(dPrint / max(p.print_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    float opaqueExcess = dMono - p.src_d_max.x;
    float hdrMask = 1.0f - smoothstep(0.25f, 0.55f, opaqueExcess);
    if (p.src_d_max.w > 0.5f) {
        float3 scanRec2020 = FILM_SAMPLE_LUT3D(printToXyzLut, uvw2, int(p.lut_dim)).xyz;
        return applyOpticalPrintExtendedLatitude(scanRec2020, logHUnshaped, p, false, true, hdrMask);
    }
    float3 logXYZ = FILM_SAMPLE_LUT3D(printToXyzLut, uvw2, int(p.lut_dim)).xyz;
    float3 xyz = exp(logXYZ * kLn10);
    xyz = applyViewingBpcXYZ(xyz, p.bpc);
    if (p.viewing_flare.x > 0.0f) {
        float fl = clamp(p.viewing_flare.x, 0.0f, 0.25f);
        xyz = xyz * (1.0f - fl) + float3(0.95045593f, 1.0f, 1.08905775f) * fl;
    }
    return applyOpticalPrintExtendedLatitude(xyzToRec2020(xyz), logHUnshaped, p, toneActive, true, hdrMask);
}

float3 lookupMissingSigmaColor(float3 dFilm, FusedPrintParams p)
{
    float3 u = clamp(dFilm / max(p.src_d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f)) * 15.0f;
    int3 i0 = min(int3(floor(u)), int3(14));
    float3 f = u - float3(i0);
    float vr = lerp(p.missing_var[i0.x].x, p.missing_var[i0.x + 1].x, f.x);
    float vg = lerp(p.missing_var[i0.y].y, p.missing_var[i0.y + 1].y, f.y);
    float vb = lerp(p.missing_var[i0.z].z, p.missing_var[i0.z + 1].z, f.z);
    return sqrt(max(float3(vr, vg, vb), float3(0.0f)));
}

float lookupMissingSigmaMonoShared(float dMono, FusedPrintParams p)
{
    float u = clamp(dMono / max(p.src_d_max.x, 1e-4f), 0.0f, 1.0f) * 15.0f;
    int i0 = min(int(floor(u)), 14);
    float f = u - float(i0);
    float v = lerp(p.missing_var[i0].x, p.missing_var[i0 + 1].x, f);
    return sqrt(max(v, 0.0f));
}

// The averaging points run in a loop, not written out one by one, so that the shader holds one copy of the
// print evaluation: drivers take seconds and hundreds of megabytes to compile six (see output_media.slang).
float3 evalPrintColorWithGH(float4 d,
                            FusedPrintParams p,
                            StructuredBuffer<float4> hdCurve,
                            Texture3D<float4> filmToRecvLut,
                            Texture3D<float4> printToXyzLut)
{
    // Point 0 is the centre, used alone when averaging is off; points 1..6 are +/- each column.
    int   first = 0;
    int   last  = 0;
    float scale = 1.0f;
    float3 col0 = float3(0.0f);
    float3 col1 = float3(0.0f);
    float3 col2 = float3(0.0f);

    if (p.enable_cholesky_gh != 0u) {
        first = 1;
        last  = 6;
        scale = 1.0f / 6.0f;
        float3 sig = lookupMissingSigmaColor(d.xyz, p);
        float rho = clamp(p.luma_corr_share, 0.0f, 0.99f);
        float l00 = 1.0f;
        float l10 = rho;
        float l11 = sqrt(max(1.0f - rho * rho, 1e-6f));
        float l20 = rho;
        float l21 = (rho - rho * rho) / l11;
        float l22 = sqrt(max(1.0f - l20 * l20 - l21 * l21, 1e-6f));

        const float s3 = 1.73205080757f;
        col0 = s3 * float3(sig.x * l00, sig.y * l10, sig.z * l20);
        col1 = s3 * float3(0.0f,        sig.y * l11, sig.z * l21);
        col2 = s3 * float3(0.0f,        0.0f,        sig.z * l22);
    }

    float3 sum = float3(0.0f);
    for (int i = first; i <= last; ++i) {
        float3 col = (i <= 2) ? col0 : ((i <= 4) ? col1 : col2);
        float3 offset = (i == 0) ? float3(0.0f) : (((i & 1) != 0) ? col : -col);
        sum += evalSinglePrintPointRec2020Shared(d.xyz + offset, d.w, p, hdCurve, filmToRecvLut, printToXyzLut);
    }
    return sum * scale;
}

float3 evalPrintMonoWithGH(float dm,
                           FusedPrintParams p,
                           StructuredBuffer<float4> hdCurve,
                           Texture3D<float4> filmToRecvLut,
                           Texture3D<float4> printToXyzLut)
{
    // Weights 4/6, 1/6, 1/6 at the centre and +/- sqrt(3)*sigma, or the centre alone.
    bool  average = (p.enable_cholesky_gh != 0u);
    float s3 = average ? (1.73205080757f * lookupMissingSigmaMonoShared(dm, p)) : 0.0f;
    int   last = average ? 2 : 0;
    float centreWeight = average ? 4.0f : 1.0f;

    float3 sum = float3(0.0f);
    for (int i = 0; i <= last; ++i) {
        float offset = (i == 0) ? 0.0f : ((i == 1) ? s3 : -s3);
        float weight = (i == 0) ? centreWeight : 1.0f;
        sum += weight * evalSinglePrintMonoPointRec2020Shared(dm + offset, p, hdCurve, filmToRecvLut, printToXyzLut);
    }
    return sum * (average ? (1.0f / 6.0f) : 1.0f);
}
