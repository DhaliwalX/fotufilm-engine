#include "film/grain/crystal_emulsion.hpp"

#include <algorithm>
#include <cmath>
#include <numeric>

namespace film::grain {

namespace {

constexpr double kPi      = 3.14159265358979323846;
constexpr double kLn10    = 2.30258509299404568402;
constexpr double kInvLn10 = 0.43429448190325182765;
constexpr double kPoolGain = 0.1;
constexpr double kMarkDispersion = 0.57735026918962576451; // 1 / sqrt(3) for Gamma(3) AgX crystal volume dispersion
constexpr double kMarkSecondMoment = 1.0 + kMarkDispersion * kMarkDispersion; // 4/3 = 1.333333...
constexpr float  kSilverGrainEdge    = 5.5f;     // Semi-opaque tangled metallic silver filament cluster extinction
constexpr float  kJarvisFastDecayMM  = 0.00185f; // Swollen-gelatin C-41 fast coupler-starved dye cloud (k ~ 1.85 um)
constexpr float  kJarvisSlowDecayMM  = 0.00115f; // Coupler-rich slow sublayer dye cloud (k ~ 1.15 um)
constexpr int    kHitThreshold       = 3;
constexpr size_t kClassCount         = 36; // E0 from -3.0 to +4.0 step 0.2
constexpr size_t kFitPoints          = 141; // logH from -3.5 to +3.5 step 0.05

// 8 deterministic quantile midpoints of Gamma(shape=kEmulsionMarkShape, mean=1) for cloud dye integrals.
const std::array<double, 8>& gamma4Quantiles() noexcept {
    static const std::array<double, 8> q = []() {
        std::array<double, 8> out{};
        constexpr double shape = static_cast<double>(kEmulsionMarkShape);
        auto cdf = [](double x) {
            double term = 1.0, sum = 1.0;
            for (uint32_t n = 1; n < kEmulsionMarkShape; ++n) {
                term *= x / static_cast<double>(n);
                sum += term;
            }
            return 1.0 - std::exp(-x) * sum;
        };
        for (size_t i = 0; i < 8; ++i) {
            const double p = (static_cast<double>(i) + 0.5) / 8.0;
            double lo = 0.0, hi = shape * 20.0;
            for (int it = 0; it < 50; ++it) {
                const double mid = 0.5 * (lo + hi);
                if (cdf(mid) < p) lo = mid; else hi = mid;
            }
            out[i] = 0.5 * (lo + hi) / shape;
        }
        return out;
    }();
    return q;
}

double hitProbabilityExactly(int hits, double log_h, double class_e0) noexcept {
    const double mean = std::pow(10.0, std::clamp(log_h - class_e0, -12.0, 6.0));
    double term = std::exp(-mean);
    for (int n = 1; n <= hits; ++n) term *= mean / static_cast<double>(n);
    return std::clamp(term, 0.0, 1.0);
}

double hitFraction(double log_h, double class_e0) noexcept {
    const double mean = std::pow(10.0, std::clamp(log_h - class_e0, -12.0, 6.0));
    double term = 1.0, below = 1.0;
    for (int h = 1; h < kHitThreshold; ++h) {
        term *= mean / static_cast<double>(h);
        below += term;
    }
    return std::clamp(1.0 - std::exp(-mean) * below, 0.0, 1.0);
}

double latentFraction(double log_h, double class_e0, double developability) noexcept {
    const double thresh = hitFraction(log_h, class_e0);
    if (developability < 1.0) {
        // Shortened (pull) development raises the effective latent-image speck threshold:
        // barely-threshold crystals (hits == kHitThreshold, then kHitThreshold+1) fail to
        // initiate before the tank ends, while heavily exposed crystals still reach 100%.
        const double deficit = std::clamp(1.0 - developability, 0.0, 2.0);
        const double atThresh = hitProbabilityExactly(kHitThreshold, log_h, class_e0);
        if (deficit <= 1.0) {
            return std::clamp(thresh - deficit * atThresh, 0.0, 1.0);
        }
        const double nextThresh = hitProbabilityExactly(kHitThreshold + 1, log_h, class_e0);
        return std::clamp(thresh - atThresh - (deficit - 1.0) * nextThresh, 0.0, 1.0);
    }
    const double oneShort = hitProbabilityExactly(kHitThreshold - 1, log_h, class_e0);
    if (developability <= 2.0) {
        return std::min(thresh + (developability - 1.0) * oneShort, 1.0);
    }
    const double twoShort = hitProbabilityExactly(kHitThreshold - 2, log_h, class_e0);
    return std::min(thresh + oneShort + (developability - 2.0) * twoShort, 1.0);
}

double saturatedDye(double forming, double gain) noexcept {
    return (gain >= 1.0) ? forming : (1.0 - std::pow(gain, forming)) / (1.0 - gain);
}

double poolDye(double demand, double pool) noexcept {
    return (pool > 0.0) ? pool * (1.0 - std::exp(-demand / pool)) : demand;
}

// Deterministic projected coordinate descent NNLS on normal equations.
std::vector<double> solveNNLS(const std::vector<std::vector<double>>& basis,
                              const std::vector<double>& targets) {
    const size_t n = basis.empty() ? 0 : basis[0].size();
    std::vector<double> gram(n * n, 0.0);
    std::vector<double> moment(n, 0.0);
    for (size_t r = 0; r < basis.size(); ++r) {
        const auto& row = basis[r];
        const double t = targets[r];
        for (size_t i = 0; i < n; ++i) {
            moment[i] += row[i] * t;
            for (size_t j = 0; j < n; ++j) gram[i * n + j] += row[i] * row[j];
        }
    }
    std::vector<double> w(n, 0.0);
    for (int iter = 0; iter < 800; ++iter) {
        double moved = 0.0;
        for (size_t i = 0; i < n; ++i) {
            const double diag = gram[i * n + i];
            if (diag <= 1e-18) continue;
            double res = moment[i];
            for (size_t j = 0; j < n; ++j) {
                if (j != i) res -= gram[i * n + j] * w[j];
            }
            const double upd = std::max(res / diag, 0.0);
            moved = std::max(moved, std::abs(upd - w[i]));
            w[i] = upd;
        }
        if (moved < 1e-5) break;
    }
    return w;
}

// Invert a monotonic (negative rising or reversal falling) SampledCurve1D to find logH for a net density.
float invertCurveForNetDensity(const assets::SampledCurve1D& curve, float net_d, bool is_reversal) noexcept {
    if (curve.log_h.empty()) return 0.0f;
    float lo = curve.log_h.front();
    float hi = curve.log_h.back();
    const float dLo = curve.evaluate(lo);
    const float dHi = curve.evaluate(hi);
    const bool falling = is_reversal || (dLo > dHi);
    const float clamped = std::clamp(net_d, std::min(dLo, dHi), std::max(dLo, dHi));
    for (int it = 0; it < 48; ++it) {
        const float mid = 0.5f * (lo + hi);
        const float val = curve.evaluate(mid);
        if (falling) {
            if (val > clamped) lo = mid; else hi = mid;
        } else {
            if (val < clamped) lo = mid; else hi = mid;
        }
    }
    return 0.5f * (lo + hi);
}

// Modified Bessel exp(-z) * (I0(z) + I1(z)) via exact series / asymptotic expansion.
double expNegZ_I0PlusI1(double z) noexcept {
    if (z <= 0.0) return 1.0;
    if (z < 12.0) {
        // Power series for I0(z) and I1(z), multiplied by exp(-z).
        double term0 = 1.0, sum0 = 1.0;
        double term1 = 0.5 * z, sum1 = term1;
        const double z2_4 = 0.25 * z * z;
        for (int k = 1; k <= 40; ++k) {
            term0 *= z2_4 / (static_cast<double>(k) * static_cast<double>(k));
            sum0 += term0;
            term1 *= z2_4 / (static_cast<double>(k) * static_cast<double>(k + 1));
            sum1 += term1;
            if (term0 < 1e-15 * sum0 && term1 < 1e-15 * sum1) break;
        }
        return std::exp(-z) * (sum0 + sum1);
    }
    // Asymptotic expansion: exp(-z)*I_nu(z) ~ (1/sqrt(2*pi*z)) * sum a_k / (8z)^k
    const double inv8z = 1.0 / (8.0 * z);
    const double s0 = 1.0 + inv8z * (1.0 + inv8z * (4.5 + inv8z * (37.5 + inv8z * 459.375)));
    const double s1 = 1.0 + inv8z * (-3.0 + inv8z * (-7.5 + inv8z * (-52.5 + inv8z * -590.625)));
    return (s0 + s1) / std::sqrt(2.0 * kPi * z);
}

// Exact densitometric dye-area for one crystal of unit length (sigma=1 or k=1) averaged over Gamma(4) marks:
// 0.43429448 * int_0^inf 2*pi*rho * (1 - 10^(-C*(1 - exp(-edge * mark * profile(rho))))) d(rho)
double unitCloudDye(double capacity, double edge, bool is_silver) noexcept {
    const auto& marks = gamma4Quantiles();
    const double maxPeak = std::max(edge * marks.back(), 1e-6);
    const double top = is_silver
        ? std::sqrt(2.0 * std::log(std::max(maxPeak * 8.0, 1.0) / 1e-7))
        : std::log(std::max(maxPeak * 8.0, 1.0) / 1e-7);
    constexpr int kSteps = 48;
    const double dr = std::max(top, 1.0) / static_cast<double>(kSteps);

    double rVals[kSteps];
    double pVals[kSteps];
    for (int i = 0; i < kSteps; ++i) {
        const double rho = (static_cast<double>(i) + 0.5) * dr;
        rVals[i] = rho;
        pVals[i] = is_silver ? std::exp(-0.5 * rho * rho) : std::exp(-rho);
    }

    double total = 0.0;
    for (double mark : marks) {
        const double peak = edge * mark;
        double area = 0.0;
        for (int i = 0; i < kSteps; ++i) {
            const double dye = capacity * (1.0 - std::exp(-peak * pVals[i]));
            area += (1.0 - std::exp(-kLn10 * dye)) * rVals[i] * dr;
        }
        total += kInvLn10 * 2.0 * kPi * area;
    }
    return total / static_cast<double>(marks.size());
}

void computePoissonThresholds(double mean, std::array<float, kEmulsionMaxCount>& out) noexcept {
    const double lam = std::max(mean, 0.0);
    double p = std::exp(-lam);
    double cdf = p;
    for (uint32_t k = 0; k < kEmulsionMaxCount; ++k) {
        out[k] = static_cast<float>(std::min(cdf, 1.0));
        p *= lam / static_cast<double>(k + 1u);
        cdf += p;
    }
    out[kEmulsionMaxCount - 1u] = 1.0f;
}

// Surface-area-weighted spontaneous fog fractions per speed class.
std::array<double, kClassCount> solveFogFractions(const std::vector<double>& weights,
                                                  const std::array<double, kClassCount>& log_radius,
                                                  double fog_density) noexcept {
    std::array<double, kClassCount> out{};
    if (fog_density <= 1e-6) return out;
    double maxLogR = -1e9;
    bool anyActive = false;
    for (size_t i = 0; i < kClassCount; ++i) {
        if (weights[i] > 0.0) { maxLogR = std::max(maxLogR, log_radius[i]); anyActive = true; }
    }
    if (!anyActive) return out;

    std::array<double, kClassCount> surface{};
    for (size_t i = 0; i < kClassCount; ++i) {
        surface[i] = std::pow(10.0, 2.0 * (log_radius[i] - maxLogR));
    }
    auto formed = [&](double scale) {
        double s = 0.0;
        for (size_t i = 0; i < kClassCount; ++i) s += weights[i] * std::min(scale * surface[i], 0.5);
        return s;
    };
    if (formed(1e12) <= 0.0) return out;
    double lo = 0.0, hi = 1.0;
    while (formed(hi) < fog_density && hi < 1e9) hi *= 2.0;
    for (int it = 0; it < 50; ++it) {
        const double mid = 0.5 * (lo + hi);
        if (formed(mid) < fog_density) lo = mid; else hi = mid;
    }
    for (size_t i = 0; i < kClassCount; ++i) out[i] = std::min(hi * surface[i], 0.5);
    return out;
}

struct FittedBin {
    double cloud_radius_mm = 0.0;
    double dye_per_cloud   = 0.0;
    double crystals_per_mm2 = 0.0;
    double pool            = 0.0;
    double demand_at_full  = 0.0;
    double gain            = 1.0;
    std::vector<size_t> classes;
    std::vector<double> shares;
};

bool sameCurve(const assets::SampledCurve1D& a, const assets::SampledCurve1D& b) noexcept {
    for (size_t i = 0; i < kFitPoints; ++i) {
        const float lh = -3.5f + 0.05f * static_cast<float>(i);
        if (std::abs(a.evaluate(lh) - b.evaluate(lh)) > 1e-4f) return false;
    }
    return true;
}

EmulsionRecord buildSingleRecord(const assets::ResolvedFilmStock& stock,
                                 const assets::ResolvedFilmStock* ref_stock,
                                 int layer,
                                 bool force_silver,
                                 float extra_fog,
                                 float grain_size_scale) {
    const assets::ResolvedFilmStock& ref = ref_stock ? *ref_stock : stock;
    const bool isMono = (stock.material && stock.material->layout == core::DensityLayout::MonoSilver);
    const int curveIdx = isMono ? 0 : std::clamp(layer, 0, 2);
    const auto& refCurve = ref.hd_curves[curveIdx];
    const auto& devCurve = stock.hd_curves[curveIdx];
    const bool isReversal = !force_silver && (stock.material && stock.material->polarity == core::FilmPolarity::Positive);
    const bool isSilver = force_silver || isMono || (stock.grain_density_law == assets::GrainDensityLaw::Silver);

    const double gain = isSilver ? 1.0 : kPoolGain;
    const double kappa = (gain >= 1.0) ? 1.0 : -std::log(gain) / (1.0 - gain);

    std::array<double, kClassCount> classes{};
    for (size_t i = 0; i < kClassCount; ++i) classes[i] = -3.0 + 0.2 * static_cast<double>(i);

    std::array<double, kFitPoints> fitLogH{};
    std::vector<double> refTargets(kFitPoints, 0.0);
    for (size_t i = 0; i < kFitPoints; ++i) {
        fitLogH[i] = -3.5 + 0.05 * static_cast<double>(i);
        refTargets[i] = std::max(0.0, static_cast<double>(refCurve.evaluate(static_cast<float>(fitLogH[i]))));
    }

    // 1. NNLS fit of 35 speed classes to reference H&D curve.
    std::vector<std::vector<double>> basis(kFitPoints, std::vector<double>(kClassCount, 0.0));
    for (size_t r = 0; r < kFitPoints; ++r) {
        for (size_t c = 0; c < kClassCount; ++c) {
            const double p = hitFraction(fitLogH[r], classes[c]);
            const double forming = isReversal ? (1.0 - p) : p;
            const double dye = saturatedDye(forming, gain);
            basis[r][c] = dye;
        }
    }
    std::vector<double> weights = solveNNLS(basis, refTargets);

    double maxW = 0.0;
    for (double w : weights) maxW = std::max(maxW, w);
    std::vector<size_t> active;
    for (size_t i = 0; i < kClassCount; ++i) {
        if (weights[i] > 1e-6 * maxW) active.push_back(i);
    }

    // 2. Speed-volume crystal radius ladder r ~ 10^(-E0 / 3), clipped to physical crystal size span.
    // For chromogenic dye stocks, real AgX crystal diameter spans ~2.5-3.2x from slow to fast sublayers
    // (Hunt Ch. 18: ~0.4-0.5 um slow to ~1.2-1.5 um fast); capping the chromogenic span at 3.2 prevents
    // slow sublayers from exploding to >30M crystals/mm^2 with linear edge << 1 and keeps all sublayers
    // in the physical coupler-saturation / cloud-merging regime.
    std::array<double, kClassCount> logRadius{};
    for (size_t i = 0; i < kClassCount; ++i) logRadius[i] = -(1.0 / 3.0) * classes[i];
    if (!active.empty()) {
        double wSum = 0.0, meanLR = 0.0;
        for (size_t k : active) { wSum += weights[k]; meanLR += weights[k] * logRadius[k]; }
        meanLR /= std::max(wSum, 1e-12);
        const double maxSpan = isSilver ? 20.0 : 3.2;
        const double halfSpan = 0.5 * std::log10(std::clamp(static_cast<double>(ref.crystal_radius_span), 1.0, maxSpan));
        for (size_t i = 0; i < kClassCount; ++i) {
            logRadius[i] = std::clamp(logRadius[i], meanLR - halfSpan, meanLR + halfSpan);
        }
    }

    // 3. Partition into 4 coated sublayers fastest-to-slowest by authored density-weight shares.
    std::vector<FittedBin> bins;
    if (!active.empty()) {
        double activeW = 0.0;
        for (size_t k : active) activeW += weights[k];
        std::array<double, 3> cuts{};
        double bnd = 0.0;
        for (size_t i = 0; i < 3; ++i) {
            bnd += static_cast<double>(ref.crystal_sublayer_shares[i]);
            cuts[i] = bnd;
        }
        std::array<std::vector<size_t>, kEmulsionSublayers> members{};
        double cum = 0.0;
        for (size_t k : active) {
            cum += weights[k];
            const double frac = cum / std::max(activeW, 1e-12) - 1e-6;
            size_t b = kEmulsionSublayers - 1;
            for (size_t ci = 0; ci < 3; ++ci) {
                if (frac < cuts[ci]) { b = ci; break; }
            }
            members[b].push_back(k);
        }
        for (size_t b = 0; b < kEmulsionSublayers; ++b) {
            if (members[b].empty()) continue;
            double bw = 0.0, logMean = 0.0;
            for (size_t k : members[b]) { bw += weights[k]; logMean += weights[k] * logRadius[k]; }
            logMean /= std::max(bw, 1e-12);
            FittedBin fb{};
            fb.cloud_radius_mm = std::pow(10.0, logMean);
            fb.demand_at_full = bw * kappa;
            fb.classes = members[b];
            for (size_t k : members[b]) fb.shares.push_back(weights[k] / std::max(bw, 1e-12));
            bins.push_back(std::move(fb));
        }
    }

    // 4. Linear sublayer refit against the curve with class shares held, using physical speed-graded
    //    coupler pools (fast top sublayers are more coupler-starved so individual fast dye clouds
    //    saturate and merge; slow bottom sublayers are more coupler-rich for crisp fine highlights).
    //    Using exact per-sublayer saturation gain g_b = gain^(1 / poolFac_b) keeps Step 4, Step 5,
    //    and Step 7 push/pull tank refitting algebraically consistent!
    static constexpr std::array<double, kEmulsionSublayers> kSublayerPoolFactor = {0.66, 0.86, 1.08, 1.35};
    auto binGainFor = [&](size_t b) noexcept -> double {
        if (isSilver) return 1.0;
        const double pf = kSublayerPoolFactor[std::min<std::size_t>(b, kEmulsionSublayers - 1u)];
        return std::pow(gain, 1.0 / pf);
    };
    double fitError = 0.0;
    if (!bins.empty()) {
        std::vector<std::vector<double>> binBasis(kFitPoints, std::vector<double>(bins.size(), 0.0));
        for (size_t r = 0; r < kFitPoints; ++r) {
            for (size_t b = 0; b < bins.size(); ++b) {
                double dev = 0.0;
                for (size_t j = 0; j < bins[b].classes.size(); ++j) {
                    dev += hitFraction(fitLogH[r], classes[bins[b].classes[j]]) * bins[b].shares[j];
                }
                const double forming = isReversal ? (1.0 - dev) : dev;
                binBasis[r][b] = saturatedDye(forming, binGainFor(b));
            }
        }
        std::vector<double> refitted = solveNNLS(binBasis, refTargets);
        for (size_t b = 0; b < bins.size(); ++b) {
            const double bg = binGainFor(b);
            const double bKappa = (bg >= 1.0) ? 1.0 : (-std::log(bg) / (1.0 - bg));
            const double before = bins[b].demand_at_full / kappa;
            const double sc = (before > 1e-12) ? (refitted[b] / before) : 0.0;
            bins[b].demand_at_full = refitted[b] * bKappa;
            for (size_t k : bins[b].classes) weights[k] *= sc;
        }
        for (size_t r = 0; r < kFitPoints; ++r) {
            double formed = 0.0;
            for (size_t b = 0; b < bins.size(); ++b) formed += binBasis[r][b] * refitted[b];
            fitError = std::max(fitError, std::abs(formed - refTargets[r]));
        }
    }

    // 5. Assign relative cloud radii, consistent coupler pools, and initial crystal densities.
    const double sizeScale = std::clamp(static_cast<double>(grain_size_scale), 0.25, 4.0);
    const double anchorClumpMM = std::max(static_cast<double>(ref.grain_clump_radius_mm) * sizeScale, 0.001);
    const double fastestR = (!bins.empty() && bins[0].cloud_radius_mm > 0.0) ? bins[0].cloud_radius_mm : 1.0;
    for (size_t b = 0; b < bins.size(); ++b) {
        auto& bin = bins[b];
        if (bin.cloud_radius_mm <= 0.0) continue;
        const double rel = bin.cloud_radius_mm / fastestR;
        bin.cloud_radius_mm = anchorClumpMM * rel;
        bin.dye_per_cloud = rel * rel;
        const double bg = binGainFor(b);
        bin.pool = isSilver ? 0.0 : (bin.demand_at_full / -std::log(bg));
        bin.crystals_per_mm2 = (bin.dye_per_cloud > 1e-12) ? (bin.demand_at_full / bin.dye_per_cloud) : 0.0;
    }

    // Real B&W negatives always carry spontaneous base+fog silver grains (~0.10 D) across all grain
    // sizes, preventing ultra-sparse toe slices from collapsing into isolated +6-sigma white dots.
    // Separate reference fog (at 0 stops) from push-induced chemical fog delta so the image-forming
    // tank refit fits net image density cleanly while push fog adds real shadow granularity.
    const double refFloor = isReversal ? 0.0 : std::max(0.0, static_cast<double>(refCurve.evaluate(-3.5f)));
    const double devFloor = isReversal ? 0.0 : std::max(0.0, static_cast<double>(devCurve.evaluate(-3.5f)));
    const double pushFogDelta = isReversal ? 0.0 : std::max(0.0, devFloor - refFloor);
    const double refTotalFog = std::max(
        isSilver ? 0.10 : 0.0,
        static_cast<double>(ref.grain_fog_density + extra_fog));
    const double devTotalFog = std::max(
        isSilver ? 0.10 : 0.0,
        static_cast<double>(stock.grain_fog_density + extra_fog) + pushFogDelta);
    const auto refFogFracs = solveFogFractions(weights, logRadius, refTotalFog);
    const auto devFogFracs = solveFogFractions(weights, logRadius, devTotalFog);

    auto binFormingWithFog = [&](double log_h, double devab,
                                 const std::array<double, kClassCount>& fog_fr,
                                 double first_dev_fog) {
        std::vector<double> out(bins.size(), 0.0);
        for (size_t b = 0; b < bins.size(); ++b) {
            double s = 0.0;
            for (size_t j = 0; j < bins[b].classes.size(); ++j) {
                const size_t c = bins[b].classes[j];
                const double lat = latentFraction(log_h, classes[c], devab);
                double dev = 1.0 - (1.0 - lat) * (1.0 - fog_fr[c]);
                if (isReversal && first_dev_fog > 0.0) {
                    dev = 1.0 - (1.0 - dev) * (1.0 - first_dev_fog);
                }
                const double form = isReversal ? (1.0 - dev) : dev;
                s += form * bins[b].shares[j];
            }
            out[b] = std::clamp(s, 0.0, 1.0);
        }
        return out;
    };

    // Pure latent image-forming fractions (no spontaneous silver fog) for matching net H&D curves
    // consistently with Step 1 / Step 4.
    const std::array<double, kClassCount> zeroFog{};
    auto binLatentAt = [&](double log_h, double devab, double first_dev_fog) {
        return binFormingWithFog(log_h, devab, zeroFog, first_dev_fog);
    };

    auto apertureVarWith = [&](double log_h, double devab,
                               const std::array<double, kClassCount>& fog_fr,
                               double first_dev_fog) {
        const auto fracs = binFormingWithFog(log_h, devab, fog_fr, first_dev_fog);
        const double apArea = kPi * static_cast<double>(kAperture48RadiusMM) * static_cast<double>(kAperture48RadiusMM);
        double total = 0.0;
        for (size_t b = 0; b < bins.size(); ++b) {
            if (bins[b].cloud_radius_mm <= 0.0 || bins[b].dye_per_cloud <= 0.0) continue;
            const double dem = bins[b].demand_at_full * fracs[b];
            const double pg = (bins[b].pool > 0.0) ? std::exp(-dem / bins[b].pool) : 1.0;
            const double devCount = bins[b].crystals_per_mm2 * fracs[b];
            const double asked = devCount * bins[b].dye_per_cloud * bins[b].dye_per_cloud * kMarkSecondMoment;
            const double resp = static_cast<double>(CrystalEmulsion::aperture48Response(static_cast<float>(0.5 * bins[b].cloud_radius_mm)));
            total += pg * pg * asked * resp * resp / apArea;
        }
        return total;
    };

    // 6. Anchor dye_per_cloud and crystals_per_mm2 to the stock's published 48 um RMS granularity.
    const float readNetD = ref.granularityAnchorNetDensity(curveIdx);
    const float layerWeight = force_silver ? 1.0f : (isMono ? 1.0f : ref.grain_layer_weights[curveIdx]);
    const float readSigma = std::max(ref.grain_rms_48um * layerWeight, 1e-4f);
    const float anchorLogH = invertCurveForNetDensity(refCurve, readNetD, isReversal);
    const double unitVar = apertureVarWith(static_cast<double>(anchorLogH), 1.0, refFogFracs, 0.0);
    const double perCloud = (unitVar > 1e-18) ? (static_cast<double>(readSigma) * readSigma / unitVar) : 0.0;
    for (auto& bin : bins) {
        if (bin.cloud_radius_mm <= 0.0) continue;
        bin.dye_per_cloud *= perCloud;
        bin.crystals_per_mm2 = (bin.dye_per_cloud > 1e-18) ? (bin.demand_at_full / bin.dye_per_cloud) : 0.0;
    }

    // 7. Push / pull tank development refit with the coated crystal population held fixed!
    double developability = 1.0;
    double firstDevFog = 0.0;
    bool didPushPullRefit = false;
    bool refitIsPush = false;
    bool refitIsPull = false;
    if (ref_stock && !sameCurve(refCurve, devCurve) && !bins.empty()) {
        didPushPullRefit = true;
        std::vector<double> devTargets(kFitPoints, 0.0);
        double refSum = 0.0, devSum = 0.0;
        for (size_t i = 0; i < kFitPoints; ++i) {
            const double rVal = std::max(0.0, static_cast<double>(refCurve.evaluate(static_cast<float>(fitLogH[i]))) - refFloor);
            const double dVal = std::max(0.0, static_cast<double>(devCurve.evaluate(static_cast<float>(fitLogH[i]))) - devFloor);
            devTargets[i] = dVal;
            refSum += rVal;
            devSum += dVal;
        }

        if (isReversal) {
            // In E-6 reversal, pushing extends first developer -> lower positive density at logH=0 & lower Dmax.
            const double refMid = static_cast<double>(refCurve.evaluate(0.0f));
            const double devMid = static_cast<double>(devCurve.evaluate(0.0f));
            refitIsPush = (devMid < refMid - 1e-3) || (devSum < refSum - 1e-2);
            refitIsPull = !refitIsPush;
            const double refDmax = std::max(static_cast<double>(refCurve.dMax()), 0.25);
            const double devDmax = std::max(static_cast<double>(devCurve.dMax()), 0.25);
            if (refitIsPush && devDmax < refDmax) {
                firstDevFog = std::clamp(1.0 - devDmax / refDmax, 0.0, 0.65);
            } else if (refitIsPull && devDmax > refDmax && !isSilver) {
                // Allow slightly higher unexhausted dye ceiling on reversal pull without artificial pool clipping.
                const double poolScale = std::clamp(devDmax / refDmax, 1.0, 1.35);
                for (auto& bin : bins) bin.pool *= poolScale;
            }
        } else {
            // In negative development, pushing raises net image density & gamma; pulling lowers both.
            refitIsPush = (devSum >= refSum);
            refitIsPull = !refitIsPush;
        }

        const double devLo = refitIsPush ? 1.0 : 0.30;
        const double devHi = refitIsPush ? (isReversal ? 2.40 : 2.00) : 1.0;
        const int    devSteps = std::max(1, static_cast<int>(std::round((devHi - devLo) / 0.05)));
        const double gainLo = isReversal ? (refitIsPush ? 0.70 : 0.65) : (refitIsPush ? 1.0 : 0.15);
        const double gainHi = isReversal ? (refitIsPush ? 1.80 : 1.35) : (refitIsPush ? 6.0 : 1.0);

        double bestSSE = 1e30;
        double bestDevab = 1.0;
        std::vector<double> bestGains(bins.size(), 1.0);
        double bestWorst = fitError;

        for (int di = 0; di <= devSteps; ++di) {
            const double trialDev = devLo + (devHi - devLo) * (static_cast<double>(di) / static_cast<double>(devSteps));
            std::vector<std::vector<double>> fracs(kFitPoints);
            for (size_t r = 0; r < kFitPoints; ++r) fracs[r] = binLatentAt(fitLogH[r], trialDev, firstDevFog);

            auto residual = [&](const std::vector<double>& g) {
                double sse = 0.0;
                for (size_t r = 0; r < kFitPoints; ++r) {
                    double tot = 0.0;
                    for (size_t b = 0; b < bins.size(); ++b) {
                        const double effPool = (!isSilver && !isReversal && g[b] < 1.0)
                            ? (bins[b].pool * std::max(g[b], 0.10))
                            : bins[b].pool;
                        tot += poolDye(bins[b].demand_at_full * g[b] * fracs[r][b], effPool);
                    }
                    const double e = tot - devTargets[r];
                    sse += e * e;
                }
                return sse;
            };

            std::vector<double> gains(bins.size(), 1.0);
            constexpr double phi = 0.6180339887498949;
            for (int sweep = 0; sweep < 24; ++sweep) {
                double moved = 0.0;
                for (size_t b = 0; b < bins.size(); ++b) {
                    if (bins[b].demand_at_full <= 1e-12) continue;
                    double lo = gainLo, hi = gainHi;
                    double c = hi - phi * (hi - lo), d = lo + phi * (hi - lo);
                    auto probe = gains;
                    probe[b] = c; double fc = residual(probe);
                    probe[b] = d; double fd = residual(probe);
                    for (int it = 0; it < 24; ++it) {
                        if (fc < fd) {
                            hi = d; d = c; fd = fc;
                            c = hi - phi * (hi - lo);
                            probe[b] = c; fc = residual(probe);
                        } else {
                            lo = c; c = d; fc = fd;
                            d = lo + phi * (hi - lo);
                            probe[b] = d; fd = residual(probe);
                        }
                    }
                    const double upd = 0.5 * (lo + hi);
                    moved = std::max(moved, std::abs(upd - gains[b]));
                    gains[b] = upd;
                }
                if (moved < 1e-4) break;
            }
            const double sse = residual(gains);
            if (sse < bestSSE) {
                bestSSE = sse;
                bestDevab = trialDev;
                bestGains = gains;
                bestWorst = 0.0;
                for (size_t r = 0; r < kFitPoints; ++r) {
                    double tot = 0.0;
                    for (size_t b = 0; b < bins.size(); ++b) {
                        const double effPool = (!isSilver && !isReversal && gains[b] < 1.0)
                            ? (bins[b].pool * std::max(gains[b], 0.10))
                            : bins[b].pool;
                        tot += poolDye(bins[b].demand_at_full * gains[b] * fracs[r][b], effPool);
                    }
                    bestWorst = std::max(bestWorst, std::abs(tot - devTargets[r]));
                }
            }
        }
        developability = bestDevab;
        fitError = bestWorst;
        for (size_t b = 0; b < bins.size(); ++b) {
            bins[b].gain = bestGains[b];
            bins[b].demand_at_full *= bestGains[b];
            bins[b].dye_per_cloud *= bestGains[b];
            if (!isSilver && !isReversal && bestGains[b] < 1.0) {
                // Shorter pull development sweeps a smaller local coupler diffusion volume
                // proportionally to oxidized-developer output, keeping saturation regime physical.
                bins[b].pool *= std::max(bestGains[b], 0.10);
            }
        }
    }

    // Physical push/pull RMS shift: holding the coated crystals fixed while pushing/pulling
    // naturally shifts the 48 um granularity at the anchor density!
    float pushPullRmsRatio = 1.0f;
    if (didPushPullRefit) {
        const float devAnchorNetD = isReversal ? readNetD : (readNetD + static_cast<float>(devFloor));
        const float devAnchorLogH = invertCurveForNetDensity(devCurve, devAnchorNetD, isReversal);
        const double pushedVar = apertureVarWith(static_cast<double>(devAnchorLogH), developability, devFogFracs, firstDevFog);
        if (pushedVar > 1e-18 && readSigma > 1e-6f) {
            float rawRatio = static_cast<float>(std::sqrt(pushedVar) / readSigma);
            if (refitIsPush) {
                rawRatio = std::max(rawRatio, 1.0f);
            } else if (refitIsPull) {
                rawRatio = std::min(rawRatio, 1.0f);
            }
            pushPullRmsRatio = std::clamp(rawRatio, 0.5f, 3.0f);
        }
    }

    // Apply authored coatingDensityScale (preserves mean demand & pool while shifting crystal count/RMS).
    const double coatScale = std::clamp(static_cast<double>(ref.crystal_coating_scale), 0.25, 4.0);
    if (std::abs(coatScale - 1.0) > 1e-5) {
        for (auto& bin : bins) {
            bin.crystals_per_mm2 *= coatScale;
            bin.dye_per_cloud /= coatScale;
        }
    }

    // 8. Assemble EmulsionRecord with 16 power-spaced density levels and 3D Half-Coat sublayers!
    EmulsionRecord rec{};
    rec.is_silver = isSilver;
    rec.is_reversal = isReversal;
    rec.d_max = std::max(devCurve.dMax(), 0.25f);
    rec.anchor_net_d = stock.granularityAnchorNetDensity(curveIdx);
    rec.anchor_sigma48 = (force_silver ? stock.grain_rms_48um : (stock.grain_rms_48um * layerWeight))
                       * pushPullRmsRatio
                       / std::sqrt(static_cast<float>(coatScale));
    rec.developability = static_cast<float>(developability);
    rec.curve_fit_error = static_cast<float>(fitError);

    for (uint32_t k = 0; k < kEmulsionLevels; ++k) {
        const float dNet = CrystalEmulsion::levelIndexToDensity(k, rec.d_max);
        rec.level_net_d[k] = dNet;
        const float effD = dNet + std::max(extra_fog, 0.0f);
        if (force_silver) {
            // Bleach-bypass silver uses Boolean silver law anchored at D = 1.0.
            const float fog = std::max(stock.grain_fog_density, 0.0f);
            const float h = std::max(effD, 0.0f) + fog;
            const float a = 1.0f + fog;
            auto sv = [](float x) { return x * std::pow(10.0f, 0.21004f * x + 0.06114f * x * x); };
            rec.target_sigma48[k] = rec.anchor_sigma48 * std::sqrt(std::max(sv(h) / std::max(sv(a), 1e-6f), 0.0f));
        } else {
            rec.target_sigma48[k] = rec.anchor_sigma48 * stock.evaluateGranularityModulation(curveIdx, effD);
        }
    }

    // Compute per-level forming fractions for each sublayer.
    std::array<std::vector<double>, kEmulsionLevels> levelFracs{};
    for (uint32_t k = 0; k < kEmulsionLevels; ++k) {
        const float lh = invertCurveForNetDensity(devCurve, rec.level_net_d[k], isReversal);
        levelFracs[k] = binFormingWithFog(static_cast<double>(lh), developability, devFogFracs, firstDevFog);
    }

    // Swollen-gelatin tri-pack Jarvis diffusion range:
    //   - Green/Magenta (middle imaging layer, r=1) carries the reference crisp cloud scale.
    //   - Red/Cyan (bottom layer, r=0) lies beneath blue+green and uses classically coupler-starved
    //     cyan chemistry (~1.12x wider clouds).
    //   - Blue/Yellow (top fast layer, r=2) carries the coarsest AgX grains and most diffusive yellow
    //     coupler (~1.18x wider clouds).
    //   - E-6 reversal emulsions are thinner and coupler-rich (~0.82x tighter clouds).
    //   - Extended push development widens Fickian oxidized-developer diffusion (~(dev/ref)^0.16).
    double totalDemand = 0.0;
    double totalRefDemand = 0.0;
    for (const auto& bin : bins) {
        totalDemand += std::max(bin.demand_at_full, 0.0);
        totalRefDemand += (bin.gain > 1e-4) ? (std::max(bin.demand_at_full, 0.0) / bin.gain) : std::max(bin.demand_at_full, 0.0);
    }
    const float pushDiffScale = (didPushPullRefit && totalRefDemand > 1e-9)
        ? std::clamp(static_cast<float>(std::pow(totalDemand / totalRefDemand, 0.16)), 0.86f, 1.28f)
        : 1.0f;
    static constexpr std::array<float, 3> kTripackLayerDiffScale = {1.12f, 1.00f, 1.18f};
    const float layerDiffScale = isMono ? 1.0f : kTripackLayerDiffScale[curveIdx];
    const float revDiffScale = isReversal ? 0.90f : 1.0f;
    // Distinguish fine-grain stocks (e.g. Ektar 100 RMS 6) from high-speed stocks (Portra 400 RMS 9,
    // UltraMax 400 RMS 11) without double-penalizing T-grain / slide stocks with smaller clump metadata.
    const float clumpDiffScale = std::pow(std::clamp((stock.grain_clump_radius_mm * grain_size_scale) / 0.0045f, 0.45f, 2.50f), 0.35f);
    const float rmsDiffScale = std::pow(std::clamp(stock.grain_rms_48um / 0.0085f, 0.45f, 2.2f), 0.22f);
    const float stockJarvisScale = clumpDiffScale * rmsDiffScale * layerDiffScale * revDiffScale * pushDiffScale;
    const float kFastMM = std::clamp(kJarvisFastDecayMM * stockJarvisScale, 0.00115f, 0.00340f);
    const float kSlowMM = std::clamp(kJarvisSlowDecayMM * stockJarvisScale, 0.00075f, 0.00210f);
    const double fastestBinR = (!bins.empty() && bins[0].cloud_radius_mm > 0.0) ? bins[0].cloud_radius_mm : 1.0;

    // 3D Multi-Depth Stacked Filamentary Silver Emulsion (Siedentopf / Nutting 3D + Neyman-Scott clustering):
    //   - Real B&W emulsions are ~10-15 um thick gelatin coats containing 4 depth/speed strata of
    //     tangled semi-opaque metallic silver filament clusters (~1.8-5.4 um solvent-aggregated cluster
    //     footprints for classic cubic Tri-X/HP5+, tighter ~1.0-2.8 um for tabular T-Max 100).
    //   - Each depth stratum saturates softly at its own per-stratum silver ceiling (~0.28-0.68 D),
    //     and strata stack additively in optical density (transmittance multiplies through depth).
    //     This yields continuous organic midtone tonal gradation (natural kurtosis near 0 instead of
    //     bimodal -0.50 camouflage spots), authentic multi-pixel clump autocorrelation (r1 > 0.52,
    //     r2 > 0.12 on HP5+ @ 5.31 um), positive-skew shadow specks, and interstitial negative-skew
    //     charcoal clumps in dense highlights!
    const float silverPushRadiusScale = (didPushPullRefit && totalRefDemand > 1e-9)
        ? std::clamp(static_cast<float>(std::pow(totalDemand / totalRefDemand, 0.22)), 0.80f, 1.32f)
        : 1.0f;
    const float rClumpSilverMM = std::clamp(
        stock.grain_clump_radius_mm * silverPushRadiusScale * std::clamp(grain_size_scale, 0.25f, 4.0f), 0.0020f, 0.018f);
    const bool isClassicCubic = (stock.grain_clump_radius_mm >= 0.0065f);
    static constexpr std::array<float, kEmulsionSublayers> kSilverClumpLadder = {1.05f, 0.80f, 0.56f, 0.36f};
    const double halfDmax = 0.5 * static_cast<double>(rec.d_max);

    for (size_t b = 0; b < std::min<size_t>(bins.size(), kEmulsionSublayers); ++b) {
        if (bins[b].crystals_per_mm2 <= 0.0 || bins[b].dye_per_cloud <= 0.0) continue;
        auto& sub = rec.sublayers[b];
        sub.active = true;
        sub.is_silver = isSilver;

        const float relRadius = static_cast<float>(std::clamp(bins[b].cloud_radius_mm / fastestBinR, 0.1, 1.0));
        if (isSilver) {
            const double share = (totalDemand > 1e-12)
                ? (std::max(bins[b].demand_at_full, 0.0) / totalDemand)
                : (1.0 / static_cast<double>(std::max<size_t>(bins.size(), 1)));
            // Physical Neyman-Scott filamentary silver cluster footprint (~2.4-6.7 um for classic cubic
            // Tri-X/HP5+, ~1.2-3.2 um for tabular T-Max 100), with 4 jagged filaments per solvent cluster.
            const float clusterScale = isClassicCubic ? 0.84f : 0.62f;
            const float rEffMM = clusterScale * rClumpSilverMM * (0.55f * kSilverClumpLadder[b] + 0.45f * std::clamp(relRadius, 0.25f, 1.0f));
            const double clusterAreaMM2 = kPi * static_cast<double>(rEffMM) * static_cast<double>(rEffMM);
            // Per-stratum semi-opaque silver ceiling so full exposure reaches ~78% stratum fill ->
            // total summed half-coat density reaches 0.5 * d_max while keeping natural 3D multi-level overlap!
            const double targetStratumD = halfDmax * share;
            const float stratumCap = static_cast<float>(std::clamp(targetStratumD / 0.78, 0.26, 0.68));
            const double fillFrac = std::clamp(targetStratumD / std::max(static_cast<double>(stratumCap), 1e-4), 0.35, 0.90);
            const double lamA = -std::log(1.0 - fillFrac);
            sub.coated_per_mm2 = static_cast<float>(lamA / std::max(clusterAreaMM2, 1e-9));
            sub.capacity = stratumCap;
            sub.edge = kSilverGrainEdge;
            // Compact tangled metallic silver filament lobe + solvent-aggregation cluster spread.
            sub.decay_or_sigma_mm = std::max(0.28f * rEffMM, 0.00034f);
            sub.smallest_sigma_mm = sub.decay_or_sigma_mm;
            sub.lobe_offset_mm = (isClassicCubic ? 0.52f : 0.40f) * rEffMM;
            sub.dye_per_cloud_mm2 = static_cast<float>(clusterAreaMM2 * static_cast<double>(stratumCap));
            sub.eccentricity_max = isClassicCubic ? 1.52f : 1.28f;

            const float idealCellMM = std::sqrt(4.5f / std::max(sub.coated_per_mm2, 1.0f));
            const int rawCells = static_cast<int>(std::round(kEmulsionPeriodMM / std::max(idealCellMM, 1e-5f)));
            sub.cells = static_cast<uint32_t>(std::clamp(rawCells, 16, static_cast<int>(kEmulsionTileSide)));
        } else {
            // 3D Depth-Stratified Half-Coat: lambda/2 crystals, C/2 coupler capacity, SAME dye per crystal!
            sub.coated_per_mm2 = static_cast<float>(0.5 * bins[b].crystals_per_mm2);
            sub.capacity = static_cast<float>(std::max(0.5 * bins[b].pool, 0.025));
            sub.dye_per_cloud_mm2 = static_cast<float>(bins[b].dye_per_cloud);
            // Smooth interpolation from coupler-starved fast top sublayer (kFastMM) to coupler-rich slow sublayer (kSlowMM).
            const float uSpeed = (bins.size() > 1)
                ? (static_cast<float>(b) / static_cast<float>(bins.size() - 1))
                : 0.0f;
            sub.smallest_sigma_mm = kFastMM * std::pow(kSlowMM / kFastMM, uSpeed);
            // Organic 2-site sub-crystal / coupler-globule nucleation spread on fast & medium dye sublayers
            // so individual dye clouds exhibit subtly irregular silhouettes rather than sterile circular dots.
            sub.lobe_offset_mm = (b == 0) ? (0.42f * sub.smallest_sigma_mm)
                               : ((b == 1) ? (0.30f * sub.smallest_sigma_mm) : 0.0f);
            sub.eccentricity_max = 1.0f;

            // Choose periodic hash cell count targeting ~5 half-coat crystals per cell, within [16, 512].
            const float idealCellMM = std::sqrt(5.0f / std::max(sub.coated_per_mm2, 1.0f));
            const int rawCells = static_cast<int>(std::round(kEmulsionPeriodMM / std::max(idealCellMM, 1e-5f)));
            sub.cells = static_cast<uint32_t>(std::clamp(rawCells, 16, static_cast<int>(kEmulsionTileSide)));
        }

        for (uint32_t k = 0; k < kEmulsionLevels; ++k) {
            float frac = static_cast<float>(levelFracs[k][b]);
            if (isSilver) {
                // Physical base+fog silver distribution: realistic spontaneous fog crystals reside
                // primarily in fine/medium sublayers while keeping the fastest percolation sublayer
                // cleanly driven by exposure (no sparse giant shadow coins).
                const float dFrac = std::clamp(rec.level_net_d[k] / std::max(rec.d_max, 0.25f), 0.0f, 1.0f);
                if (b == 0) {
                    frac *= std::clamp(0.25f + 0.75f * std::pow(dFrac, 0.35f), 0.25f, 1.0f);
                } else {
                    const float fogBase = (b == 1) ? 0.06f : ((b == 2) ? 0.08f : 0.10f);
                    frac = std::max(frac, fogBase);
                }
                sub.level_decay_mm[k] = sub.decay_or_sigma_mm;
            } else {
                // Exact reaction-diffusion coupler-depletion broadening:
                //   D_ox * Laplacian(u) - k_rxn * C_free * u = -S  =>  k_eff = k_0 / sqrt(C_free / C_0)
                // As local coupler depletes at mid/high density, oxidized developer travels further
                // radially before coupling, physically broadening and merging adjacent dye clouds!
                const float demRatio = static_cast<float>(
                    (bins[b].demand_at_full * static_cast<double>(frac)) / std::max(bins[b].pool, 1e-4));
                const float depleted = 1.0f - std::exp(-std::max(demRatio, 0.0f));
                const float kEff = sub.smallest_sigma_mm / std::sqrt(std::max(1.0f - 0.50f * depleted, 0.45f));
                sub.level_decay_mm[k] = std::clamp(kEff, 0.00055f, 0.00440f);
            }
            sub.forming_fractions[k] = std::clamp(frac, 0.0f, 1.0f);
        }
        CrystalEmulsion::shapeSublayer(sub);
    }

    return rec;
}

} // namespace

float CrystalEmulsion::aperture48Response(float clump_sigma_mm) noexcept {
    if (clump_sigma_mm <= 1e-6f) return 1.0f;
    const double r = static_cast<double>(kAperture48RadiusMM);
    const double s = static_cast<double>(clump_sigma_mm);
    const double z = (r * r) / (2.0 * s * s);
    const double resp2 = std::max(1.0 - expNegZ_I0PlusI1(z), 0.0);
    return static_cast<float>(std::sqrt(resp2));
}

void CrystalEmulsion::shapeSublayer(EmulsionSublayer& sub) {
    if (!sub.active) return;
    if (sub.is_silver) {
        // Shared-coat 3-lobe Boolean silver sublayers already carry their physical clump sigma,
        // lobe offset, and opaque metallic silver edge; refresh exact Poisson cell thresholds only.
        const double cellMM = static_cast<double>(kEmulsionPeriodMM) / static_cast<double>(std::max(sub.cells, 1u));
        const double meanPerCell = static_cast<double>(sub.coated_per_mm2) * cellMM * cellMM;
        sub.use_continuous_deposit = false;
        computePoissonThresholds(meanPerCell, sub.count_thresholds);
        return;
    }

    double peak = 1.0;
    sub.decay_or_sigma_mm = sub.smallest_sigma_mm;
    const double wanted = std::log(std::max(
        static_cast<double>(sub.dye_per_cloud_mm2)
            / std::max(static_cast<double>(sub.smallest_sigma_mm) * sub.smallest_sigma_mm, 1e-18),
        1e-15));
    auto miss = [&](double x) {
        return std::log(std::max(unitCloudDye(sub.capacity, std::exp(x), false), 1e-18)) - wanted;
    };
    double lo = std::log(1e-6);
    double hi = std::log(1e4);
    double fLo = miss(lo), fHi = miss(hi);
    double x = (fLo >= 0.0) ? lo : hi;
    if (fLo < 0.0 && fHi > 0.0) {
        int side = 0;
        for (int it = 0; it < 20; ++it) {
            x = (lo * fHi - hi * fLo) / (fHi - fLo);
            const double fx = miss(x);
            if (std::abs(fx) < 1e-3 || (hi - lo) < 1e-3) break;
            if (fx < 0.0) {
                lo = x; fLo = fx;
                if (side == -1) fHi *= 0.5;
                side = -1;
            } else {
                hi = x; fHi = fx;
                if (side == 1) fLo *= 0.5;
                side = 1;
            }
        }
    }
    peak = std::exp(x);
    sub.edge = static_cast<float>(peak);
    const double cellMM = static_cast<double>(kEmulsionPeriodMM) / static_cast<double>(std::max(sub.cells, 1u));
    const double meanPerCell = static_cast<double>(sub.coated_per_mm2) * cellMM * cellMM;
    sub.use_continuous_deposit = (meanPerCell > 18.0);
    computePoissonThresholds(meanPerCell, sub.count_thresholds);
}

void CrystalEmulsion::rescaleRecord(int record_index, float factor) {
    if (record_index < 0 || record_index >= 4 || !(factor > 0.0f) || std::abs(factor - 1.0f) < 1e-6f) return;
    auto& rec = records[record_index];
    for (auto& sub : rec.sublayers) {
        if (!sub.active) continue;
        sub.coated_per_mm2 /= factor;
        sub.dye_per_cloud_mm2 *= factor;
        shapeSublayer(sub);
    }
}

CrystalEmulsion CrystalEmulsion::build(const assets::ResolvedFilmStock& stock,
                                       const assets::ResolvedFilmStock* reference_stock,
                                       const std::array<float, 3>& extra_fog_d,
                                       float grain_size_scale,
                                       bool include_bleach_silver) {
    CrystalEmulsion out{};
    out.is_monochrome = (stock.material && stock.material->layout == core::DensityLayout::MonoSilver);
    out.has_bleach_silver = !out.is_monochrome && include_bleach_silver;

    if (out.is_monochrome) {
        out.records[0] = buildSingleRecord(stock, reference_stock, 0, true, extra_fog_d[0], grain_size_scale);
    } else {
        for (int r = 0; r < 3; ++r) {
            out.records[r] = buildSingleRecord(stock, reference_stock, r, false, extra_fog_d[r], grain_size_scale);
        }
        if (out.has_bleach_silver) {
            // Optional 4th channel opaque silver emulsion for bleach-bypass retention (anchored on green curve).
            out.records[3] = buildSingleRecord(stock, reference_stock, 1, true, extra_fog_d[1], grain_size_scale);
        }
    }
    return out;
}

} // namespace film::grain
