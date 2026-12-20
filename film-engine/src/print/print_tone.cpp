#include "film/print/print_tone.hpp"

#include <algorithm>
#include <cmath>
#include <vector>

namespace film::print {

namespace {

inline float clampf(float x, float lo, float hi) noexcept {
    return std::min(std::max(x, lo), hi);
}

// Reversing-safe smoothstep (handles both e0 < e1 and e0 > e1 cleanly!)
inline float smoothStep(float e0, float e1, float x) noexcept {
    if (std::abs(e1 - e0) < 1e-6f) return (x >= e1) ? 1.0f : 0.0f;
    const float t = clampf((x - e0) / (e1 - e0), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

inline float sgnCbrt(float x) noexcept {
    if (x == 0.0f) return 0.0f;
    return (x < 0.0f ? -1.0f : 1.0f) * std::pow(std::abs(x), 1.0f / 3.0f);
}

inline std::array<float, 3> xyzToOklab(const std::array<float, 3>& xyz) noexcept {
    const float l =  0.8189330101f * xyz[0] + 0.3618667424f * xyz[1] - 0.1288597137f * xyz[2];
    const float m =  0.0329845436f * xyz[0] + 0.9293118715f * xyz[1] + 0.0361456387f * xyz[2];
    const float s =  0.0482003018f * xyz[0] + 0.2643662691f * xyz[1] + 0.6338517070f * xyz[2];
    const float l_ = sgnCbrt(l);
    const float m_ = sgnCbrt(m);
    const float s_ = sgnCbrt(s);
    return {
        0.2104542553f * l_ + 0.7936177850f * m_ - 0.0040720468f * s_,
        1.9779984951f * l_ - 2.4285922050f * m_ + 0.4505937099f * s_,
        0.0259040371f * l_ + 0.7827717662f * m_ - 0.8086757660f * s_
    };
}

struct WeightedVal {
    float val;
    float wt;
};

float weightedPercentileSorted(const std::vector<WeightedVal>& items, double total, float q) noexcept {
    if (items.empty()) return 0.0f;
    if (total <= 1e-12) return items[items.size() / 2].val;
    const double target = static_cast<double>(clampf(q, 0.0f, 1.0f)) * total;
    double acc = 0.0;
    for (const auto& it : items) {
        acc += static_cast<double>(it.wt);
        if (acc >= target) return it.val;
    }
    return items.back().val;
}

float weightedTrimmedMeanSorted(const std::vector<WeightedVal>& items, double total, float qLo, float qHi) noexcept {
    if (items.empty() || total <= 1e-12) return 0.0f;
    const double wLo = static_cast<double>(clampf(qLo, 0.0f, 1.0f)) * total;
    const double wHi = static_cast<double>(clampf(qHi, 0.0f, 1.0f)) * total;
    double acc = 0.0;
    double num = 0.0;
    double den = 0.0;
    for (const auto& it : items) {
        const double next = acc + static_cast<double>(it.wt);
        const double ovLo = std::max(acc, wLo);
        const double ovHi = std::min(next, wHi);
        if (ovHi > ovLo) {
            const double w = ovHi - ovLo;
            num += static_cast<double>(it.val) * w;
            den += w;
        }
        acc = next;
    }
    return (den > 1e-12) ? static_cast<float>(num / den) : items[items.size() / 2].val;
}

// Solves s > 0 such that s * g(x_ref / s) = y_ref. Returns 100.0f (identity) if y_ref >= 0.995 * x_ref.
float solveOpticalRolloffScale(PrintRolloffMode mode, float x_ref, float y_ref) noexcept {
    if (!(x_ref > 1e-4f) || !(y_ref > 1e-4f) || y_ref >= x_ref * 0.995f) {
        return 100.0f;
    }
    double lo = 1e-4;
    double hi = std::max(static_cast<double>(x_ref) * 4.0, 1.0);
    auto evalAt = [&](double s) noexcept -> double {
        const double t = static_cast<double>(x_ref) / s;
        switch (mode) {
            case PrintRolloffMode::Sqrt:
                return s * (std::sqrt(1.0 + 2.0 * t) - 1.0);
            case PrintRolloffMode::Asinh:
                return s * std::asinh(t);
            case PrintRolloffMode::C2Sqrt:
                return s * (t / std::sqrt(std::sqrt(1.0 + t * t)));
            case PrintRolloffMode::Rational:
                return s * (t / (1.0 + t));
            case PrintRolloffMode::Log:
            default:
                return s * std::log1p(t);
        }
    };
    while (evalAt(hi) < static_cast<double>(y_ref) && hi < 48.0) {
        hi *= 2.0;
    }
    if (evalAt(hi) < static_cast<double>(y_ref)) {
        return 100.0f;
    }
    for (int it = 0; it < 48; ++it) {
        const double mid = 0.5 * (lo + hi);
        if (evalAt(mid) < static_cast<double>(y_ref)) lo = mid;
        else hi = mid;
    }
    return clampf(static_cast<float>(0.5 * (lo + hi)), 0.025f, 45.0f);
}

} // namespace

PaperCalibration PaperCalibration::fromProbe256(std::span<const graph::Float4> probe256,
                                                float k_origin,
                                                float sign_dir,
                                                float logh_min,
                                                float logh_max,
                                                float viewing_flare) noexcept
{
    PaperCalibration cal{};
    if (probe256.size() < 2) return cal;

    cal.sign_dir = (sign_dir < 0.0f) ? -1.0f : 1.0f;
    cal.k_origin = k_origin;
    cal.logh_min = logh_min;
    cal.logh_max = logh_max;
    const float fl = clampf(viewing_flare, 0.0f, 0.25f);

    // Probe supplies pre-flare XYZ (matching print_media.slang where BPC runs BEFORE viewing_flare!).
    // Use pre-flare XYZ for BPC anchors, and post-flare Y for k_mid/k_white/k_black anchors.
    const size_t n = probe256.size();
    std::vector<std::pair<float, float>> ky;
    ky.reserve(n);
    std::array<float, 3> maxWhiteXYZ{0.95045593f, 1.0f, 1.08905775f};
    std::array<float, 3> minBlackXYZ{0.002f, 0.002f, 0.002f};
    float yMaxPre = -1.0f;
    float yMinPre = 1e9f;
    float yMaxPost = -1.0f;
    float yMinPost = 1e9f;

    for (size_t i = 0; i < n; ++i) {
        const auto& s = probe256[i];
        const float k = -cal.sign_dir * (s.w - k_origin);
        const float yPre  = std::max(s.y, 0.0f);
        const float yPost = (fl > 0.0f) ? (yPre * (1.0f - fl) + fl) : yPre;
        ky.emplace_back(k, yPost);
        if (yPre > yMaxPre) {
            yMaxPre = yPre;
            maxWhiteXYZ = {std::max(s.x, 0.0f), yPre, std::max(s.z, 0.0f)};
        }
        if (yPre < yMinPre) {
            yMinPre = yPre;
            minBlackXYZ = {std::max(s.x, 0.0f), yPre, std::max(s.z, 0.0f)};
        }
        yMaxPost = std::max(yMaxPost, yPost);
        yMinPost = std::min(yMinPost, yPost);
    }
    std::sort(ky.begin(), ky.end(), [](const auto& a, const auto& b) { return a.first < b.first; });

    cal.white_xyz = maxWhiteXYZ;
    cal.black_xyz = minBlackXYZ;
    // Medium white Oklab chromaticity reflects post-flare displayed white
    const std::array<float, 3> dispWhiteXYZ = (fl > 0.0f)
        ? std::array<float, 3>{
              maxWhiteXYZ[0] * (1.0f - fl) + 0.95045593f * fl,
              maxWhiteXYZ[1] * (1.0f - fl) + 1.00000000f * fl,
              maxWhiteXYZ[2] * (1.0f - fl) + 1.08905775f * fl}
        : maxWhiteXYZ;
    const auto wLab = xyzToOklab(dispWhiteXYZ);
    cal.white_oklab_ab = {wLab[1], wLab[2]};

    auto solveKForY = [&](float targetY) noexcept -> float {
        for (size_t i = 1; i < ky.size(); ++i) {
            const float y0 = ky[i - 1].second;
            const float y1 = ky[i].second;
            if ((y0 <= targetY && y1 >= targetY) || (y0 >= targetY && y1 <= targetY)) {
                const float dy = y1 - y0;
                const float t = (std::abs(dy) > 1e-7f) ? clampf((targetY - y0) / dy, 0.0f, 1.0f) : 0.5f;
                return ky[i - 1].first + t * (ky[i].first - ky[i - 1].first);
            }
        }
        return (targetY <= ky.front().second) ? ky.front().first : ky.back().first;
    };

    const float ySpan = std::max(yMaxPost - yMinPost, 0.05f);
    cal.k_mid     = solveKForY(clampf(0.18f, yMinPost + 0.05f * ySpan, yMaxPost * 0.50f));
    cal.k_hi_knee = solveKForY(std::min(0.38f, yMinPost + 0.52f * ySpan));
    // Anchor k_hi_ref at ~90.5% of paper white (L* ~ 96.2) for smooth unclipped highlight roll-off,
    // and k_white at ~94.5% of paper white (L* ~ 97.8) for full latitude reporting.
    cal.k_hi_ref  = solveKForY(yMinPost + 0.905f * ySpan);
    cal.k_white   = solveKForY(yMinPost + 0.945f * ySpan);
    cal.k_sh_knee = solveKForY(std::max(0.085f, yMinPost + 0.05f * ySpan));
    // Anchor k_sh_z2 at Zone II (~0.75% above paper Dmax, L* ~ 7-9 post-BPC) so shadow roll-off
    // stays active on every steep/medium paper and sculpts Zone I-III with velvet blacks.
    cal.k_sh_z2   = solveKForY(yMinPost + 0.0075f * ySpan);
    cal.k_black   = solveKForY(yMinPost + 0.0020f * ySpan);
    cal.k_per_stop = std::max((cal.k_hi_knee - cal.k_sh_knee) * 0.5f, 0.05f);

    // Ensure all anchors stay strictly monotonic and inside the probe's [logh_min, logh_max] domain.
    const float kLoBound = ky.front().first + 0.02f;
    const float kHiBound = ky.back().first  - 0.02f;
    cal.k_sh_z2  = clampf(cal.k_sh_z2,  kLoBound, cal.k_sh_knee - 0.02f);
    cal.k_black  = clampf(cal.k_black,  kLoBound, std::min(cal.k_sh_z2, cal.k_mid - 0.10f));
    if (cal.k_black >= cal.k_sh_knee) {
        cal.k_black = std::min(cal.k_sh_knee - 0.02f, cal.k_mid - 0.10f);
    }
    cal.k_hi_ref = clampf(cal.k_hi_ref, cal.k_hi_knee + 0.03f, kHiBound);
    cal.k_white  = clampf(cal.k_white,  std::max(cal.k_hi_knee + 0.05f, cal.k_hi_ref), kHiBound);
    cal.valid    = (yMaxPost > yMinPost + 0.02f);
    return cal;
}

graph::ViewingBpcParamsGPU PaperCalibration::buildViewingBpc(int32_t bpc_mode,
                                                             float surface_reflectance,
                                                             bool is_reflection_paper) const noexcept
{
    graph::ViewingBpcParamsGPU out{};
    if (!valid || bpc_mode == 0) {
        return out; // strength == 0 => exact identity
    }
    // Auto mode (-1): active on reflection papers (smoothly attenuated by physical surface glare),
    // inactive on transmission cinema release prints unless explicitly forced (bpc_mode == 1).
    if (bpc_mode < 0 && !is_reflection_paper) {
        return out;
    }

    const float glareFrac = std::max(surface_reflectance, 0.0f);
    const std::array<float, 3> d65{0.95045593f, 1.0f, 1.08905775f};
    const std::array<float, 3> glare{d65[0] * glareFrac, d65[1] * glareFrac, d65[2] * glareFrac};

    std::array<float, 3> wBody{};
    std::array<float, 3> kS{};
    for (int c = 0; c < 3; ++c) {
        wBody[c] = std::max(white_xyz[c] - glare[c], 0.05f);
        kS[c]    = std::max(black_xyz[c] - glare[c], 1e-6f);
    }
    const float yKs = std::max(kS[1], 1e-6f);
    // Velvety darkroom black target (L* ~ 2.9, sRGB ~ 10) instead of pitch-black crush (0.0020)
    // so papers like Endura Premier retain smooth Zone I-II shadow detail!
    constexpr float kTargetBlackY = 0.0032f;
    const float effTargetY = std::min(kTargetBlackY, yKs);
    const float kRatio = effTargetY / yKs;

    std::array<float, 3> scale{};
    for (int c = 0; c < 3; ++c) {
        const float kDc = kS[c] * kRatio;
        scale[c] = (wBody[c] - kDc) / std::max(wBody[c] - kS[c], 1e-4f);
    }

    // Smooth surface attenuation: glossy/clean (0..0.004) -> 1.0, lustre (~0.010) -> ~0.6, matte (>=0.022) -> 0.0
    const float surfStr = (bpc_mode == 1) ? 1.0f : smoothStep(0.022f, 0.003f, glareFrac);
    // Smooth need ramp based on dye-body black elevation above kTargetBlackY (zero hard 0.0025 cliff!)
    const float needStr = smoothStep(kTargetBlackY * 1.05f, kTargetBlackY * 2.2f, yKs);
    const float strength = clampf(surfStr * needStr, 0.0f, 1.0f);

    out.white_xyz_and_strength[0] = wBody[0];
    out.white_xyz_and_strength[1] = wBody[1];
    out.white_xyz_and_strength[2] = wBody[2];
    out.white_xyz_and_strength[3] = strength;
    out.scale_xyz_and_pad[0]      = scale[0];
    out.scale_xyz_and_pad[1]      = scale[1];
    out.scale_xyz_and_pad[2]      = scale[2];
    out.scale_xyz_and_pad[3]      = 0.0f;
    out.glare_xyz_and_pad[0]      = glare[0];
    out.glare_xyz_and_pad[1]      = glare[1];
    out.glare_xyz_and_pad[2]      = glare[2];
    out.glare_xyz_and_pad[3]      = 0.0f;
    return out;
}

PrintToneSceneMetrics PrintToneSolver::extractMetricsFromGrid(std::span<const graph::Float4> grid_and_base,
                                                              uint32_t grid_w,
                                                              uint32_t grid_h,
                                                              const PaperCalibration& cal,
                                                              bool is_scan,
                                                              bool explicit_meter_rect) noexcept
{
    PrintToneSceneMetrics out{};
    const size_t nCells = static_cast<size_t>(grid_w) * static_cast<size_t>(grid_h);
    if (!cal.valid || grid_w < 2 || grid_h < 2 || grid_and_base.size() < nCells) return out;

    // Convert receiver logH offsets to true source-film scene stops (not steep paper display stops!)
    // so highlight/shadow spans are physically invariant to paper gamma.
    const float sceneStop = clampf((cal.scene_k_per_stop > 0.05f) ? cal.scene_k_per_stop : cal.k_per_stop, 0.08f, 0.60f);
    const float invStop = 1.0f / sceneStop;
    auto logHToStops = [&](const graph::Float4& c) noexcept -> float {
        const float dotLH = 0.25f * c.x + 0.65f * c.y + 0.10f * c.z;
        const float k = -cal.sign_dir * (dotLH - cal.k_origin);
        return (k - cal.k_mid) * invStop;
    };

    const uint32_t mx = explicit_meter_rect ? 0u : std::max(1u, static_cast<uint32_t>(static_cast<float>(grid_w) * 0.06f));
    const uint32_t my = explicit_meter_rect ? 0u : std::max(1u, static_cast<uint32_t>(static_cast<float>(grid_h) * 0.06f));
    const uint32_t xStart = (2u * mx < grid_w) ? mx : 0u;
    const uint32_t xEnd   = (2u * mx < grid_w) ? (grid_w - mx) : grid_w;
    const uint32_t yStart = (2u * my < grid_h) ? my : 0u;
    const uint32_t yEnd   = (2u * my < grid_h) ? (grid_h - my) : grid_h;

    double topSum = 0.0, topW = 0.0;
    double lowSum = 0.0, lowW = 0.0;
    if (!explicit_meter_rect) {
        for (uint32_t gy = yStart; gy < yEnd; ++gy) {
            const float yf = (static_cast<float>(gy) + 0.5f) / static_cast<float>(grid_h);
            for (uint32_t gx = xStart; gx < xEnd; ++gx) {
                const auto& cell = grid_and_base[gy * grid_w + gx];
                if (cell.w < 0.25f) continue; // Skip mostly-invalid / border cells!
                const float stops = logHToStops(cell);
                if (!std::isfinite(stops)) continue;
                if (yf < 0.35f) {
                    topSum += static_cast<double>(stops) * static_cast<double>(cell.w);
                    topW   += static_cast<double>(cell.w);
                } else {
                    lowSum += static_cast<double>(stops) * static_cast<double>(cell.w);
                    lowW   += static_cast<double>(cell.w);
                }
            }
        }
    }

    const float topMean = (topW > 1e-6) ? static_cast<float>(topSum / topW) : 0.0f;
    const float lowMean = (lowW > 1e-6) ? static_cast<float>(lowSum / lowW) : 0.0f;
    const float skyBias = explicit_meter_rect ? 0.0f : smoothStep(1.4f, 3.0f, topMean - lowMean);

    std::vector<WeightedVal> subjectW;
    std::vector<WeightedVal> allW;
    subjectW.reserve((xEnd - xStart) * (yEnd - yStart));
    allW.reserve((xEnd - xStart) * (yEnd - yStart));

    for (uint32_t gy = yStart; gy < yEnd; ++gy) {
        const float yf = (static_cast<float>(gy) + 0.5f) / static_cast<float>(grid_h);
        const float ny = yf - 0.5f;
        const float skyDeweight = explicit_meter_rect ? 1.0f : (1.0f - 0.38f * skyBias * smoothStep(0.45f, 0.15f, yf));
        for (uint32_t gx = xStart; gx < xEnd; ++gx) {
            const auto& cell = grid_and_base[gy * grid_w + gx];
            if (cell.w < 0.25f) continue;
            const float stops = logHToStops(cell);
            if (!std::isfinite(stops)) continue;
            const float nx = (static_cast<float>(gx) + 0.5f) / static_cast<float>(grid_w) - 0.5f;
            const float centerW = explicit_meter_rect ? 1.0f : (0.60f + 0.40f * std::exp(-2.4f * (nx * nx + ny * ny)));
            subjectW.push_back({stops, centerW * skyDeweight * cell.w});
            allW.push_back({stops, cell.w});
        }
    }
    if (allW.empty()) return out;

    auto cmpVal = [](const WeightedVal& a, const WeightedVal& b) { return a.val < b.val; };
    std::sort(allW.begin(), allW.end(), cmpVal);
    std::sort(subjectW.begin(), subjectW.end(), cmpVal);
    double allTot = 0.0, subjTot = 0.0;
    for (const auto& it : allW) allTot += static_cast<double>(it.wt);
    for (const auto& it : subjectW) subjTot += static_cast<double>(it.wt);

    out.s005         = weightedPercentileSorted(allW, allTot, 0.005f);
    out.s01          = weightedPercentileSorted(allW, allTot, 0.01f);
    out.s10          = weightedPercentileSorted(subjectW, subjTot, 0.10f);
    out.s25          = weightedPercentileSorted(subjectW, subjTot, 0.25f);
    out.s50          = weightedPercentileSorted(subjectW, subjTot, 0.50f);
    out.s75          = weightedPercentileSorted(subjectW, subjTot, 0.75f);
    out.s98          = weightedPercentileSorted(allW, allTot, 0.98f);
    out.s995         = weightedPercentileSorted(allW, allTot, 0.995f);
    out.trimmed_mean = weightedTrimmedMeanSorted(subjectW, subjTot, 0.15f, 0.85f);
    out.sky_bias     = skyBias;

    float sBaseModel = out.s005 - 0.50f;
    // Tail slot [nCells] holds LUT(d=0): film-base shadow floor on negative-working papers (sign_dir > 0),
    // whereas on positive-working papers (sign_dir < 0, e.g. Ilfochrome) d=0 is clear slide WHITE, not black!
    if (cal.sign_dir > 0.0f && grid_and_base.size() > nCells && grid_and_base[nCells].w > 0.5f) {
        sBaseModel = logHToStops(grid_and_base[nCells]);
    }
    out.s_base = is_scan ? std::max(sBaseModel, out.s005 - 0.50f) : sBaseModel;
    out.valid  = true;
    return out;
}

PrintToneState PrintToneSolver::solveFromMetrics(const PrintToneSceneMetrics& m,
                                                 const PaperCalibration& cal,
                                                 const PrintToneControls& ctrl,
                                                 float manual_shadow_detail,
                                                 float manual_highlight_detail,
                                                 float surface_reflectance,
                                                 bool is_reflection_paper,
                                                 bool is_scan) noexcept
{
    PrintToneState st{};
    if (!cal.valid) return st;

    st.bpc                = cal.buildViewingBpc(ctrl.bpc_mode, surface_reflectance, is_reflection_paper);
    st.medium_white_oklab = cal.white_oklab_ab;

    if (ctrl.mode == PrintToneMode::Off || (ctrl.mode != PrintToneMode::Fixed && !m.valid)) {
        st.valid = true;
        return st;
    }

    const float sceneStop   = clampf((cal.scene_k_per_stop > 0.05f) ? cal.scene_k_per_stop : 0.185f, 0.08f, 0.60f);
    const float dispStop    = std::max(cal.k_per_stop, 0.05f);
    const float hiRefK      = (cal.k_hi_ref > cal.k_mid + 0.04f) ? cal.k_hi_ref : cal.k_white;
    const float shZ2K       = (cal.k_sh_z2  < cal.k_mid - 0.04f) ? cal.k_sh_z2  : cal.k_black;
    const float rawHiRoom   = std::max(hiRefK - cal.k_mid, 0.08f);
    const float rawShRoom   = std::max(cal.k_mid - shZ2K,  0.08f);
    const float shSpanK     = std::max(std::min(cal.k_mid - cal.k_black, 3.2f * dispStop), 0.20f);
    const float hiDet       = clampf(manual_highlight_detail, 0.0f, 1.0f);
    const float shDet       = clampf(manual_shadow_detail,    0.0f, 1.0f);
    const float shProt      = clampf(ctrl.shoulder_protect,   0.0f, 1.0f);
    const float shOpenScale = clampf(ctrl.shadow_open,        0.0f, 1.0f);

    const uint32_t rollMode  = static_cast<uint32_t>(ctrl.rolloff_mode) & 0xFu;
    // Bit 0: kPrintToneFlagCurve, Bit 2: kPrintToneFlagOpticalRolloff, Bits 8..11: rolloff_mode
    const uint32_t toneFlags = 1u | 4u | (rollMode << 8u);
    const bool isPosPaper    = (cal.sign_dir < 0.0f);
    // Reversal slide film hits clear acetate (Dmin=0) around +2 EV above mid-grey, whereas negative film
    // carries +6..+10 stops of linear highlight density above mid-grey. Match highlight target accordingly!
    const float baseHiStops  = isPosPaper ? (2.10f + 1.00f * hiDet) : (5.80f + 2.40f * hiDet);
    const float baseShStops  = isPosPaper ? 2.55f : 2.85f;
    const float hiChromaBeta = 0.35f;
    const float shChromaBeta = isPosPaper ? 0.80f : 0.45f;

    if (ctrl.mode == PrintToneMode::Fixed) {
        const float userTrimStops = clampf(ctrl.user_trim_ev, -6.0f, 6.0f);
        // Center LAD cinema prints (k_mid ~ +0.089 for Y=0.18 vs LAD Y=0.10) onto display mid-grey
        // while keeping RA-4 papers (k_mid ~ 0) and unit-test zero-centered calibrations exact.
        const float ladCenterK = (std::abs(cal.k_mid) > 0.015f) ? cal.k_mid : 0.0f;
        const float shiftK     = ladCenterK + userTrimStops * dispStop;

        const float targetHiK  = baseHiStops * sceneStop;
        const float effHiRef   = rawHiRoom + shProt * std::max(targetHiK - rawHiRoom, 0.0f);
        const float hiScale    = solveOpticalRolloffScale(ctrl.rolloff_mode, effHiRef, rawHiRoom);

        // Preserve ~22% of each paper's natural shadow contrast ordering while eliminating black crush.
        const float targetShK  = baseShStops * sceneStop;
        const float effShRef   = rawShRoom
                               + 0.78f * shOpenScale * std::max(targetShK - rawShRoom, 0.0f)
                               + (1.55f * shDet) * sceneStop;
        const float shScale    = solveOpticalRolloffScale(ctrl.rolloff_mode, effShRef, rawShRoom);

        st.tone.flags_and_pad[0]  = toneFlags;
        st.tone.flags_and_pad[1]  = 0u;
        st.tone.flags_and_pad[2]  = 0u;
        st.tone.flags_and_pad[3]  = 0u;
        st.tone.anchors[0]        = shiftK;
        st.tone.anchors[1]        = cal.sign_dir;
        st.tone.anchors[2]        = cal.k_mid;
        st.tone.anchors[3]        = cal.k_origin;
        st.tone.hi_curve[0]       = cal.k_mid;
        st.tone.hi_curve[1]       = hiScale;
        st.tone.hi_curve[2]       = hiChromaBeta;
        st.tone.hi_curve[3]       = dispStop;
        st.tone.sh_curve[0]       = shScale;
        st.tone.sh_curve[1]       = shSpanK;
        st.tone.sh_curve[2]       = 1.0f;
        st.tone.sh_curve[3]       = shChromaBeta;
        st.tone.sh_guard_dodge[0] = cal.k_mid;
        st.tone.sh_guard_dodge[1] = hiDet;
        st.tone.sh_guard_dodge[2] = 0.0f;
        st.tone.sh_guard_dodge[3] = 0.0f;

        st.solved_shift_ev  = 0.0f;
        st.sky_bias         = m.valid ? m.sky_bias : 0.0f;
        st.scene_key_stops  = m.valid ? m.s50 : 0.0f;
        st.scene_p01_stops  = m.valid ? m.s01 : -3.0f;
        st.scene_p995_stops = m.valid ? m.s995 : 2.6f;
        st.valid            = true;
        return st;
    }

    // 1. Robust subject key in true scene stops: smooth blend toward trimmed_mean on wide/bimodal scenes
    const float iqrMid       = clampf(0.5f * (m.s25 + m.s75), m.s50 - 1.2f, m.s50 + 1.2f);
    const float medKey       = 0.72f * m.s50 + 0.28f * iqrMid;
    const float bimodalShare = smoothStep(1.8f, 4.2f, m.s75 - m.s25);
    const float sKey         = medKey + (0.65f * bimodalShare) * (m.trimmed_mean - medKey);
    const float hiSpan98     = std::max(m.s98 - sKey, 0.2f);
    const float hiSpan995    = std::max(m.s995 - sKey, 0.2f);

    // 2. Luminous key-aware placement decoupled from raw paper highlight wall:
    //    smooth highlight roll-off protects +6..+12 EV without ever forcing shadows dark!
    const float biasEv = clampf(ctrl.midtone_bias_ev, -2.0f, 2.0f);
    float targetKey = 0.14f + biasEv;
    float lowKeyInd = 0.0f;
    if (!ctrl.explicit_meter_rect) {
        const float narrowHk = smoothStep(2.6f, 1.2f, hiSpan98) * smoothStep(-0.3f, 0.45f, sKey) * smoothStep(-1.1f, -0.2f, m.s25);
        const float airyHk   = smoothStep(0.35f, 1.35f, sKey) * smoothStep(-0.5f, 0.35f, m.s25) * smoothStep(5.0f, 2.8f, hiSpan995);
        const float hkShare  = std::max(narrowHk, 0.75f * airyHk);
        const float hkTarget = clampf(std::max(0.55f, 2.45f - hiSpan98), 0.14f, 0.85f) + biasEv;
        targetKey = targetKey + hkShare * (hkTarget - targetKey);
        // Only a tiny graceful pull on extreme (>5-stop highlight) HDR scenes; never crush shadows to protect highlights!
        targetKey -= 0.05f * smoothStep(4.5f, 7.5f, hiSpan995) * (1.0f - 0.5f * airyHk);
        // True low-key / night preservation (requires deep key AND bright practical highlights, so underexposed scans still lift!)
        lowKeyInd = smoothStep(-1.0f, -2.2f, sKey)
                  * smoothStep(3.8f, 5.5f, hiSpan995)
                  * smoothStep(1.2f, 3.0f, m.s995);
        targetKey -= 1.15f * lowKeyInd;
    }

    float rawShiftStops = targetKey - sKey;

    if (!ctrl.explicit_meter_rect) {
        const float thinHeadroom  = is_scan ? smoothStep(0.5f, -3.5f, m.s995) : 0.0f;
        const float maxUpwardLift = (4.2f + 3.0f * thinHeadroom) - 1.4f * lowKeyInd;

        // With smooth optical roll-off holding +6 EV clouds, let backlit subjects open generously!
        const float skyBrightInd = smoothStep(0.55f, 0.90f, m.sky_bias) * smoothStep(1.8f, 3.4f, m.s98);
        const float skyLiftCap   = clampf(4.8f - m.s98, 0.90f, maxUpwardLift);
        const float effMaxLift   = maxUpwardLift + skyBrightInd * (skyLiftCap - maxUpwardLift);
        rawShiftStops = std::min(rawShiftStops, effMaxLift);

        // Smooth guard against darkening scenes whose highlights aren't overflowing
        const float negShare    = smoothStep(0.0f, -0.35f, rawShiftStops);
        const float hiUnderRoom = smoothStep(2.6f, 1.8f, m.s98 + rawShiftStops);
        const float guardedNeg  = std::max(rawShiftStops, std::min(0.0f, 2.30f - m.s98));
        rawShiftStops = rawShiftStops + negShare * hiUnderRoom * (guardedNeg - rawShiftStops);

        // Smooth backlit bimodal sky guard
        const float skyNotOverflow = smoothStep(5.5f, 3.2f, m.s98);
        const float bimodalGuard   = smoothStep(0.0f, -0.15f, rawShiftStops)
                                   * smoothStep(0.45f, 0.85f, m.sky_bias)
                                   * smoothStep(-1.0f, -2.0f, m.s25)
                                   * skyNotOverflow;
        rawShiftStops *= (1.0f - 0.45f * bimodalGuard);
    }
    rawShiftStops = clampf(rawShiftStops, -2.5f, 6.8f);

    // Total effective shift includes user's manual trim AFTER solving (so sliders always move 1:1 visual stops)
    const float userTrimStops        = clampf(ctrl.user_trim_ev, -6.0f, 6.0f);
    const float shiftK               = rawShiftStops * sceneStop + userTrimStops * dispStop;
    const float totalShiftSceneStops = rawShiftStops + userTrimStops * (dispStop / sceneStop);

    // 3. Smooth Optical Highlight Roll-Off (centered at k_mid, zero knee kink, infinite unclipped headroom)
    const float post995      = m.s995 + totalShiftSceneStops;
    const float post10       = m.s10  + totalShiftSceneStops;
    const float post01       = m.s01  + totalShiftSceneStops;
    const float extraHiStops = isPosPaper ? 0.0f : (0.55f * clampf(post995 - 5.0f, 0.0f, 6.0f));
    const float targetHiK    = (baseHiStops + extraHiStops) * sceneStop;
    const float effHiRef     = rawHiRoom + shProt * std::max(targetHiK - rawHiRoom, 0.0f);
    const float hiScale      = solveOpticalRolloffScale(ctrl.rolloff_mode, effHiRef, rawHiRoom);

    // 4. Smooth Optical Shadow Roll-Off + Hazy-Only Black Anchor (zero flat black shelf!)
    const float drSpan      = std::max(m.s98 - m.s01, 0.5f);
    const float drRel       = smoothStep(1.6f, 3.0f, drSpan);
    const float hazeDeficit = std::max(0.0f, post01 - (-1.95f));
    const float hazeShare   = (!isPosPaper) ? (smoothStep(0.08f, 0.85f, hazeDeficit) * drRel) : 0.0f;
    const float rawG        = clampf(2.60f / std::max(-post01, 0.75f), 1.0f, 1.28f);
    const float shSlopeG    = 1.0f + hazeShare * (rawG - 1.0f);

    const float adaptiveShStops = 0.25f * smoothStep(-1.4f, -2.8f, post10) * (1.0f - hazeShare);
    const float targetShK       = (baseShStops + adaptiveShStops) * sceneStop;
    const float effShRef        = rawShRoom
                                + 0.78f * shOpenScale * std::max(targetShK - rawShRoom, 0.0f)
                                + (1.55f * shDet) * sceneStop;
    const float shScale         = solveOpticalRolloffScale(ctrl.rolloff_mode, effShRef, rawShRoom);

    st.tone.flags_and_pad[0]  = toneFlags;
    st.tone.flags_and_pad[1]  = 0u;
    st.tone.flags_and_pad[2]  = 0u;
    st.tone.flags_and_pad[3]  = 0u;
    st.tone.anchors[0]        = shiftK;
    st.tone.anchors[1]        = cal.sign_dir;
    st.tone.anchors[2]        = cal.k_mid;
    st.tone.anchors[3]        = cal.k_origin;
    st.tone.hi_curve[0]       = cal.k_mid;
    st.tone.hi_curve[1]       = hiScale;
    st.tone.hi_curve[2]       = hiChromaBeta;
    st.tone.hi_curve[3]       = dispStop;
    st.tone.sh_curve[0]       = shScale;
    st.tone.sh_curve[1]       = shSpanK;
    st.tone.sh_curve[2]       = shSlopeG;
    st.tone.sh_curve[3]       = shChromaBeta;
    st.tone.sh_guard_dodge[0] = cal.k_mid;
    st.tone.sh_guard_dodge[1] = hiDet;
    st.tone.sh_guard_dodge[2] = 0.0f;
    st.tone.sh_guard_dodge[3] = 0.0f;

    st.solved_shift_ev  = rawShiftStops;
    st.sky_bias         = m.sky_bias;
    st.scene_key_stops  = sKey;
    st.scene_p01_stops  = m.s01;
    st.scene_p995_stops = m.s995;
    st.valid            = true;
    return st;
}

PrintToneSceneMetrics PrintToneSolver::extractDigitalRefMetricsFromGrid(
    std::span<const graph::Float4> grid_and_base,
    uint32_t grid_w,
    uint32_t grid_h,
    const std::array<float, 3>& anchor_logh,
    float k_per_stop,
    bool is_scan,
    bool is_mono,
    bool explicit_meter_rect,
    std::span<const graph::Float4> opt_global_grid,
    uint32_t opt_global_gw,
    uint32_t opt_global_gh) noexcept
{
    PrintToneSceneMetrics out{};
    const size_t nCells = static_cast<size_t>(grid_w) * static_cast<size_t>(grid_h);
    if (grid_w < 2 || grid_h < 2 || grid_and_base.size() < nCells) return out;
    const float kStop = clampf(k_per_stop, 0.08f, 0.45f);
    const float invStop = 1.0f / kStop;

    struct CellE {
        float ex, ey, ez;
        float w;
        float xf, yf;
    };

    auto collectCells = [&](std::span<const graph::Float4> grid, uint32_t gw, uint32_t gh,
                            bool no_inset) -> std::vector<CellE> {
        std::vector<CellE> cells;
        const size_t nc = static_cast<size_t>(gw) * static_cast<size_t>(gh);
        if (gw < 2 || gh < 2 || grid.size() < nc) return cells;
        const float insetFrac = no_inset ? 0.0f : (is_scan ? 0.08f : 0.04f);
        const uint32_t mx = no_inset ? 0u : static_cast<uint32_t>(std::floor(static_cast<float>(gw) * insetFrac));
        const uint32_t my = no_inset ? 0u : static_cast<uint32_t>(std::floor(static_cast<float>(gh) * insetFrac));
        const uint32_t xStart = (2u * mx < gw) ? mx : 0u;
        const uint32_t xEnd   = (2u * mx < gw) ? (gw - mx) : gw;
        const uint32_t yStart = (2u * my < gh) ? my : 0u;
        const uint32_t yEnd   = (2u * my < gh) ? (gh - my) : gh;
        cells.reserve((xEnd - xStart) * (yEnd - yStart));
        for (uint32_t gy = yStart; gy < yEnd; ++gy) {
            const float yf = (static_cast<float>(gy) + 0.5f) / static_cast<float>(gh);
            for (uint32_t gx = xStart; gx < xEnd; ++gx) {
                const auto& c = grid[gy * gw + gx];
                if (c.w < 0.25f) continue;
                const float ex = -(c.x - anchor_logh[0]);
                const float ey = -(c.y - anchor_logh[1]);
                const float ez = -(c.z - anchor_logh[2]);
                if (!std::isfinite(ex) || !std::isfinite(ey) || !std::isfinite(ez)) continue;
                const float xf = (static_cast<float>(gx) + 0.5f) / static_cast<float>(gw);
                cells.push_back({ex, ey, ez, c.w, xf, yf});
            }
        }
        return cells;
    };

    const auto primaryCells = collectCells(grid_and_base, grid_w, grid_h, explicit_meter_rect);
    if (primaryCells.empty()) return out;

    const bool hasSeparateGlobal =
        (opt_global_gw >= 2 && opt_global_gh >= 2 &&
         opt_global_grid.size() >= static_cast<size_t>(opt_global_gw) * static_cast<size_t>(opt_global_gh));
    const auto globalCells = hasSeparateGlobal
        ? collectCells(opt_global_grid, opt_global_gw, opt_global_gh, false)
        : std::vector<CellE>{};

    auto cellStops = [&](const CellE& c) noexcept -> float {
        if (is_mono) return c.ey * invStop;
        return (0.25f * c.ex + 0.65f * c.ey + 0.10f * c.ez) * invStop;
    };

    // 2. Sky-bias & weighted subject percentiles on primary meter region
    double topSum = 0.0, topW = 0.0, lowSum = 0.0, lowW = 0.0;
    if (!explicit_meter_rect) {
        for (const auto& c : primaryCells) {
            const float st = cellStops(c);
            if (c.yf < 0.35f) {
                topSum += static_cast<double>(st) * static_cast<double>(c.w);
                topW   += static_cast<double>(c.w);
            } else {
                lowSum += static_cast<double>(st) * static_cast<double>(c.w);
                lowW   += static_cast<double>(c.w);
            }
        }
    }
    const float topMean = (topW > 1e-6) ? static_cast<float>(topSum / topW) : 0.0f;
    const float lowMean = (lowW > 1e-6) ? static_cast<float>(lowSum / lowW) : 0.0f;
    const float skyBias = explicit_meter_rect ? 0.0f : smoothStep(1.4f, 3.0f, topMean - lowMean);

    std::vector<WeightedVal> subjectW, allW;
    subjectW.reserve(primaryCells.size());
    allW.reserve(primaryCells.size());
    for (const auto& c : primaryCells) {
        const float st = cellStops(c);
        const float nx = c.xf - 0.5f;
        const float ny = c.yf - 0.5f;
        const float centerW = explicit_meter_rect ? 1.0f : (0.60f + 0.40f * std::exp(-2.4f * (nx * nx + ny * ny)));
        const float skyDw   = explicit_meter_rect ? 1.0f : (1.0f - 0.35f * skyBias * smoothStep(0.45f, 0.15f, c.yf));
        subjectW.push_back({st, centerW * skyDw * c.w});
        allW.push_back({st, c.w});
    }
    auto cmpVal = [](const WeightedVal& a, const WeightedVal& b) { return a.val < b.val; };
    std::sort(allW.begin(), allW.end(), cmpVal);
    std::sort(subjectW.begin(), subjectW.end(), cmpVal);
    double allTot = 0.0, subjTot = 0.0;
    for (const auto& it : allW) allTot += static_cast<double>(it.wt);
    for (const auto& it : subjectW) subjTot += static_cast<double>(it.wt);

    out.s005         = weightedPercentileSorted(allW, allTot, 0.005f);
    out.s01          = weightedPercentileSorted(allW, allTot, 0.01f);
    out.s10          = weightedPercentileSorted(subjectW, subjTot, 0.10f);
    out.s25          = weightedPercentileSorted(subjectW, subjTot, 0.25f);
    out.s50          = weightedPercentileSorted(subjectW, subjTot, 0.50f);
    out.s75          = weightedPercentileSorted(subjectW, subjTot, 0.75f);
    out.s98          = weightedPercentileSorted(allW, allTot, 0.98f);
    out.s995         = weightedPercentileSorted(allW, allTot, 0.995f);
    out.trimmed_mean = weightedTrimmedMeanSorted(subjectW, subjTot, 0.15f, 0.85f);
    out.sky_bias     = skyBias;

    // On tiny spot meter boxes (<40% of frame), anchor global shadow/highlight black-point DR
    // to the full frame so metering on a face keeps rich global blacks instead of crushing or lifting.
    if (hasSeparateGlobal && !globalCells.empty()) {
        std::vector<WeightedVal> globW;
        globW.reserve(globalCells.size());
        double globTot = 0.0;
        for (const auto& c : globalCells) {
            globW.push_back({cellStops(c), c.w});
            globTot += static_cast<double>(c.w);
        }
        std::sort(globW.begin(), globW.end(), cmpVal);
        out.s005 = weightedPercentileSorted(globW, globTot, 0.005f);
        out.s01  = weightedPercentileSorted(globW, globTot, 0.01f);
        out.s98  = std::max(out.s98,  weightedPercentileSorted(globW, globTot, 0.98f));
        out.s995 = std::max(out.s995, weightedPercentileSorted(globW, globTot, 0.995f));
    }

    float sBaseModel = out.s005 - 0.50f;
    if (grid_and_base.size() > nCells && grid_and_base[nCells].w > 0.5f) {
        const auto& b = grid_and_base[nCells];
        CellE bc{-(b.x - anchor_logh[0]), -(b.y - anchor_logh[1]), -(b.z - anchor_logh[2]), 1.0f, 0.5f, 0.5f};
        sBaseModel = cellStops(bc);
    }
    out.s_base            = is_scan ? std::max(sBaseModel, out.s005 - 0.50f) : sBaseModel;
    out.valid             = true;
    return out;
}

PrintToneState PrintToneSolver::solveDigitalReferenceTone(const PrintToneSceneMetrics& m,
                                                          float k_per_stop,
                                                          const PrintToneControls& ctrl,
                                                          float manual_shadow_detail,
                                                          float manual_highlight_detail,
                                                          bool is_scan,
                                                          bool is_mono) noexcept
{
    PrintToneState st{};
    const float kStop = clampf(k_per_stop, 0.08f, 0.45f);
    st.digital_k_per_stop = kStop;
    st.medium_white_oklab = {0.0f, 0.0f};
    if (ctrl.mode == PrintToneMode::Off || (ctrl.mode != PrintToneMode::Fixed && !m.valid)) {
        st.valid = true;
        return st;
    }

    if (ctrl.mode == PrintToneMode::Fixed) {
        const float userTrimStops = clampf(ctrl.user_trim_ev, -6.0f, 6.0f);
        const float shiftE        = userTrimStops * kStop;
        constexpr float kPaperShStops = 3.35f;
        constexpr float kHiWhiteStops = 4.45f;
        const float shProt        = clampf(ctrl.shoulder_protect, 0.0f, 1.0f);
        const float hiKneeStops   = 1.45f;
        const float hiKneeE       = hiKneeStops * kStop;
        const float hiRoomE       = std::max((kHiWhiteStops - hiKneeStops) * kStop, 0.08f);
        const float hiPower       = clampf(5.5f + shProt * (4.25f - 5.5f), 1.25f, 6.0f);
        const float manualOpen    = clampf(manual_shadow_detail, 0.0f, 1.0f) * 0.35f;
        const float shSpanE       = kPaperShStops * kStop;
        const float shBlackE      = -kPaperShStops * kStop;
        const float shFloorE      = -(kPaperShStops + 0.45f) * kStop;

        st.tone.flags_and_pad[0]  = 1u; // kPrintToneFlagCurve
        st.tone.flags_and_pad[1]  = 0u;
        st.tone.flags_and_pad[2]  = 0u;
        st.tone.flags_and_pad[3]  = 0u;
        st.tone.anchors[0]        = shiftE;
        st.tone.anchors[1]        = 1.0f;
        st.tone.anchors[2]        = 0.0f;
        st.tone.anchors[3]        = 0.0f;
        st.tone.hi_curve[0]       = hiKneeE;
        st.tone.hi_curve[1]       = hiRoomE;
        st.tone.hi_curve[2]       = hiPower;
        st.tone.hi_curve[3]       = kStop;
        st.tone.sh_curve[0]       = manualOpen;
        st.tone.sh_curve[1]       = shSpanE;
        st.tone.sh_curve[2]       = 1.0f;
        st.tone.sh_curve[3]       = shBlackE;
        st.tone.sh_guard_dodge[0] = shFloorE;
        st.tone.sh_guard_dodge[1] = clampf(manual_highlight_detail, 0.0f, 1.0f);
        st.tone.sh_guard_dodge[2] = 0.0f;
        st.tone.sh_guard_dodge[3] = 0.0f;

        (void)is_mono;
        st.digital_k_per_stop = kStop;
        st.is_digital_ref_lab = true;
        st.solved_shift_ev    = 0.0f;
        st.sky_bias           = m.valid ? m.sky_bias : 0.0f;
        st.scene_key_stops    = m.valid ? m.s50 : 0.0f;
        st.scene_p01_stops    = m.valid ? m.s01 : -3.0f;
        st.scene_p995_stops   = m.valid ? m.s995 : 2.6f;
        st.valid              = true;
        return st;
    }

    const float iqrMid       = clampf(0.5f * (m.s25 + m.s75), m.s50 - 1.2f, m.s50 + 1.2f);
    const float medKey       = 0.72f * m.s50 + 0.28f * iqrMid;
    const float bimodalShare = smoothStep(1.8f, 4.2f, m.s75 - m.s25);
    const float sKey         = medKey + (0.65f * bimodalShare) * (m.trimmed_mean - medKey);
    const float hiSpan98     = std::max(m.s98  - sKey, 0.2f);
    const float hiSpan995    = std::max(m.s995 - sKey, 0.2f);

    const float biasEv = clampf(ctrl.midtone_bias_ev, -2.0f, 2.0f);
    float targetKey = 0.16f + biasEv;
    if (!ctrl.explicit_meter_rect) {
        const float narrowHk = smoothStep(2.6f, 1.2f, hiSpan98) * smoothStep(-0.3f, 0.45f, sKey) * smoothStep(-1.1f, -0.2f, m.s25);
        const float airyHk   = smoothStep(0.35f, 1.35f, sKey) * smoothStep(-0.5f, 0.35f, m.s25) * smoothStep(5.0f, 2.8f, hiSpan995);
        const float hkShare  = std::max(narrowHk, 0.75f * airyHk);
        const float hkTarget = clampf(std::max(0.55f, 2.45f - hiSpan98), 0.16f, 0.85f) + biasEv;
        targetKey = targetKey + hkShare * (hkTarget - targetKey);
        targetKey -= 0.20f * smoothStep(2.8f, 4.8f, hiSpan995) * (1.0f - 0.5f * airyHk);
    }

    float rawShiftStops = targetKey - sKey;

    if (!ctrl.explicit_meter_rect) {
        const float lowKeyInd = smoothStep(-0.8f, -2.0f, sKey)
                              * smoothStep(2.6f, 4.0f, hiSpan995)
                              * smoothStep(0.4f, 2.0f, m.s995);
        const float thinRoom  = is_scan ? smoothStep(1.0f, -2.5f, m.s995) : 0.0f;
        const float maxUpLift = (3.4f + 3.2f * thinRoom) - 1.4f * lowKeyInd;
        const float skyBright = smoothStep(0.55f, 0.90f, m.sky_bias) * smoothStep(1.2f, 2.2f, m.s98);
        const float skyCap    = clampf(2.45f - m.s98, 0.45f, maxUpLift);
        const float effMaxUp  = maxUpLift + skyBright * (skyCap - maxUpLift);
        rawShiftStops = std::min(rawShiftStops, effMaxUp);

        const float negShare = smoothStep(0.0f, -0.35f, rawShiftStops);
        const float hiUnder  = smoothStep(2.3f, 1.7f, m.s98 + rawShiftStops);
        const float guardNeg = std::max(rawShiftStops, std::min(0.0f, 2.15f - m.s98));
        rawShiftStops = rawShiftStops + negShare * hiUnder * (guardNeg - rawShiftStops);
    } else {
        // Explicit user meter box: allow full spot-metering response on backlit subjects,
        // while gently preventing extreme shadow-only boxes on high-DR frames from lifting
        // the global black floor (m.s01) above -1.15 stops into milky mid-grey washout.
        const float highDr = smoothStep(2.0f, 3.6f, m.s98 - m.s01);
        const float maxNonWash = -1.15f - m.s01;
        if (highDr > 1e-4f && rawShiftStops > maxNonWash) {
            rawShiftStops = rawShiftStops + highDr * (maxNonWash - rawShiftStops);
        }
    }
    rawShiftStops = clampf(rawShiftStops, -2.5f, 6.2f);

    const float userTrimStops   = clampf(ctrl.user_trim_ev, -6.0f, 6.0f);
    const float totalShiftStops = rawShiftStops + userTrimStops;
    const float shiftE          = totalShiftStops * kStop;

    // Adaptive Highlight Shoulder aligned with Endura-grade Digital Reference v2 (spans -3.4..+4.2 stops)
    constexpr float kPaperHiStops = 3.80f;
    constexpr float kPaperShStops = 3.35f;
    const float post995 = m.s995 + totalShiftStops;
    const float post01  = m.s01  + totalShiftStops;
    const float post10  = m.s10  + totalShiftStops;
    const float overHi  = std::max(0.0f, post995 - kPaperHiStops);
    const float overSh  = std::max(0.0f, (-kPaperShStops * 0.78f) - post10);

    const float shProt      = clampf(ctrl.shoulder_protect, 0.0f, 1.0f);
    const float hiKneeStops = 1.45f - std::min(0.32f, 0.11f * overHi) * shProt;
    constexpr float kHiWhiteStops = 4.45f;
    const float hiKneeE     = hiKneeStops * kStop;
    const float hiRoomE     = std::max((kHiWhiteStops - hiKneeStops) * kStop, 0.08f);
    const float hiRatio     = overHi / std::max(kPaperHiStops - 1.2f, 0.5f);
    const float adaptiveP   = 1.25f + 3.0f / (1.0f + 2.2f * hiRatio);
    const float hiPower     = clampf(5.5f + shProt * (adaptiveP - 5.5f), 1.25f, 6.0f);

    // Per-frame velvety black-point anchor: pulls lifted thin scans (post01 > -2.95) cleanly
    // toward rich darkroom black (L* ~ 4-7) without crushing normal shadow detail, and keeps
    // manual Shadow Detail always responsive!
    constexpr float kTargetBlackStops = -3.45f;
    const float drSpan        = std::max(m.s98 - m.s01, 0.5f);
    const float drReliability = smoothStep(1.5f, 3.2f, drSpan);
    const float blackDeficit  = std::max(0.0f, post01 - (-2.95f));
    const float anchorShare   = smoothStep(0.06f, 0.70f, blackDeficit) * drReliability;
    const float rawG          = clampf(std::abs(kTargetBlackStops) / std::max(-post01, 0.75f), 1.0f, 1.62f);
    const float shSlopeG      = 1.0f + anchorShare * (rawG - 1.0f);

    const float shOpenScale = clampf(ctrl.shadow_open, 0.0f, 1.0f);
    const float autoOpen    = clampf(0.03f + 0.08f * std::min(overSh, 1.8f), 0.0f, 0.18f) * shOpenScale;
    const float manualOpen  = clampf(manual_shadow_detail, 0.0f, 1.0f) * 0.35f;
    const float mergedOpen  = std::min(autoOpen * (1.0f - 0.85f * anchorShare) + manualOpen, 0.42f);

    const float shSpanE  = kPaperShStops * kStop;
    const float shBlackE = -kPaperShStops * kStop;
    const float shFloorE = -(kPaperShStops + 0.45f) * kStop;

    st.tone.flags_and_pad[0]  = 1u; // kPrintToneFlagCurve
    st.tone.flags_and_pad[1]  = 0u;
    st.tone.flags_and_pad[2]  = 0u;
    st.tone.flags_and_pad[3]  = 0u;
    st.tone.anchors[0]        = shiftE;
    st.tone.anchors[1]        = 1.0f; // sign_dir = +1
    st.tone.anchors[2]        = 0.0f; // k_mid = 0
    st.tone.anchors[3]        = 0.0f; // k_origin = 0 (e = -(logH - anchor) already zeroed!)
    st.tone.hi_curve[0]       = hiKneeE;
    st.tone.hi_curve[1]       = hiRoomE;
    st.tone.hi_curve[2]       = hiPower;
    st.tone.hi_curve[3]       = kStop;
    st.tone.sh_curve[0]       = mergedOpen;
    st.tone.sh_curve[1]       = shSpanE;
    st.tone.sh_curve[2]       = shSlopeG;
    st.tone.sh_curve[3]       = shBlackE;
    st.tone.sh_guard_dodge[0] = shFloorE;
    st.tone.sh_guard_dodge[1] = clampf(manual_highlight_detail, 0.0f, 1.0f);
    st.tone.sh_guard_dodge[2] = 0.0f;
    st.tone.sh_guard_dodge[3] = 0.0f;

    (void)is_mono;
    st.digital_k_per_stop = kStop;
    st.is_digital_ref_lab = true;
    st.solved_shift_ev    = rawShiftStops;
    st.sky_bias           = m.sky_bias;
    st.scene_key_stops    = sKey;
    st.scene_p01_stops    = m.s01;
    st.scene_p995_stops   = m.s995;
    st.valid              = true;
    return st;
}

PrintToneSceneMetrics PrintToneTemporalSmoother::update(const PrintToneSceneMetrics& raw, float ema_alpha) noexcept {
    if (!raw.valid) return ema_;
    const float alpha = clampf(ema_alpha, 0.02f, 1.0f);
    // Automatic scene-cut detection reset so hard cuts snap cleanly on Frame 0!
    const bool sceneCut = has_state_ && (
        std::abs(raw.s50  - ema_.s50)  > 1.8f ||
        std::abs(raw.s995 - ema_.s995) > 2.5f ||
        std::abs(raw.s01  - ema_.s01)  > 2.5f
    );
    if (!has_state_ || sceneCut || alpha >= 0.999f) {
        ema_ = raw;
        has_state_ = true;
        return ema_;
    }
    auto blend = [alpha](float& dst, float src) noexcept {
        // Tiny hysteresis deadband (0.015 stops) suppresses sub-LSB video shimmer
        if (std::abs(src - dst) > 0.015f) {
            dst = (1.0f - alpha) * dst + alpha * src;
        }
    };
    blend(ema_.s005,     raw.s005);
    blend(ema_.s01,      raw.s01);
    blend(ema_.s10,      raw.s10);
    blend(ema_.s25,      raw.s25);
    blend(ema_.s50,      raw.s50);
    blend(ema_.s75,      raw.s75);
    blend(ema_.s98,          raw.s98);
    blend(ema_.s995,         raw.s995);
    blend(ema_.trimmed_mean, raw.trimmed_mean);
    blend(ema_.sky_bias,     raw.sky_bias);
    blend(ema_.s_base,       raw.s_base);
    ema_.valid = true;
    return ema_;
}

} // namespace film::print
