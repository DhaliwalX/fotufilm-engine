#include "film/assets/spectral.hpp"

#include <algorithm>
#include <cmath>
#include <utility>
#include <vector>

namespace film::assets {

namespace {

constexpr Spectrum81 kCieX = {
    1.36800000e-03f, 2.23600000e-03f, 4.24300000e-03f, 7.65000000e-03f, 1.43100000e-02f, 2.31900000e-02f,
    4.35100000e-02f, 7.76300000e-02f, 1.34380000e-01f, 2.14770000e-01f, 2.83900000e-01f, 3.28500000e-01f,
    3.48280000e-01f, 3.48060000e-01f, 3.36200000e-01f, 3.18700000e-01f, 2.90800000e-01f, 2.51100000e-01f,
    1.95360000e-01f, 1.42100000e-01f, 9.56400000e-02f, 5.79500100e-02f, 3.20100000e-02f, 1.47000000e-02f,
    4.90000000e-03f, 2.40000000e-03f, 9.30000000e-03f, 2.91000000e-02f, 6.32700000e-02f, 1.09600000e-01f,
    1.65500000e-01f, 2.25749900e-01f, 2.90400000e-01f, 3.59700000e-01f, 4.33449900e-01f, 5.12050100e-01f,
    5.94500000e-01f, 6.78400000e-01f, 7.62100000e-01f, 8.42500000e-01f, 9.16300000e-01f, 9.78600000e-01f,
    1.02630000e+00f, 1.05670000e+00f, 1.06220000e+00f, 1.04560000e+00f, 1.00260000e+00f, 9.38400000e-01f,
    8.54449900e-01f, 7.51400000e-01f, 6.42400000e-01f, 5.41900000e-01f, 4.47900000e-01f, 3.60800000e-01f,
    2.83500000e-01f, 2.18700000e-01f, 1.64900000e-01f, 1.21200000e-01f, 8.74000000e-02f, 6.36000000e-02f,
    4.67700000e-02f, 3.29000000e-02f, 2.27000000e-02f, 1.58400000e-02f, 1.13591600e-02f, 8.11091600e-03f,
    5.79034600e-03f, 4.10945700e-03f, 2.89932700e-03f, 2.04919000e-03f, 1.43997100e-03f, 9.99949000e-04f,
    6.90079000e-04f, 4.76021000e-04f, 3.32301000e-04f, 2.34826000e-04f, 1.66151000e-04f, 1.17413000e-04f,
    8.30750000e-05f, 5.87070000e-05f, 4.15100000e-05f
};

constexpr Spectrum81 kCieY = {
    3.90000000e-05f, 6.40000000e-05f, 1.20000000e-04f, 2.17000000e-04f, 3.96000000e-04f, 6.40000000e-04f,
    1.21000000e-03f, 2.18000000e-03f, 4.00000000e-03f, 7.30000000e-03f, 1.16000000e-02f, 1.68400000e-02f,
    2.30000000e-02f, 2.98000000e-02f, 3.80000000e-02f, 4.80000000e-02f, 6.00000000e-02f, 7.39000000e-02f,
    9.09800000e-02f, 1.12600000e-01f, 1.39020000e-01f, 1.69300000e-01f, 2.08020000e-01f, 2.58600000e-01f,
    3.23000000e-01f, 4.07300000e-01f, 5.03000000e-01f, 6.08200000e-01f, 7.10000000e-01f, 7.93200000e-01f,
    8.62000000e-01f, 9.14850100e-01f, 9.54000000e-01f, 9.80300000e-01f, 9.94950100e-01f, 1.00000000e+00f,
    9.95000000e-01f, 9.78600000e-01f, 9.52000000e-01f, 9.15400000e-01f, 8.70000000e-01f, 8.16300000e-01f,
    7.57000000e-01f, 6.94900000e-01f, 6.31000000e-01f, 5.66800000e-01f, 5.03000000e-01f, 4.41200000e-01f,
    3.81000000e-01f, 3.21000000e-01f, 2.65000000e-01f, 2.17000000e-01f, 1.75000000e-01f, 1.38200000e-01f,
    1.07000000e-01f, 8.16000000e-02f, 6.10000000e-02f, 4.45800000e-02f, 3.20000000e-02f, 2.32000000e-02f,
    1.70000000e-02f, 1.19200000e-02f, 8.21000000e-03f, 5.72300000e-03f, 4.10200000e-03f, 2.92900000e-03f,
    2.09100000e-03f, 1.48400000e-03f, 1.04700000e-03f, 7.40000000e-04f, 5.20000000e-04f, 3.61100000e-04f,
    2.49200000e-04f, 1.71900000e-04f, 1.20000000e-04f, 8.48000000e-05f, 6.00000000e-05f, 4.24000000e-05f,
    3.00000000e-05f, 2.12000000e-05f, 1.49900000e-05f
};

constexpr Spectrum81 kCieZ = {
    6.45000100e-03f, 1.05499900e-02f, 2.00500100e-02f, 3.62100000e-02f, 6.78500100e-02f, 1.10200000e-01f,
    2.07400000e-01f, 3.71300000e-01f, 6.45600000e-01f, 1.03905010e+00f, 1.38560000e+00f, 1.62296000e+00f,
    1.74706000e+00f, 1.78260000e+00f, 1.77211000e+00f, 1.74410000e+00f, 1.66920000e+00f, 1.52810000e+00f,
    1.28764000e+00f, 1.04190000e+00f, 8.12950100e-01f, 6.16200000e-01f, 4.65180000e-01f, 3.53300000e-01f,
    2.72000000e-01f, 2.12300000e-01f, 1.58200000e-01f, 1.11700000e-01f, 7.82499900e-02f, 5.72500100e-02f,
    4.21600000e-02f, 2.98400000e-02f, 2.03000000e-02f, 1.34000000e-02f, 8.74999900e-03f, 5.74999900e-03f,
    3.90000000e-03f, 2.74999900e-03f, 2.10000000e-03f, 1.80000000e-03f, 1.65000100e-03f, 1.40000000e-03f,
    1.10000000e-03f, 1.00000000e-03f, 8.00000000e-04f, 6.00000000e-04f, 3.40000000e-04f, 2.40000000e-04f,
    1.90000000e-04f, 1.00000000e-04f, 5.00000000e-05f, 3.00000000e-05f, 2.00000000e-05f, 1.00000000e-05f,
    -0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f,
    0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f,
    0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f,
    0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f,
    0.00000000e+00f, 0.00000000e+00f, 0.00000000e+00f
};

constexpr Spectrum81 kD65Norm = {
    2.36463515e-02f, 2.47517925e-02f, 2.58572809e-02f, 3.25067246e-02f, 3.91562156e-02f, 4.12217906e-02f,
    4.32874130e-02f, 4.37477493e-02f, 4.42080856e-02f, 4.26112690e-02f, 4.10144997e-02f, 4.53161290e-02f,
    4.96178056e-02f, 5.24903532e-02f, 5.53633739e-02f, 5.55535838e-02f, 5.57437936e-02f, 5.50454111e-02f,
    5.43475018e-02f, 5.45987491e-02f, 5.48499965e-02f, 5.31674435e-02f, 5.14848906e-02f, 5.16131166e-02f,
    5.17418158e-02f, 5.13746446e-02f, 5.10074733e-02f, 5.02948960e-02f, 4.95823187e-02f, 5.02679259e-02f,
    5.09540063e-02f, 5.01770794e-02f, 4.94001526e-02f, 4.93149840e-02f, 4.92302885e-02f, 4.82730881e-02f,
    4.73158877e-02f, 4.64486348e-02f, 4.55813819e-02f, 4.54521622e-02f, 4.53229425e-02f, 4.36426607e-02f,
    4.19623789e-02f, 4.22748057e-02f, 4.25872325e-02f, 4.24908974e-02f, 4.23946095e-02f, 4.19450140e-02f,
    4.14954184e-02f, 4.04520558e-02f, 3.94087405e-02f, 3.95058800e-02f, 3.96030195e-02f, 3.87342052e-02f,
    3.78653908e-02f, 3.79098204e-02f, 3.79542501e-02f, 3.84423608e-02f, 3.89304715e-02f, 3.79856678e-02f,
    3.70408642e-02f, 3.50150344e-02f, 3.29892520e-02f, 3.34358667e-02f, 3.38824813e-02f, 3.45306617e-02f,
    3.51788894e-02f, 3.21636844e-02f, 2.91484795e-02f, 3.11077357e-02f, 3.30669920e-02f, 3.42975363e-02f,
    3.55280806e-02f, 3.28087419e-02f, 3.00894505e-02f, 2.60262933e-02f, 2.19631834e-02f, 2.67863757e-02f,
    3.16095680e-02f, 3.07998513e-02f, 2.99901345e-02f
};

// Helper to interpolate 10 nm log10 spectral product tables (peak = 5.000) onto the 5 nm 81-band grid
Spectrum81 buildLog10Band(const std::vector<std::pair<float, float>>& pts) {
    Spectrum81 out{};
    double sum = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        float wl = kSpectralMinNm + static_cast<float>(i) * kSpectralStepNm;
        if (wl < pts.front().first || wl > pts.back().first) continue;
        float val = 0.0f;
        for (size_t k = 0; k + 1 < pts.size(); ++k) {
            if (wl <= pts[k + 1].first) {
                float t = (wl - pts[k].first) / (pts[k + 1].first - pts[k].first);
                float lo = std::pow(10.0f, pts[k].second - 5.0f);
                float hi = std::pow(10.0f, pts[k + 1].second - 5.0f);
                val = lo + t * (hi - lo);
                break;
            }
        }
        out[i] = val;
        sum += val;
    }
    if (sum > 1e-18) {
        for (float& v : out) v = static_cast<float>(static_cast<double>(v) / sum);
    }
    return out;
}

} // namespace

const Spectrum81& cieXBar() noexcept { return kCieX; }
const Spectrum81& cieYBar() noexcept { return kCieY; }
const Spectrum81& cieZBar() noexcept { return kCieZ; }
const Spectrum81& illuminantD65Norm() noexcept { return kD65Norm; }

const Spectrum81& illuminantXenonProjectionNorm() noexcept {
    // Filtered Kinoton FP-75 xenon-arc cinema projection lamp brought to 5400 K daylight locus
    // via exp(a*q + b*q^2), q = (lambda - 560) / 100 (a = 0.13620723, b = -0.02311008), normalized so sum(S*yBar)=1.
    static const Spectrum81 s = []() {
        constexpr std::array<double, kSpectralBands> kMeasuredXenon = {
            0.136746, 0.206570, 0.281575, 0.381492, 0.477762,
            0.580290, 0.680332, 0.752829, 0.783793, 0.796124,
            0.831295, 0.891565, 0.966010, 1.007482, 1.079627,
            1.117596, 1.188808, 1.309845, 1.362901, 1.240829,
            1.162528, 1.170259, 1.136912, 1.146093, 1.091440,
            1.070819, 1.058280, 1.049140, 1.045223, 1.038052,
            1.038052, 1.031067, 1.030798, 1.024933, 1.014342,
            1.006031, 1.000000, 0.997845, 1.009409, 1.012829,
            1.009534, 1.004477, 0.979938, 0.945534, 0.913741,
            0.902674, 0.902922, 0.915710, 0.920497, 0.905554,
            0.870881, 0.821181, 0.767668, 0.738798, 0.728746,
            0.710694, 0.716394, 0.716332, 0.672787, 0.560642,
            0.420808, 0.292705, 0.180933, 0.105948, 0.061306,
            0.042653, 0.031200, 0.026257, 0.018528, 0.017583,
            0.016041, 0.014596, 0.014301, 0.015295, 0.014873,
            0.012305, 0.010856, 0.018298, 0.018653, 0.021065,
            0.017534
        };
        Spectrum81 out{};
        double sumY = 0.0;
        constexpr double kA = 0.13620723;
        constexpr double kB = -0.02311008;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
            double q = (wl - 560.0) / 100.0;
            double v = kMeasuredXenon[i] * std::exp(kA * q + kB * q * q);
            out[i] = static_cast<float>(v);
            sumY += v * static_cast<double>(kCieY[i]);
        }
        if (sumY > 1e-18) {
            for (float& v : out) v = static_cast<float>(static_cast<double>(v) / sumY);
        }
        return out;
    }();
    return s;
}

const std::array<Spectrum81, 3>& releasePrinterBeams() noexcept {
    static const std::array<Spectrum81, 3> beams = []() {
        Spectrum81 t3200 = planckianIlluminantNorm(3200.0f);
        constexpr std::array<std::array<float, 4>, 3> kBands = {{
            {590.0f, 610.0f, 700.0f, 730.0f},
            {490.0f, 510.0f, 580.0f, 610.0f},
            {400.0f, 410.0f, 480.0f, 500.0f}
        }};
        std::array<Spectrum81, 3> out{};
        for (size_t b = 0; b < 3; ++b) {
            float lo = kBands[b][0], ri = kBands[b][1], fa = kBands[b][2], hi = kBands[b][3];
            for (size_t i = 0; i < kSpectralBands; ++i) {
                float wl = kSpectralMinNm + static_cast<float>(i) * kSpectralStepNm;
                float tr = std::clamp(std::min((wl - lo) / (ri - lo), (hi - wl) / (hi - fa)), 0.0f, 1.0f);
                out[b][i] = t3200[i] * tr;
            }
        }
        return out;
    }();
    return beams;
}

Spectrum81 fixedReleasePrinterLamp(const std::array<double, 3>& beam_gain) noexcept
{
    const auto& beams = releasePrinterBeams();
    Spectrum81 lamp{};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        double v = 0.0;
        for (int b = 0; b < 3; ++b) v += beam_gain[b] * static_cast<double>(beams[b][w]);
        lamp[w] = static_cast<float>(v);
    }
    return lamp;
}

Spectrum81 solveAdditiveReleasePrinterLamp(const Spectrum81& midgrey_transmittance,
                                           const std::array<Spectrum81, 3>& print_sens,
                                           const std::array<double, 3>& target_relative_e,
                                           const std::array<double, 3>& beam_gain,
                                           double* out_untimed_peak) noexcept
{
    const auto& beams = releasePrinterBeams();
    double R[3][3] = {};
    double norms[3] = {};
    for (int b = 0; b < 3; ++b) {
        for (int c = 0; c < 3; ++c) {
            double s = 0.0;
            for (size_t w = 0; w < kSpectralBands; ++w) {
                s += static_cast<double>(beams[b][w]) * static_cast<double>(midgrey_transmittance[w])
                   * static_cast<double>(print_sens[c][w]);
            }
            R[c][b] = s;
        }
        norms[b] = std::max({R[0][b], R[1][b], R[2][b], 1e-18});
        for (int c = 0; c < 3; ++c) R[c][b] /= norms[b];
    }
    // Non-negative coordinate descent (64 sweeps)
    double x[3] = {1.0, 1.0, 1.0};
    for (int sweep = 0; sweep < 64; ++sweep) {
        for (int b = 0; b < 3; ++b) {
            double num = 0.0, den = 0.0;
            for (int c = 0; c < 3; ++c) {
                double res = target_relative_e[c];
                for (int k = 0; k < 3; ++k) if (k != b) res -= R[c][k] * x[k];
                num += R[c][b] * res;
                den += R[c][b] * R[c][b];
            }
            x[b] = (den > 1e-24) ? std::max(0.0, num / den) : 0.0;
        }
    }
    // Always normalize by the untimed peak so PrinterLights beam_gain shifts printing exposure
    // relative to the aim setup without shifting the reference energy.
    double untimedPeak = 0.0;
    for (size_t w = 0; w < kSpectralBands; ++w) {
        double v = 0.0;
        for (int b = 0; b < 3; ++b) v += (x[b] / norms[b]) * static_cast<double>(beams[b][w]);
        untimedPeak = std::max(untimedPeak, v);
    }
    const double invPeak = (untimedPeak > 1e-18) ? (1.0 / untimedPeak) : 1.0;
    if (out_untimed_peak) *out_untimed_peak = untimedPeak;
    Spectrum81 lamp{};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        double v = 0.0;
        for (int b = 0; b < 3; ++b) v += (x[b] / norms[b]) * beam_gain[b] * static_cast<double>(beams[b][w]);
        lamp[w] = static_cast<float>(v * invPeak);
    }
    return lamp;
}

Spectrum81 evaluatePrinterProfileSpectrum(float kelvin, float magenta, float yellow) noexcept {
    constexpr double kC2 = 14387769.0;
    const double T = std::isfinite(kelvin) ? std::clamp(static_cast<double>(kelvin), 2800.0, 3600.0) : 3200.0;
    const double M = std::isfinite(magenta) ? std::clamp(static_cast<double>(magenta), 0.0, 1.2) : 0.4;
    const double Y = std::isfinite(yellow)  ? std::clamp(static_cast<double>(yellow),  0.0, 1.2) : 0.5;
    Spectrum81 out{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
        // Bare lamp normalized at 560 nm (exact match to Illuminant.planckian + PrinterProfile.filteredSpectrum)
        const double lamp = std::pow(560.0 / wl, 5.0)
                          * (std::exp(kC2 / (560.0 * T)) - 1.0)
                          / (std::exp(kC2 / (wl * T)) - 1.0);
        const double m = std::exp(-0.5 * std::pow((wl - 550.0) / 45.0, 2.0));
        const double y = 1.0 / (1.0 + std::exp((wl - 500.0) / 12.0));
        out[i] = static_cast<float>(lamp * std::pow(10.0, -M * m - Y * y));
    }
    return out;
}

std::array<double, 3> whitePointD65XYZ() noexcept {
    static const std::array<double, 3> w = []() {
        double X = 0.0, Y = 0.0, Z = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double ill = static_cast<double>(kD65Norm[i]);
            X += ill * static_cast<double>(kCieX[i]);
            Y += ill * static_cast<double>(kCieY[i]);
            Z += ill * static_cast<double>(kCieZ[i]);
        }
        return std::array<double, 3>{X, Y, Z};
    }();
    return w;
}

Spectrum81 planckianIlluminantNorm(float kelvin) noexcept {
    constexpr double kC2 = 14387769.0; // h*c/k_B in nm*K
    double T = std::isfinite(kelvin) ? std::clamp(static_cast<double>(kelvin), 1000.0, 100000.0) : 6500.0;
    Spectrum81 out{};
    double sumY = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
        double ratio = std::pow(560.0 / wl, 5.0)
                     * (std::exp(kC2 / (560.0 * T)) - 1.0)
                     / (std::exp(kC2 / (wl * T)) - 1.0);
        out[i] = static_cast<float>(ratio);
        sumY += ratio * static_cast<double>(kCieY[i]);
    }
    if (sumY > 1e-18) {
        for (float& v : out) v = static_cast<float>(static_cast<double>(v) / sumY);
    }
    return out;
}

namespace {

constexpr std::array<double, kSpectralBands> kDaylightS0 = {
    63.4, 64.6, 65.8, 80.3, 94.8, 99.8, 104.8, 105.35,
    105.9, 101.35, 96.8, 105.35, 113.9, 119.75, 125.6, 125.55,
    125.5, 123.4, 121.3, 121.3, 121.3, 117.4, 113.5, 113.3,
    113.1, 111.95, 110.8, 108.65, 106.5, 107.65, 108.8, 107.05,
    105.3, 104.85, 104.4, 102.2, 100.0, 98.0, 96.0, 95.55,
    95.1, 92.1, 89.1, 89.8, 90.5, 90.4, 90.3, 89.35,
    88.4, 86.2, 84.0, 84.55, 85.1, 83.5, 81.9, 82.25,
    82.6, 83.75, 84.9, 83.1, 81.3, 76.6, 71.9, 73.1,
    74.3, 75.35, 76.4, 69.85, 63.3, 67.5, 71.7, 74.35,
    77.0, 71.1, 65.2, 56.45, 47.7, 58.15, 68.6, 66.8,
    65.0
};

constexpr std::array<double, kSpectralBands> kDaylightS1 = {
    38.5, 36.75, 35.0, 39.2, 43.4, 44.85, 46.3, 45.1,
    43.9, 40.5, 37.1, 36.9, 36.7, 36.3, 35.9, 34.25,
    32.6, 30.25, 27.9, 26.1, 24.3, 22.2, 20.1, 18.15,
    16.2, 14.7, 13.2, 10.9, 8.6, 7.35, 6.1, 5.15,
    4.2, 3.05, 1.9, 0.95, 0.0, -0.8, -1.6, -2.55,
    -3.5, -3.5, -3.5, -4.65, -5.8, -6.5, -7.2, -7.9,
    -8.6, -9.05, -9.5, -10.2, -10.9, -10.8, -10.7, -11.35,
    -12.0, -13.0, -14.0, -13.8, -13.6, -12.8, -12.0, -12.65,
    -13.3, -13.1, -12.9, -11.75, -10.6, -11.1, -11.6, -11.9,
    -12.2, -11.2, -10.2, -9.0, -7.8, -9.5, -11.2, -10.8,
    -10.4
};

constexpr std::array<double, kSpectralBands> kDaylightS2 = {
    3.0, 2.1, 1.2, 0.05, -1.1, -0.8, -0.5, -0.6,
    -0.7, -0.95, -1.2, -1.9, -2.6, -2.75, -2.9, -2.85,
    -2.8, -2.7, -2.6, -2.6, -2.6, -2.2, -1.8, -1.65,
    -1.5, -1.4, -1.3, -1.25, -1.2, -1.1, -1.0, -0.75,
    -0.5, -0.4, -0.3, -0.15, 0.0, 0.1, 0.2, 0.35,
    0.5, 1.3, 2.1, 2.65, 3.2, 3.65, 4.1, 4.4,
    4.7, 4.9, 5.1, 5.9, 6.7, 7.0, 7.3, 7.95,
    8.6, 9.2, 9.8, 10.0, 10.2, 9.25, 8.3, 8.95,
    9.6, 9.05, 8.5, 7.75, 7.0, 7.3, 7.6, 7.8,
    8.0, 7.35, 6.7, 5.95, 5.2, 6.3, 7.4, 7.1,
    6.8
};

std::array<double, kSpectralBands> planckianAnchored560(double kelvin) noexcept {
    constexpr double kC2 = 14387769.0;
    double T = std::clamp(kelvin, 1000.0, 100000.0);
    std::array<double, kSpectralBands> out{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
        out[i] = std::pow(560.0 / wl, 5.0)
               * (std::exp(kC2 / (560.0 * T)) - 1.0)
               / (std::exp(kC2 / (wl * T)) - 1.0);
    }
    return out;
}

std::array<double, kSpectralBands> daylightAnchored560(double kelvin) noexcept {
    double t = std::clamp(kelvin, 4000.0, 25000.0);
    double x = (t <= 7000.0)
        ? (0.244063 + 0.09911e3 / t + 2.9678e6 / (t * t) - 4.6070e9 / (t * t * t))
        : (0.237040 + 0.24748e3 / t + 1.9018e6 / (t * t) - 2.0064e9 / (t * t * t));
    double y = -3.000 * x * x + 2.870 * x - 0.275;
    double m = 0.0241 + 0.2562 * x - 0.7341 * y;
    double m1 = (-1.3515 - 1.7703 * x + 5.9114 * y) / m;
    double m2 = (0.0300 - 31.4424 * x + 30.0717 * y) / m;
    std::array<double, kSpectralBands> out{};
    double anchor = std::max(kDaylightS0[36] + m1 * kDaylightS1[36] + m2 * kDaylightS2[36], 1e-12);
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double v = kDaylightS0[i] + m1 * kDaylightS1[i] + m2 * kDaylightS2[i];
        out[i] = std::max(v / anchor, 0.0);
    }
    return out;
}

Spectrum81 normalizeByYBar(const std::array<double, kSpectralBands>& raw) noexcept {
    Spectrum81 out{};
    double sumY = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        sumY += raw[i] * static_cast<double>(kCieY[i]);
    }
    double inv = (sumY > 1e-18) ? (1.0 / sumY) : 1.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        out[i] = static_cast<float>(raw[i] * inv);
    }
    return out;
}

} // namespace

Spectrum81 illuminantDaylightNorm(float kelvin) noexcept {
    double T = std::isfinite(kelvin) ? static_cast<double>(kelvin) : 6504.0;
    return normalizeByYBar(daylightAnchored560(T));
}

Spectrum81 illuminantAtLocusNorm(float kelvin) noexcept {
    double T = std::isfinite(kelvin) ? std::clamp(static_cast<double>(kelvin), 1000.0, 25000.0) : 6504.0;
    if (T <= 4000.0) return normalizeByYBar(planckianAnchored560(T));
    if (T >= 5000.0) return normalizeByYBar(daylightAnchored560(T));
    double s = (T - 4000.0) / 1000.0;
    double mix = s * s * (3.0 - 2.0 * s);
    auto warm = planckianAnchored560(T);
    auto cool = daylightAnchored560(T);
    std::array<double, kSpectralBands> blended{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        blended[i] = (1.0 - mix) * warm[i] + mix * cool[i];
    }
    return normalizeByYBar(blended);
}

Spectrum81 viewingLampForKelvin(float kelvin) noexcept {
    if (kelvin <= 0.0f) return illuminantDaylightNorm(5003.0f);
    if (std::abs(kelvin - 6504.0f) < 5.0f || std::abs(kelvin - 6500.0f) < 5.0f) {
        return illuminantD65Norm();
    }
    return (kelvin >= 4000.0f) ? illuminantDaylightNorm(kelvin) : planckianIlluminantNorm(kelvin);
}

Spectrum81 directViewLampForKelvin(float kelvin, core::FilmPolarity polarity) noexcept {
    if (kelvin <= 0.0f) {
        return (polarity == core::FilmPolarity::Positive)
            ? illuminantDaylightNorm(5003.0f)
            : illuminantD65Norm();
    }
    return viewingLampForKelvin(kelvin);
}

const std::array<Spectrum81, 3>& digitalReferenceKodakNegativeDyes() noexcept {
    static const std::array<Spectrum81, 3> dyes = []() {
        constexpr std::array<double, 3> kCenters = {665.0, 548.0, 445.0};
        constexpr std::array<double, 3> kWidths  = {64.0,  50.0,  45.0};
        constexpr double kFloor = 0.035;
        std::array<std::array<double, kSpectralBands>, 3> raw{};
        for (size_t c = 0; c < 3; ++c) {
            for (size_t i = 0; i < kSpectralBands; ++i) {
                double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
                double z = (wl - kCenters[c]) / kWidths[c];
                double g = std::exp(-0.5 * z * z) + kFloor;
                raw[c][i] = std::pow(g, 6.0);
            }
        }
        std::array<Spectrum81, 3> out{};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double sum = std::max(raw[0][i] + raw[1][i] + raw[2][i], 1e-12);
            for (size_t c = 0; c < 3; ++c) {
                out[c][i] = static_cast<float>(raw[c][i] / sum);
            }
        }
        return out;
    }();
    return dyes;
}

const Spectrum81& digitalReferenceIlluminant() noexcept {
    static const Spectrum81 illum = []() {
        Spectrum81 out{};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
            double maskD = 0.20 + 0.30 / (1.0 + std::exp((wl - 535.0) / 18.0));
            out[i] = static_cast<float>(std::pow(10.0, -maskD));
        }
        return out;
    }();
    return illum;
}

Spectrum81 gaussianSpectrum(float center_nm, float fwhm_nm, float peak) noexcept {
    double sigma = std::max(static_cast<double>(fwhm_nm), 1.0) / 2.3548200450309493;
    double invTwoSig2 = 0.5 / (sigma * sigma);
    Spectrum81 out{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
        double d = wl - static_cast<double>(center_nm);
        out[i] = static_cast<float>(static_cast<double>(peak) * std::exp(-d * d * invTwoSig2));
    }
    return out;
}

Spectrum81 resampleSpectrum81(float start_nm, float step_nm, std::span<const float> values) noexcept {
    Spectrum81 out{};
    if (values.empty() || !std::isfinite(start_nm) || !std::isfinite(step_nm) || !(step_nm > 0.0f)) {
        return out;
    }
    auto clean = [](float v) noexcept -> float { return std::isfinite(v) ? v : 0.0f; };
    if (values.size() == 1) {
        out.fill(clean(values[0]));
        return out;
    }
    const double maxPos = static_cast<double>(values.size() - 1);
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
        double pos = (wl - static_cast<double>(start_nm)) / static_cast<double>(step_nm);
        if (!std::isfinite(pos) || pos <= 0.0) {
            out[i] = clean(values.front());
        } else if (pos >= maxPos) {
            out[i] = clean(values.back());
        } else {
            size_t idx = static_cast<size_t>(pos);
            if (idx + 1 >= values.size()) {
                out[i] = clean(values.back());
            } else {
                double f = pos - static_cast<double>(idx);
                out[i] = static_cast<float>(static_cast<double>(clean(values[idx])) * (1.0 - f)
                                          + static_cast<double>(clean(values[idx + 1])) * f);
            }
        }
    }
    return out;
}

std::pair<Spectrum81, float> normalizeUnitPeak(const Spectrum81& raw) noexcept {
    float pk = 0.0f;
    for (float v : raw) pk = std::max(pk, v);
    if (pk <= 1e-12f) return {raw, 0.0f};
    Spectrum81 unit{};
    float inv = 1.0f / pk;
    for (size_t i = 0; i < kSpectralBands; ++i) unit[i] = raw[i] * inv;
    return {unit, pk};
}

std::span<const LocusHullEdge> spectralLocusHullEdges() noexcept {
    static const std::vector<LocusHullEdge> edges = []() {
        std::vector<std::pair<double, double>> pts;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double s = static_cast<double>(kCieX[i]) + static_cast<double>(kCieY[i]) + static_cast<double>(kCieZ[i]);
            if (s > 1e-9) pts.emplace_back(static_cast<double>(kCieX[i]) / s, static_cast<double>(kCieY[i]) / s);
        }
        std::sort(pts.begin(), pts.end());
        pts.erase(std::unique(pts.begin(), pts.end()), pts.end());
        auto cross2 = [](auto o, auto a, auto b) {
            return (a.first - o.first) * (b.second - o.second) - (a.second - o.second) * (b.first - o.first);
        };
        std::vector<std::pair<double, double>> lower, upper;
        for (auto p : pts) {
            while (lower.size() >= 2 && cross2(lower[lower.size()-2], lower.back(), p) <= 0.0) lower.pop_back();
            lower.push_back(p);
        }
        for (auto it = pts.rbegin(); it != pts.rend(); ++it) {
            while (upper.size() >= 2 && cross2(upper[upper.size()-2], upper.back(), *it) <= 0.0) upper.pop_back();
            upper.push_back(*it);
        }
        lower.pop_back(); upper.pop_back();
        lower.insert(lower.end(), upper.begin(), upper.end());

        std::vector<LocusHullEdge> res;
        res.reserve(lower.size());
        for (size_t i = 0; i < lower.size(); ++i) {
            auto a = lower[i];
            auto b = lower[(i + 1) % lower.size()];
            double ex = b.first - a.first, ey = b.second - a.second;
            res.push_back({static_cast<float>(a.first), static_cast<float>(a.second),
                            static_cast<float>(ey), static_cast<float>(-ex)});
        }
        return res;
    }();
    return edges;
}

const std::array<Spectrum81, 3>& isoStatusAWeights() noexcept {
    // Hunt, The Reproduction of Colour, 6th ed., Table 14.1 (ISO Status A log10 spectral products, peak = 5.000)
    static const std::array<Spectrum81, 3> w = {
        buildLog10Band({{600,2.568f},{610,4.638f},{620,5.000f},{630,4.871f},{640,4.604f},
                         {650,4.286f},{660,3.900f},{670,3.551f},{680,3.165f},{690,2.776f},
                         {700,2.383f},{710,1.970f},{720,1.551f},{730,1.141f},{740,0.741f},{750,0.341f}}),
        buildLog10Band({{500,1.650f},{510,3.822f},{520,4.782f},{530,5.000f},{540,4.906f},
                         {550,4.644f},{560,4.221f},{570,3.609f},{580,2.766f},{590,1.579f}}),
        buildLog10Band({{420,3.602f},{430,4.819f},{440,5.000f},{450,4.912f},{460,4.620f},
                         {470,4.040f},{480,2.989f},{490,1.566f},{500,0.165f}})
    };
    return w;
}

const std::array<Spectrum81, 3>& isoStatusMWeights() noexcept {
    // Hunt, The Reproduction of Colour, 6th ed., Table 14.1 (ISO 5-3 Status M log10 spectral products,
    // columns P_MR, P_MG, P_MB, peak = 5.000 at 640 / 540 / 450 nm).
    static const std::array<Spectrum81, 3> w = {
        buildLog10Band({{620,2.109f},{630,4.479f},{640,5.000f},{650,4.899f},{660,4.578f},
                         {670,4.252f},{680,3.875f},{690,3.491f},{700,3.099f},{710,2.687f},
                         {720,2.269f},{730,1.859f},{740,1.449f},{750,1.054f},{760,0.654f},{770,0.254f}}),
        buildLog10Band({{470,1.152f},{480,2.207f},{490,3.156f},{500,3.804f},{510,4.272f},
                         {520,4.626f},{530,4.872f},{540,5.000f},{550,4.995f},{560,4.818f},
                         {570,4.458f},{580,3.915f},{590,3.172f},{600,2.239f},{610,1.070f}}),
        buildLog10Band({{410,2.103f},{420,4.111f},{430,4.632f},{440,4.871f},{450,5.000f},
                         {460,4.955f},{470,4.743f},{480,4.343f},{490,3.743f},{500,2.990f},{510,1.852f}})
    };
    return w;
}

const Spectrum81& visualDiffuseWeights() noexcept {
    // ISO 5-3 visual transmission densitometry weighting: S_H * yBar, where S_H is the ISO 5-3
    // transmission densitometer influx spectrum (Illuminant A + heat-absorbing filter,
    // Hunt 6th ed. Table 14.1, 380..770 nm at 10 nm, interpolated onto 5 nm grid).
    static const Spectrum81 w = []() {
        constexpr std::array<float, 41> kSH10nm = {
            10.0f,  12.0f,  15.0f,  18.0f,  21.0f,  25.0f,  29.0f,  33.0f,  38.0f,  43.0f,
            48.0f,  54.0f,  60.0f,  66.0f,  72.0f,  79.0f,  86.0f,  93.0f, 100.0f, 107.0f,
           111.0f, 115.0f, 116.0f, 119.0f, 117.0f, 113.0f, 107.0f, 102.0f,  94.0f,  89.0f,
            80.0f,  72.0f,  62.0f,  53.0f,  45.0f,  37.0f,  31.0f,  24.0f,  19.0f,  15.0f,
            11.0f
        };
        Spectrum81 sH = resampleSpectrum81(380.0f, 10.0f, kSH10nm);
        Spectrum81 out{};
        double sum = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double v = static_cast<double>(sH[i]) * static_cast<double>(kCieY[i]);
            out[i] = static_cast<float>(v);
            sum += v;
        }
        if (sum > 1e-18) {
            for (float& v : out) v = static_cast<float>(static_cast<double>(v) / sum);
        }
        return out;
    }();
    return w;
}

const std::array<Spectrum81, 3>& smpteRp180TelecineWeights() noexcept {
    static const std::array<Spectrum81, 3> w = []() {
        std::array<Spectrum81, 3> out{};
        // SMPTE RP 180-1999 Table 1 peak-normalized sensitivities interpolated linearly onto the 5 nm grid (380..780 nm):
        // R: 610..720 nm (indices 45..69)
        static constexpr float kRed[] = {
            0.0005f, 0.0010f, 0.0094f, 0.0177f, 0.0545f, 0.0913f, 0.1568f,
            0.2223f, 0.3570f, 0.4917f, 0.6592f, 0.8267f, 0.9133f, 1.0000f,
            0.8969f, 0.7937f, 0.6212f, 0.4487f, 0.3197f, 0.1907f, 0.1330f,
            0.0752f, 0.0425f, 0.0097f, 0.0049f
        };
        // G: 470..590 nm (indices 17..43)
        static constexpr float kGrn[] = {
            0.0003f, 0.0005f, 0.0008f, 0.0012f, 0.0030f, 0.0049f, 0.0208f,
            0.0366f, 0.1540f, 0.2714f, 0.4933f, 0.7152f, 0.8576f, 1.0000f,
            0.9389f, 0.8779f, 0.6682f, 0.4584f, 0.2950f, 0.1317f, 0.0698f,
            0.0079f, 0.0052f, 0.0025f, 0.0019f, 0.0013f, 0.0006f
        };
        // B: 380..490 nm (indices 0..23)
        static constexpr float kBlu[] = {
            0.0052f, 0.0340f, 0.0628f, 0.1160f, 0.1692f, 0.2917f, 0.4141f,
            0.5883f, 0.7625f, 0.8812f, 1.0000f, 0.9377f, 0.8754f, 0.7133f,
            0.5512f, 0.4066f, 0.2619f, 0.1847f, 0.1075f, 0.0668f, 0.0262f,
            0.0140f, 0.0018f, 0.0009f
        };
        for (size_t i = 0; i < sizeof(kRed) / sizeof(kRed[0]); ++i) out[0][45 + i] = kRed[i];
        for (size_t i = 0; i < sizeof(kGrn) / sizeof(kGrn[0]); ++i) out[1][17 + i] = kGrn[i];
        for (size_t i = 0; i < sizeof(kBlu) / sizeof(kBlu[0]); ++i) out[2][i]      = kBlu[i];
        for (int c = 0; c < 3; ++c) {
            double sum = 0.0;
            for (size_t i = 0; i < kSpectralBands; ++i) sum += static_cast<double>(out[c][i]);
            double inv = 1.0 / std::max(sum, 1e-18);
            for (float& x : out[c]) x = static_cast<float>(static_cast<double>(x) * inv);
        }
        return out;
    }();
    return w;
}

const std::array<Spectrum81, 3>& labScanSensitivities() noexcept {
    static const std::array<Spectrum81, 3> w = []() {
        std::array<Spectrum81, 3> out{};
        constexpr float kCenters[3] = {630.0f, 545.0f, 465.0f};
        constexpr float kSigmas[3]  = {8.5f,   14.0f,  9.5f};
        for (int c = 0; c < 3; ++c) {
            double integral = 0.0;
            for (size_t i = 0; i < kSpectralBands; ++i) {
                const double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
                const double z  = (wl - static_cast<double>(kCenters[c])) / static_cast<double>(kSigmas[c]);
                const double v  = std::exp(-0.5 * z * z);
                out[c][i] = static_cast<float>(v);
                integral += v * static_cast<double>(kD65Norm[i]);
            }
            const double inv = 1.0 / std::max(integral, 1e-12);
            for (float& x : out[c]) x = static_cast<float>(static_cast<double>(x) * inv);
        }
        return out;
    }();
    return w;
}

const std::array<Spectrum81, 3>& telecineSensitivities() noexcept {
    static const std::array<Spectrum81, 3> w = []() {
        std::array<Spectrum81, 3> out = smpteRp180TelecineWeights();
        for (int c = 0; c < 3; ++c) {
            double integral = 0.0;
            for (size_t i = 0; i < kSpectralBands; ++i) {
                integral += static_cast<double>(out[c][i]) * static_cast<double>(kD65Norm[i]);
            }
            const double inv = 1.0 / std::max(integral, 1e-12);
            for (float& x : out[c]) x = static_cast<float>(static_cast<double>(x) * inv);
        }
        return out;
    }();
    return w;
}

std::array<Spectrum81, 3> shiftReceiverBands(const std::array<Spectrum81, 3>& paper_sens,
                                             const std::array<float, 3>& peaks_nm) noexcept
{
    static constexpr float kMinNm[3] = {600.0f, 500.0f, 400.0f};
    static constexpr float kMaxNm[3] = {740.0f, 600.0f, 500.0f};
    std::array<Spectrum81, 3> out{};
    for (int c = 0; c < 3; ++c) {
        size_t peakIdx = 0;
        for (size_t i = 1; i < kSpectralBands; ++i) {
            if (paper_sens[c][i] > paper_sens[c][peakIdx]) peakIdx = i;
        }
        const float defaultPeak = static_cast<float>(kSpectralMinNm) + static_cast<float>(peakIdx) * static_cast<float>(kSpectralStepNm);
        const float targetPeak  = (std::isfinite(peaks_nm[c]) && peaks_nm[c] > 0.0f)
            ? std::clamp(peaks_nm[c], kMinNm[c], kMaxNm[c])
            : defaultPeak;
        const float shift = targetPeak - defaultPeak;
        double integral = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const float wl  = static_cast<float>(kSpectralMinNm) + static_cast<float>(i) * static_cast<float>(kSpectralStepNm);
            const float pos = (wl - shift - static_cast<float>(kSpectralMinNm)) / static_cast<float>(kSpectralStepNm);
            float val = 0.0f;
            if (pos >= 0.0f && pos <= static_cast<float>(kSpectralBands - 1u)) {
                const size_t lo = std::min<size_t>(static_cast<size_t>(pos), kSpectralBands - 2u);
                const float f   = pos - static_cast<float>(lo);
                val = paper_sens[c][lo] * (1.0f - f) + paper_sens[c][lo + 1u] * f;
            }
            out[c][i] = val;
            integral += static_cast<double>(val) * static_cast<double>(kD65Norm[i]);
        }
        const double inv = 1.0 / std::max(integral, 1e-12);
        for (float& x : out[c]) x = static_cast<float>(static_cast<double>(x) * inv);
    }
    return out;
}

float evalSoftplusCurveNetDensity(float log_h, float gamma, float toe, float toe_w,
                                  float shoulder, float shoulder_w) noexcept
{
    auto softplus = [](double x) noexcept -> double {
        if (x > 30.0) return x;
        if (x < -30.0) return std::exp(x);
        return std::log1p(std::exp(x));
    };
    const double t = static_cast<double>(toe_w) * softplus((static_cast<double>(log_h) - static_cast<double>(toe)) / static_cast<double>(toe_w));
    const double s = static_cast<double>(shoulder_w) * softplus((static_cast<double>(log_h) - static_cast<double>(shoulder)) / static_cast<double>(shoulder_w));
    const double span = static_cast<double>(shoulder) - static_cast<double>(toe);
    return static_cast<float>(static_cast<double>(gamma) * std::clamp(t - s, 0.0, span));
}

float invertSoftplusCurveNetDensity(float target_net_d, float gamma, float toe, float toe_w,
                                    float shoulder, float shoulder_w) noexcept
{
    double lo = static_cast<double>(toe) - 6.0;
    double hi = static_cast<double>(shoulder) + 6.0;
    for (int it = 0; it < 48; ++it) {
        const double mid = 0.5 * (lo + hi);
        if (evalSoftplusCurveNetDensity(static_cast<float>(mid), gamma, toe, toe_w, shoulder, shoulder_w) < target_net_d) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return static_cast<float>(0.5 * (lo + hi));
}

float evalLabScanCurveNetDensity(float log_h) noexcept {
    return evalSoftplusCurveNetDensity(log_h, 3.0f, -1.0f, 0.3f, 0.2f, 0.3f);
}

float labScanCurveMidpoint() noexcept {
    static const float mid = invertSoftplusCurveNetDensity(0.744f, 3.0f, -1.0f, 0.3f, 0.2f, 0.3f);
    return mid;
}

float evalTelecineCurveNetDensity(float log_h) noexcept {
    // Rec.709 / Spirit-class film-to-video transfer: ~1.18-1.22 overall displayed system gamma on
    // Vision3 negatives (Hunt §23.14 / BT.709), 2.77 D range (>= 2.5 D BS 4563 broadcast black),
    // 90% diffuse white near ~83-85 IRE with a silky broadcast knee through +8 EV (zero clip).
    return evalSoftplusCurveNetDensity(log_h, 4.4f, -1.55f, 0.26f, -0.92f, 0.15f);
}

float telecineCurveMidpoint() noexcept {
    static const float mid = invertSoftplusCurveNetDensity(0.744f, 4.4f, -1.55f, 0.26f, -0.92f, 0.15f);
    return mid;
}

std::array<float, 3> computeLabScanReferenceCastOffset(const std::array<double, 3>& mid_energy,
                                                       bool is_monochrome) noexcept
{
    if (is_monochrome) return {0.0f, 0.0f, 0.0f};
    const double eG = std::max(mid_energy[1], 1e-12);
    double red  = std::log10(std::max(mid_energy[0], 1e-12) / eG) - static_cast<double>(kLabScanReferenceMidRatio[0]);
    double blue = std::log10(std::max(mid_energy[2], 1e-12) / eG) - static_cast<double>(kLabScanReferenceMidRatio[1]);
    const double mag = std::sqrt(red * red + blue * blue);
    if (mag > static_cast<double>(kLabScanCastCeiling)) {
        const double held = static_cast<double>(kLabScanCastCeiling) / mag;
        red  *= held;
        blue *= held;
    }
    return {static_cast<float>(red), 0.0f, static_cast<float>(blue)};
}

std::array<float, 3> heldToGamut(const std::array<float, 3>& rgb, float luminance) noexcept {
    float scale = 1.0f;
    for (int c = 0; c < 3; ++c) {
        if (rgb[c] < 0.0f) {
            const float denom = luminance - rgb[c];
            if (denom > 1e-12f) scale = std::min(scale, luminance / denom);
            else scale = 0.0f;
        }
    }
    if (scale >= 1.0f) return rgb;
    return {
        luminance + scale * (rgb[0] - luminance),
        luminance + scale * (rgb[1] - luminance),
        luminance + scale * (rgb[2] - luminance)
    };
}

std::array<float, 3> compressedToDisplayGamut(const std::array<float, 3>& rgb,
                                              float luminance,
                                              float knee) noexcept {
    if (luminance <= 0.0f || luminance >= 1.0f) {
        const float c = std::clamp(luminance, 0.0f, 1.0f);
        return {c, c, c};
    }
    const float ch[3] = {rgb[0] - luminance, rgb[1] - luminance, rgb[2] - luminance};
    float radius = 0.0f;
    for (int c = 0; c < 3; ++c) {
        const float dist = (ch[c] >= 0.0f) ? (ch[c] / (1.0f - luminance)) : (-ch[c] / luminance);
        radius = std::max(radius, dist);
    }
    const float k = std::clamp(knee, 0.05f, 0.99f);
    if (radius <= k) return rgb;
    const float room = 1.0f - k;
    const float over = radius - k;
    const float compressed = k + room * over / (over + room);
    const float s = compressed / radius;
    return {luminance + ch[0] * s, luminance + ch[1] * s, luminance + ch[2] * s};
}

std::array<float, 3> applyLabScanFinish(const std::array<float, 3>& p3,
                                        float strength,
                                        bool chromatic,
                                        float floor_luma) noexcept
{
    const float st = std::isfinite(strength) ? std::clamp(strength, 0.0f, 1.0f) : 1.0f;
    if (st <= 0.0f) return p3;

    // Display P3 luminance weights (matching ColorScience.displayP3LuminanceWeights)
    constexpr float kWr = 0.228974564f, kWg = 0.691738522f, kWb = 0.079286914f;
    constexpr float kPi = 3.14159265358979323846f;
    constexpr float kHighlightLift = 0.006f;
    constexpr float kBlackPull     = 0.019f;

    const float lum = kWr * p3[0] + kWg * p3[1] + kWb * p3[2];
    std::array<float, 3> toned = p3;
    if (lum > 1e-6f) {
        const float level  = std::cbrt(lum);
        const float upper  = std::clamp((level - 0.55f) / 0.45f, 0.0f, 1.0f);
        const float lifted = level + st * (kHighlightLift * std::sin(kPi * upper)
                           - kBlackPull * std::clamp(1.0f - level / 0.35f, 0.0f, 1.0f));
        const float target = std::max(lifted, 0.0f);
        const float gain   = (target * target * target) / lum;
        toned = {p3[0] * gain, p3[1] * gain, p3[2] * gain};
    }
    if (!chromatic) return toned;

    const auto srgb = linearDisplayP3ToSRGB(toned);
    // Oklab (Ottosson 2020) on linear sRGB (signed cube root preserves wide-gamut P3 roundtrip)
    const float l = std::cbrt(0.4122214708f * srgb[0] + 0.5363325363f * srgb[1] + 0.0514459929f * srgb[2]);
    const float m = std::cbrt(0.2119034982f * srgb[0] + 0.6806995451f * srgb[1] + 0.1073969566f * srgb[2]);
    const float s = std::cbrt(0.0883024619f * srgb[0] + 0.2817188376f * srgb[1] + 0.6299787005f * srgb[2]);
    const float L = 0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s;
    float a       = 1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s;
    float b       = 0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s;

    // Shadow near-neutral cyan-blue crossover
    const float onset = (floor_luma > 0.0f)
        ? std::clamp(std::log2(std::max(lum, 1e-12f) / floor_luma) - 0.5f, 0.0f, 1.0f)
        : 1.0f;
    const float shadow = std::clamp((0.70f - L) / 0.40f, 0.0f, 1.0f)
                       * std::clamp((L - 0.04f) / 0.16f, 0.0f, 1.0f) * onset;
    const float sat     = std::sqrt(a * a + b * b) / std::max(L, 1e-3f);
    const float neutral = L * std::exp(-sat / 0.1f);
    a += st * neutral * shadow * (-0.045f);
    b += st * neutral * shadow * (-0.033f);

    // Three broad Oklab hue corrections (matching LabScanFinish.corrections)
    struct HueCorr { float hue, width, chroma, turn; };
    static constexpr HueCorr kCorrs[3] = {
        { 45.0f, 35.0f, 0.97f,  2.3f},
        {135.0f, 35.0f, 0.89f,  5.5f},
        {240.0f, 35.0f, 1.05f, -6.4f},
    };
    float chroma = std::sqrt(a * a + b * b);
    float hue    = std::atan2(b, a) * (180.0f / kPi);
    float gain   = 1.0f;
    float turn   = 0.0f;
    for (const auto& c : kCorrs) {
        float dist = std::fmod(hue - c.hue, 360.0f);
        if (dist > 180.0f) dist -= 360.0f;
        if (dist < -180.0f) dist += 360.0f;
        const float w = std::exp(-0.5f * (dist / c.width) * (dist / c.width));
        gain *= 1.0f + st * (c.chroma - 1.0f) * w;
        turn += st * c.turn * w;
    }
    const float satFade = std::clamp((chroma - 0.08f) / (0.20f - 0.08f), 0.0f, 1.0f);
    const float fade = std::clamp(L / 0.25f, 0.0f, 1.0f)
                     * std::clamp((1.0f - L) / 0.08f, 0.0f, 1.0f)
                     * (1.0f - satFade * satFade * (3.0f - 2.0f * satFade));
    chroma *= 1.0f + (gain - 1.0f) * fade;
    hue    += turn * fade;
    const float rad = hue * (kPi / 180.0f);
    a = chroma * std::cos(rad);
    b = chroma * std::sin(rad);

    const float lo = L + 0.3963377774f * a + 0.2158037573f * b;
    const float mo = L - 0.1055613458f * a - 0.0638541728f * b;
    const float so = L - 0.0894841775f * a - 1.2914855480f * b;
    const float l3 = lo * lo * lo;
    const float m3 = mo * mo * mo;
    const float s3 = so * so * so;
    const std::array<float, 3> outSrgb = {
         4.0767416621f * l3 - 3.3077115913f * m3 + 0.2309699292f * s3,
        -1.2684380046f * l3 + 2.6097574011f * m3 - 0.3413193965f * s3,
        -0.0041960863f * l3 - 0.7034186147f * m3 + 1.7076147010f * s3
    };
    return linearSRGBToDisplayP3(outSrgb);
}

std::array<float, 3> linearDisplayP3ToSRGB(const std::array<float, 3>& p3) noexcept {
    return {
         1.22494018f  * p3[0] - 0.224940176f * p3[1],
        -0.042056955f * p3[0] + 1.04205695f  * p3[1],
        -0.019637555f * p3[0] - 0.078636046f * p3[1] + 1.09827360f * p3[2]
    };
}

std::array<float, 3> linearSRGBToDisplayP3(const std::array<float, 3>& srgb) noexcept {
    return {
        0.822461969f * srgb[0] + 0.177538031f * srgb[1],
        0.033194199f * srgb[0] + 0.966805801f * srgb[1],
        0.017082631f * srgb[0] + 0.072397441f * srgb[1] + 0.910519929f * srgb[2]
    };
}

std::array<float, 3> linearRec2020ToDisplayP3(const std::array<float, 3>& r2020) noexcept {
    return {
         1.343578253f * r2020[0] - 0.282179671f * r2020[1] - 0.061398582f * r2020[2],
        -0.065297453f * r2020[0] + 1.075787916f * r2020[1] - 0.010490463f * r2020[2],
         0.002821787f * r2020[0] - 0.019598495f * r2020[1] + 1.016776707f * r2020[2]
    };
}

std::array<float, 3> linearDisplayP3ToRec2020(const std::array<float, 3>& p3) noexcept {
    return {
         0.753833034f * p3[0] + 0.198597369f * p3[1] + 0.047569597f * p3[2],
         0.045743849f * p3[0] + 0.941777220f * p3[1] + 0.012478931f * p3[2],
        -0.001210340f * p3[0] + 0.017601717f * p3[1] + 0.983608623f * p3[2]
    };
}

std::array<double, 3> rec2020ToXYZ(const std::array<double, 3>& rgb) noexcept {
    return {
        0.6369580483 * rgb[0] + 0.1446169036 * rgb[1] + 0.1688809752 * rgb[2],
        0.2627002120 * rgb[0] + 0.6779980715 * rgb[1] + 0.0593017165 * rgb[2],
        0.0000000000 * rgb[0] + 0.0280726930 * rgb[1] + 1.0609850577 * rgb[2]
    };
}

std::array<double, 3> xyzToRec2020(const std::array<double, 3>& xyz) noexcept {
    return {
         1.7166511880 * xyz[0] - 0.3556707838 * xyz[1] - 0.2533662814 * xyz[2],
        -0.6666843518 * xyz[0] + 1.6164812366 * xyz[1] + 0.0157685458 * xyz[2],
         0.0176398574 * xyz[0] - 0.0427706133 * xyz[1] + 0.9421031212 * xyz[2]
    };
}

std::array<double, 3> xyzToDisplayP3(const std::array<double, 3>& xyz) noexcept {
    return {
         2.4934969119414250 * xyz[0] - 0.9313836179191239 * xyz[1] - 0.4027107844507168 * xyz[2],
        -0.8294889695615747 * xyz[0] + 1.7626640603183463 * xyz[1] + 0.0236246858419436 * xyz[2],
         0.0358458302437845 * xyz[0] - 0.0761723892680418 * xyz[1] + 0.9568845240076872 * xyz[2]
    };
}

std::array<double, 3> displayP3ToXYZ(const std::array<double, 3>& rgb) noexcept {
    return {
        0.4865709486482162 * rgb[0] + 0.2656676931690931 * rgb[1] + 0.1982172852343625 * rgb[2],
        0.2289745640697488 * rgb[0] + 0.6917385218365064 * rgb[1] + 0.0792869140937450 * rgb[2],
        0.0000000000000000 * rgb[0] + 0.0451133818589026 * rgb[1] + 1.0439443689009760 * rgb[2]
    };
}

std::array<double, 3> rec2020ToAP0D65(const std::array<double, 3>& rgb) noexcept {
    return {
        0.670231843 * rgb[0] + 0.152168745 * rgb[1] + 0.177599412 * rgb[2],
        0.044501114 * rgb[0] + 0.854482372 * rgb[1] + 0.101016514 * rgb[2],
        0.000000000 * rgb[0] + 0.025777047 * rgb[1] + 0.974222953 * rgb[2]
    };
}

std::array<double, 3> ap0D65ToRec2020(const std::array<double, 3>& e) noexcept {
    return {
         1.509371119 * e[0] - 0.261310044 * e[1] - 0.248061075 * e[2],
        -0.078854123 * e[0] + 1.187622946 * e[1] - 0.108768823 * e[2],
         0.002086408 * e[0] - 0.031423416 * e[1] + 1.029337008 * e[2]
    };
}

std::array<double, 3> bradfordAdaptXYZ(const std::array<double, 3>& xyz,
                                       const std::array<double, 3>& srcWhiteXYZ,
                                       const std::array<double, 3>& dstWhiteXYZ) noexcept
{
    auto toCone = [](const std::array<double, 3>& v) -> std::array<double, 3> {
        return {
             0.8951000 * v[0] + 0.2664000 * v[1] - 0.1614000 * v[2],
            -0.7502000 * v[0] + 1.7135000 * v[1] + 0.0367000 * v[2],
             0.0389000 * v[0] - 0.0685000 * v[1] + 1.0296000 * v[2]
        };
    };
    auto fromCone = [](const std::array<double, 3>& c) -> std::array<double, 3> {
        return {
             0.9869929054667121 * c[0] - 0.1470542564209901 * c[1] + 0.1599626516637312 * c[2],
             0.4323052697233944 * c[0] + 0.5183602715367774 * c[1] + 0.0492912282128556 * c[2],
            -0.0085286645751773 * c[0] + 0.0400428216540849 * c[1] + 0.9684866957875500 * c[2]
        };
    };
    auto srcC = toCone(srcWhiteXYZ);
    auto dstC = toCone(dstWhiteXYZ);
    auto inC  = toCone(xyz);
    std::array<double, 3> adapted = {
        inC[0] * (dstC[0] / std::max(srcC[0], 1e-12)),
        inC[1] * (dstC[1] / std::max(srcC[1], 1e-12)),
        inC[2] * (dstC[2] / std::max(srcC[2], 1e-12))
    };
    return fromCone(adapted);
}

} // namespace film::assets
