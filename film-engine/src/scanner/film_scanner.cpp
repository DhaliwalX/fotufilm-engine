#include "film/scanner/film_scanner.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#ifndef __EMSCRIPTEN__
#include <thread>
#endif

namespace film::scanner {

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;
using namespace film::graph;

constexpr double kLn10 = 2.30258509299404568402;

uint64_t fnv1a(const void* data, size_t n, uint64_t h = 14695981039346656037ull) noexcept {
    const auto* p = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < n; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

bool invert3x3(const double A[3][3], double inv[3][3]) noexcept {
    double det = A[0][0] * (A[1][1] * A[2][2] - A[1][2] * A[2][1])
               - A[0][1] * (A[1][0] * A[2][2] - A[1][2] * A[2][0])
               + A[0][2] * (A[1][0] * A[2][1] - A[1][1] * A[2][0]);
    if (std::abs(det) < 1e-15) return false;
    double d = 1.0 / det;
    inv[0][0] =  (A[1][1] * A[2][2] - A[1][2] * A[2][1]) * d;
    inv[0][1] = -(A[0][1] * A[2][2] - A[0][2] * A[2][1]) * d;
    inv[0][2] =  (A[0][1] * A[1][2] - A[0][2] * A[1][1]) * d;
    inv[1][0] = -(A[1][0] * A[2][2] - A[1][2] * A[2][0]) * d;
    inv[1][1] =  (A[0][0] * A[2][2] - A[0][2] * A[2][0]) * d;
    inv[1][2] = -(A[0][0] * A[1][2] - A[0][2] * A[1][0]) * d;
    inv[2][0] =  (A[1][0] * A[2][1] - A[1][1] * A[2][0]) * d;
    inv[2][1] = -(A[0][0] * A[2][1] - A[0][1] * A[2][0]) * d;
    inv[2][2] =  (A[0][0] * A[1][1] - A[0][1] * A[1][0]) * d;
    return true;
}

void buildRegularizedLinearUnmix(const BaseAwareDyeUnmixer& unmixer,
                                 const std::array<double, 3>& dMid,
                                 float color_separation,
                                 std::array<float, 9>& out_mat,
                                 double min_reg = 0.002) noexcept
{
    double J[3][3] = {};
    const double eps = 1e-4;
    auto f0 = unmixer.forwardNetDensity(dMid);
    for (int k = 0; k < 3; ++k) {
        auto dp = dMid; dp[k] += eps;
        auto fp = unmixer.forwardNetDensity(dp);
        for (int c = 0; c < 3; ++c) J[c][k] = (fp[c] - f0[c]) / eps;
    }

    double sep = std::clamp(static_cast<double>(color_separation), 0.0, 1.0);
    double reg = min_reg + (1.0 - sep) * (1.0 - sep) * 0.45;
    double JTJ[3][3] = {};
    for (int r = 0; r < 3; ++r)
        for (int c = 0; c < 3; ++c) {
            double s = 0.0;
            for (int k = 0; k < 3; ++k) s += J[k][r] * J[k][c];
            JTJ[r][c] = s + ((r == c) ? reg : 0.0);
        }

    double invJTJ[3][3] = {};
    double M[3][3] = {{1, 0, 0}, {0, 1, 0}, {0, 0, 1}};
    if (invert3x3(JTJ, invJTJ)) {
        for (int r = 0; r < 3; ++r)
            for (int c = 0; c < 3; ++c) {
                double s = 0.0;
                for (int k = 0; k < 3; ++k) s += invJTJ[r][k] * J[c][k];
                M[r][c] = s;
            }
    }
    for (int r = 0; r < 3; ++r) {
        double diagTarget = 1.0 / std::max(J[r][r], 0.1);
        double rowDiag = M[r][r];
        if (sep < 0.999 && rowDiag > 1e-6) {
            double blendDiag = sep * M[r][r] + (1.0 - sep) * diagTarget;
            double scale = blendDiag / rowDiag;
            for (int c = 0; c < 3; ++c) M[r][c] = (c == r) ? blendDiag : (M[r][c] * sep * scale);
        }
    }
    for (int r = 0; r < 3; ++r)
        for (int c = 0; c < 3; ++c)
            out_mat[r * 3 + c] = static_cast<float>(M[r][c]);
}

void buildOwnDiagGreyUnmix(const BaseAwareDyeUnmixer& unmixer,
                           const std::array<double, 3>& dMid,
                           std::array<float, 9>& out_mat) noexcept
{
    out_mat = {1,0,0, 0,1,0, 0,0,1};
    double mom[3] = {0.0, 0.0, 0.0};
    double prod[3] = {0.0, 0.0, 0.0};
    constexpr double kScales[7] = {0.25, 0.50, 0.75, 1.0, 1.25, 1.50, 2.0};
    for (double s : kScales) {
        std::array<double, 3> u = {dMid[0] * s, dMid[1] * s, dMid[2] * s};
        std::array<double, 3> g{};
        if (!unmixer.evalForwardGrossDensity(u, g)) continue;
        auto baseD = unmixer.baseIntegralDensity();
        for (int c = 0; c < 3; ++c) {
            double dScan = g[c] - baseD[c];
            mom[c]  += dScan * dScan;
            prod[c] += dScan * u[c];
        }
    }
    for (int c = 0; c < 3; ++c) {
        out_mat[c * 3 + c] = (mom[c] > 1e-6) ? static_cast<float>(prod[c] / mom[c]) : 1.0f;
    }
}

Spectrum81 mixedD65Emitters(const std::array<std::pair<float, float>, 3>& bands) noexcept {
    std::array<Spectrum81, 3> em{};
    std::array<std::array<double, 3>, 3> prim{};
    const auto& xbar = cieXBar();
    const auto& ybar = cieYBar();
    const auto& zbar = cieZBar();
    const auto& d65  = illuminantD65Norm();
    std::array<double, 3> white{0.0, 0.0, 0.0};
    for (int k = 0; k < 3; ++k) {
        em[k] = gaussianSpectrum(bands[k].first, bands[k].second, 1.0f);
    }
    for (size_t i = 0; i < kSpectralBands; ++i) {
        white[0] += d65[i] * xbar[i];
        white[1] += d65[i] * ybar[i];
        white[2] += d65[i] * zbar[i];
        for (int k = 0; k < 3; ++k) {
            prim[k][0] += em[k][i] * xbar[i];
            prim[k][1] += em[k][i] * ybar[i];
            prim[k][2] += em[k][i] * zbar[i];
        }
    }
    auto det3 = [](const std::array<double, 3>& a, const std::array<double, 3>& b, const std::array<double, 3>& c) {
        return a[0] * (b[1] * c[2] - b[2] * c[1])
             - b[0] * (a[1] * c[2] - a[2] * c[1])
             + c[0] * (a[1] * b[2] - a[2] * b[1]);
    };
    double whole = det3(prim[0], prim[1], prim[2]);
    std::array<double, 3> lvl{1.0, 1.0, 1.0};
    if (std::abs(whole) > 1e-12) {
        lvl[0] = std::max(det3(white, prim[1], prim[2]) / whole, 0.0);
        lvl[1] = std::max(det3(prim[0], white, prim[2]) / whole, 0.0);
        lvl[2] = std::max(det3(prim[0], prim[1], white) / whole, 0.0);
    }
    Spectrum81 out{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        out[i] = static_cast<float>(lvl[0] * em[0][i] + lvl[1] * em[1][i] + lvl[2] * em[2][i]);
    }
    return out;
}

} // namespace

Spectrum81 scannerBacklightSpectrum(ScannerBacklightKind kind) noexcept {
    switch (kind) {
        case ScannerBacklightKind::WhiteLED: {
            // High-CRI ~5500K white LED panel: 452 nm blue pump + broad asymmetric 550 nm phosphor.
            auto pump = gaussianSpectrum(452.0f, 22.0f, 1.7f);
            Spectrum81 out{};
            for (size_t i = 0; i < kSpectralBands; ++i) {
                float wl = kSpectralMinNm + kSpectralStepNm * static_cast<float>(i);
                float sig = (wl < 550.0f) ? 45.0f : 85.0f;
                float phos = std::exp(-0.5f * std::pow((wl - 550.0f) / sig, 2.0f));
                out[i] = pump[i] + phos;
            }
            return out;
        }
        case ScannerBacklightKind::RGB_LED:
            return mixedD65Emitters({{{625.0f, 18.0f}, {522.0f, 30.0f}, {455.0f, 22.0f}}});
        case ScannerBacklightKind::Halogen3200K:
            return planckianIlluminantNorm(3200.0f);
        case ScannerBacklightKind::DisplayScreen:
            return mixedD65Emitters({{{626.0f, 36.0f}, {528.0f, 30.0f}, {460.0f, 20.0f}}});
        default:
            return illuminantD65Norm();
    }
}

std::array<Spectrum81, 3> scannerSensorSensitivities(ScannerSensorKind kind) noexcept {
    if (kind == ScannerSensorKind::NarrowbandFilmScanner) {
        return {
            gaussianSpectrum(645.0f, 30.0f, 1.0f),
            gaussianSpectrum(535.0f, 30.0f, 1.0f),
            gaussianSpectrum(450.0f, 25.0f, 1.0f)
        };
    }
    // Wavelength-wise median relative spectral sensitivity across Academy rawtoaces Bayer CMOS profiles (380-780 nm @ 5 nm).
    static constexpr Spectrum81 kGenericCmosR = {
        0.00033f, 0.00065f, 0.00098f, 0.00174f, 0.00317f, 0.00444f, 0.00792f, 0.01732f, 0.02892f,
        0.04461f, 0.05835f, 0.05054f, 0.04709f, 0.03905f, 0.03561f, 0.03553f, 0.03391f, 0.03851f,
        0.04120f, 0.04437f, 0.05279f, 0.06105f, 0.06103f, 0.06528f, 0.07345f, 0.08448f, 0.09740f,
        0.11980f, 0.14198f, 0.15434f, 0.16584f, 0.16581f, 0.13824f, 0.11018f, 0.08812f, 0.08208f,
        0.07866f, 0.10487f, 0.20348f, 0.42992f, 0.67028f, 0.85180f, 1.00000f, 0.99002f, 0.97346f,
        0.92904f, 0.87627f, 0.78356f, 0.69861f, 0.62108f, 0.54858f, 0.49330f, 0.44966f, 0.39700f,
        0.34353f, 0.29612f, 0.25398f, 0.21761f, 0.17399f, 0.12337f, 0.07730f, 0.04837f, 0.02085f,
        0.01276f, 0.00442f, 0.00373f, 0.00304f, 0.00236f, 0.00177f, 0.00101f, 0.00032f, 0.00032f,
        0.00032f, 0.00032f, 0.00031f, 0.00031f, 0.00030f, 0.00030f, 0.00030f, 0.00030f, 0.00030f,
    };
    static constexpr Spectrum81 kGenericCmosG = {
        0.00029f, 0.00058f, 0.00086f, 0.00142f, 0.00269f, 0.00374f, 0.01097f, 0.02715f, 0.05677f,
        0.07127f, 0.08112f, 0.09905f, 0.11763f, 0.12753f, 0.14227f, 0.16206f, 0.18837f, 0.28247f,
        0.38602f, 0.45590f, 0.49904f, 0.51920f, 0.55409f, 0.61465f, 0.71036f, 0.80385f, 0.90351f,
        0.93294f, 0.97674f, 0.98916f, 1.00000f, 0.99674f, 0.97769f, 0.94632f, 0.92351f, 0.86853f,
        0.81175f, 0.74998f, 0.68559f, 0.61526f, 0.54488f, 0.46610f, 0.39258f, 0.32326f, 0.25347f,
        0.19763f, 0.14069f, 0.10482f, 0.07290f, 0.05811f, 0.04642f, 0.03928f, 0.03396f, 0.02903f,
        0.02422f, 0.02147f, 0.01840f, 0.01647f, 0.01560f, 0.01306f, 0.00969f, 0.00664f, 0.00372f,
        0.00261f, 0.00114f, 0.00100f, 0.00084f, 0.00067f, 0.00053f, 0.00037f, 0.00021f, 0.00021f,
        0.00021f, 0.00021f, 0.00020f, 0.00020f, 0.00020f, 0.00020f, 0.00020f, 0.00020f, 0.00020f,
    };
    static constexpr Spectrum81 kGenericCmosB = {
        0.00077f, 0.00141f, 0.00211f, 0.00497f, 0.01433f, 0.02270f, 0.10072f, 0.26711f, 0.51079f,
        0.64499f, 0.77923f, 0.83929f, 0.90817f, 0.93530f, 0.96497f, 0.98113f, 1.00000f, 0.98808f,
        0.98324f, 0.95403f, 0.92622f, 0.84904f, 0.77508f, 0.69118f, 0.59996f, 0.50941f, 0.42198f,
        0.34512f, 0.26885f, 0.22148f, 0.17469f, 0.14466f, 0.12407f, 0.10006f, 0.07507f, 0.05930f,
        0.04360f, 0.03305f, 0.02509f, 0.02141f, 0.01809f, 0.01607f, 0.01425f, 0.01262f, 0.01083f,
        0.00989f, 0.00894f, 0.00856f, 0.00805f, 0.00846f, 0.00892f, 0.00910f, 0.00897f, 0.00976f,
        0.01040f, 0.01027f, 0.00985f, 0.00911f, 0.00836f, 0.00663f, 0.00378f, 0.00266f, 0.00138f,
        0.00090f, 0.00046f, 0.00041f, 0.00035f, 0.00028f, 0.00022f, 0.00015f, 0.00008f, 0.00008f,
        0.00008f, 0.00008f, 0.00008f, 0.00008f, 0.00008f, 0.00008f, 0.00008f, 0.00008f, 0.00008f,
    };
    return {kGenericCmosR, kGenericCmosG, kGenericCmosB};
}

std::shared_ptr<FilmMaterial> buildGenericFilmMaterial(GenericFilmFamily family) noexcept {
    auto mat = std::make_shared<FilmMaterial>();
    if (family == GenericFilmFamily::MonochromeSilver) {
        mat->id       = "generic_bw_silver";
        mat->polarity = FilmPolarity::Negative;
        mat->layout   = DensityLayout::MonoSilver;
        mat->base_mask_spectrum.fill(0.15f);
        Spectrum81 ag{};
        for (size_t w = 0; w < kSpectralBands; ++w) ag[w] = 1.0f - 0.15f * (static_cast<float>(w) / 80.0f);
        mat->unit_dyes[0] = normalizeUnitPeak(ag).first;
        mat->callier_q = {1.38f, 1.0f, 1.0f, 1.0f};
        mat->nominal_midgrey_d     = {0.75f, 0.75f, 0.75f, 0.0f};
        mat->nominal_dmax          = {2.8f, 2.8f, 2.8f, 3.5f};
        mat->nominal_midtone_gamma = 0.65f;
        mat->content_hash          = 0x6E310002ull;
        return mat;
    }

    const bool isPos = (family == GenericFilmFamily::ColorReversalSlide);
    mat->id       = isPos ? "generic_e6_slide" : "generic_c41_negative";
    mat->polarity = isPos ? FilmPolarity::Positive : FilmPolarity::Negative;
    mat->layout   = DensityLayout::ColorCMY;

    for (size_t w = 0; w < kSpectralBands; ++w) {
        float wl = kSpectralMinNm + kSpectralStepNm * static_cast<float>(w);
        if (isPos) {
            mat->base_mask_spectrum[w] = 0.08f;
        } else {
            float blueMask  = 0.65f * std::exp(-0.5f * std::pow((wl - 445.0f) / 48.0f, 2.0f));
            float greenMask = 0.35f * std::exp(-0.5f * std::pow((wl - 520.0f) / 52.0f, 2.0f));
            mat->base_mask_spectrum[w] = 0.18f + blueMask + greenMask;
        }
    }
    mat->unit_dyes[0] = normalizeUnitPeak(gaussianSpectrum(660.0f, 110.0f, 1.0f)).first;
    mat->unit_dyes[1] = normalizeUnitPeak(gaussianSpectrum(545.0f,  95.0f, 1.0f)).first;
    mat->unit_dyes[2] = normalizeUnitPeak(gaussianSpectrum(445.0f,  90.0f, 1.0f)).first;
    mat->callier_q = {1.0f, 1.0f, 1.0f, 1.0f};
    mat->nominal_midgrey_d     = isPos ? std::array<float, 4>{0.75f, 0.75f, 0.75f, 0.0f}
                                       : std::array<float, 4>{0.75f, 0.78f, 0.82f, 0.0f};
    mat->nominal_dmax          = {3.2f, 3.2f, 3.2f, 3.5f};
    mat->nominal_midtone_gamma = isPos ? 1.85f : 0.65f;
    mat->content_hash          = isPos ? 0x6E310003ull : 0x6E310001ull;
    return mat;
}

PictureAreaRect detectPictureArea(std::span<const float> rgba32f, uint32_t width, uint32_t height,
                                  float border_bright_threshold) noexcept
{
    if (width == 0 || height == 0 || rgba32f.size() < static_cast<size_t>(width) * height * 4) {
        return {0, 0, width, height};
    }

    auto pxRgb = [&](uint32_t x, uint32_t y) -> std::array<float, 3> {
        size_t i = (static_cast<size_t>(y) * width + x) * 4;
        return {rgba32f[i + 0], rgba32f[i + 1], rgba32f[i + 2]};
    };

    // Estimate outer perimeter rebate color vs interior center median so masked orange negative rebates are detected cleanly!
    std::array<std::vector<float>, 3> edgeSamples, centerSamples;
    for (uint32_t x = 0; x < width; ++x) {
        auto t = pxRgb(x, 0);
        auto b = pxRgb(x, height - 1);
        for (int c = 0; c < 3; ++c) { edgeSamples[c].push_back(t[c]); edgeSamples[c].push_back(b[c]); }
    }
    for (uint32_t y = 0; y < height; ++y) {
        auto l = pxRgb(0, y);
        auto r = pxRgb(width - 1, y);
        for (int c = 0; c < 3; ++c) { edgeSamples[c].push_back(l[c]); edgeSamples[c].push_back(r[c]); }
    }
    uint32_t cx0 = width / 4, cx1 = std::max(cx0 + 1, (width * 3) / 4);
    uint32_t cy0 = height / 4, cy1 = std::max(cy0 + 1, (height * 3) / 4);
    uint32_t stepX = std::max(1u, (cx1 - cx0) / 16u);
    uint32_t stepY = std::max(1u, (cy1 - cy0) / 16u);
    for (uint32_t y = cy0; y < cy1; y += stepY) {
        for (uint32_t x = cx0; x < cx1; x += stepX) {
            auto p = pxRgb(x, y);
            for (int c = 0; c < 3; ++c) centerSamples[c].push_back(p[c]);
        }
    }
    std::array<float, 3> edgeMed{}, centerMed{};
    for (int c = 0; c < 3; ++c) {
        std::sort(edgeSamples[c].begin(), edgeSamples[c].end());
        std::sort(centerSamples[c].begin(), centerSamples[c].end());
        edgeMed[c]   = edgeSamples[c][edgeSamples[c].size() / 2];
        centerMed[c] = centerSamples[c][centerSamples[c].size() / 2];
    }
    float edgeVsCenter = std::max({std::abs(edgeMed[0] - centerMed[0]),
                                   std::abs(edgeMed[1] - centerMed[1]),
                                   std::abs(edgeMed[2] - centerMed[2])});
    const bool hasRebateBorder = (edgeVsCenter > 0.04f);

    auto isBorderPx = [&](uint32_t x, uint32_t y) {
        auto rgb = pxRgb(x, y);
        float lum = 0.2627f * rgb[0] + 0.6780f * rgb[1] + 0.0593f * rgb[2];
        // 1. Opaque black film holder (< 0.015) or unexposed clear backlight (> threshold)
        if (lum < 0.015f || lum > border_bright_threshold) return true;
        // 2. Uniform masked negative rebate distinct from picture interior
        if (hasRebateBorder) {
            float d = std::max({std::abs(rgb[0] - edgeMed[0]),
                                std::abs(rgb[1] - edgeMed[1]),
                                std::abs(rgb[2] - edgeMed[2])});
            if (d < 0.03f) return true;
        }
        return false;
    };

    uint32_t x0 = 0, x1 = width, y0 = 0, y1 = height;
    while (x0 + 4 < x1) {
        uint32_t b = 0;
        for (uint32_t y = 0; y < height; ++y) if (isBorderPx(x0, y)) ++b;
        if (b * 100 >= height * 85) ++x0; else break;
    }
    while (x1 > x0 + 4) {
        uint32_t b = 0;
        for (uint32_t y = 0; y < height; ++y) if (isBorderPx(x1 - 1, y)) ++b;
        if (b * 100 >= height * 85) --x1; else break;
    }
    while (y0 + 4 < y1) {
        uint32_t b = 0;
        for (uint32_t x = x0; x < x1; ++x) if (isBorderPx(x, y0)) ++b;
        if (b * 100 >= (x1 - x0) * 85) ++y0; else break;
    }
    while (y1 > y0 + 4) {
        uint32_t b = 0;
        for (uint32_t x = x0; x < x1; ++x) if (isBorderPx(x, y1 - 1)) ++b;
        if (b * 100 >= (x1 - x0) * 85) --y1; else break;
    }
    return {x0, y0, x1, y1};
}

std::array<float, 3> estimateStrayLightFromDarkMask(std::span<const float> rgba32f, uint32_t width, uint32_t height,
                                                    PictureAreaRect picture_area) noexcept
{
    if (width == 0 || height == 0 || rgba32f.size() < static_cast<size_t>(width) * height * 4) {
        return {0.0f, 0.0f, 0.0f};
    }
    std::vector<float> rs, gs, bs;
    for (uint32_t y = 0; y < height; ++y) {
        for (uint32_t x = 0; x < width; ++x) {
            bool outside = (x < picture_area.x0 || x >= picture_area.x1 ||
                            y < picture_area.y0 || y >= picture_area.y1);
            if (!outside) continue;
            size_t i = (static_cast<size_t>(y) * width + x) * 4;
            float lum = 0.2627f * rgba32f[i] + 0.6780f * rgba32f[i + 1] + 0.0593f * rgba32f[i + 2];
            if (lum < 0.08f) {
                rs.push_back(rgba32f[i + 0]);
                gs.push_back(rgba32f[i + 1]);
                bs.push_back(rgba32f[i + 2]);
            }
        }
    }
    if (rs.size() < 8) return {0.0f, 0.0f, 0.0f};
    std::sort(rs.begin(), rs.end());
    std::sort(gs.begin(), gs.end());
    std::sort(bs.begin(), bs.end());
    size_t p10 = rs.size() / 10;
    return {std::max(rs[p10], 0.0f), std::max(gs[p10], 0.0f), std::max(bs[p10], 0.0f)};
}

VirtualScanSample virtualScanFilmPoint(const FilmMaterial& true_mat,
                                       const std::array<double, 4>& true_net_d,
                                       const Spectrum81& lamp,
                                       const std::array<Spectrum81, 3>& sensor,
                                       double scanner_callier_alpha,
                                       std::array<double, 3> stray_light_rgb) noexcept
{
    VirtualScanSample out{};
    double alpha = std::clamp(scanner_callier_alpha, 0.0, 1.0);
    double q[4];
    for (int k = 0; k < 4; ++k) q[k] = 1.0 + alpha * (static_cast<double>(true_mat.callier_q[k]) - 1.0);

    double normBacklight[3] = {0.0, 0.0, 0.0};
    double rawFilm[3]       = {0.0, 0.0, 0.0};
    double rawRebate[3]     = {0.0, 0.0, 0.0};

    for (size_t w = 0; w < kSpectralBands; ++w) {
        double D_base = static_cast<double>(true_mat.base_mask_spectrum[w]);
        double D_tot = D_base;
        if (true_mat.layout == DensityLayout::MonoSilver) {
            D_tot += q[0] * true_net_d[0] * static_cast<double>(true_mat.unit_dyes[0][w]);
        } else {
            D_tot += q[0] * true_net_d[0] * static_cast<double>(true_mat.unit_dyes[0][w])
                   + q[1] * true_net_d[1] * static_cast<double>(true_mat.unit_dyes[1][w])
                   + q[2] * true_net_d[2] * static_cast<double>(true_mat.unit_dyes[2][w]);
            if (true_mat.layout == DensityLayout::ColorCMY_Silver && true_net_d[3] != 0.0) {
                D_tot += q[3] * true_net_d[3] * static_cast<double>(true_mat.unit_dyes[3][w]);
            }
        }
        double T_film   = std::exp(-D_tot * kLn10);
        double T_rebate = std::exp(-D_base * kLn10);
        double L = static_cast<double>(lamp[w]);
        for (int c = 0; c < 3; ++c) {
            double wt = L * static_cast<double>(sensor[c][w]);
            normBacklight[c] += wt;
            rawFilm[c]       += wt * T_film;
            rawRebate[c]     += wt * T_rebate;
        }
    }
    for (int c = 0; c < 3; ++c) {
        double inv = 1.0 / std::max(normBacklight[c], 1e-18);
        out.clear_backlight_rgb[c] = static_cast<float>(1.0 + stray_light_rgb[c]);
        out.clear_rebate_rgb[c]    = static_cast<float>(rawRebate[c] * inv + stray_light_rgb[c]);
        out.linear_rgb[c]          = static_cast<float>(rawFilm[c] * inv + stray_light_rgb[c]);
    }
    return out;
}

FilmScanner::FilmScanner(IGpuDevice& device, const AssetPackView& pack)
    : device_(device), pack_(pack) {}

FilmScanner::~FilmScanner() {
    for (auto& kv : color_unmix_cache_) {
        if (kv.second.lut_tex.valid()) device_.destroyTexture(kv.second.lut_tex);
    }
    color_unmix_cache_.clear();
}

bool FilmScanner::initPipelines(bool fail_on_archive_miss) {
    pso_scan_color_    = device_.createComputePipeline("scan_unmix_color_u16", "scanUnmixColorU16", fail_on_archive_miss);
    pso_scan_mono_     = device_.createComputePipeline("scan_unmix_mono_r32f", "scanUnmixMonoR32F", fail_on_archive_miss);
    // Denoise shaders are loaded opportunistically so stale archives never break scanning at 0%.
    pso_denoise_color_ = device_.createComputePipeline("scan_denoise_density_u16", "scanDenoiseDensityU16", false);
    pso_denoise_mono_  = device_.createComputePipeline("scan_denoise_density_mono_r32f", "scanDenoiseDensityMonoR32F", false);
    return pso_scan_color_.valid() && pso_scan_mono_.valid();
}

namespace {
// Colour-noise tuning, mirrored by `NegativeScanDenoise` in Swift. The first octave takes the
// speckle out with wide colour limits; each later one, already cleaner, is held closer to the
// colour it is centred on so small coloured detail is not averaged into its surroundings.
constexpr float kChromaReach       = 8.0f;  // px at a 2000 px long edge
constexpr float kChromaMaxStep     = 32.0f;
constexpr float kChromaFirstWidth  = 2.0f;
constexpr float kChromaWidthDecay  = 0.6f;
constexpr float kChromaMinWidth    = 0.15f;

// Share of the filtered colour used: 0 at 0%, 0.875 at 50%, 1 at 100%.
float chromaBlend(float strength) noexcept {
    const float rest = 1.0f - strength;
    return 1.0f - rest * rest * rest;
}

struct DenoisePassSpec {
    uint32_t step;
    float    chroma_weight;
    float    luma_weight;
};

std::vector<DenoisePassSpec> buildDenoisePasses(uint32_t full_w, uint32_t full_h,
                                                const ScannerConfig& cfg, bool is_mono) noexcept {
    std::vector<DenoisePassSpec> out;
    const float chromaNr = is_mono ? 0.0f : std::clamp(cfg.chroma_denoise, 0.0f, 1.0f);
    const float lumaNr   = std::clamp(cfg.luma_denoise, 0.0f, 1.0f);
    if (chromaNr <= 0.001f && lumaNr <= 0.001f) return out;

    const float size = std::clamp(cfg.denoise_size, 0.0f, 1.0f);
    const float sizeMult = std::exp2((size - 0.5f) * 2.0f); // 0.5x .. 2.0x
    const float fullLong = static_cast<float>(std::max<uint32_t>(std::max(full_w, full_h), 2000u));
    const float scale = fullLong / 2000.0f;
    // Consecutive power-of-2 octaves (1 to 32) scaled continuously to full-frame physical size
    // so preview, 100% ROI zoom, and full export filter the same film area with zero pass-band holes.
    const float maxC = (chromaNr > 0.001f) ? std::clamp(kChromaReach * scale * sizeMult, 1.0f, kChromaMaxStep) : 0.0f;
    const float maxL = (lumaNr   > 0.001f) ? std::clamp(2.0f * scale * sizeMult, 1.0f, 8.0f)  : 0.0f;

    constexpr uint32_t kSteps[6] = {1u, 2u, 4u, 8u, 16u, 32u};
    for (uint32_t step : kSteps) {
        const float sf = static_cast<float>(step);
        const float half = sf * 0.5f;
        float wc = 0.0f;
        if (maxC > 0.0f) {
            wc = (sf <= maxC) ? 1.0f : ((step > 1u) ? std::max(0.0f, (maxC - half) / half) : 1.0f);
        }
        float wl = 0.0f;
        if (maxL > 0.0f) {
            wl = (sf <= maxL) ? 1.0f : ((step > 1u) ? std::max(0.0f, (maxL - half) / half) : 1.0f);
        }
        if (wc > 0.01f || wl > 0.01f) {
            out.push_back({step, wc, wl});
        }
    }
    return out;
}
} // namespace

uint32_t scannerDenoiseRadiusPx(uint32_t full_w, uint32_t full_h, const ScannerConfig& cfg, bool is_mono) noexcept {
    uint32_t radius = 0u;
    for (const auto& spec : buildDenoisePasses(full_w, full_h, cfg, is_mono)) {
        radius += spec.step;
    }
    return radius;
}

std::array<float, 3> FilmScanner::unmixSignedNetDensity(
    const FilmMaterial& mat,
    const std::array<Spectrum81, 3>& effective_response,
    const std::array<float, 3>& raw_net_d) noexcept
{
    if (mat.layout == DensityLayout::MonoSilver) {
        return {raw_net_d[1], raw_net_d[1], raw_net_d[1]};
    }
    std::array<Spectrum81, 3> dyes3 = {mat.unit_dyes[0], mat.unit_dyes[1], mat.unit_dyes[2]};
    BaseAwareDyeUnmixer unmixer(dyes3, mat.base_mask_spectrum, effective_response);
    std::array<float, 9> mInit{};
    buildRegularizedLinearUnmix(unmixer,
                                {mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]},
                                1.0f, mInit, 1e-6);
    std::array<double, 3> guess = {
        mInit[0] * raw_net_d[0] + mInit[1] * raw_net_d[1] + mInit[2] * raw_net_d[2],
        mInit[3] * raw_net_d[0] + mInit[4] * raw_net_d[1] + mInit[5] * raw_net_d[2],
        mInit[6] * raw_net_d[0] + mInit[7] * raw_net_d[1] + mInit[8] * raw_net_d[2]
    };
    auto r = unmixer.unmixNetDensityBounded({raw_net_d[0], raw_net_d[1], raw_net_d[2]}, -0.35, 5.0, &guess, 1e-10);
    return {
        static_cast<float>(r.analytical_net_d[0]),
        static_cast<float>(r.analytical_net_d[1]),
        static_cast<float>(r.analytical_net_d[2])
    };
}

void FilmScanner::unmixSignedNetDensities(
    const FilmMaterial& mat,
    const std::array<Spectrum81, 3>& effective_response,
    const float* raw_net_d_xyz,
    float* out_analytical_d_xyz,
    uint32_t count) noexcept
{
    if (count == 0u || !raw_net_d_xyz || !out_analytical_d_xyz) return;
    if (mat.layout == DensityLayout::MonoSilver) {
        for (uint32_t i = 0; i < count; ++i) {
            const float g = raw_net_d_xyz[i * 3u + 1u];
            out_analytical_d_xyz[i * 3u + 0u] = g;
            out_analytical_d_xyz[i * 3u + 1u] = g;
            out_analytical_d_xyz[i * 3u + 2u] = g;
        }
        return;
    }
    std::array<Spectrum81, 3> dyes3 = {mat.unit_dyes[0], mat.unit_dyes[1], mat.unit_dyes[2]};
    BaseAwareDyeUnmixer unmixer(dyes3, mat.base_mask_spectrum, effective_response);
    std::array<float, 9> mInit{};
    buildRegularizedLinearUnmix(unmixer,
                                {mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]},
                                1.0f, mInit, 1e-6);
    for (uint32_t i = 0; i < count; ++i) {
        const float r0 = raw_net_d_xyz[i * 3u + 0u];
        const float r1 = raw_net_d_xyz[i * 3u + 1u];
        const float r2 = raw_net_d_xyz[i * 3u + 2u];
        if (!std::isfinite(r0) || !std::isfinite(r1) || !std::isfinite(r2)) {
            out_analytical_d_xyz[i * 3u + 0u] = 0.0f;
            out_analytical_d_xyz[i * 3u + 1u] = 0.0f;
            out_analytical_d_xyz[i * 3u + 2u] = 0.0f;
            continue;
        }
        std::array<double, 3> guess = {
            mInit[0] * r0 + mInit[1] * r1 + mInit[2] * r2,
            mInit[3] * r0 + mInit[4] * r1 + mInit[5] * r2,
            mInit[6] * r0 + mInit[7] * r1 + mInit[8] * r2
        };
        auto u = unmixer.unmixNetDensityBounded({r0, r1, r2}, -0.35, 5.0, &guess, 1e-6);
        out_analytical_d_xyz[i * 3u + 0u] = static_cast<float>(u.analytical_net_d[0]);
        out_analytical_d_xyz[i * 3u + 1u] = static_cast<float>(u.analytical_net_d[1]);
        out_analytical_d_xyz[i * 3u + 2u] = static_cast<float>(u.analytical_net_d[2]);
    }
}

PreparedScanUnmix FilmScanner::prepareScanUnmix(uint32_t src_width,
                                                uint32_t src_height,
                                                const ScannerConfig& cfg,
                                                RoiRect roi,
                                                bool srgb_input)
{
    PreparedScanUnmix out{};
    if (src_width == 0 || src_height == 0) return out;
    if (!pso_scan_color_.valid() && !initPipelines(false)) return out;

    RoiRect effRoi = roi.empty() ? RoiRect{0u, 0u, src_width, src_height} : roi;
    if (effRoi.x >= src_width || effRoi.y >= src_height ||
        effRoi.w == 0 || effRoi.h == 0 ||
        effRoi.w > src_width - effRoi.x || effRoi.h > src_height - effRoi.y) {
        return out;
    }

    // 1. Resolve target FilmMaterial according to calibration tier (Tier 1/2 stock vs Tier 3 generic fallback)
    std::shared_ptr<FilmMaterial> mat;
    if (cfg.tier == ScannerCalibrationTier::Tier3_StockAgnostic || cfg.target_stock_id.empty()) {
        mat = buildGenericFilmMaterial(cfg.generic_family);
    } else {
        auto stockOpt = pack_.resolveFilmStock(cfg.target_stock_id);
        if (!stockOpt || !stockOpt->material) return out;
        mat = stockOpt->material;
    }

    // 2. Resolve effective channel spectral response (signed camera+decoder+lamp response OR lamp*sensor)
    std::array<Spectrum81, 3> weights{};
    if (cfg.use_custom_effective_response) {
        for (int c = 0; c < 3; ++c) {
            double sum = 0.0;
            for (size_t w = 0; w < kSpectralBands; ++w) sum += static_cast<double>(cfg.custom_effective_response[c][w]);
            double inv = (std::abs(sum) > 1e-18) ? (1.0 / sum) : 0.0;
            for (size_t w = 0; w < kSpectralBands; ++w) {
                weights[c][w] = static_cast<float>(static_cast<double>(cfg.custom_effective_response[c][w]) * inv);
            }
        }
    } else {
        Spectrum81 lamp = (cfg.backlight_kind == ScannerBacklightKind::CustomSpectrum)
            ? cfg.custom_lamp
            : scannerBacklightSpectrum(cfg.backlight_kind);
        auto sensor = (cfg.sensor_kind == ScannerSensorKind::CustomSensitivities)
            ? cfg.custom_sensor
            : scannerSensorSensitivities(cfg.sensor_kind);
        for (int c = 0; c < 3; ++c) {
            double sum = 0.0;
            for (size_t w = 0; w < kSpectralBands; ++w) {
                weights[c][w] = std::max(lamp[w], 0.0f) * std::max(sensor[c][w], 0.0f);
                sum += weights[c][w];
            }
            if (sum > 1e-18) {
                for (size_t w = 0; w < kSpectralBands; ++w) weights[c][w] = static_cast<float>(weights[c][w] / sum);
            }
        }
    }

    const bool isMono = (mat->layout == DensityLayout::MonoSilver);
    const float chromaNr = isMono ? 0.0f : std::clamp(cfg.chroma_denoise, 0.0f, 1.0f);
    const float lumaNr   = std::clamp(cfg.luma_denoise, 0.0f, 1.0f);
    const auto denoisePasses = buildDenoisePasses(
        cfg.frame_width_px > 0u ? cfg.frame_width_px : src_width,
        cfg.frame_height_px > 0u ? cfg.frame_height_px : src_height, cfg, isMono);
    const bool willDenoise = !denoisePasses.empty();
    if (willDenoise) {
        auto pso = isMono ? pso_denoise_mono_ : pso_denoise_color_;
        if (!pso.valid()) return out;
        out.pso_denoise = pso;
    }
    const float alpha = std::clamp(cfg.scanner_callier_alpha, 0.0f, 1.0f);
    const bool preCalibrated = (cfg.anchor_mode == BaseAnchorMode::PreCalibratedNetDensity);

    out.is_mono  = isMono;
    out.material = mat;

    if (isMono) {
        constexpr uint32_t kN = 256;
        const float dMaxRaw = 3.6f;
        const auto& Wg = weights[1];
        double baseG = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            baseG += static_cast<double>(Wg[w]) * std::exp(-static_cast<double>(mat->base_mask_spectrum[w]) * kLn10);
        }
        double baseD = -std::log10(std::max(baseG, 1e-30));

        out.mono_lut_1d.assign(preCalibrated ? 2u : kN, 0.0f);
        if (!preCalibrated) {
            for (uint32_t i = 0; i < kN; ++i) {
                double targetGross = baseD + (static_cast<double>(i) / (kN - 1)) * dMaxRaw;
                double d = (static_cast<double>(i) / (kN - 1)) * dMaxRaw;
                for (int iter = 0; iter < 25; ++iter) {
                    double s = 0.0, num = 0.0;
                    for (size_t w = 0; w < kSpectralBands; ++w) {
                        double tot = mat->base_mask_spectrum[w] + d * mat->unit_dyes[0][w];
                        double wt = static_cast<double>(Wg[w]) * std::exp(-tot * kLn10);
                        s += wt;
                        num += wt * static_cast<double>(mat->unit_dyes[0][w]);
                    }
                    double cur = -std::log10(std::max(s, 1e-30));
                    double resD = cur - targetGross;
                    if (std::abs(resD) < 1e-10) break;
                    double slope = num / std::max(s, 1e-30);
                    if (slope < 1e-12) break;
                    d = std::max(0.0, d - resD / slope);
                }
                float dOut = static_cast<float>(d);
                if (cfg.has_balance_lut) {
                    const float maxD  = std::max(cfg.balance_max_d, 1e-4f);
                    const float pos   = std::clamp(dOut / maxD, 0.0f, 1.0f) * 64.0f;
                    const int   idx   = std::min(static_cast<int>(std::floor(pos)), 63);
                    const float frac  = pos - static_cast<float>(idx);
                    const float delta = cfg.balance_lut[1][idx] * (1.0f - frac)
                                      + cfg.balance_lut[1][idx + 1] * frac;
                    dOut = std::max(0.0f, cfg.record_gains[1] * dOut + delta);
                }
                out.mono_lut_1d[i] = dOut;
            }
        }

        float invQ0 = 1.0f / (1.0f + alpha * (mat->callier_q[0] - 1.0f));
        ScanUnmixMonoParamsGPU p{};
        p.width     = effRoi.w;
        p.height    = effRoi.h;
        p.lut_n     = preCalibrated ? 2u : kN;
        p.lut_d_max = dMaxRaw;
        p.flat_and_flare[0] = cfg.flat_field_gain[1];
        p.flat_and_flare[1] = cfg.stray_light_rgb[1];
        p.flat_and_flare[2] = cfg.clear_base_rgb[1];
        p.flat_and_flare[3] = (cfg.anchor_mode == BaseAnchorMode::ClearBacklight) ? static_cast<float>(baseD) : 0.0f;
        p.luma_and_callier[0] = 0.0f;
        p.luma_and_callier[1] = 1.0f;
        p.luma_and_callier[2] = 0.0f;
        p.luma_and_callier[3] = invQ0;
        p.sample_bounds[0] = cfg.min_sample_rgb[1];
        p.sample_bounds[1] = cfg.max_sample_rgb[1];
        p.sample_bounds[2] = cfg.opaque_density;
        p.sample_bounds[3] = cfg.use_sample_bounds ? 1.0f : 0.0f;
        p.roi_x = effRoi.x;
        p.roi_y = effRoi.y;
        p.pad0  = preCalibrated ? 1u : (srgb_input ? 2u : 0u);
        p.pad1  = willDenoise ? 1u : 0u;
        out.mono_params = p;
        out.pso_unmix   = pso_scan_mono_;
    } else if (preCalibrated || (cfg.force_linear_unmix && cfg.use_custom_unmix_matrix)) {
        constexpr uint64_t kDummyLutKey = 0x5CA00001ull;
        auto it = color_unmix_cache_.find(kDummyLutKey);
        if (it == color_unmix_cache_.end()) {
            CachedColorUnmix entry{};
            entry.lut_tex = device_.createTexture({1u, 1u, 1u, PixelFormat::RGBA32Float, TextureDim::Tex3D,
                                                   TextureUsage::Sampled | TextureUsage::CopyDst, "ScanDummyLut1"});
            if (!entry.lut_tex.valid()) return out;
            it = color_unmix_cache_.emplace(kDummyLutKey, entry).first;
        }
        ScanUnmixColorParamsGPU p{};
        p.width         = effRoi.w;
        p.height        = effRoi.h;
        p.lut_dim       = 1u;
        p.use_lut_unmix = preCalibrated ? 2u : 0u;
        for (int c = 0; c < 3; ++c) {
            p.flat_field_gain[c]  = cfg.flat_field_gain[c];
            p.stray_light_rgb[c]  = cfg.stray_light_rgb[c];
            p.clear_base_rgb[c]   = cfg.clear_base_rgb[c];
            p.base_density_sub[c] = 0.0f;
            p.inv_callier_q[c]    = 1.0f / (1.0f + alpha * (mat->callier_q[c] - 1.0f));
            p.lut_d_max[c]        = 3.6f;
            p.record_gains[c]     = cfg.record_gains[c];
            p.dye_peaks_scale[c]  = cfg.dye_peaks_scale[c];
            p.min_sample_rgb[c]   = cfg.min_sample_rgb[c];
            p.max_sample_rgb[c]   = cfg.max_sample_rgb[c];
        }
        p.inv_callier_q[3]   = 1.0f;
        p.lut_d_max[3]       = cfg.unmix_density_scale;
        p.record_gains[3]    = cfg.has_balance_lut ? 1.0f : 0.0f;
        p.dye_peaks_scale[3] = std::max(cfg.balance_max_d, 1e-4f);
        p.min_sample_rgb[3]  = cfg.use_sample_bounds ? 1.0f : 0.0f;
        p.max_sample_rgb[3]  = cfg.opaque_density;
        if (cfg.use_custom_unmix_matrix) {
            p.unmix_mat_row0[0] = cfg.custom_unmix_matrix[0]; p.unmix_mat_row0[1] = cfg.custom_unmix_matrix[1]; p.unmix_mat_row0[2] = cfg.custom_unmix_matrix[2];
            p.unmix_mat_row1[0] = cfg.custom_unmix_matrix[3]; p.unmix_mat_row1[1] = cfg.custom_unmix_matrix[4]; p.unmix_mat_row1[2] = cfg.custom_unmix_matrix[5];
            p.unmix_mat_row2[0] = cfg.custom_unmix_matrix[6]; p.unmix_mat_row2[1] = cfg.custom_unmix_matrix[7]; p.unmix_mat_row2[2] = cfg.custom_unmix_matrix[8];
        }
        p.unmix_mat_row1[3] = willDenoise ? 1.0f : 0.0f;
        if (cfg.has_balance_lut) {
            for (int i = 0; i < 65; ++i) {
                p.balance_lut[i][0] = cfg.balance_lut[0][i];
                p.balance_lut[i][1] = cfg.balance_lut[1][i];
                p.balance_lut[i][2] = cfg.balance_lut[2][i];
                p.balance_lut[i][3] = 0.0f;
            }
        }
        p.roi_x = effRoi.x;
        p.roi_y = effRoi.y;
        p.pad0  = (!preCalibrated && srgb_input) ? 1u : 0u;
        out.color_params = p;
        out.lut_3d_tex   = it->second.lut_tex;
        out.pso_unmix    = pso_scan_color_;
    } else {
        constexpr uint32_t kDim = 33;
        float sepClamped = std::clamp(cfg.color_separation, 0.0f, 1.0f);
        uint64_t cacheKey = fnv1a(&mat->content_hash, sizeof(mat->content_hash), 0x5CA03335ull);
        cacheKey = fnv1a(weights.data(), sizeof(weights), cacheKey);

        std::array<Spectrum81, 3> dyes3 = {mat->unit_dyes[0], mat->unit_dyes[1], mat->unit_dyes[2]};
        const std::array<double, 3> dMid = {
            mat->nominal_midgrey_d[0], mat->nominal_midgrey_d[1], mat->nominal_midgrey_d[2]
        };

        auto it = color_unmix_cache_.find(cacheKey);
        if (it == color_unmix_cache_.end()) {
            if (color_unmix_cache_.size() >= kMaxColorUnmix) {
                auto victim = color_unmix_cache_.end();
                for (auto e = color_unmix_cache_.begin(); e != color_unmix_cache_.end(); ++e) {
                    if (e->first != 0x5CA00001ull &&
                        (victim == color_unmix_cache_.end() || e->second.last_use < victim->second.last_use)) {
                        victim = e;
                    }
                }
                if (victim != color_unmix_cache_.end()) {
                    if (victim->second.lut_tex.valid()) device_.destroyTexture(victim->second.lut_tex);
                    color_unmix_cache_.erase(victim);
                }
            }

            BaseAwareDyeUnmixer unmixer(dyes3, mat->base_mask_spectrum, weights);
            auto baseD = unmixer.baseIntegralDensity();

            CachedColorUnmix entry{};
            entry.lut_d_max = {3.6f, 3.6f, 3.6f};
            entry.base_d_sub = {static_cast<float>(baseD[0]), static_cast<float>(baseD[1]), static_cast<float>(baseD[2])};
            buildRegularizedLinearUnmix(unmixer, dMid, 1.0f, entry.extrap_mat, 1e-6);
            buildOwnDiagGreyUnmix(unmixer, dMid, entry.own_diag_mat);

            std::vector<Float4> lutData(kDim * kDim * kDim);
            auto fillSlices = [&](uint32_t zBegin, uint32_t zEnd) {
                for (uint32_t z = zBegin; z < zEnd; ++z) {
                    double dz = (static_cast<double>(z) / (kDim - 1)) * entry.lut_d_max[2];
                    for (uint32_t y = 0; y < kDim; ++y) {
                        double dy = (static_cast<double>(y) / (kDim - 1)) * entry.lut_d_max[1];
                        std::array<double, 3> prev = {0.0, 0.0, 0.0};
                        bool hasPrev = false;
                        for (uint32_t x = 0; x < kDim; ++x) {
                            double dx = (static_cast<double>(x) / (kDim - 1)) * entry.lut_d_max[0];
                            if (x == 0 && y == 0 && z == 0) {
                                lutData[0] = {0.0f, 0.0f, 0.0f, 0.0f};
                                prev = {0.0, 0.0, 0.0};
                                hasPrev = true;
                                continue;
                            }
                            std::array<double, 3> linGuess = {
                                entry.extrap_mat[0] * dx + entry.extrap_mat[1] * dy + entry.extrap_mat[2] * dz,
                                entry.extrap_mat[3] * dx + entry.extrap_mat[4] * dy + entry.extrap_mat[5] * dz,
                                entry.extrap_mat[6] * dx + entry.extrap_mat[7] * dy + entry.extrap_mat[8] * dz
                            };
                            const auto* guessPtr = hasPrev ? &prev : &linGuess;
                            auto u = unmixer.unmixNetDensityBounded({dx, dy, dz}, -0.35, 5.0, guessPtr, 1e-9);
                            if (u.max_residual_d > 1e-4 && hasPrev) {
                                auto u2 = unmixer.unmixNetDensityBounded({dx, dy, dz}, -0.35, 5.0, &linGuess, 1e-9);
                                if (u2.max_residual_d < u.max_residual_d) u = u2;
                            }
                            prev = u.analytical_net_d;
                            hasPrev = (u.max_residual_d < 1e-3);
                            lutData[(z * kDim + y) * kDim + x] = {
                                static_cast<float>(u.analytical_net_d[0]),
                                static_cast<float>(u.analytical_net_d[1]),
                                static_cast<float>(u.analytical_net_d[2]),
                                0.0f
                            };
                        }
                    }
                }
            };

#ifndef __EMSCRIPTEN__
            unsigned int nThreads = std::min<unsigned int>(std::max<unsigned int>(1u, std::thread::hardware_concurrency()), 8u);
            if (nThreads > 1u) {
                // Slices are handed out one at a time: they differ in work, and a phone's or tablet's cores in speed.
                std::atomic<uint32_t> nextSlice{0};
                std::vector<std::thread> workers;
                workers.reserve(nThreads);
                for (unsigned int t = 0; t < nThreads; ++t) {
                    workers.emplace_back([&] {
                        for (uint32_t z = nextSlice.fetch_add(1); z < kDim; z = nextSlice.fetch_add(1)) fillSlices(z, z + 1);
                    });
                }
                for (auto& th : workers) th.join();
            } else {
                fillSlices(0, kDim);
            }
#else
            fillSlices(0, kDim);
#endif

            auto lutStage = device_.createBuffer({lutData.size() * sizeof(Float4), BufferUsage::CopySrc | BufferUsage::CopyDst, "UnmixLutStage"});
            device_.uploadBuffer(lutStage, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(lutData.data()), lutData.size() * sizeof(Float4)));
            entry.lut_tex = device_.createTexture({kDim, kDim, kDim, PixelFormat::RGBA32Float, TextureDim::Tex3D,
                                                   TextureUsage::Sampled | TextureUsage::CopyDst, "ScanUnmixLut33"});
            bool uploadOk = entry.lut_tex.valid() && device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyBufferToTexture3D(lutStage, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                          entry.lut_tex, kDim, kDim, kDim);
            });
            device_.destroyBuffer(lutStage);
            if (!uploadOk) {
                if (entry.lut_tex.valid()) device_.destroyTexture(entry.lut_tex);
                return out;
            }
            it = color_unmix_cache_.emplace(cacheKey, entry).first;
        }
        it->second.last_use = ++color_unmix_uses_;

        const auto& entry = it->second;
        std::array<float, 9> fallbackMat = entry.own_diag_mat;
        if (cfg.use_custom_unmix_matrix) {
            fallbackMat = cfg.custom_unmix_matrix;
        } else if (!cfg.uniform_separation_blend) {
            BaseAwareDyeUnmixer unmixer(dyes3, mat->base_mask_spectrum, weights);
            buildRegularizedLinearUnmix(unmixer, dMid, sepClamped, fallbackMat);
        }

        ScanUnmixColorParamsGPU p{};
        p.width         = effRoi.w;
        p.height        = effRoi.h;
        p.lut_dim       = kDim;
        p.use_lut_unmix = 1u;
        for (int c = 0; c < 3; ++c) {
            p.flat_field_gain[c]  = cfg.flat_field_gain[c];
            p.stray_light_rgb[c]  = cfg.stray_light_rgb[c];
            p.clear_base_rgb[c]   = cfg.clear_base_rgb[c];
            p.base_density_sub[c] = (cfg.anchor_mode == BaseAnchorMode::ClearBacklight) ? entry.base_d_sub[c] : 0.0f;
            p.inv_callier_q[c]    = 1.0f / (1.0f + alpha * (mat->callier_q[c] - 1.0f));
            p.lut_d_max[c]        = entry.lut_d_max[c];
            p.record_gains[c]     = cfg.record_gains[c];
            p.dye_peaks_scale[c]  = cfg.dye_peaks_scale[c];
            p.min_sample_rgb[c]   = cfg.min_sample_rgb[c];
            p.max_sample_rgb[c]   = cfg.max_sample_rgb[c];
        }
        p.inv_callier_q[3]   = sepClamped;
        p.lut_d_max[3]       = cfg.unmix_density_scale;
        p.record_gains[3]    = cfg.has_balance_lut ? 1.0f : 0.0f;
        p.dye_peaks_scale[3] = std::max(cfg.balance_max_d, 1e-4f);
        p.min_sample_rgb[3]  = cfg.use_sample_bounds ? 1.0f : 0.0f;
        p.max_sample_rgb[3]  = cfg.opaque_density;

        p.unmix_mat_row0[0] = fallbackMat[0]; p.unmix_mat_row0[1] = fallbackMat[1]; p.unmix_mat_row0[2] = fallbackMat[2];
        p.unmix_mat_row0[3] = cfg.uniform_separation_blend ? 1.0f : 0.0f;
        p.unmix_mat_row1[0] = fallbackMat[3]; p.unmix_mat_row1[1] = fallbackMat[4]; p.unmix_mat_row1[2] = fallbackMat[5];
        p.unmix_mat_row1[3] = willDenoise ? 1.0f : 0.0f;
        p.unmix_mat_row2[0] = fallbackMat[6]; p.unmix_mat_row2[1] = fallbackMat[7]; p.unmix_mat_row2[2] = fallbackMat[8];

        p.extrap_mat_row0[0] = entry.extrap_mat[0]; p.extrap_mat_row0[1] = entry.extrap_mat[1]; p.extrap_mat_row0[2] = entry.extrap_mat[2];
        p.extrap_mat_row1[0] = entry.extrap_mat[3]; p.extrap_mat_row1[1] = entry.extrap_mat[4]; p.extrap_mat_row1[2] = entry.extrap_mat[5];
        p.extrap_mat_row2[0] = entry.extrap_mat[6]; p.extrap_mat_row2[1] = entry.extrap_mat[7]; p.extrap_mat_row2[2] = entry.extrap_mat[8];

        if (cfg.has_balance_lut) {
            for (int i = 0; i < 65; ++i) {
                p.balance_lut[i][0] = cfg.balance_lut[0][i];
                p.balance_lut[i][1] = cfg.balance_lut[1][i];
                p.balance_lut[i][2] = cfg.balance_lut[2][i];
                p.balance_lut[i][3] = 0.0f;
            }
        }
        p.roi_x = effRoi.x;
        p.roi_y = effRoi.y;
        p.pad0  = srgb_input ? 1u : 0u;

        out.color_params = p;
        out.lut_3d_tex   = entry.lut_tex;
        out.pso_unmix    = pso_scan_color_;
    }

    if (willDenoise) {
        const float detailPreserve = std::clamp(cfg.denoise_detail, 0.0f, 1.0f);
        const float opaqueLim = std::max(cfg.opaque_density, 2.0f) * 0.90f;
        const float lumaBaseBlend = (lumaNr > 0.001f) ? (0.85f * std::pow(lumaNr, 0.80f)) : 0.0f;
        out.denoise_params.reserve(denoisePasses.size());
        for (size_t i = 0; i < denoisePasses.size(); ++i) {
            const auto& spec = denoisePasses[i];
            const bool applyLuma = spec.luma_weight > 0.01f && lumaNr > 0.001f;
            const bool isFinal   = (i + 1u == denoisePasses.size());
            // Neighbours further apart than one pixel would vote small coloured detail out.
            const bool medianRef = spec.step == 1u;
            ScanDenoiseParamsGPU dp{};
            dp.width           = effRoi.w;
            dp.height          = effRoi.h;
            dp.step_px         = spec.step;
            dp.flags           = (applyLuma ? 1u : 0u) | (isFinal ? 2u : 0u) | (medianRef ? 4u : 0u);
            dp.chroma_strength = chromaNr;
            dp.luma_strength   = lumaNr;
            dp.detail_preserve = detailPreserve;
            dp.pass_luma_scale = std::max(0.45f, std::pow(0.80f, static_cast<float>(i)));
            dp.chroma_blend    = chromaBlend(chromaNr) * spec.chroma_weight;
            dp.chroma_width    = std::max(kChromaMinWidth, kChromaFirstWidth * std::pow(kChromaWidthDecay, static_cast<float>(i)));
            dp.luma_blend      = lumaBaseBlend * spec.luma_weight;
            dp.opaque_limit    = opaqueLim;
            out.denoise_params.push_back(dp);
        }
    }

    out.ok = true;
    return out;
}

ScanResult FilmScanner::scanToDevelopedFilm(GpuTextureHandle scan_linear_tex,
                                            const ScannerConfig& cfg,
                                            RoiRect roi)
{
    ScanResult res{};
    if (!scan_linear_tex.valid()) return res;
    TextureDesc sd = device_.textureDesc(scan_linear_tex);
    if (sd.width == 0 || sd.height == 0) return res;

    RoiRect effRoi = roi.empty() ? RoiRect{0u, 0u, sd.width, sd.height} : roi;
    auto prep = prepareScanUnmix(sd.width, sd.height, cfg, effRoi, false);
    if (!prep.ok || !prep.material) return res;

    TextureDesc dd{};
    dd.width  = effRoi.w;
    dd.height = effRoi.h;
    dd.format = prep.is_mono ? PixelFormat::R32Float : PixelFormat::RGBA16Uint;
    dd.usage  = TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc;
    dd.debug_label = "ScannedDevelopedFilm";
    auto devTex = device_.createTexture(dd);
    if (!devTex.valid()) return res;

    const bool willDenoise = !prep.denoise_params.empty();
    GpuTextureHandle scratchTex{};
    if (willDenoise) {
        scratchTex = device_.createTexture(dd);
        if (!scratchTex.valid()) {
            device_.destroyTexture(devTex);
            return res;
        }
    }

    GpuBufferHandle uboUnmix{};
    GpuBufferHandle bufMonoLut{};
    if (prep.is_mono) {
        uboUnmix = device_.createBuffer({sizeof(prep.mono_params), BufferUsage::Uniform | BufferUsage::CopyDst, "ScanMonoUBO"});
        bufMonoLut = device_.createBuffer({prep.mono_lut_1d.size() * sizeof(float), BufferUsage::Storage | BufferUsage::CopyDst, "ScanMonoLut"});
        device_.uploadBuffer(uboUnmix, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&prep.mono_params), sizeof(prep.mono_params)));
        device_.uploadBuffer(bufMonoLut, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(prep.mono_lut_1d.data()), prep.mono_lut_1d.size() * sizeof(float)));
    } else {
        uboUnmix = device_.createBuffer({sizeof(prep.color_params), BufferUsage::Uniform | BufferUsage::CopyDst, "ScanColorUBO"});
        device_.uploadBuffer(uboUnmix, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&prep.color_params), sizeof(prep.color_params)));
    }

    std::vector<GpuBufferHandle> denoiseUbos;
    denoiseUbos.reserve(prep.denoise_params.size());
    for (const auto& dp : prep.denoise_params) {
        auto ubo = device_.createBuffer({sizeof(dp), BufferUsage::Uniform | BufferUsage::CopyDst, "ScanDenoiseUBO"});
        device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&dp), sizeof(dp)));
        denoiseUbos.push_back(ubo);
    }

    // Fused single command buffer: unmix + all denoise octaves in ONE submitAndWait!
    GpuTextureHandle finalTex = devTex;
    GpuTextureHandle unusedTex = scratchTex;
    DispatchStats st{};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        if (prep.is_mono) {
            BufferBinding bufs[2] = {{uboUnmix, 0}, {bufMonoLut, 0}};
            TextureBinding texs[2] = {{scan_linear_tex}, {devTex}};
            enc.dispatchCompute(prep.pso_unmix, {bufs, texs, {}}, effRoi.w, effRoi.h, 1, 16, 16, 1);
        } else {
            BufferBinding bufs[1] = {{uboUnmix, 0}};
            TextureBinding texs[3] = {{scan_linear_tex}, {prep.lut_3d_tex}, {devTex}};
            enc.dispatchCompute(prep.pso_unmix, {bufs, texs, {}}, effRoi.w, effRoi.h, 1, 16, 16, 1);
        }
        if (willDenoise) {
            GpuTextureHandle curIn = devTex;
            GpuTextureHandle curOut = scratchTex;
            for (size_t i = 0; i < denoiseUbos.size(); ++i) {
                BufferBinding bufs[1] = {{denoiseUbos[i], 0}};
                TextureBinding texs[2] = {{curIn}, {curOut}};
                enc.dispatchCompute(prep.pso_denoise, {bufs, texs, {}}, effRoi.w, effRoi.h, 1, 16, 16, 1);
                std::swap(curIn, curOut);
            }
            finalTex  = curIn;
            unusedTex = curOut;
        }
    }, &st);

    device_.destroyBuffer(uboUnmix);
    if (bufMonoLut.valid()) device_.destroyBuffer(bufMonoLut);
    for (auto ubo : denoiseUbos) device_.destroyBuffer(ubo);

    if (!ok) {
        device_.destroyTexture(devTex);
        if (scratchTex.valid()) device_.destroyTexture(scratchTex);
        return res;
    }
    if (unusedTex.valid()) device_.destroyTexture(unusedTex);

    res.ok = true;
    res.gpu_ms = st.gpu_ms;
    res.developed.density_tex           = {finalTex.id};
    res.developed.encoding              = prep.is_mono ? DensityEncoding{DensityFormat::Float32, -0.34f, 5.10f, 0} : DensityEncoding{};
    res.developed.material              = std::move(prep.material);
    res.developed.domain.full_width_px  = sd.width;
    res.developed.domain.full_height_px = sd.height;
    res.developed.domain.roi_x          = effRoi.x;
    res.developed.domain.roi_y          = effRoi.y;
    res.developed.domain.roi_w          = effRoi.w;
    res.developed.domain.roi_h          = effRoi.h;
    res.developed.domain.gate_width_mm  = cfg.gate_width_mm;
    res.developed.domain.gate_height_mm = cfg.gate_height_mm;
    const uint32_t frameW = cfg.frame_width_px  > 0u ? cfg.frame_width_px  : sd.width;
    const uint32_t frameH = cfg.frame_height_px > 0u ? cfg.frame_height_px : sd.height;
    res.developed.domain.px_per_mm_x    = static_cast<float>(frameW) / std::max(cfg.gate_width_mm, 1.0f);
    res.developed.domain.px_per_mm_y    = static_cast<float>(frameH) / std::max(cfg.gate_height_mm, 1.0f);
    res.developed.exposure_ref          = ExposureReference::UnknownUncalibrated;
    return res;
}

} // namespace film::scanner
