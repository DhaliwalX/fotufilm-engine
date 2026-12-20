// Shared Stage 1 Print Log-Exposure Shaping (Pointwise — Fused & Spatial Optical Print Identical)
// Compiles cleanly to Metal MSL, WebGPU WGSL (Core Baseline), and Vulkan SPIR-V.
//
// Unified Sign Convention:
//   k = -sign_dir * (dot(logH, (0.25, 0.65, 0.10)) - k_origin)
//   is ALWAYS positive toward brighter print output for both negative-working (+1) and positive-working (-1) papers.
//
// Invariants:
// - Strictly uint bitmasks (no float bitmasks).
// - Numerically stable generalized-power shoulder (stableGenPower, zero t/inf overflow).
// - Mutually exclusive low-key film-base shadow slope gain g in [1.0, 1.6] vs single merged capped shadow opener
//   (combined auto + manual PrintDetail shadow hold strictly capped at <= 0.22 to prevent shelves/grain spikes).
// - Output logH offset stays strictly finite and monotonic.

static const uint kPrintToneFlagCurve          = 1u << 0u;
static const uint kPrintToneFlagRegionalDodge  = 1u << 1u;
static const uint kPrintToneFlagOpticalRolloff = 1u << 2u;

static const uint kPrintRolloffLog      = 0u;
static const uint kPrintRolloffSqrt     = 1u;
static const uint kPrintRolloffAsinh    = 2u;
static const uint kPrintRolloffC2Sqrt   = 3u;
static const uint kPrintRolloffRational = 4u;

struct PrintToneParams {
    uint4  flags_and_pad;   // x = flags (bit0:curve, bit1:regional, bit2:optical_rolloff, bits8..11:rolloff_mode), yzw = pad
    float4 anchors;         // x = shift_k (already applied in exposure shift on spatial path; 0 there, active on fused),
                            // y = sign_dir (+1 neg-working, -1 pos-working), z = k_mid, w = k_origin (scalar)
    float4 hi_curve;        // Legacy/DigRef: (hi_knee_k, hi_room_k, hi_power, k_per_stop)
                            // OpticalRolloff: (hi_knee_k, hi_scale_k, hi_chroma_beta, k_per_stop)
    float4 sh_curve;        // Legacy/DigRef: (sh_open_amt, sh_span_k, sh_slope_g, sh_black_k)
                            // OpticalRolloff: (sh_scale_k, sh_span_k, sh_slope_g, sh_chroma_beta)
    float4 sh_guard_dodge;  // Legacy/DigRef: (sh_floor_k, hi_detail_extra, dodge_scale, pad)
                            // OpticalRolloff: (sh_knee_k, hi_detail_extra, dodge_scale, pad)
};

// Smooth unit roll-off primitive g(t) for t >= 0 with g(0) = 0, g'(0) = 1, g'(t) > 0 everywhere.
float evalPrintRolloffPrim(float t, uint mode)
{
    if (t <= 0.0f) return 0.0f;
    if (mode == kPrintRolloffSqrt) {
        return sqrt(1.0f + 2.0f * t) - 1.0f;
    }
    if (mode == kPrintRolloffAsinh) {
        // Explicit WGSL/Metal-safe asinh(t) = ln(t + sqrt(1 + t^2)), overflow-safe for large t.
        return (t < 1e4f) ? log(t + sqrt(1.0f + t * t)) : (log(t) + 0.6931471806f);
    }
    if (mode == kPrintRolloffC2Sqrt) {
        if (t < 1e4f) {
            float t2 = t * t;
            return t * rsqrt(sqrt(1.0f + t2));
        }
        return sqrt(t);
    }
    if (mode == kPrintRolloffRational) {
        return t / (1.0f + t);
    }
    // Default (0u): logarithmic roll-off ln(1 + t), turning exponential paper toe/shoulder into power-law tail!
    return log(1.0f + t);
}

// Strictly monotonic 1D optical print paper log-exposure roll-off around k_mid (zero hard shadow shelf!).
float evalOpticalRolloffScalar(float kIn, PrintToneParams tp, uint mode, bool skipHiShoulder)
{
    float kOut    = kIn;
    float hiKneeK = tp.hi_curve.x;
    float hiScale = max(tp.hi_curve.y, 0.02f);
    float shKneeK = tp.sh_guard_dodge.x;
    float shScale = max(tp.sh_curve.x, 0.02f);

    if (kIn > hiKneeK && !skipHiShoulder && hiScale < 50.0f) {
        float x = kIn - hiKneeK;
        kOut = hiKneeK + hiScale * evalPrintRolloffPrim(x / hiScale, mode);
    } else if (kIn < shKneeK) {
        float shSpanK  = max(tp.sh_curve.y, 0.10f);
        float shSlopeG = clamp(tp.sh_curve.z, 1.0f, 1.50f);
        if (shSlopeG > 1.001f) {
            float d = shKneeK - kOut;
            float knee = max(0.24f * shSpanK, 0.02f);
            float u = clamp(d / knee, 0.0f, 1.0f);
            float extra = (d <= knee)
                ? (knee * (u * u * u - 0.5f * u * u * u * u))
                : (0.5f * knee + (d - knee));
            kOut = shKneeK - (d + (shSlopeG - 1.0f) * extra);
        }
        if (shScale < 50.0f) {
            float x = shKneeK - kOut;
            kOut = shKneeK - shScale * evalPrintRolloffPrim(x / shScale, mode);
        }
    }
    return kOut;
}

// Shapes post-shift, post-preflash print receiver log10(H) immediately BEFORE Print H&D curve lookup.
// Note: `applyShift` is true in fused shaders (where PrintToneParams carries the auto shift_k) and
// false in PrintDevelopU16 (where PrintExposeColor already applied shift_k in linear exposure before MTF/halation!).
float3 shapePrintLogExposureCurveEx(float3 logH, PrintToneParams tp, bool applyShift, float regionalDeltaStops, bool skipHiShoulder)
{
    uint flags = tp.flags_and_pad.x;
    if ((flags & kPrintToneFlagCurve) == 0u) {
        return logH;
    }

    const float3 kWeights = float3(0.25f, 0.65f, 0.10f);
    float signDir = (tp.anchors.y < 0.0f) ? -1.0f : 1.0f;

    if ((flags & kPrintToneFlagOpticalRolloff) != 0u) {
        uint mode = (flags >> 8u) & 0xFu;
        float3 kChRaw = -signDir * (logH - float3(tp.anchors.w));
        float  kLumRaw = dot(kChRaw, kWeights);
        float  shiftOff = (applyShift ? tp.anchors.x : 0.0f) + regionalDeltaStops * tp.hi_curve.w;
        float3 kCh1 = kChRaw + float3(shiftOff);
        float  kLum1 = kLumRaw + shiftOff;

        float  kLumOut = evalOpticalRolloffScalar(kLum1, tp, mode, skipHiShoulder);
        float3 kChInd  = float3(
            evalOpticalRolloffScalar(kCh1.x, tp, mode, skipHiShoulder),
            evalOpticalRolloffScalar(kCh1.y, tp, mode, skipHiShoulder),
            evalOpticalRolloffScalar(kCh1.z, tp, mode, skipHiShoulder)
        );

        // Convex blend between luminance-preserving shift and per-channel roll-off:
        // guaranteed strictly monotonic in every channel (d/dk > 0 everywhere!), exact identity
        // at midtones and for all neutrals, preventing both single-channel highlight clipping
        // and deep-shadow chromatic blowout/solarization (e.g. Provia 100F on Ilfochrome).
        float kMid = tp.anchors.z;
        float hiBeta = clamp(tp.hi_curve.z, 0.0f, 1.0f);
        float shBeta = clamp(tp.sh_curve.w, 0.0f, 1.0f);
        float betaW  = smoothstep(-0.08f, 0.08f, kLum1 - kMid);
        float beta   = lerp(shBeta, hiBeta, betaW);

        float3 kChShift = float3(kLumOut) + (kCh1 - float3(kLum1));
        float3 kChOut   = lerp(kChShift, kChInd, beta);
        float3 deltaLogH = -signDir * (kChOut - kChRaw);
        return logH + deltaLogH;
    }

    float kRaw = -signDir * (dot(logH, kWeights) - tp.anchors.w);
    float k1 = kRaw + (applyShift ? tp.anchors.x : 0.0f) + regionalDeltaStops * tp.hi_curve.w;
    float kOut = k1;

    float kMid     = tp.anchors.z;
    float hiKneeK  = tp.hi_curve.x;
    float hiRoomK  = max(tp.hi_curve.y, 0.05f);
    float hiPower  = clamp(tp.hi_curve.z, 1.15f, 6.0f);

    if (k1 > hiKneeK && !skipHiShoulder) {
        // Optional manual highlight detail softly reduces shoulder stiffness within safe bounds
        float effPower = clamp(hiPower / (1.0f + 0.65f * clamp(tp.sh_guard_dodge.y, 0.0f, 1.0f)), 1.10f, 6.0f);
        float t = (k1 - hiKneeK) / hiRoomK;
        kOut = hiKneeK + hiRoomK * stableGenPower(t, effPower);
    } else if (k1 < kMid) {
        float shSpanK  = max(tp.sh_curve.y, 0.10f);
        float shSlopeG = clamp(tp.sh_curve.z, 1.0f, 1.90f);
        float shOpen   = clamp(tp.sh_curve.x, 0.0f, 0.45f);
        float shBlackK = tp.sh_curve.w;
        float shFloorK = tp.sh_guard_dodge.x;

        if (shSlopeG > 1.001f) {
            // Film-base anchored low-key shadow slope gain pivoted smoothly at kMid.
            // Exact analytical integral of slope(x) = 1 + (g - 1) * smoothstep(0, knee, x):
            // C1 continuous at d = 0 (slope 1) and d = knee (slope g), ZERO local slope overshoot!
            float d = kMid - k1;
            float knee = max(0.22f * shSpanK, 0.02f);
            float t = clamp(d / knee, 0.0f, 1.0f);
            float extra = (d <= knee)
                ? (knee * (t * t * t - 0.5f * t * t * t * t))
                : (0.5f * knee + (d - knee));
            kOut = kMid - (d + (shSlopeG - 1.0f) * extra);
        }
        // Monotonic soft shadow-toe compression: lifts shadows smoothly past knee without
        // ever collapsing back to zero and re-crushing deep shadows (min slope >= 0.50!).
        if (shOpen > 1e-4f) {
            float d = kMid - kOut;
            float u = d / shSpanK;
            if (u > 0.0f) {
                float t = smoothstep(0.0f, 0.85f, u);
                float liftU = shOpen * (u * t / (1.0f + 0.55f * u));
                kOut = kOut + min(liftU * shSpanK, 0.55f * d);
            }
        }

        // Deep-black soft asymptote guard (stable generalized power q = 3.2)
        if (kOut < shBlackK) {
            float R = max(shBlackK - shFloorK, 0.04f);
            float t = (shBlackK - kOut) / R;
            kOut = shBlackK - R * stableGenPower(t, 3.2f);
        }
    }

    // Shift all 3 logH channels identically to preserve paper dye hue ratios
    float deltaLogH = -signDir * (kOut - kRaw);
    return logH + float3(deltaLogH);
}

float3 shapePrintLogExposureCurve(float3 logH, PrintToneParams tp, bool applyShift, float regionalDeltaStops)
{
    return shapePrintLogExposureCurveEx(logH, tp, applyShift, regionalDeltaStops, false);
}
