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

// Round off the transition into shoulder protection while keeping the raw p99.5 statistic.
float shoulderStop(const PrintToneSceneMetrics& m) noexcept {
    if (!m.integrate_tail) return m.s995;
    float sum = 0.0f;
    for (size_t i = 32; i < m.upper_tail.size(); ++i) sum += m.upper_tail[i];
    return sum / 16.0f;
}

constexpr uint32_t kScanShoulder = 1u << 3; // kPrintToneScanShoulder in print_tone.slang

// Hold print exposure fixed. Use a gentler, nearly linear upper segment before
// the white limit so bright texture still has a slope. Slope and knee travel
// through the existing tone state, including preview-to-export reuse.
void fitScanShoulder(PrintToneState& st, const PrintToneSceneMetrics& m,
                     float autoShift, float whiteStops, float protect, float target, bool digital) noexcept {
    if (!m.integrate_tail || protect <= 0.0f) return;
    const float stop = st.tone.hi_curve[3];
    const float brightest = autoShift + 0.70f * m.s98 + 0.30f * shoulderStop(m);
    const float knee = digital ? 0.75f : 0.35f;
    const float pivot = knee + 0.50f; // Integral of the shader's one-stop slope transition.
    const float slope = clampf((target - pivot) / std::max(brightest - pivot, 0.1f), 0.34f, 1.0f);
    st.tone.flags_and_pad[0] |= kScanShoulder;
    st.tone.hi_curve[0] = st.tone.anchors[2] + knee * stop;
    st.tone.hi_curve[1] = std::max(0.05f, (whiteStops - knee) * stop);
    st.tone.hi_curve[2] = 1.0f - protect * (1.0f - slope);
}

struct WeightedVal {
    float val;
    float wt;
};

bool cmpVal(const WeightedVal& a, const WeightedVal& b) noexcept { return a.val < b.val; }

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

void measureTones(PrintToneSceneMetrics& out, std::vector<WeightedVal>& allW,
                  std::vector<WeightedVal>& subjectW, float skyBias, bool automaticScan) noexcept {
    std::sort(allW.begin(), allW.end(), cmpVal);
    std::sort(subjectW.begin(), subjectW.end(), cmpVal);
    double allTot = 0.0, subjTot = 0.0;
    for (const auto& it : allW) allTot += static_cast<double>(it.wt);
    for (const auto& it : subjectW) subjTot += static_cast<double>(it.wt);

    out.s005         = weightedPercentileSorted(allW, allTot, 0.005f);
    out.s01          = weightedPercentileSorted(allW, allTot, 0.01f);
    out.s10          = weightedPercentileSorted(subjectW, subjTot, 0.10f);
    out.s25          = weightedPercentileSorted(subjectW, subjTot, 0.25f);
    out.s75          = weightedPercentileSorted(subjectW, subjTot, 0.75f);
    out.s995         = weightedPercentileSorted(allW, allTot, 0.995f);
    out.trimmed_mean = weightedTrimmedMeanSorted(subjectW, subjTot, 0.15f, 0.85f);
    out.sky_bias     = skyBias;
    if (automaticScan) {
        out.integrate_tail = true;
        out.body_span = weightedTrimmedMeanSorted(allW, allTot, 0.80f, 0.95f)
                      - weightedTrimmedMeanSorted(allW, allTot, 0.05f, 0.20f);
        out.s98 = weightedTrimmedMeanSorted(allW, allTot, 0.96f, 0.995f);
        out.s50 = weightedTrimmedMeanSorted(subjectW, subjTot, 0.40f, 0.60f);
        // Integrate over the brightest 1.6% so one changing grid cell cannot
        // abruptly switch the entire frame between two exposure solutions.
        size_t j = 0;
        double accumulated = allW[0].wt;
        for (size_t i = 0; i < out.upper_tail.size(); ++i) {
            const double rank = 0.984 + 0.0155 * (i + 0.5) / out.upper_tail.size();
            while (j + 1 < allW.size() && accumulated < rank * allTot)
                accumulated += allW[++j].wt;
            out.upper_tail[i] = allW[j].val;
        }
    } else {
        out.s50 = weightedPercentileSorted(subjectW, subjTot, 0.50f);
        out.s98 = weightedPercentileSorted(allW, allTot, 0.98f);
    }
}

template <typename Meter>
float scanShift(const PrintToneSceneMetrics& m, Meter meter, float shadowLimit, float maxShift) noexcept {
    if (!m.integrate_tail) return meter(m.s995);
    double sum = 0.0;
    for (float tail : m.upper_tail) sum += meter(tail);
    const float mean = static_cast<float>(sum / m.upper_tail.size());
    const float span = smoothStep(4.5f, 6.5f, m.s98 - m.s10);
    const float under = std::max(0.0f, -shadowLimit - (m.s10 + mean));
    return clampf(mean + span * std::min(under, 1.25f), -2.5f, maxShift);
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
    // Target 94.5% of paper white (L* ~ 97.8) so measured curves with long asymptotic toes don't push
    // paperHiStops past 6+ stops and delay shoulder protection!
    cal.k_white   = solveKForY(yMinPost + 0.945f * ySpan);
    cal.k_sh_knee = solveKForY(std::max(0.085f, yMinPost + 0.05f * ySpan));
    // Anchor k_black at the deepest sculpted shadow floor (~0.65% above paper Dmax, L* ~ 5-7)
    // instead of deep on the flat Dmax asymptote (0.18%), so wide-toe papers like Endura Premier
    // report their real usable shadow latitude and activate shadow protection before black crush!
    cal.k_black   = solveKForY(yMinPost + 0.0065f * ySpan);
    cal.k_per_stop = std::max((cal.k_hi_knee - cal.k_sh_knee) * 0.5f, 0.05f);

    // Ensure k_white stays strictly inside the probe's [logh_min, logh_max] domain!
    const float kLoBound = ky.front().first + 0.02f;
    const float kHiBound = ky.back().first  - 0.02f;
    cal.k_black = clampf(cal.k_black, kLoBound, cal.k_mid - 0.10f);
    cal.k_white = clampf(cal.k_white, cal.k_hi_knee + 0.05f, kHiBound);
    cal.valid   = (yMaxPost > yMinPost + 0.02f);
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

    const float invStop = 1.0f / std::max(cal.k_per_stop, 0.05f);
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

    measureTones(out, allW, subjectW, skyBias, is_scan && !explicit_meter_rect);

    float sBaseModel = out.s005 - 0.50f;
    if (grid_and_base.size() > nCells && grid_and_base[nCells].w > 0.5f) {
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

    if (ctrl.mode == PrintToneMode::Off || !m.valid) {
        st.valid = true;
        return st;
    }

    // 1. Robust subject key: smooth blend toward trimmed_mean on wide/bimodal scenes (s75 - s25 > 1.8 stops)
    //    eliminates the 50/50 backlit sky/ground median cliff while preserving unimodal median anchoring!
    const float iqrMid       = clampf(0.5f * (m.s25 + m.s75), m.s50 - 1.2f, m.s50 + 1.2f);
    const float medKey       = 0.72f * m.s50 + 0.28f * iqrMid;
    const float bimodalShare = smoothStep(1.8f, 4.2f, m.s75 - m.s25);
    const float sKey         = medKey + (0.65f * bimodalShare) * (m.trimmed_mean - medKey);
    const float hiSpan98     = std::max(m.s98 - sKey, 0.2f);
    const float paperHiStops = std::max((cal.k_white - cal.k_mid) / cal.k_per_stop, 0.5f);
    const float paperShStops = std::max((cal.k_mid - cal.k_black) / cal.k_per_stop, 0.5f);

    auto meterShift = [&](float tail) {
        const float hiSpan995    = std::max(tail - sKey, 0.2f);

        // 2. Luminous key-aware placement with smooth high-key preservation
        float targetKey = 0.14f + clampf(ctrl.midtone_bias_ev, -2.0f, 2.0f);
        const float narrowHk = smoothStep(2.6f, 1.2f, hiSpan98) * smoothStep(-0.3f, 0.45f, sKey) * smoothStep(-1.1f, -0.2f, m.s25);
        const float airyHk   = smoothStep(0.35f, 1.35f, sKey) * smoothStep(-0.5f, 0.35f, m.s25) * smoothStep(5.0f, 2.8f, hiSpan995);
        const float hkShare  = std::max(narrowHk, 0.75f * airyHk);
        const float hkTarget = clampf(std::max(0.55f, 2.45f - hiSpan98), 0.14f, 0.85f) + clampf(ctrl.midtone_bias_ev, -2.0f, 2.0f);
        targetKey = targetKey + hkShare * (hkTarget - targetKey);
        targetKey -= 0.22f * smoothStep(2.8f, 4.8f, hiSpan995) * (1.0f - 0.5f * airyHk);

        float rawShiftStops = targetKey - sKey;

        // Continuous low-key / night preservation (gated on actual bright highlights so thin scans still lift!)
        // + thin-scan lift headroom + sky-highlight budget (scaled cleanly to paper highlight latitude so
        // wide-shoulder RA-4 papers like Endura Premier aren't choked dark on high-DR backlit scenes!).
        const float lowKeyInd    = smoothStep(-0.8f, -2.0f, sKey)
                                 * smoothStep(2.6f, 4.0f, hiSpan995)
                                 * smoothStep(0.4f, 2.0f, tail);
        const float thinHeadroom = is_scan ? smoothStep(0.5f, -3.5f, tail) : 0.0f;
        const float baseMaxLift  = clampf(paperHiStops * 0.90f, 3.4f, 4.9f);
        const float maxUpwardLift = (baseMaxLift + 3.0f * thinHeadroom) - 1.2f * lowKeyInd;
        // When a bright upper sky sits over a darker foreground, cap upward lift smoothly around the
        // paper's textured-cloud ceiling so backlit subjects open naturally without washing clouds white.
        const float skyBrightInd = ctrl.explicit_meter_rect ? 0.0f
                                 : (smoothStep(0.55f, 0.90f, m.sky_bias) * smoothStep(1.5f, 3.0f, m.s98));
        const float skyCloudCeil = std::min(paperHiStops * 0.85f, 4.6f);
        const float skyLiftCap   = clampf(skyCloudCeil - m.s98, 0.75f, maxUpwardLift);
        const float effMaxLift   = maxUpwardLift + skyBrightInd * (skyLiftCap - maxUpwardLift);
        rawShiftStops = std::min(rawShiftStops, effMaxLift);

        // Smooth guard against darkening scenes whose highlights aren't overflowing
        const float negShare    = smoothStep(0.0f, -0.35f, rawShiftStops);
        const float hiUnderRoom = smoothStep(2.3f, 1.7f, m.s98 + rawShiftStops);
        const float guardedNeg  = std::max(rawShiftStops, std::min(0.0f, 2.15f - m.s98));
        rawShiftStops = rawShiftStops + negShare * hiUnderRoom * (guardedNeg - rawShiftStops);

        // Smooth backlit bimodal sky guard (releases when sky s98 already overflows paper white!)
        const float skyNotOverflow = smoothStep(paperHiStops + 1.5f, paperHiStops - 0.3f, m.s98);
        const float bimodalGuard = smoothStep(0.0f, -0.15f, rawShiftStops)
                                 * smoothStep(0.45f, 0.85f, m.sky_bias)
                                 * smoothStep(-1.0f, -2.0f, m.s25)
                                 * skyNotOverflow;
        rawShiftStops *= (1.0f - 0.45f * bimodalGuard);
        rawShiftStops = clampf(rawShiftStops, -2.5f, 6.8f);
        return rawShiftStops;
    };
    const float rawShiftStops = scanShift(m, meterShift, std::min(3.2f, 0.75f * paperShStops), 6.8f);

    // Total effective shift includes user's manual trim AFTER solving (so sliders always respond 1:1!)
    const float userTrimStops = clampf(ctrl.user_trim_ev, -6.0f, 6.0f);
    const float totalShiftStops = rawShiftStops + userTrimStops;
    const float shiftK = totalShiftStops * cal.k_per_stop;

    // 3. Adaptive Pre-Paper Highlight Shoulder (asymptote strictly inside [logh_min, logh_max]!)

    const float post995    = shoulderStop(m) + totalShiftStops;
    const float post10     = m.s10  + totalShiftStops;
    const float overflowHi = std::max(0.0f, post995 - paperHiStops);
    const float overflowSh = std::max(0.0f, (-paperShStops * 0.72f) - post10);

    const float shProt = clampf(ctrl.shoulder_protect, 0.0f, 1.0f);
    const float hiKneeDrop = std::min(0.28f, 0.10f * overflowHi) * cal.k_per_stop * shProt;
    const float hiKneeK    = cal.k_hi_knee - hiKneeDrop;
    const float hiRoomK    = std::max(cal.k_white - hiKneeK, 0.05f);
    const float hiRatio    = overflowHi / std::max(paperHiStops - 1.1f, 0.5f);
    const float adaptiveP  = 1.15f + 3.05f / (1.0f + 2.4f * hiRatio);
    // When shoulder_protect < 1, blend stiffness smoothly toward crisp 5.5
    const float hiPower    = clampf(5.5f + shProt * (adaptiveP - 5.5f), 1.15f, 6.0f);

    // 4. Film-Base Low-Key Slope Gain g + Monotonic Shadow-Toe Protection (prevents steep RA-4
    //    papers like Endura Premier from crushing deep shadows while keeping Shadow Detail responsive!).
    const float postBase        = m.s_base + totalShiftStops;
    const float targetShStops   = std::min(paperShStops, 3.25f);
    const float sceneDarkSpan   = std::max(0.0f - postBase, 0.65f);
    const float baseLiftDeficit = std::max(0.0f, postBase - (-targetShStops * 0.78f));
    const float lowKeySlopeStr  = smoothStep(0.10f, 0.75f, baseLiftDeficit);
    const float rawG            = clampf(targetShStops / sceneDarkSpan, 1.0f, 1.32f);
    const float shSlopeG        = 1.0f + lowKeySlopeStr * (rawG - 1.0f);

    const float shOpenScale  = clampf(ctrl.shadow_open, 0.0f, 1.0f);
    const float autoOpen     = clampf(0.12f + 0.14f * std::min(overflowSh, 1.6f), 0.0f, 0.30f) * shOpenScale;
    const float manualOpen   = clampf(manual_shadow_detail, 0.0f, 1.0f) * 0.35f;
    // Attenuate auto-open only when pulling up lifted film bases; NEVER disable user's manual Shadow Detail!
    // Reduce automatic paper dodge for wide scans. Leave manual detail intact.
    const float paperOpen = m.integrate_tail
        ? autoOpen * (1.0f - 0.38f * smoothStep(1.2f, 3.0f, m.body_span)) : autoOpen;
    const float mergedOpen   = std::min(paperOpen * (1.0f - 0.85f * lowKeySlopeStr) + manualOpen, 0.45f);

    const float shSpanK  = std::max(std::min(cal.k_mid - cal.k_black, 3.2f * cal.k_per_stop), 0.20f);
    const float shFloorK = cal.k_black - 0.25f * cal.k_per_stop;

    st.tone.flags_and_pad[0]  = 1u; // kPrintToneFlagCurve
    st.tone.flags_and_pad[1]  = 0u;
    st.tone.flags_and_pad[2]  = 0u;
    st.tone.flags_and_pad[3]  = 0u;
    st.tone.anchors[0]        = shiftK;
    st.tone.anchors[1]        = cal.sign_dir;
    st.tone.anchors[2]        = cal.k_mid;
    st.tone.anchors[3]        = cal.k_origin;
    st.tone.hi_curve[0]       = hiKneeK;
    st.tone.hi_curve[1]       = hiRoomK;
    st.tone.hi_curve[2]       = hiPower;
    st.tone.hi_curve[3]       = cal.k_per_stop;
    fitScanShoulder(st, m, rawShiftStops, paperHiStops, shProt, 0.76f * paperHiStops, false);
    st.tone.sh_curve[0]       = mergedOpen;
    st.tone.sh_curve[1]       = shSpanK;
    st.tone.sh_curve[2]       = shSlopeG;
    st.tone.sh_curve[3]       = cal.k_black;
    st.tone.sh_guard_dodge[0] = shFloorK;
    st.tone.sh_guard_dodge[1] = clampf(manual_highlight_detail, 0.0f, 1.0f);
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
    float auto_crossover_slope_strength,
    float auto_crossover_cast_strength,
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
    const auto& crossCells = (hasSeparateGlobal && !globalCells.empty()) ? globalCells : primaryCells;

    // 1. Neutral-Weighted Auto-Crossover & Cast Stabilization (Scans only, color only!)
    const float slopeStr = clampf(auto_crossover_slope_strength, 0.0f, 1.0f);
    const float castStr  = clampf(auto_crossover_cast_strength,  0.0f, 1.0f);
    float slopeR = 1.0f, slopeB = 1.0f, pivotG = 0.0f, shiftR = 0.0f, shiftB = 0.0f;

    if (is_scan && !is_mono && (slopeStr > 1e-4f || castStr > 1e-4f) && crossCells.size() >= 16) {
        std::vector<WeightedVal> drVals, dbVals;
        drVals.reserve(crossCells.size());
        dbVals.reserve(crossCells.size());
        double totW = 0.0;
        for (const auto& c : crossCells) {
            drVals.push_back({c.ex - c.ey, c.w});
            dbVals.push_back({c.ez - c.ey, c.w});
            totW += static_cast<double>(c.w);
        }
        std::sort(drVals.begin(), drVals.end(), cmpVal);
        std::sort(dbVals.begin(), dbVals.end(), cmpVal);
        const float drMed = weightedPercentileSorted(drVals, totW, 0.50f);
        const float dbMed = weightedPercentileSorted(dbVals, totW, 0.50f);

        std::vector<double> wNeut(crossCells.size(), 0.0);
        double wSum = 0.0, rSum = 0.0, gSum = 0.0, bSum = 0.0;
        constexpr double kInvTwoSigma2 = 1.0 / (2.0 * 0.12 * 0.12);
        for (size_t i = 0; i < crossCells.size(); ++i) {
            const auto& c = crossCells[i];
            const double dr = static_cast<double>((c.ex - drMed) - c.ey);
            const double db = static_cast<double>((c.ez - dbMed) - c.ey);
            const double wn = static_cast<double>(c.w) * std::exp(-(dr * dr + db * db) * kInvTwoSigma2);
            wNeut[i] = wn;
            wSum += wn;
            rSum += wn * static_cast<double>(c.ex);
            gSum += wn * static_cast<double>(c.ey);
            bSum += wn * static_cast<double>(c.ez);
        }
        if (wSum > 1.0) {
            const double rBar = rSum / wSum;
            const double gBar = gSum / wSum;
            const double bBar = bSum / wSum;
            double varG = 0.0, covRG = 0.0, covBG = 0.0;
            for (size_t i = 0; i < crossCells.size(); ++i) {
                const double w  = wNeut[i];
                const double dg = static_cast<double>(crossCells[i].ey) - gBar;
                varG  += w * dg * dg;
                covRG += w * (static_cast<double>(crossCells[i].ex) - rBar) * dg;
                covBG += w * (static_cast<double>(crossCells[i].ez) - bBar) * dg;
            }
            const float stdG = static_cast<float>(std::sqrt(varG / wSum));
            pivotG = static_cast<float>(gBar);
            const float relW = smoothStep(1.5f, 8.0f, static_cast<float>(wSum));
            const float rel  = smoothStep(0.08f, 0.22f, stdG) * relW;
            const float castR = static_cast<float>(rBar - gBar);
            const float castB = static_cast<float>(bBar - gBar);
            if (slopeStr > 1e-4f && varG > 1e-5) {
                const float mR = clampf(static_cast<float>(covRG / varG), 0.72f, 1.38f);
                const float mB = clampf(static_cast<float>(covBG / varG), 0.72f, 1.38f);
                slopeR = 1.0f / (1.0f + 0.88f * slopeStr * rel * (mR - 1.0f));
                slopeB = 1.0f / (1.0f + 0.88f * slopeStr * rel * (mB - 1.0f));
                // Pivot slope correction cleanly around each channel's own centroid (rBar, bBar)
                // so slope correction never alters mean white balance when castStr == 0 (picked neutral / roll).
                shiftR = castR * (1.0f - slopeR);
                shiftB = castB * (1.0f - slopeB);
            }
            if (castStr > 1e-4f) {
                // C1 smooth asymmetric cast pull (strongly clears cyan/cold casts, gently keeps warm sunlight!)
                const float pullR = 0.40f + 0.25f * smoothStep(0.02f, -0.02f, castR);
                const float pullB = 0.40f + 0.32f * smoothStep(-0.02f, 0.02f, castB);
                shiftR += castStr * relW * (-pullR * castR + 0.010f * kStop);
                shiftB += castStr * relW * (-pullB * castB - 0.016f * kStop);
            }
        }
    }

    auto cellStops = [&](const CellE& c) noexcept -> float {
        if (is_mono) return c.ey * invStop;
        const float r = pivotG + (c.ex - pivotG) * slopeR + shiftR;
        const float g = c.ey;
        const float b = pivotG + (c.ez - pivotG) * slopeB + shiftB;
        return (0.25f * r + 0.65f * g + 0.10f * b) * invStop;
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
    measureTones(out, allW, subjectW, skyBias, is_scan && !explicit_meter_rect);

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
    out.crossover_slope_r = slopeR;
    out.crossover_slope_b = slopeB;
    out.crossover_pivot_g = pivotG;
    out.crossover_shift_r = shiftR;
    out.crossover_shift_b = shiftB;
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
    if (ctrl.mode == PrintToneMode::Off || !m.valid) {
        st.valid = true;
        return st;
    }

    const float iqrMid       = clampf(0.5f * (m.s25 + m.s75), m.s50 - 1.2f, m.s50 + 1.2f);
    const float medKey       = 0.72f * m.s50 + 0.28f * iqrMid;
    const float bimodalShare = smoothStep(1.8f, 4.2f, m.s75 - m.s25);
    const float sKey         = medKey + (0.65f * bimodalShare) * (m.trimmed_mean - medKey);
    const float hiSpan98     = std::max(m.s98  - sKey, 0.2f);
    auto meterShift = [&](float tail) {
        const float hiSpan995    = std::max(tail - sKey, 0.2f);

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
                                  * smoothStep(0.4f, 2.0f, tail);
            const float thinRoom  = is_scan ? smoothStep(1.0f, -2.5f, tail) : 0.0f;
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
        return rawShiftStops;
    };
    const float rawShiftStops = scanShift(m, meterShift, 2.65f, 6.2f);

    const float userTrimStops   = clampf(ctrl.user_trim_ev, -6.0f, 6.0f);
    const float totalShiftStops = rawShiftStops + userTrimStops;
    const float shiftE          = totalShiftStops * kStop;

    // Adaptive Highlight Shoulder aligned with Endura-grade Digital Reference v2 (spans -3.4..+4.2 stops)
    constexpr float kPaperHiStops = 3.80f;
    constexpr float kPaperShStops = 3.35f;
    const float post995 = shoulderStop(m) + totalShiftStops;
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
    const float drReliability = m.integrate_tail
        ? std::max(smoothStep(0.9f, 2.4f, m.s75 - m.s25),
                   0.90f * smoothStep(1.0f, 2.5f, m.body_span))
        : smoothStep(1.5f, 3.2f, drSpan);
    const float blackDeficit  = std::max(0.0f, post01 + (m.integrate_tail ? 3.24f : 2.95f));
    const float anchorShare   = smoothStep(0.06f, 0.70f, blackDeficit) * drReliability;
    // The shader starts steepening below middle grey. Account for the
    // integrated knee when estimating the gain needed for a rich black.
    const float rawG = m.integrate_tail
        ? clampf(1.0f + (3.15f + post01) / std::max(-post01 - 0.65f, 0.75f), 1.0f, 1.74f)
        : clampf(std::abs(kTargetBlackStops) / std::max(-post01, 0.75f), 1.0f, 1.62f);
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
    fitScanShoulder(st, m, rawShiftStops, kHiWhiteStops, shProt, 3.24f, true);
    st.tone.sh_curve[0]       = mergedOpen;
    st.tone.sh_curve[1]       = shSpanE;
    st.tone.sh_curve[2]       = shSlopeG;
    st.tone.sh_curve[3]       = shBlackE;
    st.tone.sh_guard_dodge[0] = shFloorE;
    st.tone.sh_guard_dodge[1] = clampf(manual_highlight_detail, 0.0f, 1.0f);
    st.tone.sh_guard_dodge[2] = 0.0f;
    st.tone.sh_guard_dodge[3] = 0.0f;

    st.crossover_slope_r  = is_mono ? 1.0f : m.crossover_slope_r;
    st.crossover_slope_b  = is_mono ? 1.0f : m.crossover_slope_b;
    st.crossover_pivot_g  = is_mono ? 0.0f : m.crossover_pivot_g;
    st.crossover_shift_r  = is_mono ? 0.0f : m.crossover_shift_r;
    st.crossover_shift_b  = is_mono ? 0.0f : m.crossover_shift_b;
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
    if (!has_state_ || sceneCut || raw.integrate_tail != ema_.integrate_tail || alpha >= 0.999f) {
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
    if (raw.integrate_tail) {
        for (size_t i = 0; i < raw.upper_tail.size(); ++i)
            blend(ema_.upper_tail[i], raw.upper_tail[i]);
    }
    blend(ema_.body_span, raw.body_span);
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
    blend(ema_.crossover_slope_r, raw.crossover_slope_r);
    blend(ema_.crossover_slope_b, raw.crossover_slope_b);
    blend(ema_.crossover_pivot_g, raw.crossover_pivot_g);
    blend(ema_.crossover_shift_r, raw.crossover_shift_r);
    blend(ema_.crossover_shift_b, raw.crossover_shift_b);
    ema_.valid = true;
    return ema_;
}

} // namespace film::print
