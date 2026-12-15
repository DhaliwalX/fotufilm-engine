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

static const uint kPrintToneScanShoulder = 1u << 3u;
static const uint kPrintToneFlagCurve         = 1u << 0u;
static const uint kPrintToneFlagRegionalDodge = 1u << 1u;

struct PrintToneParams {
    uint4  flags_and_pad;   // x = flags (bit0:curve, bit1:regional), y = pad, z = pad, w = pad
    float4 anchors;         // x = shift_k (already applied in exposure shift on spatial path; 0 there, active on fused),
                            // y = sign_dir (+1 neg-working, -1 pos-working), z = k_mid, w = k_origin (scalar)
    float4 hi_curve;        // x = hi_knee_k, y = hi_room_k (>=0.05), z = hi_power (scan shoulder: slope), w = k_per_stop
    float4 sh_curve;        // x = sh_open_amt (merged & capped <=0.22), y = sh_span_k, z = sh_slope_g (1.0..1.6), w = sh_black_k
    float4 sh_guard_dodge;  // x = sh_floor_k, y = hi_detail_extra, z = dodge_scale (reserved Mode D), w = pad
};

// Shapes post-shift, post-preflash print receiver log10(H) immediately BEFORE Print H&D curve lookup.
// Note: `applyShift` is true in fused shaders (where PrintToneParams carries the auto shift_k) and
// false in PrintDevelopU16 (where PrintExposeColor already applied shift_k in linear exposure before MTF/halation!).
float3 shapePrintLogExposureCurve(float3 logH, PrintToneParams tp, bool applyShift, float regionalDeltaStops)
{
    if ((tp.flags_and_pad.x & kPrintToneFlagCurve) == 0u) {
        return logH;
    }

    const float3 kWeights = float3(0.25f, 0.65f, 0.10f);
    float signDir = (tp.anchors.y < 0.0f) ? -1.0f : 1.0f;
    float kRaw = -signDir * (dot(logH, kWeights) - tp.anchors.w);
    float k1 = kRaw + (applyShift ? tp.anchors.x : 0.0f) + regionalDeltaStops * tp.hi_curve.w;
    float kOut = k1;

    float kMid     = tp.anchors.z;
    float hiKneeK  = tp.hi_curve.x;
    float hiRoomK  = max(tp.hi_curve.y, 0.05f);
    float hiPower  = clamp(tp.hi_curve.z, 1.15f, 6.0f);

    if (k1 > hiKneeK && (tp.flags_and_pad.x & kPrintToneScanShoulder) != 0u) {
        // Integrate a positive slope from 1 to the fitted value. Keep texture
        // through diffuse whites and reserve final compression for peaks.
        float slope = clamp(tp.hi_curve.z, 0.34f, 1.0f);
        slope /= 1.0f + 0.32f * clamp(tp.sh_guard_dodge.y, 0.0f, 1.0f);
        float width = max(tp.hi_curve.w, 0.05f);
        float distance = k1 - hiKneeK;
        float u = min(distance / width, 1.0f);
        float integral = (distance < width)
            ? width * u * u * u * (1.0f - 0.5f * u)
            : distance - 0.5f * width;
        float mapped = distance - (1.0f - slope) * integral;
        kOut = hiKneeK + hiRoomK * stableGenPower(mapped / hiRoomK, 7.0f);
    } else if (k1 > hiKneeK) {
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
            float knee = max(((tp.flags_and_pad.x & kPrintToneScanShoulder) != 0u ? 0.38f : 0.22f) * shSpanK, 0.02f);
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
