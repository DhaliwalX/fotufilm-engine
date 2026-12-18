// Shared DirectView and DigitalOutput linear-light evaluation helpers
// Used identically by both fused Fragment delivery passes and unfused OutputLinear compute passes.
// Includes zero-overhead adaptive Cholesky 6-point 3D Gauss-Hermite preview-vs-export grain expectation correction.

#include "common/spectral_math.slang"
#include "common/viewing.slang"
#include "common/print_tone.slang"

struct DirectViewParams {
    uint   width;
    uint   height;
    uint   lut_dim;                // 33
    uint   invert_for_inspection;  // 0 = physical lightbox/projector, 1 = quick negative inspection invert
    float4 d_max;                  // xyz = nominal_dmax[0..2]
    float4 silver_xyz_attn;        // xyz = per-unit-silver log10 attenuation in XYZ
    float4 exposure_and_flare;     // x = 2^exposure_gain_ev, y = viewing_flare, z = is_mono, w = highlight_detail
    ViewingBpcParams  bpc;         // 48 B Per-component affine XYZ BPC (spatial prints & VC B&W!)
    OutputGradeParams grade;
    DisplayParams     display;
};

float3 evaluateDirectViewLinear(float4 d, Texture3D<float4> viewLut, DirectViewParams p)
{
    float3 d3 = (p.exposure_and_flare.z > 0.5f) ? float3(d.x, 0.0f, 0.0f) : d.xyz;
    float3 uvw = clamp(d3 / max(p.d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    float3 logXYZ = sampleLut3DTetrahedral(viewLut, uvw, int(p.lut_dim)).xyz;
    if (d.w > 0.0f) {
        logXYZ -= d.w * p.silver_xyz_attn.xyz;
    }
    float3 xyz = exp(logXYZ * kLn10) * p.exposure_and_flare.x;
    xyz = applyViewingBpcXYZ(xyz, p.bpc);
    if (p.exposure_and_flare.y > 0.0f) {
        float fl = clamp(p.exposure_and_flare.y, 0.0f, 0.25f);
        xyz = xyz * (1.0f - fl) + float3(0.95045593f, 1.0f, 1.08905775f) * fl;
    }
    float3 rec2020 = xyzToRec2020(xyz);
    float shDet = p.d_max.w;
    float hiDet = p.exposure_and_flare.w;
    if ((shDet > 1e-5f || hiDet > 1e-5f) && p.invert_for_inspection == 0u) {
        float lum = dot(rec2020, float3(0.2627002120f, 0.6779980715f, 0.0593017165f));
        float atD = -log(max(lum, 1e-6f)) * kInvLn10;
        const float viewGrey = 0.7447274949f; // -log10(0.18)
        float3 lightXyz = exp(viewLut.Load(int4(0, 0, 0, 0)).xyz * kLn10) * p.exposure_and_flare.x;
        float3 darkXyz  = exp(viewLut.Load(int4(int(p.lut_dim) - 1, int(p.lut_dim) - 1, int(p.lut_dim) - 1, 0)).xyz * kLn10) * p.exposure_and_flare.x;
        float lightD = -log(max(lightXyz.y, 1e-6f)) * kInvLn10;
        float darkD  = -log(max(darkXyz.y, 1e-6f)) * kInvLn10;
        float hold = evalPrintDetailHold(atD, viewGrey, darkD, viewGrey - 0.30103f, lightD + 0.03f, shDet, hiDet);
        rec2020 *= exp(hold * kLn10);
    }
    if (p.invert_for_inspection != 0u) {
        rec2020 = clamp(float3(1.0f) - rec2020, float3(0.0f), float3(1.0f));
    } else if (p.display.delivery_intent == kDeliveryIntentHDR && p.display.hdr_headroom_stops > 1e-4f) {
        float spec = clamp(p.display.hdr_specular_expand, -1.5f, 2.5f);
        if (abs(spec) > 1e-4f) {
            float lum = dot(rec2020, float3(0.2627002120f, 0.6779980715f, 0.0593017165f));
            if (lum > 0.18f) {
                float stops = log2(lum / 0.18f);
                rec2020 *= exp2(spec * smoothstep(0.0f, 2.2f, stops));
            }
        }
    }
    return rec2020;
}

struct DigitalOutputParams {
    uint   width;
    uint   height;
    uint   lut_dim;                // 33
    uint   polarity;               // 0 = Negative, 1 = Positive
    float4 d_max;                  // xyz = nominal_dmax[0..2], w = is_mono
    float4 anchor_log_h;           // xyz = receiver log10(H) at mid-grey anchor, w = nominal_gamma
    float4 silver_recv_attn;       // xyz = per-unit-silver log10 receiver attenuation
    float4 balance_and_grade;      // xyz = cmy_balance_stops (Legacy) OR receiver log10 shift (Styles 1..3), w = exposure_ev
    float4 tone_controls;          // x = paper_grade (Legacy: contrast ~1.0; Styles 2..3: grade 0..5), y = highlight_rolloff, z = shadow_toe, w = black_anchor
    float4 hdr_and_gh;             // x = target_headroom_stops, y = enable_cholesky_gh (0/1), z = luma_corr_share, w = digital_style (0=Legacy,1=ReferenceExposure,2=GradedPrint,3=AutoLevels)
    float4 color_mat_row0;         // Receiver RGB -> linear Rec.2020 3x3 calibration matrix
    float4 color_mat_row1;
    float4 color_mat_row2;
    float4 missing_var[16];        // Per-channel missing sub-pixel grain variance Delta sigma^2_k(D) over [0, d_max]
    float4 shadow_toe_params;      // x = base_read (>0 overrides recvLut(0,0,0)), y = exact exposure_shift_logh, z = toe_black_read, w = use_screen_shadow_toe
    float4 shadow_toe_table[16];   // 64 uniform FP32 samples of ScreenShadowToe transmittance over [0, toe_black_read]
    PrintToneParams   tone;        // 80 B Stage 1 luminous print tone (bit0 activates Lab-Grade Digital Reference v2)
    float4 digital_ref_params;     // x = color_finish_strength [0..1], y = k_per_stop, z = base_gamma, w = pad
    OutputGradeParams grade;
    DisplayParams     display;
};

float digitalSoftplus(float x)
{
    return (x > 0.0f) ? (x + log(1.0f + exp(-x))) : log(1.0f + exp(x));
}

// Calibrated Reference Exposure receiver H&D curve (dMin=0.07, gamma=2.60, toe=-0.52/0.16, shoulder=0.42/0.14)
float digitalRefCurveNetDensity(float x)
{
    float t = 0.16f * digitalSoftplus((x + 0.52f) / 0.16f);
    float s = 0.14f * digitalSoftplus((x - 0.42f) / 0.14f);
    return 2.60f * clamp(t - s, 0.0f, 0.94f);
}

// Smooth C2 shadow-side stretch from mid-grey (v=0) to film base (v=base) so film base lands on display black.
float digitalStretchShadows(float v, float base, float scale)
{
    if (v <= 0.0f || base <= 0.0f || abs(scale - 1.0f) < 1e-6f) return v;
    if (scale <= 0.4f) return v * scale;
    float width = 0.28f * base;
    float norm = 1.0f - exp(-(base / width) * (base / width));
    float ratio = v / width;
    return v + (scale - 1.0f) * v * (1.0f - exp(-ratio * ratio)) / max(norm, 1e-6f);
}

// Graded paper H&D curve for Graded Print & Auto Levels (grade in [0..5], default 2.0).
float digitalGradedTransmittance(float val, float grade)
{
    float g = clamp(grade, 0.0f, 5.0f);
    float k = 2.894f * exp(0.225f * (g - 2.0f));
    const float vStar = 0.6955f;
    float pivot = 0.46f - vStar / k;
    const float dMinEff = 0.004f;
    const float dMaxEff = 2.295f;
    const float aHl = 3.0f;
    const float aSh = 6.0f;
    float v = k * (val - pivot);
    v += 0.05f * 0.6f * tanh((v - vStar) / 0.6f);
    float v1 = dMinEff + digitalSoftplus(aHl * (v - dMinEff)) / aHl;
    float d = dMaxEff - digitalSoftplus(aSh * (dMaxEff - v1)) / aSh;
    const float black = 0.00501187234f; // 10^-2.3
    return clamp((exp(-d * kLn10) - black) / (1.0f - black), 0.0f, 1.0f);
}

// Graded shadow-side read warp: keeps contrast continuous across mid-grey while anchoring film base to black.
float digitalGradedShadowRead(float relative, float black, float grade)
{
    float g = clamp(grade, 0.0f, 5.0f);
    float ratio = exp(0.225f * (g - 2.0f));
    if (abs(ratio - 1.0f) < 1e-6f) return relative;
    if (relative <= 0.0f) return ratio * relative;
    if (relative >= black || black <= 0.0f) return relative;
    float u = relative / black;
    return black * ratio * u / (1.0f + (ratio - 1.0f) * u);
}

// 64-sample ScreenShadowToe lookup packed across float4 shadow_toe_table[16].
float sampleShadowToe64(float relative, float blackRead, float4 table[16])
{
    if (relative <= 0.0f) return table[0].x;
    if (relative >= blackRead || blackRead <= 1e-5f) return 0.0f;
    float s = clamp(relative / blackRead, 0.0f, 1.0f) * 63.0f;
    int idx = min(int(floor(s)), 62);
    float f = s - float(idx);
    int v0 = idx >> 2;
    int c0 = idx & 3;
    int idx1 = idx + 1;
    int v1 = idx1 >> 2;
    int c1 = idx1 & 3;
    float a = table[v0][c0];
    float b = table[v1][c1];
    return a + f * (b - a);
}

float digitalHueDistDeg(float a, float b)
{
    float d = a - b;
    d -= 360.0f * floor((d + 180.0f) * (1.0f / 360.0f));
    return d;
}

float3 applyDigitalRefColorFinishRec2020(float3 rec2020, float strength)
{
    float finStr = clamp(strength, 0.0f, 1.0f);
    if (finStr <= 1e-4f) {
        return rec2020;
    }
    float3 xyz = float3(
        0.6369580483f * rec2020.x + 0.1446169036f * rec2020.y + 0.1688809752f * rec2020.z,
        0.2627002120f * rec2020.x + 0.6779980715f * rec2020.y + 0.0593017165f * rec2020.z,
        0.0000000000f * rec2020.x + 0.0280726930f * rec2020.y + 1.0609850577f * rec2020.z
    );
    float3 lab = xyzToOklabSafe(xyz);
    float C = length(lab.yz);
    if (C > 1e-5f) {
        float hueDeg = atan2(lab.z, lab.y) * 57.2957795131f;
        float dSkin   = digitalHueDistDeg(hueDeg, 50.0f) * (1.0f / 22.0f);
        float dMagRed = digitalHueDistDeg(hueDeg, 5.0f)  * (1.0f / 26.0f);
        float dTeal   = digitalHueDistDeg(hueDeg, 165.0f) * (1.0f / 32.0f);

        float skinMask   = exp(-0.5f * dSkin * dSkin);
        float magRedMask = exp(-0.5f * dMagRed * dMagRed);
        float tealMask   = exp(-0.5f * dTeal * dTeal);

        float satTaper = 1.0f - smoothstep(0.11f, 0.23f, C);
        float lMask    = smoothstep(0.10f, 0.28f, lab.x) * (1.0f - smoothstep(0.88f, 0.97f, lab.x));
        float cRamp    = smoothstep(0.008f, 0.035f, C);

        float vibGain     = 1.0f + finStr * (0.13f - 0.08f * skinMask) * satTaper * lMask;
        float hueShiftDeg = finStr * (10.0f * magRedMask - 9.0f * tealMask) * lMask * cRamp;

        float newC   = C * vibGain;
        float newRad = (hueDeg + hueShiftDeg) * 0.01745329252f;
        lab.y = newC * cos(newRad);
        lab.z = newC * sin(newRad);
    }
    float3 outXyz = oklabToXYZ(lab);
    return max(xyzToRec2020(outXyz), float3(0.0f));
}

float3 evaluateDigitalSinglePoint(float4 d, Texture3D<float4> recvLut, DigitalOutputParams p)
{
    float3 d3 = (p.d_max.w > 0.5f) ? float3(d.x, 0.0f, 0.0f) : d.xyz;
    float3 uvw = clamp(d3 / max(p.d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f));
    float3 logH = sampleLut3DTetrahedral(recvLut, uvw, int(p.lut_dim)).xyz;
    if (d.w > 0.0f) {
        logH -= d.w * p.silver_recv_attn.xyz;
    }

    int style = int(round(p.hdr_and_gh.w));
    if (style == 4) {
        // Kodak Cineon Log printing-density code values (SMPTE RP 180):
        // LAD mid-grey = 445 / 1023, 0.002 D per 10-bit code value (500 codes / D), unclipped.
        float3 densityAboveGrey = -(logH - p.anchor_log_h.xyz);
        float3 sig = (float3(445.0f) + densityAboveGrey * 500.0f) * (1.0f / 1023.0f);
        if (p.d_max.w > 0.5f) {
            sig = float3(sig.y);
        }
        return sig;
    }

    // Opaque scan holders (`opaque_density`) and enlarger carriers (`carrierD`) exceed the
    // film's physical D-max across all channels and must stay anchored at SDR diffuse white.
    float opaqueExcess = (p.d_max.w > 0.5f)
        ? (d.x - p.d_max.x)
        : min(d.x - p.d_max.x, min(d.y - p.d_max.y, d.z - p.d_max.z));
    float hdrMask = 1.0f - smoothstep(0.25f, 0.55f, opaqueExcess);
    bool isPrintHDR = (p.display.delivery_intent == kDeliveryIntentHDR)
        && (p.display.hdr_headroom_stops > 1e-4f)
        && (hdrMask > 1e-4f);

    // Lab-Grade Digital Reference v2 (Stage 1 PrintMeterGrid luminous timing +
    // photographic S-curve + calibrated 3x3 + skin-safe Oklab color finish; mono-safe!).
    if ((p.tone.flags_and_pad.x & kPrintToneFlagCurve) != 0u && p.polarity == 0u) {
        float3 e = -(logH - p.anchor_log_h.xyz);
        bool isMono = (p.d_max.w > 0.5f);
        if (!isMono) {
            // Apply user CMY / warmth / tint (matching legacy sign: +CMY darkens channel)
            e -= p.balance_and_grade.xyz;
        }
        // Shared Stage 1 C1 luminance curve shaping (preserves film hue ratios!).
        // In Print HDR mode, bypass Stage 1's SDR highlight ceiling so all negative highlight latitude survives.
        float3 eShaped = -shapePrintLogExposureCurveEx(-e, p.tone, true, 0.0f, isPrintHDR);

        float kStop     = max(p.digital_ref_params.y, 0.05f);
        float baseGamma = clamp(p.digital_ref_params.z, 0.50f, 2.50f);
        float hiDet     = clamp(p.color_mat_row1.w, 0.0f, 1.0f);
        const float dMin      = 0.008f;         // Paper-white ceiling = 0.9817 (strictly < 1.0)
        const float dMax      = 2.65f;          // Photographic D-max = 0.0022 (rich velvety black)
        const float wHi       = 0.62f;          // Endura-grade 4.5-stop silky highlight roll-off
        const float wSh       = 0.24f;          // Crisp photographic shadow toe (open detail + true blacks)
        const float x0        = 0.519417505f;   // Exact anchor: D(x0) = -log10(0.18)
        const float slopeComp = 1.438581911f;   // Exact 1 / D'(x0) so mid-grey contrast == baseGamma
        const float dKnee     = 0.42f;          // Highlight path-to-white onset
        const float dMid      = 0.7447274949f;  // -log10(0.18)

        float3 sVec = eShaped / kStop;
        float  sLum = isMono ? sVec.y : dot(sVec, float3(0.25f, 0.65f, 0.10f));
        // Highlight Detail (hiDet in [0..1]) smoothly opens positive stops ONLY (zero midtone/shadow drift!)
        float  sLumEff = (sLum > 0.0f)
            ? (sLum / (1.0f + 0.26f * hiDet * smoothstep(0.0f, 2.4f, sLum)))
            : sLum;
        float effDMin = dMin;
        float dLum;
        if (isPrintHDR && sLum > 0.0f) {
            // True Extended Print Latitude: exact 0.18 mid-grey & slope match at sLum = 0,
            // preserving full negative contrast up to 2.0 * W so Stage 2's filmic shoulder is the single roll-off.
            float peakExt = exp2(clamp(p.display.hdr_headroom_stops, 0.0f, 5.0f)) * 2.0f;
            float dMinHdr = -log(peakExt) * kInvLn10;
            float specShift = clamp(p.display.hdr_specular_expand, -1.5f, 2.5f) * smoothstep(0.0f, 2.2f, sLum);
            float sHdr = max(sLumEff + specShift, 0.0f);
            float roomD = max(dMid - dMinHdr, 0.35f);
            float tExp = sHdr * baseGamma * 0.3010299957f;
            float dLumHdr = clamp(dMid - roomD * stableGenPower(tExp / roomD, 4.0f), dMinHdr, dMax);
            if (hdrMask < 0.9999f) {
                float xLum = x0 - sLumEff * baseGamma * slopeComp * 0.3010299957f;
                float uHi  = clamp((xLum - dMin) / wHi, -30.0f, 30.0f);
                float uSh  = clamp((xLum - dMax) / wSh, -30.0f, 30.0f);
                float dLumSdr = clamp(dMin + wHi * digitalSoftplus(uHi) - wSh * digitalSoftplus(uSh), dMin, dMax);
                effDMin = lerp(dMin, dMinHdr, hdrMask);
                dLum = lerp(dLumSdr, dLumHdr, hdrMask);
            } else {
                effDMin = dMinHdr;
                dLum = dLumHdr;
            }
        } else {
            float xLum = x0 - sLumEff * baseGamma * slopeComp * 0.3010299957f;
            float uHi  = clamp((xLum - dMin) / wHi, -30.0f, 30.0f);
            float uSh  = clamp((xLum - dMax) / wSh, -30.0f, 30.0f);
            dLum = clamp(dMin + wHi * digitalSoftplus(uHi) - wSh * digitalSoftplus(uSh), dMin, dMax);
            if (isPrintHDR) {
                float peakExt = exp2(clamp(p.display.hdr_headroom_stops, 0.0f, 5.0f)) * 2.0f;
                effDMin = lerp(dMin, -log(peakExt) * kInvLn10, hdrMask);
            }
        }
        if (isMono) {
            float yMono = max(exp(-clamp(dLum, effDMin, 4.0f) * kLn10), 0.0004f);
            return float3(yMono, yMono, yMono);
        }
        float span      = max(dKnee - effDMin, 0.412f);
        float dAboveMin = max(dLum - effDMin, 0.0f);
        float uChroma   = dAboveMin / span;
        float cScale    = stableGenPower(uChroma, 4.0f);
        float headroom  = (uChroma <= 1.0f)
            ? (span * pow(1.0f + uChroma * uChroma * uChroma * uChroma, 0.25f))
            : (dAboveMin * pow(1.0f + pow(uChroma, -4.0f), 0.25f));
        float hiCap     = max(0.92f * headroom, 1e-4f);
        float dBelowMax = max(dMax - dLum, 0.02f);
        float shCap     = max(0.92f * dBelowMax / max(cScale, 1e-4f), 1e-4f);
        float3 lin = float3(0.0f);
        for (int c = 0; c < 3; ++c) {
            float dDelta = -(sVec[c] - sLum) * baseGamma * 0.3010299957f;
            float dEff   = (dDelta < 0.0f)
                ? (-hiCap * tanh(clamp(-dDelta / hiCap, 0.0f, 20.0f)))
                : ( shCap * tanh(clamp( dDelta / shCap, 0.0f, 20.0f)));
            float dChan  = dLum + cScale * dEff;
            lin[c] = max(exp(-clamp(dChan, effDMin, 4.0f) * kLn10), 0.0004f);
        }
        float3 r20 = float3(
            dot(p.color_mat_row0.xyz, lin),
            dot(p.color_mat_row1.xyz, lin),
            dot(p.color_mat_row2.xyz, lin)
        );
        r20 = max(r20, float3(0.0f));
        return applyDigitalRefColorFinishRec2020(r20, p.digital_ref_params.x);
    }
    if (style >= 1 && p.polarity == 0u) {
        // Digital Reference Styles: 1 = Reference Exposure, 2 = Graded Print, 3 = Auto Levels.
        // relRead: 0 at mid-grey, +baseRead at unexposed film base, negative in highlights.
        const float kRefAnchor     = -0.2618395f;
        const float kRefBaseTarget =  1.0248001f;
        const float kRefFloor      =  0.00359749f;
        const float kGradedBase    =  0.73f;
        const float kGradedPerVal  =  0.73f / 0.54f;

        float3 baseLogH = recvLut.Load(int4(0, 0, 0, 0)).xyz;
        float3 baseR    = max(baseLogH - p.anchor_log_h.xyz, float3(0.05f));
        float  baseG    = (p.shadow_toe_params.x > 0.01f)
            ? p.shadow_toe_params.x
            : ((p.d_max.w > 0.5f) ? baseR.x : baseR.y);
        float3 relRead  = logH - p.anchor_log_h.xyz;

        float3 lin = float3(0.0f);
        float shDet = p.color_mat_row0.w;
        float hiDet = p.color_mat_row1.w;
        float expShiftLogH = p.shadow_toe_params.y;
        if (style == 1) {
            // Reference Exposure: fixed calibrated curve, black-point compensated to film base.
            float3 shifted = relRead + float3(expShiftLogH) + p.balance_and_grade.xyz;
            if (shDet > 1e-5f || hiDet > 1e-5f) {
                float at = dot(shifted, float3(0.25f, 0.65f, 0.10f));
                float hold = evalPrintDetailHold(at, 0.0f, baseG, -0.30103f * (baseG / kGradedBase),
                                                 -0.5948148f * (baseG / kGradedBase), shDet, hiDet);
                shifted -= float3(hold);
            }
            float baseScale = kRefBaseTarget / baseG;
            for (int c = 0; c < 3; ++c) {
                float r = shifted[c];
                if (isPrintHDR && r < 0.0f) {
                    float peakExt = exp2(clamp(p.display.hdr_headroom_stops, 0.0f, 5.0f)) * 2.0f;
                    float dMinHdr = -log(peakExt) * kInvLn10;
                    const float dMid = 0.7447274949f;
                    float roomD = max(dMid - dMinHdr, 0.35f);
                    float hiStops = (-r) / 0.3010299957f;
                    float specShift = clamp(p.display.hdr_specular_expand, -1.5f, 2.5f) * smoothstep(0.0f, 2.2f, hiStops);
                    float tExp = max((-r) + specShift * 0.3010299957f, 0.0f) * 2.20f;
                    float dHdr = clamp(dMid - roomD * stableGenPower(tExp / roomD, 4.0f), dMinHdr, 4.0f);
                    float hdrVal = max(exp(-dHdr * kLn10), 0.0f);
                    if (hdrMask < 0.9999f) {
                        float netD = digitalRefCurveNetDensity(kRefAnchor + r);
                        float sdrVal = max((exp(-netD * kLn10) - kRefFloor) / (1.0f - kRefFloor), 0.0f);
                        lin[c] = lerp(sdrVal, hdrVal, hdrMask);
                    } else {
                        lin[c] = hdrVal;
                    }
                } else {
                    if (r > 0.0f) {
                        r = digitalStretchShadows(r, baseG, baseScale);
                    }
                    float netD = digitalRefCurveNetDensity(kRefAnchor + r);
                    lin[c] = max((exp(-netD * kLn10) - kRefFloor) / (1.0f - kRefFloor), 0.0f);
                }
            }
        } else {
            // Graded Print (style == 2) & Auto Levels (style == 3): graded paper H&D curve (grade 0..5)
            // blended C1 across mid-grey into film-base shadows (or ScreenShadowToe for Auto Levels).
            float grade      = clamp(p.tone_controls.x, 0.0f, 5.0f);
            float scale      = kGradedBase / baseG;
            float3 levelled  = relRead * scale + float3(expShiftLogH) + p.balance_and_grade.xyz;
            if (shDet > 1e-5f || hiDet > 1e-5f) {
                float at = dot(levelled, float3(0.25f, 0.65f, 0.10f));
                float hold = evalPrintDetailHold(at, 0.0f, kGradedBase, -0.30103f, -0.5948148f, shDet, hiDet);
                levelled -= float3(hold);
            }
            bool useShadowToe = (style == 3) && (p.shadow_toe_params.w > 0.5f);
            float toeBlack = max(p.shadow_toe_params.z, 0.05f);
            for (int c = 0; c < 3; ++c) {
                float r   = levelled[c];
                float val = r / kGradedPerVal + 0.46f;
                float hi;
                if (isPrintHDR && r < 0.0f) {
                    float peakExt = exp2(clamp(p.display.hdr_headroom_stops, 0.0f, 5.0f)) * 2.0f;
                    float dMinHdr = -log(peakExt) * kInvLn10;
                    const float dMid = 0.7447274949f;
                    float roomD = max(dMid - dMinHdr, 0.35f);
                    float slopeD = 2.14f * exp(0.225f * (grade - 2.0f));
                    float hiStops = (-r) / 0.3010299957f;
                    float specShift = clamp(p.display.hdr_specular_expand, -1.5f, 2.5f) * smoothstep(0.0f, 2.2f, hiStops);
                    float tExp = max((-r) + specShift * 0.3010299957f, 0.0f) * slopeD;
                    float dHdr = clamp(dMid - roomD * stableGenPower(tExp / roomD, 4.0f), dMinHdr, 4.0f);
                    float hdrHi = max(exp(-dHdr * kLn10), 0.0f);
                    hi = (hdrMask < 0.9999f) ? lerp(digitalGradedTransmittance(val, grade), hdrHi, hdrMask) : hdrHi;
                } else {
                    hi = digitalGradedTransmittance(val, grade);
                }
                float sh  = 0.0f;
                if (useShadowToe) {
                    float gr = digitalGradedShadowRead(r, toeBlack, grade);
                    sh = sampleShadowToe64(gr, toeBlack, p.shadow_toe_table);
                } else {
                    float gr  = digitalGradedShadowRead(r, kGradedBase, grade);
                    float shR = digitalStretchShadows(gr, kGradedBase, kRefBaseTarget / kGradedBase);
                    float shD = digitalRefCurveNetDensity(kRefAnchor + shR);
                    sh = max((exp(-shD * kLn10) - kRefFloor) / (1.0f - kRefFloor), 0.0f);
                }
                float t   = clamp((r + 0.04f) / 0.08f, 0.0f, 1.0f);
                float b   = t * t * (3.0f - 2.0f * t);
                lin[c]    = hi * (1.0f - b) + sh * b;
            }
        }

        float3 rec2020 = float3(
            dot(p.color_mat_row0.xyz, lin),
            dot(p.color_mat_row1.xyz, lin),
            dot(p.color_mat_row2.xyz, lin)
        );
        if (p.d_max.w > 0.5f) {
            rec2020 = float3(rec2020.x);
        }
        return rec2020;
    }

    float signPol = (p.polarity == 0u) ? -1.0f : 1.0f;
    float invLog10_2 = 3.321928094887362f;
    float normGamma = max(p.anchor_log_h.w, 0.1f);
    float grade = max(p.tone_controls.x, 0.1f);
    float3 rawDelta = ((signPol * (logH - p.anchor_log_h.xyz) * invLog10_2) / normGamma) * grade;
    float3 shiftEV = float3(p.balance_and_grade.w) + p.balance_and_grade.xyz;

    float shDet = p.color_mat_row0.w;
    float hiDet = p.color_mat_row1.w;
    if (shDet > 1e-5f || hiDet > 1e-5f) {
        float at = -dot(rawDelta + shiftEV, float3(0.25f, 0.65f, 0.10f)) * 0.30103f;
        float hold = evalPrintDetailHold(at, 0.0f, 0.73f, -0.30103f, -0.70f, shDet, hiDet);
        rawDelta += float3(hold * invLog10_2);
    }

    float3 lin;
    if (p.polarity == 0u) {
        // Negative film-base black anchor: unexposed film base (d = 0) maps cleanly to 0.0
        // without shifting 18% mid-grey (rawDelta = 0 -> normRel = 1.0) or exposure linearity.
        float3 baseLogH = recvLut.Load(int4(0, 0, 0, 0)).xyz;
        float3 baseDelta = ((signPol * (baseLogH - p.anchor_log_h.xyz) * invLog10_2) / normGamma) * grade;
        float3 baseFrac = exp2(clamp(baseDelta, float3(-14.0f), float3(-0.5f)));
        float3 rel = exp2(clamp(rawDelta, float3(-14.0f), float3(14.0f)));
        float3 normRel = max(rel - baseFrac, float3(0.0f)) / max(float3(1.0f) - baseFrac, float3(0.25f));
        lin = 0.18f * normRel * exp2(clamp(shiftEV, float3(-14.0f), float3(14.0f)));
    } else {
        lin = 0.18f * exp2(clamp(rawDelta + shiftEV, float3(-14.0f), float3(14.0f)));
    }

    float3 rec2020 = float3(
        dot(p.color_mat_row0.xyz, lin),
        dot(p.color_mat_row1.xyz, lin),
        dot(p.color_mat_row2.xyz, lin)
    );
    rec2020 = max(rec2020, float3(0.0f));

    // Smooth C1 shoulder rolloff targeting peak white W = 2^target_headroom_stops (SDR=1.0, HDR>1.0).
    // When Print HDR Stage 2 is active, expand speculars smoothly and hand off to Stage 2 filmic shoulder.
    if (isPrintHDR) {
        float spec = clamp(p.display.hdr_specular_expand, -1.5f, 2.5f);
        if (abs(spec) > 1e-4f) {
            float lum = dot(rec2020, float3(0.2627002120f, 0.6779980715f, 0.0593017165f));
            if (lum > 0.18f) {
                rec2020 *= exp2(spec * smoothstep(0.0f, 2.2f, log2(lum / 0.18f)));
            }
        }
        float toe = clamp(p.tone_controls.z, 0.0f, 1.0f);
        for (int c = 0; c < 3; ++c) {
            float x = rec2020[c];
            if (toe > 1e-4f) {
                x = (x * x) / (x + toe * 0.015f);
            }
            rec2020[c] = max(x + p.tone_controls.w, 0.0f);
        }
    } else {
        float peakW = exp2(max(p.hdr_and_gh.x, 0.0f) * hdrMask);
        float knee = 0.5f * peakW;
        float roll = clamp(p.tone_controls.y, 0.0f, 1.0f);
        float shP = lerp(12.0f, 1.25f, roll);
        float span = max(peakW - knee, 1e-4f);
        for (int c = 0; c < 3; ++c) {
            float x = rec2020[c];
            if (x > knee) {
                float t = (x - knee) / span;
                float rolled = t / pow(1.0f + pow(t, shP), 1.0f / shP);
                x = knee + span * rolled;
            }
            float toe = clamp(p.tone_controls.z, 0.0f, 1.0f);
            if (toe > 1e-4f) {
                x = (x * x) / (x + toe * 0.015f);
            }
            x = max(x + p.tone_controls.w, 0.0f);
            rec2020[c] = x;
        }
    }

    if (p.d_max.w > 0.5f) {
        rec2020 = float3(rec2020.x);
    }
    return rec2020;
}

float3 lookupDigitalMissingSigma(float3 dFilm, DigitalOutputParams p)
{
    float3 u = clamp(dFilm / max(p.d_max.xyz, float3(1e-4f)), float3(0.0f), float3(1.0f)) * 15.0f;
    int3 i0 = min(int3(floor(u)), int3(14));
    float3 f = u - float3(i0);
    float vr = lerp(p.missing_var[i0.x].x, p.missing_var[i0.x + 1].x, f.x);
    float vg = lerp(p.missing_var[i0.y].y, p.missing_var[i0.y + 1].y, f.y);
    float vb = lerp(p.missing_var[i0.z].z, p.missing_var[i0.z + 1].z, f.z);
    return sqrt(max(float3(vr, vg, vb), float3(0.0f)));
}

float3 evaluateDigitalOutputLinear(float4 d, Texture3D<float4> recvLut, DigitalOutputParams p)
{
    if (p.hdr_and_gh.y < 0.5f) {
        return evaluateDigitalSinglePoint(d, recvLut, p);
    }
    if (p.d_max.w > 0.5f) {
        // 1D 3-point Gauss-Hermite for MonoSilver (weights 1/6, 4/6, 1/6 at d +/- sqrt(3)*sigma)
        float sig = lookupDigitalMissingSigma(float3(d.x), p).x;
        float s3 = 1.73205080757f * sig;
        float3 c0 = evaluateDigitalSinglePoint(float4(d.x, 0.0f, 0.0f, d.w), recvLut, p);
        float3 cp = evaluateDigitalSinglePoint(float4(d.x + s3, 0.0f, 0.0f, d.w), recvLut, p);
        float3 cm = evaluateDigitalSinglePoint(float4(d.x - s3, 0.0f, 0.0f, d.w), recvLut, p);
        return (4.0f * c0 + cp + cm) * (1.0f / 6.0f);
    }
    // Degree-3 6-point 3D Gauss-Hermite cubature along covariance Cholesky columns
    float3 sig = lookupDigitalMissingSigma(d.xyz, p);
    float rho = clamp(p.hdr_and_gh.z, 0.0f, 0.99f);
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

    return (
        evaluateDigitalSinglePoint(float4(d.xyz + col0, d.w), recvLut, p) +
        evaluateDigitalSinglePoint(float4(d.xyz - col0, d.w), recvLut, p) +
        evaluateDigitalSinglePoint(float4(d.xyz + col1, d.w), recvLut, p) +
        evaluateDigitalSinglePoint(float4(d.xyz - col1, d.w), recvLut, p) +
        evaluateDigitalSinglePoint(float4(d.xyz + col2, d.w), recvLut, p) +
        evaluateDigitalSinglePoint(float4(d.xyz - col2, d.w), recvLut, p)
    ) * (1.0f / 6.0f);
}
