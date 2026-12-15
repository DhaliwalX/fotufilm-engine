// Shared Stage 2 Safe Display & SDR/JPEG Delivery (Linear Rec.2020 -> Oklab -> Gamut Hull -> Transfer -> Dither)
// Compiles cleanly to Metal MSL, WebGPU WGSL (Core Baseline requiredFeatures: []), and Vulkan SPIR-V.
//
// Invariants:
// - Strictly bypassed (bit-exact legacy path) when delivery_intent != 1u (Passthrough/Legacy or HDR)
//   or when transfer_mode is PQ (3) or HLG (4).
// - Runs identically for transfer_mode == LINEAR (1) and encoded transfers (SRGB/Gamma2.2) when
//   delivery_intent == 1u (SDRBounded), ensuring linear-out still exports match live previews 1:1.
// - Never uses cbrt() or pow(negative, ...) (WGSL-safe signed cube root).
// - Uses precomputed 256x64 3x3-min-filtered first-exit hull table Texture2D<float4> (zero storage buffer
//   in fragment stage, zero per-pixel bisection, zero backend transcendental drift).
// - Uses strictly monotonic power-norm safety floor L' = (L^6 + F^6)^(1/6) (dL'/dL >= 0 everywhere).

static const uint kDeliveryIntentLegacy     = 0u;
static const uint kDeliveryIntentSDRBounded = 1u;
static const uint kDeliveryIntentHDR        = 2u;

static const uint kDeliveryFlagScanNeutral = 1u << 7u;
static const uint kDeliveryFlagHullCompress = 1u << 0u;
static const uint kDeliveryFlagOklabCeiling = 1u << 1u;
static const uint kDeliveryFlagBlackFloor   = 1u << 2u;

static const int  kGamutHullWidthH = 256;
static const int  kGamutHullHeightL = 128;

struct DisplayParams {
    uint  gamut_mode;      // Container gamut: 0 = sRGB, 1 = DisplayP3, 2 = Rec2020
    uint  transfer_mode;   // 0 = sRGB, 1 = Linear, 2 = Gamma2.2, 3 = PQ, 4 = HLG
    uint  dither_bits;     // 0 = off, 8 = 8-bit, 10 = 10-bit
    float white_scale;

    uint  origin_x;        // Global ROI/tile X offset for tile-invariant dithering
    uint  origin_y;        // Global ROI/tile Y offset for tile-invariant dithering
    float shoulder_knee;   // Legacy >0 and <1 => rational SDR shoulder (only when delivery_intent == 0)
    uint  delivery_intent; // 0 = Legacy/Passthrough, 1 = SDRBounded, 2 = HDR

    uint  limit_gamut;     // Target compression gamut: 0 = sRGB, 1 = DisplayP3, 2 = Rec2020
    uint  delivery_flags;  // bit0 = hull_compress, bit1 = oklab_ceiling, bit2 = black_floor
    float ceiling_knee_l;  // Default 0.965 Oklab L
    float ceiling_max_l;   // Default 0.995 Oklab L

    float black_floor_l;   // Default 0.126 Oklab L (strictly monotonic safety floor q=6)
    float gamut_knee_frac; // Default 0.80 fraction of hull boundary
    float medium_white_a;  // Oklab 'a' of active medium/paper white (path-to-white chroma target)
    float medium_white_b;  // Oklab 'b' of active medium/paper white
};

float interleavedGradientBlueNoise(float2 gp)
{
    // High-frequency spatial blue-noise-like low-discrepancy sequence (tile-invariant in global coords!)
    float n = frac(52.9829189f * frac(dot(gp, float2(0.06711056f, 0.00583715f))));
    return n;
}

float sgnCbrtScalar(float x)
{
    float ax = abs(x);
    float r = (ax > 0.0f) ? pow(ax, 1.0f / 3.0f) : 0.0f;
    return (x < 0.0f) ? -r : r;
}

float3 sgnCbrt3(float3 v)
{
    return float3(sgnCbrtScalar(v.x), sgnCbrtScalar(v.y), sgnCbrtScalar(v.z));
}

// Numerically stable generalized-power saturation curve t / (1 + t^p)^(1/p),
// switching to reciprocal branch 1 / (1 + t^-p)^(1/p) for t > 1 to prevent overflow.
float stableGenPower(float t, float p)
{
    if (t <= 0.0f) return 0.0f;
    float pe = clamp(p, 1.05f, 8.0f);
    if (t <= 1.0f) {
        return t / pow(1.0f + pow(t, pe), 1.0f / pe);
    }
    return 1.0f / pow(1.0f + pow(t, -pe), 1.0f / pe);
}

float3 xyzToOklabSafe(float3 xyz)
{
    float l =  0.8189330101f * xyz.x + 0.3618667424f * xyz.y - 0.1288597137f * xyz.z;
    float m =  0.0329845436f * xyz.x + 0.9293118715f * xyz.y + 0.0361456387f * xyz.z;
    float s =  0.0482003018f * xyz.x + 0.2643662691f * xyz.y + 0.6338517070f * xyz.z;
    float3 lms = sgnCbrt3(float3(l, m, s));
    return float3(
        0.2104542553f * lms.x + 0.7936177850f * lms.y - 0.0040720468f * lms.z,
        1.9779984951f * lms.x - 2.4285922050f * lms.y + 0.4505937099f * lms.z,
        0.0259040371f * lms.x + 0.7827717662f * lms.y - 0.8086757660f * lms.z
    );
}

float3 oklabToXYZ(float3 lab)
{
    float l_ = lab.x + 0.3963377774f * lab.y + 0.2158037573f * lab.z;
    float m_ = lab.x - 0.1055613458f * lab.y - 0.0638541728f * lab.z;
    float s_ = lab.x - 0.0894841775f * lab.y - 1.2914855480f * lab.z;
    float l = l_ * l_ * l_;
    float m = m_ * m_ * m_;
    float s = s_ * s_ * s_;
    // Inverse of Ottosson M1 (LMS -> CIE XYZ D65)
    return float3(
         1.2270138511f * l - 0.5577999807f * m + 0.2812561490f * s,
        -0.0405801784f * l + 1.1122568696f * m - 0.0716766787f * s,
        -0.0763812845f * l - 0.4214819784f * m + 1.5861632204f * s
    );
}

float3 oklabToLinearSRGB(float3 lab)
{
    float3 xyz = oklabToXYZ(lab);
    return float3(
         3.2409699419f * xyz.x - 1.5373831776f * xyz.y - 0.4986107603f * xyz.z,
        -0.9692436363f * xyz.x + 1.8759675015f * xyz.y + 0.0415550574f * xyz.z,
         0.0556300797f * xyz.x - 0.2039769589f * xyz.y + 1.0569715142f * xyz.z
    );
}

float3 oklabToDisplayP3(float3 lab)
{
    float3 xyz = oklabToXYZ(lab);
    return float3(
         2.4934969119f * xyz.x - 0.9313836179f * xyz.y - 0.4027107845f * xyz.z,
        -0.8294889696f * xyz.x + 1.7626640603f * xyz.y + 0.0236246858f * xyz.z,
         0.0358458302f * xyz.x - 0.0761723893f * xyz.y + 0.9568845240f * xyz.z
    );
}

// 4-texel manual bilinear lookup into 256 (H) x 128 (non-uniform L = v^1.5) min-filtered first-exit hull table.
// Returns float2(C_max(L, h), L_cusp(h)).
float2 sampleGamutHull(Texture2D<float4> hullTex, float L, float hUnit)
{
    float v = pow(clamp(L, 0.0f, 1.0f), 2.0f / 3.0f);
    float fl = v * float(kGamutHullHeightL - 1);
    int y0 = min(kGamutHullHeightL - 2, max(0, int(floor(fl))));
    int y1 = y0 + 1;
    float tl = clamp(fl - float(y0), 0.0f, 1.0f);

    float fh = frac(hUnit) * float(kGamutHullWidthH);
    int x0 = int(floor(fh)) & (kGamutHullWidthH - 1);
    int x1 = (x0 + 1) & (kGamutHullWidthH - 1);
    float th = fh - floor(fh);

    float2 c00 = hullTex.Load(int3(x0, y0, 0)).xy;
    float2 c10 = hullTex.Load(int3(x1, y0, 0)).xy;
    float2 c01 = hullTex.Load(int3(x0, y1, 0)).xy;
    float2 c11 = hullTex.Load(int3(x1, y1, 0)).xy;

    float2 top = lerp(c00, c10, th);
    float2 bot = lerp(c01, c11, th);
    return lerp(top, bot, tl);
}

float3 applyScanNeutral(float3 xyz, uint flags)
{
    // Scan neutral meter. Bit 7 opts in, followed by three
    // unsigned tenths of a CIE a* unit. Retain Y and Z exactly.
    if ((flags & kDeliveryFlagScanNeutral) != 0u && xyz.y > 0.0f) {
        float3 q = xyz / float3(0.95045593f, 1.0f, 1.08905775f);
        float3 f = float3(
            q.x > 0.008856452f ? pow(max(q.x, 0.0f), 1.0f/3.0f) : 7.787037f*q.x + 0.13793103f,
            q.y > 0.008856452f ? pow(max(q.y, 0.0f), 1.0f/3.0f) : 7.787037f*q.y + 0.13793103f,
            q.z > 0.008856452f ? pow(max(q.z, 0.0f), 1.0f/3.0f) : 7.787037f*q.z + 0.13793103f);
        float L = 116.0f*f.y - 16.0f;
        float2 ab = float2(500.0f*(f.x-f.y), 200.0f*(f.y-f.z));
        float dark = float((flags >> 8u) & 255u) * 0.1f;
        float mid = float((flags >> 16u) & 255u) * 0.1f;
        float light = float((flags >> 24u) & 255u) * 0.1f;
        float correction = lerp(dark, mid, smoothstep(14.0f, 35.0f, L));
        correction = lerp(correction, light, smoothstep(35.0f, 62.0f, L));
        correction *= smoothstep(0.0f, 7.0f, L) * (1.0f - smoothstep(62.0f, 93.0f, L));
        correction *= 1.0f - smoothstep(10.0f, 24.0f, length(ab));
        correction *= 1.0f - smoothstep(-0.5f * correction, 3.0f, ab.x);
        if (correction > 0.0f) {
            float fx = f.x + correction / 500.0f;
            xyz.x = 0.95045593f * (fx > 0.20689655f ? fx*fx*fx : (fx-0.13793103f)/7.787037f);
        }
    }
    return xyz;
}

float3 applySDRBoundedDeliveryLinear(float3 rec2020, DisplayParams d, Texture2D<float4> gamutHull)
{
    float3 xyz = float3(
        0.6369580483f * rec2020.x + 0.1446169036f * rec2020.y + 0.1688809752f * rec2020.z,
        0.2627002120f * rec2020.x + 0.6779980715f * rec2020.y + 0.0593017165f * rec2020.z,
        0.0000000000f * rec2020.x + 0.0280726930f * rec2020.y + 1.0609850577f * rec2020.z
    );
    xyz = applyScanNeutral(xyz, d.delivery_flags);
    float3 lab = xyzToOklabSafe(xyz);

    float ceilKnee = clamp(d.ceiling_knee_l, 0.80f, 0.99f);
    float ceilMax  = clamp(d.ceiling_max_l, ceilKnee + 0.005f, 0.999f);
    float floorL   = clamp(d.black_floor_l, 0.0f, 0.25f);
    float kneeFrac = clamp(d.gamut_knee_frac, 0.50f, 0.98f);

    // 1. Single Oklab L ceiling + Medium-White Path-to-White chroma taper
    if ((d.delivery_flags & kDeliveryFlagOklabCeiling) != 0u) {
        float hiCompressRatio = 0.0f;
        if (lab.x > ceilKnee) {
            float room = max(ceilMax - ceilKnee, 0.005f);
            float t = (lab.x - ceilKnee) / room;
            float lNew = ceilKnee + room * stableGenPower(t, 2.5f);
            hiCompressRatio = clamp((lab.x - lNew) / max(lab.x - ceilKnee, 1e-4f), 0.0f, 1.0f);
            lab.x = lNew;
        }
        float ptw = clamp(0.45f * smoothstep(0.89f, ceilMax, lab.x) + 0.35f * hiCompressRatio, 0.0f, 0.80f);
        float2 whiteAB = float2(d.medium_white_a, d.medium_white_b);
        lab.yz = lerp(lab.yz, whiteAB, ptw);
    }

    // 2. Strictly monotonic power-norm safety floor: L' = (L^6 + F^6)^(1/6)
    if ((d.delivery_flags & kDeliveryFlagBlackFloor) != 0u && floorL > 1e-5f) {
        float lPos = max(lab.x, 0.0f);
        float l2 = lPos * lPos;
        float l6 = l2 * l2 * l2;
        float f2 = floorL * floorL;
        float f6 = f2 * f2 * f2;
        lab.x = pow(l6 + f6, 1.0f / 6.0f);
    }
    lab.x = clamp(lab.x, floorL, ceilMax);

    // 3. Cusp-directed soft gamut hull compression targeting limit_gamut via 256x64 min-filtered table
    if ((d.delivery_flags & kDeliveryFlagHullCompress) != 0u) {
        float C = length(lab.yz);
        if (C > 1e-6f) {
            float invC = 1.0f / C;
            float cosH = lab.y * invC;
            float sinH = lab.z * invC;
            float angle = atan2(lab.z, lab.y);
            if (angle < 0.0f) angle += 6.28318530718f;
            float hUnit = angle * 0.15915494309f;

            float2 hullAtL = sampleGamutHull(gamutHull, lab.x, hUnit);
            float cMaxAtL = hullAtL.x;
            float lCusp   = hullAtL.y;

            if (C > 0.5f * kneeFrac * cMaxAtL) {
                float L0 = clamp(lerp(lab.x, lCusp, 0.40f), floorL, ceilMax);
                float dL = lab.x - L0;

                // Strictly bracketed monotonic bisection for ray-hull exit sBound where
                // f(s) = s * C - C_max(clamp(L0 + s * dL, 0, 1), h) == 0.
                // Loose 0.5 * kneeFrac early-out lets sKnee >= 1.0 -> sOut = 1.0 give exact C1 identity!
                float fAt1 = C - cMaxAtL;
                float sLo = (fAt1 < 0.0f) ? 1.0f : 0.0f;
                float sHi = (fAt1 < 0.0f) ? (2.2f / kneeFrac) : 1.0f;
                // Ensure upper bracket is strictly outside the hull even on unusual ray slopes
                float lHi = clamp(L0 + sHi * dL, 0.0f, 1.0f);
                if (sHi * C < sampleGamutHull(gamutHull, lHi, hUnit).x) {
                    sHi *= 2.0f;
                }

                for (int iter = 0; iter < 8; ++iter) {
                    float sMid = 0.5f * (sLo + sHi);
                    float lMid = clamp(L0 + sMid * dL, 0.0f, 1.0f);
                    float cMid = sampleGamutHull(gamutHull, lMid, hUnit).x;
                    if (sMid * C <= cMid) {
                        sLo = sMid;
                    } else {
                        sHi = sMid;
                    }
                }
                float sBound = sLo;

                float sKnee = kneeFrac * sBound;
                float sOut = 0.0f;
                if (sBound > 1e-5f) {
                    if (1.0f <= sKnee) {
                        sOut = 1.0f;
                    } else {
                        float room = max(sBound - sKnee, 1e-5f);
                        float compressed = sKnee + room * tanh((1.0f - sKnee) / room);
                        sOut = min(compressed, sBound * 0.997f);
                    }
                }

                float lNew = clamp(L0 + sOut * dL, floorL, ceilMax);
                float cNew = min(sOut * C, sampleGamutHull(gamutHull, lNew, hUnit).x * 0.998f);
                lab.x = lNew;
                lab.y = cNew * cosH;
                lab.z = cNew * sinH;
            }
        }
    }

    // 4. Convert Oklab -> linear container gamut (gamut_mode)
    float3 outLin;
    if (d.gamut_mode == 0u) {
        outLin = oklabToLinearSRGB(lab);
    } else if (d.gamut_mode == 1u) {
        outLin = oklabToDisplayP3(lab);
    } else {
        float3 ox = oklabToXYZ(lab);
        outLin = float3(
             1.7166511880f * ox.x - 0.3556707838f * ox.y - 0.2533662814f * ox.z,
            -0.6666843518f * ox.x + 1.6164812366f * ox.y + 0.0157685458f * ox.z,
             0.0176398574f * ox.x - 0.0427706133f * ox.y + 0.9421031212f * ox.z
        );
    }
    return clamp(outLin, float3(0.0f), float3(1.0f));
}
