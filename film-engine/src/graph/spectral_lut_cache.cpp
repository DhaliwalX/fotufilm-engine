#include "film/graph/spectral_lut_cache.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <optional>
#include <thread>
#include <vector>

namespace film::graph {

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;

constexpr double kLn10 = 2.30258509299404568402;

struct alignas(16) ExposureBuildParamsGPU {
    uint32_t grid_n       = 97;
    uint32_t hull_count   = 0;
    float    locus_margin = 0.995f;
    float    pad0         = 0.0f;
    Float4   white_xyz{};
    Float4   ref_denom{};
    Float4   cmf_prior[81]{};
    Float4   film_sens[81]{};
    Float4   hull_edges[48]{};
};

struct alignas(16) BayesBuildParamsGPU {
    uint32_t grid_n          = 33;
    uint32_t albedo_dim      = 10;
    uint32_t expert_count    = 14;
    uint32_t subspace_rank   = 16;

    uint32_t off_basis       = 0;
    uint32_t off_res_cov     = 0;
    uint32_t off_log_pi      = 0;
    uint32_t off_res_scale   = 0;

    uint32_t off_mean        = 0;
    uint32_t off_cov_sub     = 0;
    float    bma_temp        = 1.45f;
    float    jensen_weight   = 0.5f;

    float    passive_ceiling = 0.92f;
    float    floor_frac      = 0.004f;
    float    floor_luminance = 2.5e-4f;
    float    emission_span   = 36.0f;

    Float4   cam_luma_weights{0.2627002f, 0.6779981f, 0.0593017f, 0.018f};
    Float4   flat_exposure{1.0f, 1.0f, 1.0f, 0.0f};
    Float4   obs_cam[81]{};
    Float4   film_weights[81]{};
};
static_assert(sizeof(BayesBuildParamsGPU) == 64 + 32 + 81 * 32, "BayesBuildParamsGPU layout mismatch");

struct alignas(16) BayesRangeGPU {
    uint32_t first = 0;
    uint32_t count = 0;
    uint32_t pad0  = 0;
    uint32_t pad1  = 0;
};

constexpr uint32_t kBayesPosteriorWords = 42u; // kPosteriorWords in bayes_exposure.slang

struct alignas(16) FilmToReceiverBuildParamsGPU {
    uint32_t lut_dim       = 33;
    uint32_t is_monochrome = 0;
    float    callier_blend = 0.0f;
    float    pad0          = 0.0f;
    Float4   d_max{};
    Float4   callier_q{};
    Float4   timing_offset{};
    Float4   contrast_scale{1.0f, 1.0f, 1.0f, 0.0f};
    Float4   base_and_lamp[81]{};
    Float4   unit_dyes[81]{};
    Float4   recv_sens[81]{};
};

struct alignas(16) PrintToXYZBuildParamsGPU {
    uint32_t lut_dim       = 33;
    uint32_t is_monochrome = 0;
    uint32_t adapt_to_d65  = 1;
    float    callier_blend = 0.0f;
    Float4   d_max{};
    Float4   callier_q{};
    Float4   norm_and_flare{};
    Float4   bradford_row0{};
    Float4   bradford_row1{};
    Float4   bradford_row2{};
    Float4   surface_glare_xyz{};
    Float4   base_and_lamp[81]{};
    Float4   unit_dyes[81]{};
    Float4   cie_cmf[81]{};
};

struct alignas(16) PrintToXYZStatusABuildParamsGPU {
    uint32_t lut_dim      = 33;
    uint32_t adapt_to_d65 = 1;
    uint32_t active_count = 0;
    float    norm_scale   = 1.0f;
    Float4   d_max{};
    Float4   base_integral_d{};
    Float4   bradford_row0{};
    Float4   bradford_row1{};
    Float4   bradford_row2{};
    Float4   surface_glare_xyz{};
    Float4   sa_weights[81]{};
    Float4   sa_dyes[81]{};
    Float4   view_base_xyz[81]{};
    Float4   view_q_dyes_ln10[81]{};
};

struct alignas(16) DigitalReferenceBuildParamsGPU {
    uint32_t lut_dim            = 33;
    uint32_t active_film_count  = 0;
    uint32_t active_unmix_count = 0;
    uint32_t use_toe            = 0;
    Float4   d_max{};
    Float4   inv_mid_e{};
    Float4   unmix_row0{};
    Float4   unmix_row1{};
    Float4   unmix_row2{};
    Float4   toe_from{};
    Float4   toe_inv_span{};
    Float4   film_base_paper[81]{};
    Float4   film_q_dyes_ln10[81]{};
    Float4   unmix_band[81]{};
    Float4   unmix_dye[81]{};
    Float4   toe_delta[256]{};
};

void factorResidualCovTopK(const std::vector<float>& res_cov_81x81,
                           uint32_t k_rank,
                           std::vector<float>& out_v_kx81,
                           std::vector<float>& out_diag_81) noexcept
{
    constexpr size_t N = kSpectralBands;
    std::vector<double> A(N * N, 0.0);
    std::vector<double> Q(N * N, 0.0);
    std::vector<double> origDiag(N, 0.0);
    for (size_t r = 0; r < N; ++r) {
        Q[r * N + r] = 1.0;
        origDiag[r] = std::max(static_cast<double>(res_cov_81x81[r * N + r]), 0.0);
        for (size_t c = 0; c < N; ++c) {
            A[r * N + c] = 0.5 * (static_cast<double>(res_cov_81x81[r * N + c])
                                + static_cast<double>(res_cov_81x81[c * N + r]));
        }
    }

    // Cyclic Jacobi symmetric eigendecomposition (converges to <1e-12 in 6-8 sweeps for 81x81, < 1 ms)
    for (int sweep = 0; sweep < 10; ++sweep) {
        double maxOff = 0.0;
        for (size_t p = 0; p < N; ++p) {
            for (size_t q = p + 1; q < N; ++q) {
                const double apq = A[p * N + q];
                maxOff = std::max(maxOff, std::abs(apq));
                if (std::abs(apq) <= 1e-12) continue;
                const double app = A[p * N + p];
                const double aqq = A[q * N + q];
                const double tau = (aqq - app) / (2.0 * apq);
                const double t = (tau >= 0.0)
                    ? (1.0 / (tau + std::sqrt(1.0 + tau * tau)))
                    : (-1.0 / (-tau + std::sqrt(1.0 + tau * tau)));
                const double c = 1.0 / std::sqrt(1.0 + t * t);
                const double s = t * c;
                A[p * N + p] = app - t * apq;
                A[q * N + q] = aqq + t * apq;
                A[p * N + q] = 0.0;
                A[q * N + p] = 0.0;
                for (size_t r = 0; r < N; ++r) {
                    if (r == p || r == q) continue;
                    const double arp = A[r * N + p];
                    const double arq = A[r * N + q];
                    const double np = c * arp - s * arq;
                    const double nq = s * arp + c * arq;
                    A[r * N + p] = A[p * N + r] = np;
                    A[r * N + q] = A[q * N + r] = nq;
                }
                for (size_t r = 0; r < N; ++r) {
                    const double qrp = Q[r * N + p];
                    const double qrq = Q[r * N + q];
                    Q[r * N + p] = c * qrp - s * qrq;
                    Q[r * N + q] = s * qrp + c * qrq;
                }
            }
        }
        if (maxOff <= 1e-11) break;
    }

    std::vector<size_t> order(N);
    for (size_t i = 0; i < N; ++i) order[i] = i;
    std::sort(order.begin(), order.end(), [&](size_t a, size_t b) {
        return A[a * N + a] > A[b * N + b];
    });

    out_v_kx81.assign(static_cast<size_t>(k_rank) * N, 0.0f);
    out_diag_81.assign(N, 0.0f);
    std::vector<double> covered(N, 0.0);
    for (uint32_t k = 0; k < k_rank && k < N; ++k) {
        const size_t col = order[k];
        const double lam = std::max(A[col * N + col], 0.0);
        const double sc = std::sqrt(lam);
        for (size_t i = 0; i < N; ++i) {
            const double v = sc * Q[i * N + col];
            out_v_kx81[static_cast<size_t>(k) * N + i] = static_cast<float>(v);
            covered[i] += v * v;
        }
    }
    for (size_t i = 0; i < N; ++i) {
        out_diag_81[i] = static_cast<float>(std::max(origDiag[i] - covered[i], 0.0));
    }
}

uint64_t fnv1a(const void* data, size_t n, uint64_t h = 14695981039346656037ull) noexcept {
    const auto* p = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < n; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

template <typename T>
uint64_t hashPod(const T& v, uint64_t h) noexcept {
    return fnv1a(&v, sizeof(T), h);
}

double filterAt(const Spectrum81* filter_light, size_t band) noexcept {
    return filter_light ? static_cast<double>((*filter_light)[band]) : 1.0;
}

uint64_t hashFilterLight(const Spectrum81* filter_light, uint64_t h) noexcept {
    return filter_light ? hashPod(*filter_light, h) : h;
}

// What a lens filter leaves of each band's light, times the exposure given for it. Empty without one.
std::optional<Spectrum81> lensFilterLight(const ResolvedFilmStock& stock, const LensFilterSpectrum* filter) noexcept {
    if (!filter || !filter->active) return std::nullopt;
    const double gain = lensFilterExposureGain(stock.spectral_sensitivities, *filter);
    Spectrum81 light{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        light[i] = static_cast<float>(gain * static_cast<double>(filter->transmittance[i]));
    }
    return light;
}

// Compute 3x3 Bradford chromatic adaptation matrix from srcWhite -> dstWhite
void computeBradfordMatrix(const std::array<double, 3>& srcW,
                           const std::array<double, 3>& dstW,
                           Float4& r0, Float4& r1, Float4& r2) noexcept
{
    auto col0 = bradfordAdaptXYZ({1.0, 0.0, 0.0}, srcW, dstW);
    auto col1 = bradfordAdaptXYZ({0.0, 1.0, 0.0}, srcW, dstW);
    auto col2 = bradfordAdaptXYZ({0.0, 0.0, 1.0}, srcW, dstW);
    r0 = {static_cast<float>(col0[0]), static_cast<float>(col1[0]), static_cast<float>(col2[0]), 0.0f};
    r1 = {static_cast<float>(col0[1]), static_cast<float>(col1[1]), static_cast<float>(col2[1]), 0.0f};
    r2 = {static_cast<float>(col0[2]), static_cast<float>(col1[2]), static_cast<float>(col2[2]), 0.0f};
}

} // namespace

double lensFilterExposureGain(const std::array<Spectrum81, 3>& film_sensitivities,
                              const LensFilterSpectrum& filter) noexcept
{
    if (!filter.active || filter.metering == LensFilterMetering::None) return 1.0;
    const auto& d65  = illuminantD65Norm();
    const auto& yBar = cieYBar();
    double through = 0.0, open = 0.0, peak = 0.0;
    std::array<double, 3> recordThrough{}, recordOpen{};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double light = static_cast<double>(d65[i]);
        const double t     = static_cast<double>(filter.transmittance[i]);
        peak     = std::max(peak, t);
        open    += light * static_cast<double>(yBar[i]);
        through += light * static_cast<double>(yBar[i]) * t;
        for (size_t c = 0; c < 3; ++c) {
            const double s = light * static_cast<double>(film_sensitivities[c][i]);
            recordOpen[c]    += s;
            recordThrough[c] += s * t;
        }
    }
    auto record = [&](size_t c) { return recordThrough[c] / std::max(recordOpen[c], 1e-12); };
    const double luminous = through / std::max(open, 1e-12);
    if (luminous < 1e-3 * peak) {
        return 1.0 / std::max({record(0), record(1), record(2), 1.0 / 256.0});
    }
    return 1.0 / std::max(filter.metering == LensFilterMetering::FilmSpeed ? record(1) : luminous, 1e-6);
}

std::array<float, 3> fitCameraLumaWeights(const std::array<Spectrum81, 3>& camera_ssf,
                                          const Spectrum81& capture_illum) noexcept
{
    const auto& yBar = cieYBar();
    double illY = 0.0;
    double whiteC[3] = {0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double E = std::max(static_cast<double>(capture_illum[i]), 0.0);
        illY += E * static_cast<double>(yBar[i]);
        for (int c = 0; c < 3; ++c) {
            whiteC[c] += E * std::max(static_cast<double>(camera_ssf[c][i]), 0.0);
        }
    }
    if (illY <= 1e-12 || whiteC[0] <= 1e-12 || whiteC[1] <= 1e-12 || whiteC[2] <= 1e-12) {
        return {0.2627002120f, 0.6779980715f, 0.0593017165f};
    }

    // Solve 3x3 normal equations: (O O^T + reg I) w = O y_target where O[c][i] = E_i * C_c[i] / whiteC[c]
    double A[3][3] = {};
    double b[3] = {};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double E = std::max(static_cast<double>(capture_illum[i]), 0.0);
        const double yt = (E * static_cast<double>(yBar[i])) / illY;
        double o[3] = {
            (E * std::max(static_cast<double>(camera_ssf[0][i]), 0.0)) / whiteC[0],
            (E * std::max(static_cast<double>(camera_ssf[1][i]), 0.0)) / whiteC[1],
            (E * std::max(static_cast<double>(camera_ssf[2][i]), 0.0)) / whiteC[2]
        };
        for (int r = 0; r < 3; ++r) {
            b[r] += o[r] * yt;
            for (int c = 0; c < 3; ++c) A[r][c] += o[r] * o[c];
        }
    }
    const double reg = 1e-6 * std::max((A[0][0] + A[1][1] + A[2][2]) / 3.0, 1e-12);
    for (int i = 0; i < 3; ++i) A[i][i] += reg;

    // Gaussian elimination for 3x3
    double M[3][4] = {
        {A[0][0], A[0][1], A[0][2], b[0]},
        {A[1][0], A[1][1], A[1][2], b[1]},
        {A[2][0], A[2][1], A[2][2], b[2]}
    };
    for (int col = 0; col < 3; ++col) {
        int piv = col;
        for (int row = col + 1; row < 3; ++row) {
            if (std::abs(M[row][col]) > std::abs(M[piv][col])) piv = row;
        }
        if (std::abs(M[piv][col]) < 1e-18) return {0.2627002120f, 0.6779980715f, 0.0593017165f};
        if (piv != col) std::swap(M[piv], M[col]);
        const double inv = 1.0 / M[col][col];
        for (int j = col; j < 4; ++j) M[col][j] *= inv;
        for (int row = 0; row < 3; ++row) {
            if (row == col) continue;
            const double f = M[row][col];
            for (int j = col; j < 4; ++j) M[row][j] -= f * M[col][j];
        }
    }
    double w[3] = {std::max(M[0][3], 1e-4), std::max(M[1][3], 1e-4), std::max(M[2][3], 1e-4)};
    const double sum = w[0] + w[1] + w[2];
    if (!(sum > 0.0) || !std::isfinite(sum)) {
        return {0.2627002120f, 0.6779980715f, 0.0593017165f};
    }
    return {
        static_cast<float>(w[0] / sum),
        static_cast<float>(w[1] / sum),
        static_cast<float>(w[2] / sum)
    };
}

bool invertWhitePreserving3x3(const float in_m[9], std::array<float, 9>& out_inv) noexcept {
    if (!in_m) return false;
    double a[3][3]{};
    double inv[3][3] = {{1.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, 0.0, 1.0}};
    for (int r = 0; r < 3; ++r) {
        for (int c = 0; c < 3; ++c) {
            const float v = in_m[r * 3 + c];
            if (!std::isfinite(v)) return false;
            a[r][c] = static_cast<double>(v);
        }
    }
    for (int col = 0; col < 3; ++col) {
        int piv = col;
        for (int row = col + 1; row < 3; ++row) {
            if (std::abs(a[row][col]) > std::abs(a[piv][col])) piv = row;
        }
        if (std::abs(a[piv][col]) < 1e-12) return false;
        if (piv != col) {
            for (int k = 0; k < 3; ++k) {
                std::swap(a[col][k], a[piv][k]);
                std::swap(inv[col][k], inv[piv][k]);
            }
        }
        const double lead = a[col][col];
        for (int k = 0; k < 3; ++k) {
            a[col][k] /= lead;
            inv[col][k] /= lead;
        }
        for (int row = 0; row < 3; ++row) {
            if (row == col) continue;
            const double f = a[row][col];
            if (f == 0.0) continue;
            for (int k = 0; k < 3; ++k) {
                a[row][k] -= f * a[col][k];
                inv[row][k] -= f * inv[col][k];
            }
        }
    }
    for (int r = 0; r < 3; ++r) {
        const double s = inv[r][0] + inv[r][1] + inv[r][2];
        const double norm = (std::abs(s) > 1e-4) ? (1.0 / s) : 1.0;
        for (int c = 0; c < 3; ++c) {
            out_inv[static_cast<size_t>(r * 3 + c)] = static_cast<float>(inv[r][c] * norm);
        }
    }
    return true;
}

std::array<float, 9> fitRec2020ToCameraMatrix(const std::array<core::Spectrum81, 3>& camera_ssf,
                                              const core::Spectrum81& capture_illum,
                                              const assets::ReflectancePriorRPR1* prior) noexcept
{
    static constexpr std::array<float, 9> kIdentity = {
        1.0f, 0.0f, 0.0f,
        0.0f, 1.0f, 0.0f,
        0.0f, 0.0f, 1.0f
    };
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();
    // Exact XYZ(D65) -> linear Rec.2020 matrix
    static constexpr double kXyzToRec2020[3][3] = {
        { 1.7166511880, -0.3556707838, -0.2533662814},
        {-0.6666843518,  1.6164812366,  0.0157685458},
        { 0.0176398574, -0.0427706133,  0.9421031212}
    };

    double whiteC[3] = {0.0, 0.0, 0.0};
    double whiteXyz[3] = {0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double e = std::max(static_cast<double>(capture_illum[i]), 0.0);
        for (int c = 0; c < 3; ++c) whiteC[c] += e * std::max(static_cast<double>(camera_ssf[c][i]), 0.0);
        whiteXyz[0] += e * static_cast<double>(xBar[i]);
        whiteXyz[1] += e * static_cast<double>(yBar[i]);
        whiteXyz[2] += e * static_cast<double>(zBar[i]);
    }
    if (whiteC[0] <= 1e-12 || whiteC[1] <= 1e-12 || whiteC[2] <= 1e-12 || whiteXyz[1] <= 1e-12) {
        return kIdentity;
    }
    double whiteRec[3] = {0.0, 0.0, 0.0};
    for (int r = 0; r < 3; ++r) {
        whiteRec[r] = (kXyzToRec2020[r][0] * whiteXyz[0]
                     + kXyzToRec2020[r][1] * whiteXyz[1]
                     + kXyzToRec2020[r][2] * whiteXyz[2]) / whiteXyz[1];
        if (std::abs(whiteRec[r]) <= 1e-12) return kIdentity;
    }

    // Build representative training reflectances: RPR3 generative expert means + smooth Gaussian sweeps
    std::vector<std::array<double, kSpectralBands>> refls;
    refls.reserve(48);
    if (prior && prior->isRPR3() && prior->generativePrior().valid()) {
        const auto& gp = prior->generativePrior();
        for (uint32_t m = 0; m < gp.expert_count; ++m) {
            std::array<double, kSpectralBands> s{};
            const float* mu = gp.expert_mean.data() + static_cast<size_t>(m) * kSpectralBands;
            for (size_t i = 0; i < kSpectralBands; ++i) {
                const double z = std::clamp(static_cast<double>(mu[i]), -16.0, 16.0);
                s[i] = 1.0 / (1.0 + std::exp(-z));
            }
            refls.push_back(s);
        }
    }
    // Add smooth broad-band Gaussian + sigmoid reflectance probes across 420..660 nm
    for (int k = 0; k < 18; ++k) {
        const double center = 415.0 + 14.5 * static_cast<double>(k);
        std::array<double, kSpectralBands> s{};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double wl = 380.0 + 5.0 * static_cast<double>(i);
            const double d = (wl - center) / 38.0;
            s[i] = 0.06 + 0.78 * std::exp(-0.5 * d * d);
        }
        refls.push_back(s);
    }
    for (int k = 0; k < 6; ++k) {
        const double edge = 470.0 + 35.0 * static_cast<double>(k);
        std::array<double, kSpectralBands> sLo{}, sHi{};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double wl = 380.0 + 5.0 * static_cast<double>(i);
            const double u = 1.0 / (1.0 + std::exp(-(wl - edge) / 18.0));
            sHi[i] = 0.05 + 0.80 * u;
            sLo[i] = 0.05 + 0.80 * (1.0 - u);
        }
        refls.push_back(sHi);
        refls.push_back(sLo);
    }

    double gram[3][3]{};
    double moment[3][3]{};
    for (const auto& refl : refls) {
        double q[3] = {0.0, 0.0, 0.0};
        double xyz[3] = {0.0, 0.0, 0.0};
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double er = std::max(static_cast<double>(capture_illum[i]), 0.0) * refl[i];
            for (int c = 0; c < 3; ++c) q[c] += er * std::max(static_cast<double>(camera_ssf[c][i]), 0.0);
            xyz[0] += er * static_cast<double>(xBar[i]);
            xyz[1] += er * static_cast<double>(yBar[i]);
            xyz[2] += er * static_cast<double>(zBar[i]);
        }
        for (int c = 0; c < 3; ++c) q[c] /= whiteC[c];
        double tgt[3] = {0.0, 0.0, 0.0};
        for (int r = 0; r < 3; ++r) {
            const double rec = (kXyzToRec2020[r][0] * xyz[0]
                              + kXyzToRec2020[r][1] * xyz[1]
                              + kXyzToRec2020[r][2] * xyz[2]) / whiteXyz[1];
            tgt[r] = rec / whiteRec[r];
        }
        for (int r = 0; r < 3; ++r) {
            for (int c = 0; c < 3; ++c) {
                gram[r][c] += q[r] * q[c];
                moment[r][c] += tgt[r] * q[c];
            }
        }
    }
    const double ridge = 1e-6 * std::max((gram[0][0] + gram[1][1] + gram[2][2]) / 3.0, 1e-12);
    for (int i = 0; i < 3; ++i) gram[i][i] += ridge;

    float mForward[9]{};
    for (int row = 0; row < 3; ++row) {
        double M[3][4] = {
            {gram[0][0], gram[0][1], gram[0][2], moment[row][0]},
            {gram[1][0], gram[1][1], gram[1][2], moment[row][1]},
            {gram[2][0], gram[2][1], gram[2][2], moment[row][2]}
        };
        for (int col = 0; col < 3; ++col) {
            int piv = col;
            for (int r = col + 1; r < 3; ++r) {
                if (std::abs(M[r][col]) > std::abs(M[piv][col])) piv = r;
            }
            if (std::abs(M[piv][col]) < 1e-18) return kIdentity;
            if (piv != col) std::swap(M[piv], M[col]);
            const double inv = 1.0 / M[col][col];
            for (int j = col; j < 4; ++j) M[col][j] *= inv;
            for (int r = 0; r < 3; ++r) {
                if (r == col) continue;
                const double f = M[r][col];
                for (int j = col; j < 4; ++j) M[r][j] -= f * M[col][j];
            }
        }
        const double sum = M[0][3] + M[1][3] + M[2][3];
        const double norm = (std::abs(sum) > 1e-4) ? (1.0 / sum) : 1.0;
        mForward[row * 3 + 0] = static_cast<float>(M[0][3] * norm);
        mForward[row * 3 + 1] = static_cast<float>(M[1][3] * norm);
        mForward[row * 3 + 2] = static_cast<float>(M[2][3] * norm);
    }

    std::array<float, 9> invOut = kIdentity;
    if (!invertWhitePreserving3x3(mForward, invOut)) return kIdentity;
    return invOut;
}

SpectralLUTCache::SpectralLUTCache(IGpuDevice& device, size_t max_entries)
    : device_(device), max_entries_(std::max<size_t>(max_entries, 4)) {}

SpectralLUTCache::~SpectralLUTCache() {
    clear();
}

bool SpectralLUTCache::initPipelines(bool fail_on_archive_miss) {
    pso_exposure_              = device_.createComputePipeline("build_exposure_lut",              "buildExposureLUT",          fail_on_archive_miss);
    pso_bayes_colours_         = device_.createComputePipeline("bayes_colours",                   "bayesColours",              fail_on_archive_miss);
    pso_bayes_solve_           = device_.createComputePipeline("bayes_solve",                     "bayesSolve",                fail_on_archive_miss);
    pso_bayes_expose_          = device_.createComputePipeline("bayes_expose",                    "bayesExpose",               fail_on_archive_miss);
    pso_film_to_recv_          = device_.createComputePipeline("build_film_to_receiver_lut",      "buildFilmToReceiverLUT",    fail_on_archive_miss);
    pso_print_to_xyz_          = device_.createComputePipeline("build_print_to_xyz_lut",          "buildPrintToXYZLUT",        fail_on_archive_miss);
    pso_print_to_xyz_status_a_ = device_.createComputePipeline("build_print_to_xyz_status_a_lut", "buildPrintToXYZStatusALUT", fail_on_archive_miss);
    pso_digital_ref_           = device_.createComputePipeline("build_digital_reference_lut",     "buildDigitalReferenceLUT",  fail_on_archive_miss);
    return pso_exposure_.valid() && pso_film_to_recv_.valid() && pso_print_to_xyz_.valid()
        && pso_print_to_xyz_status_a_.valid() && pso_digital_ref_.valid();
}

void SpectralLUTCache::clear() {
    for (const auto& e : lru_) device_.destroyTexture(e.tex);
    lru_.clear();
    map_.clear();
    if (prior_gpu_buf_.valid()) {
        device_.destroyBuffer(prior_gpu_buf_);
        prior_gpu_buf_ = {};
        prior_gpu_hash_ = 0;
    }
    releaseCameraSolve();
}

void SpectralLUTCache::releaseCameraSolve() {
    if (bayes_colours_buf_.valid()) device_.destroyBuffer(bayes_colours_buf_);
    if (bayes_posterior_buf_.valid()) device_.destroyBuffer(bayes_posterior_buf_);
    bayes_colours_buf_ = {};
    bayes_posterior_buf_ = {};
    bayes_solve_key_ = 0;
}

bool SpectralLUTCache::dispatchBayesRanges(GpuComputePipelineHandle pso, GpuBufferHandle params_ubo,
                                           std::span<const GpuBufferHandle> buffers, uint32_t voxels,
                                           DispatchStats& total)
{
    auto rangeUbo = device_.createBuffer({sizeof(BayesRangeGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "BayesRangeUBO"});
    if (!rangeUbo.valid()) return false;
    std::vector<BufferBinding> bufs = {{params_ubo, 0}, {rangeUbo, 0}};
    for (const auto& b : buffers) bufs.push_back({b, 0});
    BindGroup bg{bufs, {}, {}};
    bool ok = true;
    uint32_t groups = 32u; // of 4 voxels: about 5 ms of a phone's solve, and fewer would take as long
    for (uint32_t first = 0; ok && first < voxels;) {
        BayesRangeGPU range{};
        range.first = first;
        range.count = std::min(voxels - first, groups * 4u);
        DispatchStats st{};
        ok = device_.uploadBuffer(rangeUbo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&range), sizeof(range)))
            && device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.dispatchCompute(pso, bg, 16u * ((range.count + 3u) / 4u), 4u, 1u, 16u, 4u, 1u);
            }, &st);
        total.gpu_ms += st.gpu_ms;
        total.cpu_submit_ms += st.cpu_submit_ms;
        first += range.count;
        // The display shares this GPU and nothing interrupts a dispatch, so each stays within a frame.
        if (st.gpu_ms < 2.5) groups = std::min(groups * 2u, 16384u);
        else if (st.gpu_ms > 9.0) groups = std::max(groups / 2u, 16u);
    }
    device_.destroyBuffer(rangeUbo);
    return ok;
}

void SpectralLUTCache::pin(GpuTextureHandle tex) noexcept {
    if (!tex.valid()) return;
    for (auto& e : lru_) {
        if (e.tex == tex) {
            ++e.pin_count;
            return;
        }
    }
}

void SpectralLUTCache::unpin(GpuTextureHandle tex) noexcept {
    if (!tex.valid()) return;
    for (auto& e : lru_) {
        if (e.tex == tex) {
            if (e.pin_count > 0) --e.pin_count;
            break;
        }
    }
    evictIfNeeded();
}

void SpectralLUTCache::evictIfNeeded(bool protect_front) {
    while (lru_.size() > max_entries_) {
        // Evict oldest UNPINNED entry from back; never destroy a pinned LUT or a brand-new
        // entry at lru_.begin() before its caller has had a chance to pin it!
        auto stop = (protect_front && !lru_.empty()) ? std::next(lru_.begin()) : lru_.begin();
        auto it = lru_.end();
        while (it != stop) {
            --it;
            if (it->pin_count == 0) {
                map_.erase(it->key);
                device_.destroyTexture(it->tex);
                lru_.erase(it);
                goto next_check;
            }
        }
        break; // All eligible cached entries are actively pinned (or protected front)
    next_check:;
    }
}

GpuTextureHandle SpectralLUTCache::lookupLru(uint64_t key) {
    auto it = map_.find(key);
    if (it == map_.end()) return {};
    lru_.splice(lru_.begin(), lru_, it->second);
    ++hits_;
    return it->second->tex;
}

void SpectralLUTCache::insertLru(uint64_t key, GpuTextureHandle tex) {
    lru_.push_front({key, tex, 0u});
    map_[key] = lru_.begin();
    ++misses_;
    evictIfNeeded(true);
}

GpuTextureHandle SpectralLUTCache::getOrBuildExposureLUT(const ResolvedFilmStock& stock,
                                                         bool match_working_white_balance,
                                                         DispatchStats* out_build_stats,
                                                         const CameraSensorObservation* camera_obs,
                                                         const LensFilterSpectrum* lens_filter)
{
    const auto light = lensFilterLight(stock, lens_filter);
    return getOrBuildExposureLUTForSensitivities(
        stock.spectral_sensitivities,
        stock.reference_illuminant_kelvin,
        match_working_white_balance,
        "ExposureLUT_RPR1_3x33x33",
        "ExposureLUT_3x97x97",
        out_build_stats,
        camera_obs,
        light ? &*light : nullptr);
}

GpuTextureHandle SpectralLUTCache::getOrBuildDonorExposureLUT(const ResolvedFilmStock& stock,
                                                              bool match_working_white_balance,
                                                              DispatchStats* out_build_stats,
                                                              const CameraSensorObservation* camera_obs,
                                                              const LensFilterSpectrum* lens_filter)
{
    const auto light = lensFilterLight(stock, lens_filter);
    if (stock.donor_layers.empty()) return {};
    std::array<Spectrum81, 3> donorSens{};
    for (size_t m = 0; m < 3u; ++m) {
        const size_t src = (m < stock.donor_layers.size()) ? m : 0u;
        donorSens[m] = stock.donor_layers[src].spectral_sensitivity;
    }
    return getOrBuildExposureLUTForSensitivities(
        donorSens,
        stock.reference_illuminant_kelvin,
        match_working_white_balance,
        "DonorExposureLUT_RPR1_3x33x33",
        "DonorExposureLUT_3x97x97",
        out_build_stats,
        camera_obs,
        light ? &*light : nullptr);
}

GpuTextureHandle SpectralLUTCache::getOrBuildHalationExposureLUT(
    const ResolvedFilmStock& stock,
    const std::array<Spectrum81, 3>& halo_sensitivities,
    bool match_working_white_balance,
    DispatchStats* out_build_stats,
    const CameraSensorObservation* camera_obs,
    const LensFilterSpectrum* lens_filter)
{
    const auto light = lensFilterLight(stock, lens_filter);
    return getOrBuildExposureLUTForSensitivities(
        halo_sensitivities,
        stock.reference_illuminant_kelvin,
        match_working_white_balance,
        "HalationExposureLUT_RPR1_3x33x33",
        "HalationExposureLUT_3x97x97",
        out_build_stats,
        camera_obs,
        light ? &*light : nullptr);
}

Spectrum81 SpectralLUTCache::cameraCaptureIlluminant(const CameraSensorObservation& camera_obs,
                                                     float reference_illuminant_kelvin,
                                                     bool match_working_white_balance) noexcept
{
    double capSum = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        capSum += std::max(static_cast<double>(camera_obs.capture_illum[i]), 0.0);
    }
    if (capSum > 1e-6) return camera_obs.capture_illum;
    return match_working_white_balance ? illuminantAtLocusNorm(reference_illuminant_kelvin) : illuminantD65Norm();
}

bool SpectralLUTCache::dispatchCameraExposure(const std::array<Spectrum81, 3>& sensitivities,
                                              float reference_illuminant_kelvin,
                                              bool match_working_white_balance,
                                              const CameraSensorObservation& camera_obs,
                                              GpuBufferHandle out_buf,
                                              GpuTextureHandle out_tex,
                                              DispatchStats* out_build_stats,
                                              const Spectrum81* filter_light)
{
    const Spectrum81 refIll   = illuminantAtLocusNorm(reference_illuminant_kelvin);
    const Spectrum81 sceneIll = match_working_white_balance ? refIll : illuminantD65Norm();
    const Spectrum81 capIll   = cameraCaptureIlluminant(camera_obs, reference_illuminant_kelvin,
                                                        match_working_white_balance);
    const auto lumaW = fitCameraLumaWeights(camera_obs.camera_ssf, capIll);

    if (!pso_bayes_colours_.valid()) pso_bayes_colours_ = device_.createComputePipeline("bayes_colours", "bayesColours", false);
    if (!pso_bayes_solve_.valid())   pso_bayes_solve_   = device_.createComputePipeline("bayes_solve", "bayesSolve", false);
    if (!pso_bayes_expose_.valid())  pso_bayes_expose_  = device_.createComputePipeline("bayes_expose", "bayesExpose", false);
    if (!pso_bayes_colours_.valid() || !pso_bayes_solve_.valid() || !pso_bayes_expose_.valid()) return false;

    // Upload factored & coalesced RPR3 generative prior (~26 KB) to GPU once per prior hash:
    //   - shared_basis [R * 81]
    //   - residual top-8 eigenmodes V [8 * 81] + exact diagonal tail d_tail [81]
    //   - expert_log_pi [M], expert_res_scale [M]
    //   - coalesced expert_mean [81 * M] and expert_cov_sub [R * R * M]
    const auto& gp = reflectance_prior_->generativePrior();
    if (gp.expert_count > 16u || gp.subspace_rank > 16u) return false;
    if (!prior_gpu_buf_.valid() || prior_gpu_hash_ != reflectance_prior_->contentHash()) {
        if (prior_gpu_buf_.valid()) device_.destroyBuffer(prior_gpu_buf_);
        constexpr uint32_t kResK = 8u;
        std::vector<float> resV, resDiag;
        factorResidualCovTopK(gp.residual_cov, kResK, resV, resDiag);

        const uint32_t M = gp.expert_count;
        const uint32_t R = gp.subspace_rank;
        std::vector<float> meanT(kSpectralBands * M, 0.0f);
        for (uint32_t m = 0; m < M; ++m) {
            for (size_t i = 0; i < kSpectralBands; ++i) {
                meanT[i * M + m] = gp.expert_mean[static_cast<size_t>(m) * kSpectralBands + i];
            }
        }
        std::vector<float> covT(static_cast<size_t>(R) * R * M, 0.0f);
        for (uint32_t m = 0; m < M; ++m) {
            for (uint32_t k = 0; k < R; ++k) {
                for (uint32_t l = 0; l < R; ++l) {
                    covT[(static_cast<size_t>(k) * R + l) * M + m] =
                        gp.expert_cov_sub[(static_cast<size_t>(m) * R + k) * R + l];
                }
            }
        }

        std::vector<float> flat;
        auto append = [&](const std::vector<float>& v) -> uint32_t {
            uint32_t off = static_cast<uint32_t>(flat.size());
            flat.insert(flat.end(), v.begin(), v.end());
            return off;
        };
        prior_off_basis_     = append(gp.shared_basis);
        prior_off_res_cov_   = append(resV);
        (void)append(resDiag); // Stored immediately after resV at off_res_cov + 8 * 81
        prior_off_log_pi_    = append(gp.expert_log_pi);
        prior_off_res_scale_ = append(gp.expert_res_scale);
        prior_off_mean_      = append(meanT);
        prior_off_cov_sub_   = append(covT);
        const uint64_t priorBytes = static_cast<uint64_t>(flat.size()) * sizeof(float);
        prior_gpu_buf_ = device_.createBuffer({priorBytes, BufferUsage::Storage | BufferUsage::CopyDst, "RPR3GenerativePrior"});
        if (!prior_gpu_buf_.valid()) return false;
        device_.uploadBuffer(prior_gpu_buf_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(flat.data()), priorBytes));
        prior_gpu_hash_ = reflectance_prior_->contentHash();
    }

    constexpr uint32_t kGridN = kCameraExposureGridN;
    const uint32_t albedoDim = reflectance_prior_->albedoDimension();
    const uint32_t depth = 3u * albedoDim;

    const auto& yBar = cieYBar();
    double sceneY = 0.0, refY = 0.0;
    double camWhite[3] = {0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        sceneY += static_cast<double>(sceneIll[i]) * static_cast<double>(yBar[i]);
        refY   += static_cast<double>(refIll[i])   * static_cast<double>(yBar[i]);
        const double ec = std::max(static_cast<double>(capIll[i]), 0.0);
        for (int c = 0; c < 3; ++c) {
            camWhite[c] += ec * std::max(static_cast<double>(camera_obs.camera_ssf[c][i]), 0.0);
        }
    }
    sceneY = std::max(sceneY, 1e-12);
    refY   = std::max(refY,   1e-12);
    for (int c = 0; c < 3; ++c) camWhite[c] = std::max(camWhite[c], 1e-12);

    double refDenom[3] = {0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double rl = static_cast<double>(refIll[i]) / refY;
        for (int c = 0; c < 3; ++c) refDenom[c] += rl * static_cast<double>(sensitivities[c][i]);
    }
    for (int c = 0; c < 3; ++c) refDenom[c] = std::max(refDenom[c], 1e-12);

    BayesBuildParamsGPU params{};
    params.grid_n          = kGridN;
    params.albedo_dim      = albedoDim;
    params.expert_count    = gp.expert_count;
    params.subspace_rank   = gp.subspace_rank;
    params.off_basis       = prior_off_basis_;
    params.off_res_cov     = prior_off_res_cov_;
    params.off_log_pi      = prior_off_log_pi_;
    params.off_res_scale   = prior_off_res_scale_;
    params.off_mean        = prior_off_mean_;
    params.off_cov_sub     = prior_off_cov_sub_;
    params.bma_temp        = 1.45f;
    params.jensen_weight   = 0.5f;
    params.passive_ceiling = gp.passive_ceiling;
    params.floor_frac      = gp.floor_frac;
    params.floor_luminance = gp.floor_luminance;
    params.emission_span   = 36.0f;
    params.cam_luma_weights = {lumaW[0], lumaW[1], lumaW[2], 0.018f};

    double flatE[3] = {0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double ec = std::max(static_cast<double>(capIll[i]), 0.0);
        const float o0 = static_cast<float>((ec * std::max(static_cast<double>(camera_obs.camera_ssf[0][i]), 0.0)) / camWhite[0]);
        const float o1 = static_cast<float>((ec * std::max(static_cast<double>(camera_obs.camera_ssf[1][i]), 0.0)) / camWhite[1]);
        const float o2 = static_cast<float>((ec * std::max(static_cast<double>(camera_obs.camera_ssf[2][i]), 0.0)) / camWhite[2]);
        params.obs_cam[i] = {o0, o1, o2, o0 + o1 + o2};

        const double sl = static_cast<double>(sceneIll[i]) * filterAt(filter_light, i) / sceneY;
        const double fw0 = (sl * static_cast<double>(sensitivities[0][i])) / refDenom[0];
        const double fw1 = (sl * static_cast<double>(sensitivities[1][i])) / refDenom[1];
        const double fw2 = (sl * static_cast<double>(sensitivities[2][i])) / refDenom[2];
        params.film_weights[i] = {static_cast<float>(fw0), static_cast<float>(fw1), static_cast<float>(fw2), 0.0f};
        flatE[0] += fw0;
        flatE[1] += fw1;
        flatE[2] += fw2;
    }
    params.flat_exposure = {static_cast<float>(flatE[0]), static_cast<float>(flatE[1]), static_cast<float>(flatE[2]), 0.0f};

    auto ubo = device_.createBuffer({sizeof(params), BufferUsage::Uniform | BufferUsage::CopyDst, "BayesExposureUBO"});
    if (!ubo.valid()) return false;
    device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&params), sizeof(params)));

    // The spectra behind every camera colour do not depend on the film, and finding them is nearly all of the
    // work, so they are kept for the next film.
    DispatchStats total{};
    bool ok = true;
    const uint32_t colours = 3u * kGridN * kGridN;
    const uint32_t passiveVoxels = colours * (albedoDim - 1u);
    uint64_t solveKey = hashPod(prior_gpu_hash_, 0xE1000005ull);
    solveKey = hashPod(params.obs_cam, solveKey);
    solveKey = hashPod(params.cam_luma_weights, solveKey);
    if (!bayes_posterior_buf_.valid() || bayes_solve_key_ != solveKey) {
        releaseCameraSolve();
        bayes_colours_buf_ = device_.createBuffer({uint64_t{colours} * 2u * sizeof(Float4), BufferUsage::Storage, "BayesColours"});
        bayes_posterior_buf_ = device_.createBuffer({uint64_t{passiveVoxels} * gp.expert_count * kBayesPosteriorWords * sizeof(uint32_t),
                                                     BufferUsage::Storage, "BayesPosterior"});
        ok = bayes_colours_buf_.valid() && bayes_posterior_buf_.valid();
        if (ok) {
            BufferBinding bufs[2] = {{ubo, 0}, {bayes_colours_buf_, 0}};
            BindGroup bg{bufs, {}, {}};
            ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.dispatchCompute(pso_bayes_colours_, bg, colours, 1u, 1u, 64u, 1u, 1u);
            }, &total);
        }
        const GpuBufferHandle solve[3] = {prior_gpu_buf_, bayes_colours_buf_, bayes_posterior_buf_};
        ok = ok && dispatchBayesRanges(pso_bayes_solve_, ubo, solve, passiveVoxels, total);
        if (ok) bayes_solve_key_ = solveKey;
        else releaseCameraSolve();
    }
    const GpuBufferHandle expose[4] = {prior_gpu_buf_, bayes_colours_buf_, bayes_posterior_buf_, out_buf};
    ok = ok && dispatchBayesRanges(pso_bayes_expose_, ubo, expose, kGridN * kGridN * depth, total);
    if (ok && out_tex.valid()) {
        DispatchStats st{};
        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            enc.copyBufferToTexture3D(out_buf, 0, kGridN * sizeof(Float4), kGridN * kGridN * sizeof(Float4),
                                      out_tex, kGridN, kGridN, depth);
        }, &st);
        total.gpu_ms += st.gpu_ms;
        total.cpu_submit_ms += st.cpu_submit_ms;
    }
    if (out_build_stats) *out_build_stats = total;
    device_.destroyBuffer(ubo);
    return ok;
}

bool SpectralLUTCache::readCameraExposureTable(const std::array<Spectrum81, 3>& sensitivities,
                                               float reference_illuminant_kelvin,
                                               bool match_working_white_balance,
                                               const CameraSensorObservation& camera_obs,
                                               std::vector<std::array<float, 4>>& out_table)
{
    if (!camera_obs.active || !reflectance_prior_ || !reflectance_prior_->isRPR3()
        || !reflectance_prior_->generativePrior().valid()) {
        return false;
    }
    out_table.assign(static_cast<size_t>(3u) * reflectance_prior_->albedoDimension()
                     * kCameraExposureGridN * kCameraExposureGridN, std::array<float, 4>{});
    const uint64_t bytes = static_cast<uint64_t>(out_table.size()) * sizeof(out_table[0]);
    auto buf = device_.createBuffer({bytes, BufferUsage::Storage | BufferUsage::CopySrc, "BayesExposureReadback"});
    if (!buf.valid()) return false;
    const bool ok = dispatchCameraExposure(sensitivities, reference_illuminant_kelvin, match_working_white_balance,
                                           camera_obs, buf, {}, nullptr, nullptr)
        && device_.readbackBuffer(buf, std::span<uint8_t>(reinterpret_cast<uint8_t*>(out_table.data()), bytes));
    device_.destroyBuffer(buf);
    return ok;
}

GpuTextureHandle SpectralLUTCache::getOrBuildExposureLUTForSensitivities(
    const std::array<Spectrum81, 3>& sensitivities,
    float reference_illuminant_kelvin,
    bool match_working_white_balance,
    const char* rpr1_label,
    const char* maxent_label,
    DispatchStats* out_build_stats,
    const CameraSensorObservation* camera_obs,
    const Spectrum81* filter_light)
{
    const bool useTier1B = (camera_obs != nullptr && camera_obs->active
                            && reflectance_prior_ != nullptr && reflectance_prior_->isRPR3()
                            && reflectance_prior_->generativePrior().valid());

    if (useTier1B) {
        const Spectrum81 capIll = cameraCaptureIlluminant(*camera_obs, reference_illuminant_kelvin,
                                                          match_working_white_balance);
        const auto lumaW = fitCameraLumaWeights(camera_obs->camera_ssf, capIll);

        uint64_t key = 0xE1000004ull;
        key = hashPod(reflectance_prior_->contentHash(), key);
        key = hashPod(sensitivities, key);
        key = hashPod(match_working_white_balance, key);
        key = hashPod(reference_illuminant_kelvin, key);
        key = hashPod(camera_obs->camera_ssf, key);
        key = hashPod(capIll, key);
        key = hashPod(lumaW, key);
        key = hashFilterLight(filter_light, key);

        if (auto cached = lookupLru(key); cached.valid()) return cached;
        constexpr uint32_t kGridN = kCameraExposureGridN;
        const uint32_t depth = 3u * reflectance_prior_->albedoDimension();
        const uint64_t lutBytes = static_cast<uint64_t>(depth) * kGridN * kGridN * sizeof(Float4);
        TextureDesc td{};
        td.width  = kGridN;
        td.height = kGridN;
        td.depth  = depth;
        td.dim    = TextureDim::Tex3D;
        td.format = PixelFormat::RGBA32Float;
        td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
        td.debug_label = "ExposureLUT_RPR3_Tier1B_3x10x33x33";
        auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "BayesExposureStage"});
        auto tex = device_.createTexture(td);
        const bool ok = outBuf.valid() && tex.valid()
            && dispatchCameraExposure(sensitivities, reference_illuminant_kelvin, match_working_white_balance,
                                      *camera_obs, outBuf, tex, out_build_stats, filter_light);
        if (outBuf.valid()) device_.destroyBuffer(outBuf);
        if (!ok) {
            if (tex.valid()) device_.destroyTexture(tex);
            return {};
        }
        insertLru(key, tex);
        return tex;
    }

    if (reflectance_prior_ && reflectance_prior_->isRPR3()) {
        uint64_t key = 0xE1000003ull;
        key = hashPod(reflectance_prior_->contentHash(), key);
        key = hashPod(sensitivities, key);
        key = hashPod(match_working_white_balance, key);
        key = hashPod(reference_illuminant_kelvin, key);
        key = hashFilterLight(filter_light, key);

        if (auto cached = lookupLru(key); cached.valid()) return cached;

        constexpr uint32_t kGridN = 97u;
        const uint32_t albedoDim = reflectance_prior_->albedoDimension();
        const uint32_t depth = 3u * albedoDim;
        const Spectrum81 refIll   = illuminantAtLocusNorm(reference_illuminant_kelvin);
        const Spectrum81 sceneIll = match_working_white_balance ? refIll : illuminantD65Norm();

        std::vector<Float4> table(static_cast<size_t>(depth) * kGridN * kGridN);
        reflectance_prior_->evalDomainExposureTable3D(kGridN, sensitivities,
                                                      sceneIll, refIll,
                                                      reinterpret_cast<float*>(table.data()),
                                                      filter_light);

        const uint64_t lutBytes = static_cast<uint64_t>(table.size()) * sizeof(Float4);
        TextureDesc td{};
        td.width  = kGridN;
        td.height = kGridN;
        td.depth  = depth;
        td.dim    = TextureDim::Tex3D;
        td.format = PixelFormat::RGBA32Float;
        td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
        td.debug_label = "ExposureLUT_RPR3_3x10x97x97";
        auto tex = device_.createTexture(td);
        if (!tex.valid()) return {};

        auto stageBuf = device_.createBuffer({lutBytes, BufferUsage::CopySrc | BufferUsage::CopyDst, "ExposureRPR3Stage"});
        bool ok = false;
        if (stageBuf.valid()) {
            device_.uploadBuffer(stageBuf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(table.data()), lutBytes));
            ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyBufferToTexture3D(stageBuf, 0, kGridN * sizeof(Float4), kGridN * kGridN * sizeof(Float4),
                                          tex, kGridN, kGridN, depth);
            }, out_build_stats);
            device_.destroyBuffer(stageBuf);
        }
        if (!ok) {
            device_.destroyTexture(tex);
            return {};
        }
        insertLru(key, tex);
        return tex;
    }

    if (reflectance_prior_) {
        uint64_t key = 0xE1000002ull;
        key = hashPod(reflectance_prior_->contentHash(), key);
        key = hashPod(sensitivities, key);
        key = hashPod(match_working_white_balance, key);
        key = hashPod(reference_illuminant_kelvin, key);
        key = hashFilterLight(filter_light, key);

        if (auto cached = lookupLru(key); cached.valid()) return cached;

        constexpr uint32_t kGridN = 33;
        const float invN1 = 1.0f / static_cast<float>(kGridN - 1u);
        const float margin = 1.5f * invN1;
        const Spectrum81 refIll   = illuminantAtLocusNorm(reference_illuminant_kelvin);
        const Spectrum81 sceneIll = match_working_white_balance ? refIll : illuminantD65Norm();

        std::vector<Float4> table(static_cast<size_t>(3u) * kGridN * kGridN);
        reflectance_prior_->evalDomainExposureTable(kGridN, sensitivities,
                                                    sceneIll, refIll, margin,
                                                    reinterpret_cast<float*>(table.data()),
                                                    filter_light);

        const uint64_t lutBytes = static_cast<uint64_t>(table.size()) * sizeof(Float4);
        TextureDesc td{};
        td.width  = kGridN;
        td.height = kGridN;
        td.depth  = 3;
        td.dim    = TextureDim::Tex3D;
        td.format = PixelFormat::RGBA32Float;
        td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
        td.debug_label = rpr1_label;
        auto tex = device_.createTexture(td);
        if (!tex.valid()) return {};

        auto stageBuf = device_.createBuffer({lutBytes, BufferUsage::CopySrc | BufferUsage::CopyDst, "ExposureRPR1Stage"});
        bool ok = false;
        if (stageBuf.valid()) {
            device_.uploadBuffer(stageBuf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(table.data()), lutBytes));
            ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyBufferToTexture3D(stageBuf, 0, kGridN * sizeof(Float4), kGridN * kGridN * sizeof(Float4),
                                          tex, kGridN, kGridN, 3);
            }, out_build_stats);
            device_.destroyBuffer(stageBuf);
        }
        if (!ok) {
            device_.destroyTexture(tex);
            return {};
        }
        insertLru(key, tex);
        return tex;
    }

    uint64_t key = 0xE1000001ull;
    key = hashPod(sensitivities, key);
    key = hashPod(match_working_white_balance, key);
    if (!match_working_white_balance) key = hashPod(reference_illuminant_kelvin, key);
    key = hashFilterLight(filter_light, key);

    if (auto cached = lookupLru(key); cached.valid()) return cached;
    if (!pso_exposure_.valid() && !initPipelines(false)) return {};

    constexpr uint32_t kGridN = 97;
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();
    const auto& d65  = illuminantD65Norm();
    Spectrum81 refIll = match_working_white_balance
        ? d65
        : planckianIlluminantNorm(reference_illuminant_kelvin);

    ExposureBuildParamsGPU params{};
    params.grid_n       = kGridN;
    params.locus_margin = 0.995f;
    auto wp = whitePointD65XYZ();
    params.white_xyz = {
        static_cast<float>(wp[0]), static_cast<float>(wp[1]), static_cast<float>(wp[2]),
        static_cast<float>(wp[0] + wp[1] + wp[2])
    };

    double refD[3] = {0.0, 0.0, 0.0};
    for (size_t i = 0; i < kSpectralBands; ++i) {
        double s = static_cast<double>(xBar[i]) + static_cast<double>(yBar[i]) + static_cast<double>(zBar[i]);
        bool valid = (s > 1e-9 && d65[i] > 1e-12f);
        if (valid) {
            params.cmf_prior[i] = {
                static_cast<float>(static_cast<double>(xBar[i]) / s),
                static_cast<float>(static_cast<double>(yBar[i]) / s),
                static_cast<float>(static_cast<double>(d65[i]) * s),
                d65[i]
            };
        }
        const float through = static_cast<float>(filterAt(filter_light, i));
        params.film_sens[i] = {
            sensitivities[0][i] * through,
            sensitivities[1][i] * through,
            sensitivities[2][i] * through,
            0.0f
        };
        for (int c = 0; c < 3; ++c) {
            refD[c] += static_cast<double>(refIll[i]) * static_cast<double>(sensitivities[c][i]);
        }
    }
    params.ref_denom = {static_cast<float>(refD[0]), static_cast<float>(refD[1]), static_cast<float>(refD[2]), 0.0f};

    auto edges = spectralLocusHullEdges();
    params.hull_count = static_cast<uint32_t>(std::min<size_t>(edges.size(), 48));
    for (uint32_t e = 0; e < params.hull_count; ++e) {
        params.hull_edges[e] = {edges[e].ax, edges[e].ay, edges[e].nx_out, edges[e].ny_out};
    }

    auto ubo = device_.createBuffer({sizeof(params), BufferUsage::Uniform | BufferUsage::CopyDst, "ExposureBuildUBO"});
    uint64_t lutBytes = static_cast<uint64_t>(kGridN) * kGridN * 3 * sizeof(Float4);
    auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "ExposureLutStage"});
    device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&params), sizeof(params)));

    TextureDesc td{};
    td.width  = kGridN;
    td.height = kGridN;
    td.depth  = 3;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = maxent_label;
    auto tex = device_.createTexture(td);

    BufferBinding bufs[2] = {{ubo, 0}, {outBuf, 0}};
    BindGroup bg{bufs, {}, {}};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        enc.dispatchCompute(pso_exposure_, bg, kGridN, kGridN, 3, 8, 8, 1);
        enc.copyBufferToTexture3D(outBuf, 0, kGridN * sizeof(Float4), kGridN * kGridN * sizeof(Float4),
                                  tex, kGridN, kGridN, 3);
    }, out_build_stats);

    device_.destroyBuffer(ubo);
    device_.destroyBuffer(outBuf);
    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

GpuTextureHandle SpectralLUTCache::getOrBuildFilmToReceiverLUT(const FilmMaterial& mat,
                                                               const std::array<Spectrum81, 3>& recv_sens,
                                                               const Spectrum81& lamp,
                                                               const std::array<float, 3>& timing_offset,
                                                               float callier_blend,
                                                               DispatchStats* out_build_stats,
                                                               const std::array<float, 3>& contrast_scale)
{
    uint64_t key = 0xF2000003ull;
    key = hashPod(mat.content_hash, key);
    key = hashPod(mat.layout, key);
    key = hashPod(recv_sens, key);
    key = hashPod(lamp, key);
    key = hashPod(timing_offset, key);
    key = hashPod(callier_blend, key);
    key = hashPod(contrast_scale, key);

    if (auto cached = lookupLru(key); cached.valid()) return cached;
    if (!pso_film_to_recv_.valid() && !initPipelines(false)) return {};

    constexpr uint32_t kDim = 33;
    FilmToReceiverBuildParamsGPU params{};
    params.lut_dim        = kDim;
    params.is_monochrome  = (mat.layout == DensityLayout::MonoSilver) ? 1u : 0u;
    params.callier_blend  = callier_blend;
    params.d_max          = {mat.nominal_dmax[0], mat.nominal_dmax[1], mat.nominal_dmax[2], 0.0f};
    params.callier_q      = {mat.callier_q[0], mat.callier_q[1], mat.callier_q[2], mat.callier_q[3]};
    params.timing_offset  = {timing_offset[0], timing_offset[1], timing_offset[2], 0.0f};
    params.contrast_scale = {contrast_scale[0], contrast_scale[1], contrast_scale[2], 0.0f};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        params.base_and_lamp[w] = {mat.base_mask_spectrum[w], lamp[w], mat.unit_dyes[3][w], 0.0f};
        params.unit_dyes[w]     = {mat.unit_dyes[0][w], mat.unit_dyes[1][w], mat.unit_dyes[2][w], 0.0f};
        params.recv_sens[w]     = {recv_sens[0][w], recv_sens[1][w], recv_sens[2][w], 0.0f};
    }

    auto ubo = device_.createBuffer({sizeof(params), BufferUsage::Uniform | BufferUsage::CopyDst, "FilmToRecvBuildUBO"});
    uint64_t lutBytes = static_cast<uint64_t>(kDim) * kDim * kDim * sizeof(Float4);
    auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "FilmToRecvStage"});
    device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&params), sizeof(params)));

    TextureDesc td{};
    td.width = kDim; td.height = kDim; td.depth = kDim;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = "FilmToReceiverLUT_33";
    auto tex = device_.createTexture(td);

    BufferBinding bufs[2] = {{ubo, 0}, {outBuf, 0}};
    BindGroup bg{bufs, {}, {}};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        enc.dispatchCompute(pso_film_to_recv_, bg, kDim, kDim, kDim, 4, 4, 4);
        enc.copyBufferToTexture3D(outBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                  tex, kDim, kDim, kDim);
    }, out_build_stats);

    device_.destroyBuffer(ubo);
    device_.destroyBuffer(outBuf);
    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

GpuTextureHandle SpectralLUTCache::getOrBuildDigitalReferenceLUT(const FilmMaterial& mat,
                                                                 const ResolvedFilmStock* opt_stock,
                                                                 const std::array<Spectrum81, 3>& paper_sens,
                                                                 float callier_blend,
                                                                 bool apply_toe_balance,
                                                                 DispatchStats* out_build_stats,
                                                                 const std::array<float, 3>& custom_bands_nm)
{
    const bool useToe = apply_toe_balance && (opt_stock != nullptr) && !opt_stock->hd_curves[0].log_h.empty()
                        && (mat.layout != DensityLayout::MonoSilver);
    const bool hasCustomBands = (custom_bands_nm[0] > 0.0f || custom_bands_nm[1] > 0.0f || custom_bands_nm[2] > 0.0f)
                                && (mat.layout != DensityLayout::MonoSilver);

    uint64_t key = 0xF200000Bull;
    key = hashPod(mat.content_hash, key);
    key = hashPod(mat.layout, key);
    key = hashPod(paper_sens, key);
    key = hashPod(callier_blend, key);
    key = hashPod(useToe, key);
    key = hashPod(hasCustomBands, key);
    if (hasCustomBands) key = hashPod(custom_bands_nm, key);
    if ((useToe || hasCustomBands) && opt_stock && !opt_stock->hd_curves[0].log_h.empty()) {
        for (int c = 0; c < 3; ++c) {
            key = fnv1a(opt_stock->hd_curves[c].log_h.data(),
                        opt_stock->hd_curves[c].log_h.size() * sizeof(float), key);
            key = fnv1a(opt_stock->hd_curves[c].density.data(),
                        opt_stock->hd_curves[c].density.size() * sizeof(float), key);
        }
    }

    if (auto cached = lookupLru(key); cached.valid()) return cached;
    if (!hasCustomBands && !pso_digital_ref_.valid() && !initPipelines(false)) return {};

    constexpr uint32_t kDim = 33;
    const double q0 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[0] - 1.0);
    const double q1 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[1] - 1.0);
    const double q2 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[2] - 1.0);

    auto evalEnergyWith = [&](const std::array<Spectrum81, 3>& sens, double d0, double d1, double d2) -> std::array<double, 3> {
        std::array<double, 3> e{0.0, 0.0, 0.0};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double D = static_cast<double>(mat.base_mask_spectrum[w])
                           + q0 * d0 * static_cast<double>(mat.unit_dyes[0][w])
                           + q1 * d1 * static_cast<double>(mat.unit_dyes[1][w])
                           + q2 * d2 * static_cast<double>(mat.unit_dyes[2][w]);
            const double t = std::exp(-D * kLn10);
            e[0] += t * static_cast<double>(sens[0][w]);
            e[1] += t * static_cast<double>(sens[1][w]);
            e[2] += t * static_cast<double>(sens[2][w]);
        }
        return e;
    };

    if (hasCustomBands) {
        const auto movedSens = shiftReceiverBands(paper_sens, custom_bands_nm);
        const auto midPaper  = evalEnergyWith(paper_sens, mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]);
        const auto midMoved  = evalEnergyWith(movedSens,  mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]);
        DigitalReferenceUnmixer paperUnmix(paper_sens);
        DigitalReferenceUnmixer movedUnmix(movedSens);

        auto readPaper = [&](double d0, double d1, double d2) -> std::array<float, 3> {
            const auto e = evalEnergyWith(paper_sens, d0, d1, d2);
            return paperUnmix.read({
                static_cast<float>(std::log10(std::max(e[0], 1e-12) / std::max(midPaper[0], 1e-12))),
                static_cast<float>(std::log10(std::max(e[1], 1e-12) / std::max(midPaper[1], 1e-12))),
                static_cast<float>(std::log10(std::max(e[2], 1e-12) / std::max(midPaper[2], 1e-12)))
            });
        };
        auto readMoved = [&](double d0, double d1, double d2) -> std::array<float, 3> {
            const auto e = evalEnergyWith(movedSens, d0, d1, d2);
            return movedUnmix.read({
                static_cast<float>(std::log10(std::max(e[0], 1e-12) / std::max(midMoved[0], 1e-12))),
                static_cast<float>(std::log10(std::max(e[1], 1e-12) / std::max(midMoved[1], 1e-12))),
                static_cast<float>(std::log10(std::max(e[2], 1e-12) / std::max(midMoved[2], 1e-12)))
            });
        };

        std::array<std::vector<std::pair<float, float>>, 3> neutMap;
        std::array<std::vector<std::pair<float, float>>, 3> toeWedges;
        if (opt_stock && !opt_stock->hd_curves[0].log_h.empty()) {
            std::array<float, 3> dMin = {
                opt_stock->hd_curves[0].evaluate(-8.0f),
                opt_stock->hd_curves[1].evaluate(-8.0f),
                opt_stock->hd_curves[2].evaluate(-8.0f)
            };
            for (int i = 0; i <= 256; ++i) {
                const float lh = 4.0f - 12.0f * (static_cast<float>(i) / 256.0f);
                const double d0 = std::max(static_cast<double>(opt_stock->hd_curves[0].evaluate(lh)) - dMin[0], 0.0);
                const double d1 = std::max(static_cast<double>(opt_stock->hd_curves[1].evaluate(lh)) - dMin[1], 0.0);
                const double d2 = std::max(static_cast<double>(opt_stock->hd_curves[2].evaluate(lh)) - dMin[2], 0.0);
                const auto rm = readMoved(d0, d1, d2);
                const auto rp = readPaper(d0, d1, d2);
                for (int c = 0; c < 3; ++c) {
                    if (neutMap[c].empty() || rm[c] > neutMap[c].back().first + 1e-5f) {
                        neutMap[c].emplace_back(rm[c], rp[c]);
                    }
                    if (useToe && lh <= 0.0f && (toeWedges[c].empty() || rp[c] > toeWedges[c].back().first + 1e-5f)) {
                        toeWedges[c].emplace_back(rp[c], rp[1] - rp[c]);
                    }
                }
            }
        }
        auto mapNeutral = [&](int c, float v) noexcept -> float {
            const auto& m = neutMap[c];
            if (m.size() < 2) return v;
            if (v <= m.front().first) return m.front().second + (v - m.front().first);
            if (v >= m.back().first)  return m.back().second  + (v - m.back().first);
            size_t lo = 0, hi = m.size() - 1;
            while (hi - lo > 1) {
                const size_t mid = (lo + hi) >> 1;
                if (m[mid].first <= v) lo = mid; else hi = mid;
            }
            const float t = (v - m[lo].first) / std::max(m[hi].first - m[lo].first, 1e-6f);
            return m[lo].second + t * (m[hi].second - m[lo].second);
        };
        auto applyToe = [&](int c, float v) noexcept -> float {
            if (!useToe || toeWedges[c].size() < 2) return v;
            const auto& s = toeWedges[c];
            const float firstX = s.front().first, firstY = s.front().second;
            const float lastX  = s.back().first,  lastY  = s.back().second;
            if (lastX <= firstX) return v;
            const float from = firstX + 0.5f * (lastX - firstX);
            if (v <= from) return v;
            const float u = std::clamp((v - from) / std::max(lastX - from, 1e-6f), 0.0f, 1.0f);
            float off = lastY;
            if (v < lastX) {
                for (size_t i = 1; i < s.size(); ++i) {
                    if (s[i].first >= v) {
                        const float t = (v - s[i - 1].first) / std::max(s[i].first - s[i - 1].first, 1e-6f);
                        off = s[i - 1].second + t * (s[i].second - s[i - 1].second);
                        break;
                    }
                }
            }
            return v + u * u * (3.0f - 2.0f * u) * (off - firstY);
        };

        std::vector<Float4> table(static_cast<size_t>(kDim) * kDim * kDim);
        const float invN = 1.0f / static_cast<float>(kDim - 1u);
        for (uint32_t iz = 0; iz < kDim; ++iz) {
            const double d2 = static_cast<double>(iz) * invN * mat.nominal_dmax[2];
            for (uint32_t iy = 0; iy < kDim; ++iy) {
                const double d1 = static_cast<double>(iy) * invN * mat.nominal_dmax[1];
                for (uint32_t ix = 0; ix < kDim; ++ix) {
                    const double d0 = static_cast<double>(ix) * invN * mat.nominal_dmax[0];
                    auto r = readMoved(d0, d1, d2);
                    for (int c = 0; c < 3; ++c) r[c] = applyToe(c, mapNeutral(c, r[c]));
                    table[(static_cast<size_t>(iz) * kDim + iy) * kDim + ix] = {r[0], r[1], r[2], 0.0f};
                }
            }
        }
        const uint64_t lutBytes = static_cast<uint64_t>(table.size()) * sizeof(Float4);
        TextureDesc td{};
        td.width = kDim; td.height = kDim; td.depth = kDim;
        td.dim = TextureDim::Tex3D; td.format = PixelFormat::RGBA32Float;
        td.usage = TextureUsage::Sampled | TextureUsage::CopyDst;
        td.debug_label = "DigitalReferenceCustomBandsLUT_33";
        auto tex = device_.createTexture(td);
        if (!tex.valid()) return {};
        auto stage = device_.createBuffer({lutBytes, BufferUsage::CopySrc | BufferUsage::CopyDst, "DigitalRefCustomStage"});
        bool ok = false;
        if (stage.valid()) {
            device_.uploadBuffer(stage, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(table.data()), lutBytes));
            ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyBufferToTexture3D(stage, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4), tex, kDim, kDim, kDim);
            }, out_build_stats);
            device_.destroyBuffer(stage);
        }
        if (!ok) { device_.destroyTexture(tex); return {}; }
        insertLru(key, tex);
        return tex;
    }

    auto evalEnergy = [&](double d0, double d1, double d2) -> std::array<double, 3> {
        return evalEnergyWith(paper_sens, d0, d1, d2);
    };

    const auto midE = evalEnergy(mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]);
    DigitalReferenceUnmixer unmixer(paper_sens);

    DigitalReferenceBuildParamsGPU gpuParams{};
    gpuParams.lut_dim = kDim;
    gpuParams.use_toe = useToe ? 1u : 0u;
    gpuParams.d_max   = {mat.nominal_dmax[0], mat.nominal_dmax[1], mat.nominal_dmax[2], 0.0f};
    gpuParams.inv_mid_e = {
        static_cast<float>(1.0 / std::max(midE[0], 1e-12)),
        static_cast<float>(1.0 / std::max(midE[1], 1e-12)),
        static_cast<float>(1.0 / std::max(midE[2], 1e-12)),
        0.0f
    };
    const auto& rows = unmixer.linearRows();
    gpuParams.unmix_row0 = {rows[0][0], rows[0][1], rows[0][2], 0.0f};
    gpuParams.unmix_row1 = {rows[1][0], rows[1][1], rows[1][2], 0.0f};
    gpuParams.unmix_row2 = {rows[2][0], rows[2][1], rows[2][2], 0.0f};

    uint32_t activeFilm = 0u;
    for (size_t w = 0; w < kSpectralBands; ++w) {
        const double bt = std::exp(-static_cast<double>(mat.base_mask_spectrum[w]) * kLn10);
        const float bp0 = static_cast<float>(bt * static_cast<double>(paper_sens[0][w]));
        const float bp1 = static_cast<float>(bt * static_cast<double>(paper_sens[1][w]));
        const float bp2 = static_cast<float>(bt * static_cast<double>(paper_sens[2][w]));
        if (bp0 > 0.0f || bp1 > 0.0f || bp2 > 0.0f) {
            gpuParams.film_base_paper[activeFilm] = {bp0, bp1, bp2, 0.0f};
            gpuParams.film_q_dyes_ln10[activeFilm] = {
                static_cast<float>(q0 * static_cast<double>(mat.unit_dyes[0][w]) * kLn10),
                static_cast<float>(q1 * static_cast<double>(mat.unit_dyes[1][w]) * kLn10),
                static_cast<float>(q2 * static_cast<double>(mat.unit_dyes[2][w]) * kLn10),
                0.0f
            };
            ++activeFilm;
        }
    }
    gpuParams.active_film_count = activeFilm;

    const size_t activeUnmix = unmixer.activeBandCount();
    gpuParams.active_unmix_count = static_cast<uint32_t>(activeUnmix);
    for (size_t k = 0; k < activeUnmix; ++k) {
        const size_t w = unmixer.activeBandIndex(k);
        const auto& bw = unmixer.bandWeights(w);
        const auto& dy = unmixer.refDyes(w);
        gpuParams.unmix_band[k] = {bw[0], bw[1], bw[2], 0.0f};
        gpuParams.unmix_dye[k]  = {dy[0], dy[1], dy[2], 0.0f};
    }

    // Optional Auto Levels per-channel shadow toe balance (ScreenToeBalance from SpectralModel.swift):
    // 257-sample 1D neutral wedge built once on CPU (< 0.2 ms) and sampled uniformly into 256-entry GPU table.
    if (useToe) {
        auto readUnmixed = [&](double d0, double d1, double d2) -> std::array<float, 3> {
            const auto e = evalEnergy(d0, d1, d2);
            std::array<float, 3> rel = {
                static_cast<float>(std::log10(std::max(e[0], 1e-12) / std::max(midE[0], 1e-12))),
                static_cast<float>(std::log10(std::max(e[1], 1e-12) / std::max(midE[1], 1e-12))),
                static_cast<float>(std::log10(std::max(e[2], 1e-12) / std::max(midE[2], 1e-12)))
            };
            return unmixer.read(rel);
        };
        std::array<std::vector<std::pair<float, float>>, 3> toeWedges;
        std::array<float, 3> dMin = {
            opt_stock->hd_curves[0].evaluate(-8.0f),
            opt_stock->hd_curves[1].evaluate(-8.0f),
            opt_stock->hd_curves[2].evaluate(-8.0f)
        };
        for (int i = 0; i <= 256; ++i) {
            const float logH = -8.0f * (static_cast<float>(i) / 256.0f);
            const double d0 = std::max(static_cast<double>(opt_stock->hd_curves[0].evaluate(logH)) - static_cast<double>(dMin[0]), 0.0);
            const double d1 = std::max(static_cast<double>(opt_stock->hd_curves[1].evaluate(logH)) - static_cast<double>(dMin[1]), 0.0);
            const double d2 = std::max(static_cast<double>(opt_stock->hd_curves[2].evaluate(logH)) - static_cast<double>(dMin[2]), 0.0);
            const auto r = readUnmixed(d0, d1, d2);
            for (int c = 0; c < 3; ++c) {
                if (toeWedges[c].empty() || r[c] > toeWedges[c].back().first + 1e-5f) {
                    toeWedges[c].emplace_back(r[c], r[1] - r[c]);
                }
            }
        }
        for (int c = 0; c < 3; ++c) {
            const auto& samples = toeWedges[c];
            if (samples.size() < 2) continue;
            const auto& first = samples.front();
            const auto& last  = samples.back();
            if (last.first <= first.first) continue;
            const float from = first.first + 0.5f * (last.first - first.first);
            const float span = std::max(last.first - from, 1e-6f);
            if (c == 0)      { gpuParams.toe_from.x = from; gpuParams.toe_inv_span.x = 1.0f / span; }
            else if (c == 1) { gpuParams.toe_from.y = from; gpuParams.toe_inv_span.y = 1.0f / span; }
            else             { gpuParams.toe_from.z = from; gpuParams.toe_inv_span.z = 1.0f / span; }
            for (uint32_t i = 0; i < 256u; ++i) {
                const float u = static_cast<float>(i) / 255.0f;
                const float v = from + u * span;
                float offset = last.second;
                for (size_t idx = 1; idx < samples.size(); ++idx) {
                    if (samples[idx].first >= v) {
                        const auto& a = samples[idx - 1];
                        const auto& b = samples[idx];
                        offset = a.second + (b.second - a.second) * (v - a.first) / std::max(b.first - a.first, 1e-6f);
                        break;
                    }
                }
                const float delta = u * u * (3.0f - 2.0f * u) * (offset - first.second);
                if (c == 0)      gpuParams.toe_delta[i].x = delta;
                else if (c == 1) gpuParams.toe_delta[i].y = delta;
                else             gpuParams.toe_delta[i].z = delta;
            }
        }
    }

    const uint64_t lutBytes = static_cast<uint64_t>(kDim) * kDim * kDim * sizeof(Float4);
    TextureDesc td{};
    td.width = kDim; td.height = kDim; td.depth = kDim;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = "DigitalReferenceLUT_33";
    auto tex = device_.createTexture(td);
    if (!tex.valid()) return {};

    auto ubo = device_.createBuffer({sizeof(gpuParams), BufferUsage::Uniform | BufferUsage::CopyDst, "DigitalRefBuildUBO"});
    auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "DigitalRefStage"});
    bool ok = false;
    if (ubo.valid() && outBuf.valid()) {
        device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&gpuParams), sizeof(gpuParams)));
        BufferBinding bufs[2] = {{ubo, 0}, {outBuf, 0}};
        BindGroup bg{bufs, {}, {}};
        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            enc.dispatchCompute(pso_digital_ref_, bg, kDim, kDim, kDim, 4, 4, 4);
            enc.copyBufferToTexture3D(outBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                      tex, kDim, kDim, kDim);
        }, out_build_stats);
    }
    if (ubo.valid()) device_.destroyBuffer(ubo);
    if (outBuf.valid()) device_.destroyBuffer(outBuf);
    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

GpuTextureHandle SpectralLUTCache::getOrBuildPrintToXYZLUT(const FilmMaterial& mat,
                                                           const Spectrum81& viewing_lamp,
                                                           bool normalize_to_clear_base,
                                                           bool adapt_to_d65,
                                                           float callier_blend,
                                                           DispatchStats* out_build_stats,
                                                           bool adapt_to_lad_white,
                                                           bool unmix_status_a_3d,
                                                           bool adapt_to_midgrey_18pct,
                                                           float surface_reflectance,
                                                           uint32_t negative_viewing_mode)
{
    const float glare = std::clamp(surface_reflectance, 0.0f, 0.25f);
    uint64_t key = 0xD3000004ull;
    key = hashPod(mat.content_hash, key);
    key = hashPod(mat.layout, key);
    key = hashPod(viewing_lamp, key);
    key = hashPod(normalize_to_clear_base, key);
    key = hashPod(adapt_to_d65, key);
    key = hashPod(callier_blend, key);
    key = hashPod(adapt_to_lad_white, key);
    key = hashPod(unmix_status_a_3d, key);
    if (adapt_to_midgrey_18pct) key = hashPod(adapt_to_midgrey_18pct, key);
    if (glare > 0.0f) key = hashPod(glare, key);
    if (negative_viewing_mode != 0u) key = hashPod(negative_viewing_mode, key);

    if (auto cached = lookupLru(key); cached.valid()) return cached;
    const bool useStatusAGpu = unmix_status_a_3d && (mat.layout != DensityLayout::MonoSilver);
    if ((useStatusAGpu && !pso_print_to_xyz_status_a_.valid()) ||
        (!useStatusAGpu && !pso_print_to_xyz_.valid())) {
        if (!initPipelines(false)) return {};
    }

    constexpr uint32_t kDim = 33;
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();
    const double bodyScale = std::max(1.0 - static_cast<double>(glare), 0.0);

    // Precompute bare viewing lamp XYZ (used for spectral surface glare & reference white)
    double lampX = 0.0, lampY = 0.0, lampZ = 0.0;
    for (size_t i = 0; i < kSpectralBands; ++i) {
        const double L = static_cast<double>(viewing_lamp[i]);
        lampX += L * static_cast<double>(xBar[i]);
        lampY += L * static_cast<double>(yBar[i]);
        lampZ += L * static_cast<double>(zBar[i]);
    }
    const Float4 glareXYZ = {
        static_cast<float>(static_cast<double>(glare) * lampX),
        static_cast<float>(static_cast<double>(glare) * lampY),
        static_cast<float>(static_cast<double>(glare) * lampZ),
        0.0f
    };

    double normScale = 1.0;
    std::array<double, 3> srcW = whitePointD65XYZ();
    bool customLinearMatrix = false;
    Float4 customR0{}, customR1{}, customR2{};

    if (negative_viewing_mode == 1u || negative_viewing_mode == 2u) {
        // Negative Viewing (SpectralModel.swift:1322-1371):
        // lightBox (1): uniform scalar gain placing clear base's brightest Display P3 channel at 0.90 (preserving orange mask).
        // scanner  (2): exact per-channel Display P3 clear-base division (neutralizing clear base to white).
        double clearX = 0.0, clearY = 0.0, clearZ = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            const double s = static_cast<double>(viewing_lamp[i])
                           * std::exp(-static_cast<double>(mat.base_mask_spectrum[i]) * kLn10);
            clearX += s * static_cast<double>(xBar[i]);
            clearY += s * static_cast<double>(yBar[i]);
            clearZ += s * static_cast<double>(zBar[i]);
        }
        const double invLampY = 1.0 / std::max(lampY, 1e-12);
        srcW = {lampX * invLampY, 1.0, lampZ * invLampY};
        std::array<double, 3> baseXYZ = {clearX * invLampY, clearY * invLampY, clearZ * invLampY};
        if (adapt_to_d65) {
            baseXYZ = bradfordAdaptXYZ(baseXYZ, srcW, whitePointD65XYZ());
        }
        const auto baseP3 = xyzToDisplayP3(baseXYZ);
        if (negative_viewing_mode == 1u) {
            const double brightest = std::max({baseP3[0], baseP3[1], baseP3[2], 1e-6});
            normScale = (0.9 / brightest) * invLampY;
        } else {
            normScale = invLampY;
            const std::array<double, 3> invBase = {
                1.0 / std::max(baseP3[0], 1e-6),
                1.0 / std::max(baseP3[1], 1e-6),
                1.0 / std::max(baseP3[2], 1e-6)
            };
            auto applyCol = [&](const std::array<double, 3>& e) {
                auto x = adapt_to_d65 ? bradfordAdaptXYZ(e, srcW, whitePointD65XYZ()) : e;
                auto p = xyzToDisplayP3(x);
                return displayP3ToXYZ({p[0] * invBase[0], p[1] * invBase[1], p[2] * invBase[2]});
            };
            auto c0 = applyCol({1.0, 0.0, 0.0});
            auto c1 = applyCol({0.0, 1.0, 0.0});
            auto c2 = applyCol({0.0, 0.0, 1.0});
            customR0 = {static_cast<float>(c0[0]), static_cast<float>(c1[0]), static_cast<float>(c2[0]), 0.0f};
            customR1 = {static_cast<float>(c0[1]), static_cast<float>(c1[1]), static_cast<float>(c2[1]), 0.0f};
            customR2 = {static_cast<float>(c0[2]), static_cast<float>(c1[2]), static_cast<float>(c2[2]), 0.0f};
            customLinearMatrix = true;
        }
    } else if (adapt_to_lad_white || adapt_to_midgrey_18pct) {
        std::optional<BaseAwareDyeUnmixer> statusAUnmixer;
        if (unmix_status_a_3d && mat.layout != DensityLayout::MonoSilver) {
            std::array<Spectrum81, 3> dyes = {mat.unit_dyes[0], mat.unit_dyes[1], mat.unit_dyes[2]};
            statusAUnmixer.emplace(BaseAwareDyeUnmixer::forBasis(dyes, mat.base_mask_spectrum, IntegralBasis::StatusA));
        }
        auto evalRawXYZ = [&](const std::array<float, 3>& dIn) {
            std::array<double, 3> d = {dIn[0], dIn[1], dIn[2]};
            if (statusAUnmixer) {
                d = statusAUnmixer->unmixNetDensity(d, false).analytical_net_d;
            }
            double X = 0.0, Y = 0.0, Z = 0.0;
            for (size_t i = 0; i < kSpectralBands; ++i) {
                double D = static_cast<double>(mat.base_mask_spectrum[i])
                         + d[0] * static_cast<double>(mat.unit_dyes[0][i])
                         + d[1] * static_cast<double>(mat.unit_dyes[1][i])
                         + d[2] * static_cast<double>(mat.unit_dyes[2][i]);
                double s = static_cast<double>(viewing_lamp[i]) * (bodyScale * std::exp(-D * kLn10) + static_cast<double>(glare));
                X += s * static_cast<double>(xBar[i]);
                Y += s * static_cast<double>(yBar[i]);
                Z += s * static_cast<double>(zBar[i]);
            }
            return std::array<double, 3>{X, Y, Z};
        };
        auto rawClear = evalRawXYZ({0.0f, 0.0f, 0.0f});
        auto rawLad   = evalRawXYZ({mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]});
        double normClearY = std::max(rawClear[1], 1e-12);
        double normLadY   = std::max(rawLad[1], 1e-12);
        srcW = {rawLad[0] / normLadY, 1.0, rawLad[2] / normLadY};
        if (adapt_to_midgrey_18pct) {
            normScale = 0.18 / normLadY;
        } else {
            auto clearAdapt = bradfordAdaptXYZ(
                {rawClear[0] / normClearY, rawClear[1] / normClearY, rawClear[2] / normClearY},
                srcW, whitePointD65XYZ());
            auto clearP3 = xyzToDisplayP3(clearAdapt);
            double peakC = std::max({clearP3[0], clearP3[1], clearP3[2], 1e-6});
            double gain = 1.0 / peakC;
            normScale = gain / normClearY;
        }
    } else {
        double wX = 0.0, wY = 0.0, wZ = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double baseT = normalize_to_clear_base
                ? std::exp(-static_cast<double>(mat.base_mask_spectrum[i]) * kLn10)
                : 1.0;
            double s = static_cast<double>(viewing_lamp[i]) * baseT;
            wX += s * static_cast<double>(xBar[i]);
            wY += s * static_cast<double>(yBar[i]);
            wZ += s * static_cast<double>(zBar[i]);
        }
        double norm = std::max(wY, 1e-12);
        srcW = {wX / norm, wY / norm, wZ / norm};
        normScale = 1.0 / norm;
    }

    PrintToXYZBuildParamsGPU params{};
    params.lut_dim       = kDim;
    params.is_monochrome = (mat.layout == DensityLayout::MonoSilver) ? 1u : 0u;
    params.adapt_to_d65  = (customLinearMatrix || adapt_to_d65 || adapt_to_lad_white || adapt_to_midgrey_18pct) ? 1u : 0u;
    params.callier_blend = callier_blend;
    params.d_max         = {mat.nominal_dmax[0], mat.nominal_dmax[1], mat.nominal_dmax[2], 0.0f};
    params.callier_q     = {mat.callier_q[0], mat.callier_q[1], mat.callier_q[2], mat.callier_q[3]};
    params.norm_and_flare = {static_cast<float>(normScale), 0.0f, 0.0f, 0.0f};
    params.surface_glare_xyz = glareXYZ;
    if (customLinearMatrix) {
        params.bradford_row0 = customR0;
        params.bradford_row1 = customR1;
        params.bradford_row2 = customR2;
    } else {
        computeBradfordMatrix(srcW, whitePointD65XYZ(), params.bradford_row0, params.bradford_row1, params.bradford_row2);
    }

    uint64_t lutBytes = static_cast<uint64_t>(kDim) * kDim * kDim * sizeof(Float4);
    TextureDesc td{};
    td.width = kDim; td.height = kDim; td.depth = kDim;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = unmix_status_a_3d ? "PrintToXYZLUT3D_StatusA_33" : "PrintToXYZLUT_33";
    auto tex = device_.createTexture(td);
    if (!tex.valid()) return {};

    bool ok = false;
    if (useStatusAGpu) {
        // GPU-parallel exact 3D nonnegative Status-A dye unmixing across all 33^3 print/paper nodes.
        // Note: Status-A net curves are unmixed on unit base (base_mask_spectrum = 0) matching PrintDyeUnmix;
        // paper substrate reflectance (if non-clean PrintSurface) enters in the viewing integral below!
        std::array<Spectrum81, 3> dyes = {mat.unit_dyes[0], mat.unit_dyes[1], mat.unit_dyes[2]};
        Spectrum81 zeroBase{};
        auto unmixer = BaseAwareDyeUnmixer::forBasis(dyes, zeroBase, IntegralBasis::StatusA);

        const double q0 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[0] - 1.0);
        const double q1 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[1] - 1.0);
        const double q2 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[2] - 1.0);

        PrintToXYZStatusABuildParamsGPU saParams{};
        saParams.lut_dim      = kDim;
        saParams.adapt_to_d65 = params.adapt_to_d65;
        saParams.active_count = static_cast<uint32_t>(unmixer.activeBandCount());
        saParams.norm_scale   = static_cast<float>(normScale);
        saParams.d_max        = params.d_max;
        const auto baseIntD   = unmixer.baseIntegralDensity();
        saParams.base_integral_d = {
            static_cast<float>(baseIntD[0]),
            static_cast<float>(baseIntD[1]),
            static_cast<float>(baseIntD[2]),
            0.0f
        };
        saParams.bradford_row0     = params.bradford_row0;
        saParams.bradford_row1     = params.bradford_row1;
        saParams.bradford_row2     = params.bradford_row2;
        saParams.surface_glare_xyz = glareXYZ;

        for (size_t k = 0; k < unmixer.activeBandCount(); ++k) {
            const size_t w = unmixer.activeBandIndex(k);
            const double bt = unmixer.baseTransmittance(w);
            saParams.sa_weights[k] = {
                static_cast<float>(unmixer.normalizedWeight(0, w) * bt),
                static_cast<float>(unmixer.normalizedWeight(1, w) * bt),
                static_cast<float>(unmixer.normalizedWeight(2, w) * bt),
                0.0f
            };
            saParams.sa_dyes[k] = {
                static_cast<float>(unmixer.unitDye(0, w)),
                static_cast<float>(unmixer.unitDye(1, w)),
                static_cast<float>(unmixer.unitDye(2, w)),
                0.0f
            };
        }
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double lb = bodyScale * static_cast<double>(viewing_lamp[w]) *
                              std::exp(-static_cast<double>(mat.base_mask_spectrum[w]) * kLn10);
            saParams.view_base_xyz[w] = {
                static_cast<float>(lb * static_cast<double>(xBar[w])),
                static_cast<float>(lb * static_cast<double>(yBar[w])),
                static_cast<float>(lb * static_cast<double>(zBar[w])),
                0.0f
            };
            saParams.view_q_dyes_ln10[w] = {
                static_cast<float>(q0 * static_cast<double>(mat.unit_dyes[0][w]) * kLn10),
                static_cast<float>(q1 * static_cast<double>(mat.unit_dyes[1][w]) * kLn10),
                static_cast<float>(q2 * static_cast<double>(mat.unit_dyes[2][w]) * kLn10),
                0.0f
            };
        }

        auto ubo = device_.createBuffer({sizeof(saParams), BufferUsage::Uniform | BufferUsage::CopyDst, "PrintToXYZStatusAUBO"});
        auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "PrintToXYZ3DStage"});
        if (ubo.valid() && outBuf.valid()) {
            device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&saParams), sizeof(saParams)));
            BufferBinding bufs[2] = {{ubo, 0}, {outBuf, 0}};
            BindGroup bg{bufs, {}, {}};
            ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.dispatchCompute(pso_print_to_xyz_status_a_, bg, kDim, kDim, kDim, 4, 4, 4);
                enc.copyBufferToTexture3D(outBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                          tex, kDim, kDim, kDim);
            }, out_build_stats);
        }
        if (ubo.valid()) device_.destroyBuffer(ubo);
        if (outBuf.valid()) device_.destroyBuffer(outBuf);
    } else {
        for (size_t w = 0; w < kSpectralBands; ++w) {
            params.base_and_lamp[w] = {
                mat.base_mask_spectrum[w],
                static_cast<float>(bodyScale * static_cast<double>(viewing_lamp[w])),
                mat.unit_dyes[3][w],
                0.0f
            };
            params.unit_dyes[w]     = {mat.unit_dyes[0][w], mat.unit_dyes[1][w], mat.unit_dyes[2][w], 0.0f};
            params.cie_cmf[w]       = {xBar[w], yBar[w], zBar[w], 0.0f};
        }

        auto ubo = device_.createBuffer({sizeof(params), BufferUsage::Uniform | BufferUsage::CopyDst, "PrintToXYZBuildUBO"});
        auto outBuf = device_.createBuffer({lutBytes, BufferUsage::Storage | BufferUsage::CopySrc, "PrintToXYZStage"});
        device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&params), sizeof(params)));

        BufferBinding bufs[2] = {{ubo, 0}, {outBuf, 0}};
        BindGroup bg{bufs, {}, {}};
        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            enc.dispatchCompute(pso_print_to_xyz_, bg, kDim, kDim, kDim, 4, 4, 4);
            enc.copyBufferToTexture3D(outBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                      tex, kDim, kDim, kDim);
        }, out_build_stats);

        device_.destroyBuffer(ubo);
        device_.destroyBuffer(outBuf);
    }

    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

GpuTextureHandle SpectralLUTCache::getOrBuildScanCalibrationLUT(const ResolvedFilmStock& stock,
                                                                bool is_telecine,
                                                                float lab_scan_look,
                                                                float callier_blend,
                                                                bool match_working_white_balance,
                                                                DispatchStats* out_build_stats)
{
    if (!stock.material) return {};
    const FilmMaterial& mat = *stock.material;
    const bool isMono = (mat.layout == DensityLayout::MonoSilver);
    const float look  = is_telecine ? 0.0f : (std::isfinite(lab_scan_look) ? std::clamp(lab_scan_look, 0.0f, 1.0f) : 1.0f);
    const float cb    = std::isfinite(callier_blend) ? std::clamp(callier_blend, 0.0f, 1.0f) : 0.0f;

    uint64_t key = 0x5CA00001ull;
    key = hashPod(mat.content_hash, key);
    key = hashPod(stock.spectral_sensitivities, key);
    key = hashPod(stock.reference_illuminant_kelvin, key);
    key = hashPod(is_telecine, key);
    key = hashPod(look, key);
    key = hashPod(cb, key);
    key = hashPod(match_working_white_balance, key);
    const uint64_t priorHash = reflectance_prior_ ? reflectance_prior_->contentHash() : 0ull;
    key = hashPod(priorHash, key);
    for (int c = 0; c < 3; ++c) {
        const size_t n = stock.hd_curves[c].density.size();
        key = hashPod(n, key);
        if (n > 0) {
            key = fnv1a(stock.hd_curves[c].log_h.data(), n * sizeof(float), key);
            key = fnv1a(stock.hd_curves[c].density.data(), n * sizeof(float), key);
        }
    }

    if (auto cached = lookupLru(key); cached.valid()) return cached;

    constexpr uint32_t kDim = 33u;
    const float invDim1 = 1.0f / static_cast<float>(kDim - 1u);
    const float range   = is_telecine ? kTelecineRange : kLabScanRange;
    std::vector<Float4> table(static_cast<size_t>(kDim) * kDim * kDim);

    if (isMono) {
        for (uint32_t iz = 0; iz < kDim; ++iz) {
            for (uint32_t iy = 0; iy < kDim; ++iy) {
                for (uint32_t ix = 0; ix < kDim; ++ix) {
                    const float dx = static_cast<float>(ix) * invDim1 * range;
                    const float dy = static_cast<float>(iy) * invDim1 * range;
                    const float dz = static_cast<float>(iz) * invDim1 * range;
                    const std::array<float, 3> rgb = {
                        std::pow(10.0f, -dx), std::pow(10.0f, -dy), std::pow(10.0f, -dz)
                    };
                    std::array<float, 3> p3 = is_telecine
                        ? linearSRGBToDisplayP3(rgb)
                        : applyLabScanFinish(rgb, look, false, 0.0f);
                    const auto r2020 = linearDisplayP3ToRec2020(p3);
                    table[(static_cast<size_t>(iz) * kDim + iy) * kDim + ix] = {r2020[0], r2020[1], r2020[2], 1.0f};
                }
            }
        }
    } else {
        // 1. Build CPU AP0-D65 exposure table (matching getOrBuildExposureLUT / UpstreamExpose)
        constexpr uint32_t kExpN = 33u;
        std::vector<Float4> expTable;
        std::vector<float> expTable3D;
        uint32_t expAlbedoDim = 1u;
        float expSoftBand = 0.16f;
        std::array<std::array<float, 3>, 3> fallbackMat{};
        const bool hasPrior = (reflectance_prior_ != nullptr);
        const bool isRPR3Prior = hasPrior && reflectance_prior_->isRPR3();
        if (isRPR3Prior) {
            expAlbedoDim = reflectance_prior_->albedoDimension();
            expSoftBand  = reflectance_prior_->ceilSoftBand();
            expTable3D.resize(static_cast<size_t>(3u) * expAlbedoDim * kExpN * kExpN * 4u);
            const Spectrum81 refIll   = illuminantAtLocusNorm(stock.reference_illuminant_kelvin);
            const Spectrum81 sceneIll = match_working_white_balance ? refIll : illuminantD65Norm();
            reflectance_prior_->evalDomainExposureTable3D(kExpN, stock.spectral_sensitivities,
                                                          sceneIll, refIll, expTable3D.data());
        } else if (hasPrior) {
            expTable.resize(static_cast<size_t>(3u) * kExpN * kExpN);
            const Spectrum81 refIll   = illuminantAtLocusNorm(stock.reference_illuminant_kelvin);
            const Spectrum81 sceneIll = match_working_white_balance ? refIll : illuminantD65Norm();
            reflectance_prior_->evalDomainExposureTable(kExpN, stock.spectral_sensitivities,
                                                        sceneIll, refIll, 1.5f / static_cast<float>(kExpN - 1u),
                                                        reinterpret_cast<float*>(expTable.data()));
        } else {
            // Smooth 3-primary Gaussian spectral fallback when no reflectance prior is loaded:
            // solves exact 3x3 Rec.2020 -> Gaussian basis -> film exposure so neutrals and
            // chromatic patches stay accurate instead of dropping negative CMF lobes.
            const Spectrum81 refIll   = illuminantAtLocusNorm(stock.reference_illuminant_kelvin);
            const Spectrum81 sceneIll = match_working_white_balance ? refIll : illuminantD65Norm();
            const auto& xBar = cieXBar();
            const auto& yBar = cieYBar();
            const auto& zBar = cieZBar();
            constexpr double kPrimMu[3]  = {612.0, 540.0, 452.0};
            constexpr double kPrimSig[3] = { 34.0,  30.0,  26.0};
            double basis[3][kSpectralBands]{};
            double M[3][3]{}; // M[rgb_row][basis_col]
            double S[3][3]{}; // S[film_row][basis_col]
            double refDen[3] = {0.0, 0.0, 0.0};
            for (size_t w = 0; w < kSpectralBands; ++w) {
                const double lam = 380.0 + 5.0 * static_cast<double>(w);
                const auto rgb2020 = xyzToRec2020({xBar[w], yBar[w], zBar[w]});
                const double sc = static_cast<double>(sceneIll[w]);
                const double rf = static_cast<double>(refIll[w]);
                for (int c = 0; c < 3; ++c) {
                    refDen[c] += rf * static_cast<double>(stock.spectral_sensitivities[c][w]);
                    const double z = (lam - kPrimMu[c]) / kPrimSig[c];
                    basis[c][w] = std::exp(-0.5 * z * z);
                }
                for (int b = 0; b < 3; ++b) {
                    const double sb = sc * basis[b][w];
                    for (int r = 0; r < 3; ++r) {
                        M[r][b] += sb * rgb2020[r];
                        S[r][b] += sb * static_cast<double>(stock.spectral_sensitivities[r][w]);
                    }
                }
            }
            // Invert 3x3 M
            const double det =
                M[0][0] * (M[1][1] * M[2][2] - M[1][2] * M[2][1]) -
                M[0][1] * (M[1][0] * M[2][2] - M[1][2] * M[2][0]) +
                M[0][2] * (M[1][0] * M[2][1] - M[1][1] * M[2][0]);
            if (std::abs(det) > 1e-18) {
                const double invDet = 1.0 / det;
                double invM[3][3]{};
                invM[0][0] =  (M[1][1] * M[2][2] - M[1][2] * M[2][1]) * invDet;
                invM[0][1] = -(M[0][1] * M[2][2] - M[0][2] * M[2][1]) * invDet;
                invM[0][2] =  (M[0][1] * M[1][2] - M[0][2] * M[1][1]) * invDet;
                invM[1][0] = -(M[1][0] * M[2][2] - M[1][2] * M[2][0]) * invDet;
                invM[1][1] =  (M[0][0] * M[2][2] - M[0][2] * M[2][0]) * invDet;
                invM[1][2] = -(M[0][0] * M[1][2] - M[0][2] * M[1][0]) * invDet;
                invM[2][0] =  (M[1][0] * M[2][1] - M[1][1] * M[2][0]) * invDet;
                invM[2][1] = -(M[0][0] * M[2][1] - M[0][1] * M[2][0]) * invDet;
                invM[2][2] =  (M[0][0] * M[1][1] - M[0][1] * M[1][0]) * invDet;
                double sceneW[3] = {0.0, 0.0, 0.0};
                for (size_t w = 0; w < kSpectralBands; ++w) {
                    const double sc = static_cast<double>(sceneIll[w]);
                    for (int c = 0; c < 3; ++c) sceneW[c] += sc * static_cast<double>(stock.spectral_sensitivities[c][w]);
                }
                for (int r = 0; r < 3; ++r) {
                    double rowSum = 0.0;
                    double row[3] = {0.0, 0.0, 0.0};
                    for (int k = 0; k < 3; ++k) {
                        for (int b = 0; b < 3; ++b) row[k] += S[r][b] * invM[b][k];
                        rowSum += row[k];
                    }
                    const double gain = (sceneW[r] / std::max(refDen[r], 1e-12)) / std::max(rowSum, 1e-12);
                    for (int k = 0; k < 3; ++k) fallbackMat[r][k] = static_cast<float>(row[k] * gain);
                }
            } else {
                for (int r = 0; r < 3; ++r) fallbackMat[r][r] = 1.0f;
            }
        }

        auto sampleExposureAP0 = [&](const std::array<float, 3>& ap0) noexcept -> std::array<float, 3> {
            const float wx = std::max(ap0[0], 0.0f);
            const float wy = std::max(ap0[1], 0.0f);
            const float wz = std::max(ap0[2], 0.0f);
            const float peak = std::max({wx, wy, wz});
            if (peak <= 1e-12f) return {0.0f, 0.0f, 0.0f};
            if (isRPR3Prior) {
                const auto r20 = ap0D65ToRec2020({wx, wy, wz});
                return ReflectancePriorRPR1::sampleExposureTable3D(
                    expTable3D.data(), kExpN, expAlbedoDim, expSoftBand,
                    {static_cast<float>(r20[0]), static_cast<float>(r20[1]), static_cast<float>(r20[2])},
                    1.0f / 0.18f);
            }
            if (!hasPrior) {
                const auto r20 = ap0D65ToRec2020({wx, wy, wz});
                const float g = 1.0f / 0.18f;
                return {
                    std::max(static_cast<float>(fallbackMat[0][0] * r20[0] + fallbackMat[0][1] * r20[1] + fallbackMat[0][2] * r20[2]) * g, 0.0f),
                    std::max(static_cast<float>(fallbackMat[1][0] * r20[0] + fallbackMat[1][1] * r20[1] + fallbackMat[1][2] * r20[2]) * g, 0.0f),
                    std::max(static_cast<float>(fallbackMat[2][0] * r20[0] + fallbackMat[2][1] * r20[1] + fallbackMat[2][2] * r20[2]) * g, 0.0f)
                };
            }
            const float invP = 1.0f / peak;
            const float ux = wx * invP, uy = wy * invP, uz = wz * invP;
            uint32_t face = 0;
            float u = 0.0f, v = 0.0f;
            if (ux >= uy && ux >= uz) {
                face = 0u; u = uy; v = uz;
            } else if (uy >= uz) {
                face = 1u; u = ux; v = uz;
            } else {
                face = 2u; u = ux; v = uy;
            }
            const float su = std::clamp(u, 0.0f, 1.0f) * static_cast<float>(kExpN - 1u);
            const float sv = std::clamp(v, 0.0f, 1.0f) * static_cast<float>(kExpN - 1u);
            const uint32_t u0 = std::min(static_cast<uint32_t>(su), kExpN - 2u);
            const uint32_t v0 = std::min(static_cast<uint32_t>(sv), kExpN - 2u);
            const float fu = su - static_cast<float>(u0);
            const float fv = sv - static_cast<float>(v0);
            const size_t base = static_cast<size_t>(face) * kExpN * kExpN;
            const Float4& c00 = expTable[base + static_cast<size_t>(v0) * kExpN + u0];
            const Float4& c10 = expTable[base + static_cast<size_t>(v0) * kExpN + (u0 + 1u)];
            const Float4& c01 = expTable[base + static_cast<size_t>(v0 + 1u) * kExpN + u0];
            const Float4& c11 = expTable[base + static_cast<size_t>(v0 + 1u) * kExpN + (u0 + 1u)];
            const float scale = peak * (1.0f / 0.18f);
            auto bilerp = [&](float a00, float a10, float a01, float a11) noexcept -> float {
                const float a = a00 + fu * (a10 - a00);
                const float b = a01 + fu * (a11 - a01);
                return std::max((a + fv * (b - a)) * scale, 0.0f);
            };
            return {
                bilerp(c00.x, c10.x, c01.x, c11.x),
                bilerp(c00.y, c10.y, c01.y, c11.y),
                bilerp(c00.z, c10.z, c01.z, c11.z)
            };
        };

        // 2. Build 33^3 CPU FilmToReceiver LUT under equal-energy lamp + scanner LED/RP-180 sensitivities
        const auto& recvSens = is_telecine ? telecineSensitivities() : labScanSensitivities();
        const double q0 = 1.0 + static_cast<double>(cb) * (static_cast<double>(mat.callier_q[0]) - 1.0);
        const double q1 = 1.0 + static_cast<double>(cb) * (static_cast<double>(mat.callier_q[1]) - 1.0);
        const double q2 = 1.0 + static_cast<double>(cb) * (static_cast<double>(mat.callier_q[2]) - 1.0);

        std::array<double, 3> midE = {0.0, 0.0, 0.0};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double D = static_cast<double>(mat.base_mask_spectrum[w])
                           + q0 * static_cast<double>(mat.nominal_midgrey_d[0]) * static_cast<double>(mat.unit_dyes[0][w])
                           + q1 * static_cast<double>(mat.nominal_midgrey_d[1]) * static_cast<double>(mat.unit_dyes[1][w])
                           + q2 * static_cast<double>(mat.nominal_midgrey_d[2]) * static_cast<double>(mat.unit_dyes[2][w]);
            const double T = std::exp(-D * kLn10);
            for (int c = 0; c < 3; ++c) midE[c] += T * static_cast<double>(recvSens[c][w]);
        }
        const std::array<float, 3> castOffset = is_telecine
            ? std::array<float, 3>{0.0f, 0.0f, 0.0f}
            : computeLabScanReferenceCastOffset(midE, false);
        const std::array<float, 3> negLogMid = {
            static_cast<float>(-std::log10(std::max(midE[0], 1e-12))) + castOffset[0],
            static_cast<float>(-std::log10(std::max(midE[1], 1e-12))) + castOffset[1],
            static_cast<float>(-std::log10(std::max(midE[2], 1e-12))) + castOffset[2]
        };

        std::vector<std::array<float, 3>> recvTable(static_cast<size_t>(kDim) * kDim * kDim);
        // Precompute base transmittance * sens and q*dye*ln10 for fast 33^3 fill
        double baseSens[3][kSpectralBands]{};
        double qDye0[kSpectralBands]{}, qDye1[kSpectralBands]{}, qDye2[kSpectralBands]{};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double tBase = std::exp(-static_cast<double>(mat.base_mask_spectrum[w]) * kLn10);
            for (int c = 0; c < 3; ++c) baseSens[c][w] = tBase * static_cast<double>(recvSens[c][w]);
            qDye0[w] = q0 * static_cast<double>(mat.unit_dyes[0][w]) * kLn10;
            qDye1[w] = q1 * static_cast<double>(mat.unit_dyes[1][w]) * kLn10;
            qDye2[w] = q2 * static_cast<double>(mat.unit_dyes[2][w]) * kLn10;
        }
        // Factor exp(-d0*qDye0 - d1*qDye1 - d2*qDye2) into 1D exponentials per grid index!
        std::vector<double> exp0(kDim * kSpectralBands), exp1(kDim * kSpectralBands), exp2(kDim * kSpectralBands);
        for (uint32_t i = 0; i < kDim; ++i) {
            const double d0 = static_cast<double>(i) * invDim1 * static_cast<double>(mat.nominal_dmax[0]);
            const double d1 = static_cast<double>(i) * invDim1 * static_cast<double>(mat.nominal_dmax[1]);
            const double d2 = static_cast<double>(i) * invDim1 * static_cast<double>(mat.nominal_dmax[2]);
            for (size_t w = 0; w < kSpectralBands; ++w) {
                exp0[i * kSpectralBands + w] = std::exp(-d0 * qDye0[w]);
                exp1[i * kSpectralBands + w] = std::exp(-d1 * qDye1[w]);
                exp2[i * kSpectralBands + w] = std::exp(-d2 * qDye2[w]);
            }
        }
        for (uint32_t iz = 0; iz < kDim; ++iz) {
            const double* e2 = &exp2[iz * kSpectralBands];
            for (uint32_t iy = 0; iy < kDim; ++iy) {
                const double* e1 = &exp1[iy * kSpectralBands];
                double e12[kSpectralBands];
                for (size_t w = 0; w < kSpectralBands; ++w) e12[w] = e1[w] * e2[w];
                for (uint32_t ix = 0; ix < kDim; ++ix) {
                    const double* e0 = &exp0[ix * kSpectralBands];
                    double s0 = 0.0, s1 = 0.0, s2 = 0.0;
                    for (size_t w = 0; w < kSpectralBands; ++w) {
                        const double t = e0[w] * e12[w];
                        s0 += t * baseSens[0][w];
                        s1 += t * baseSens[1][w];
                        s2 += t * baseSens[2][w];
                    }
                    recvTable[(static_cast<size_t>(iz) * kDim + iy) * kDim + ix] = {
                        static_cast<float>(std::log10(std::max(s0, 1e-12))) + negLogMid[0],
                        static_cast<float>(std::log10(std::max(s1, 1e-12))) + negLogMid[1],
                        static_cast<float>(std::log10(std::max(s2, 1e-12))) + negLogMid[2]
                    };
                }
            }
        }

        auto sampleRecvTable = [&](const std::array<float, 3>& u) noexcept -> std::array<float, 3> {
            const float qx = std::clamp(u[0], 0.0f, 1.0f) * static_cast<float>(kDim - 1u);
            const float qy = std::clamp(u[1], 0.0f, 1.0f) * static_cast<float>(kDim - 1u);
            const float qz = std::clamp(u[2], 0.0f, 1.0f) * static_cast<float>(kDim - 1u);
            const uint32_t x0 = std::min(static_cast<uint32_t>(qx), kDim - 2u);
            const uint32_t y0 = std::min(static_cast<uint32_t>(qy), kDim - 2u);
            const uint32_t z0 = std::min(static_cast<uint32_t>(qz), kDim - 2u);
            const float fx = qx - static_cast<float>(x0);
            const float fy = qy - static_cast<float>(y0);
            const float fz = qz - static_cast<float>(z0);
            auto at = [&](uint32_t x, uint32_t y, uint32_t z) -> const std::array<float, 3>& {
                return recvTable[(static_cast<size_t>(z) * kDim + y) * kDim + x];
            };
            const auto& c000 = at(x0, y0, z0);     const auto& c100 = at(x0 + 1, y0, z0);
            const auto& c010 = at(x0, y0 + 1, z0); const auto& c110 = at(x0 + 1, y0 + 1, z0);
            const auto& c001 = at(x0, y0, z0 + 1); const auto& c101 = at(x0 + 1, y0, z0 + 1);
            const auto& c011 = at(x0, y0 + 1, z0 + 1); const auto& c111 = at(x0 + 1, y0 + 1, z0 + 1);
            std::array<float, 3> out{};
            for (int c = 0; c < 3; ++c) {
                const float x00 = c000[c] + fx * (c100[c] - c000[c]);
                const float x10 = c010[c] + fx * (c110[c] - c010[c]);
                const float x01 = c001[c] + fx * (c101[c] - c001[c]);
                const float x11 = c011[c] + fx * (c111[c] - c011[c]);
                const float y0v = x00 + fy * (x10 - x00);
                const float y1v = x01 + fy * (x11 - x01);
                out[c] = y0v + fz * (y1v - y0v);
            }
            return out;
        };

        const float midpoint = is_telecine ? telecineCurveMidpoint() : labScanCurveMidpoint();
        const float invRange = 1.0f / range;
        const std::array<float, 3> tcSlopeBalance = is_telecine
            ? computeTelecineSlopeBalance(mat, &stock, cb)
            : std::array<float, 3>{1.0f, 1.0f, 1.0f};
        const std::array<float, 3> invFilmDMax = {
            1.0f / std::max(mat.nominal_dmax[0], 1e-4f),
            1.0f / std::max(mat.nominal_dmax[1], 1e-4f),
            1.0f / std::max(mat.nominal_dmax[2], 1e-4f)
        };

        auto evalResponseAP0 = [&](const std::array<float, 3>& ap0) noexcept -> std::array<float, 3> {
            const auto rec = sampleExposureAP0(ap0);
            const std::array<float, 3> act = {
                std::clamp(stock.hd_curves[0].evaluate(std::log10(std::max(rec[0], 1e-6f))) * invFilmDMax[0], 0.0f, 1.0f),
                std::clamp(stock.hd_curves[1].evaluate(std::log10(std::max(rec[1], 1e-6f))) * invFilmDMax[1], 0.0f, 1.0f),
                std::clamp(stock.hd_curves[2].evaluate(std::log10(std::max(rec[2], 1e-6f))) * invFilmDMax[2], 0.0f, 1.0f)
            };
            const auto r = sampleRecvTable(act);
            if (is_telecine) {
                return {
                    evalTelecineCurveNetDensity(midpoint + tcSlopeBalance[0] * r[0]) * invRange,
                    evalTelecineCurveNetDensity(midpoint + tcSlopeBalance[1] * r[1]) * invRange,
                    evalTelecineCurveNetDensity(midpoint + tcSlopeBalance[2] * r[2]) * invRange
                };
            }
            return {
                evalLabScanCurveNetDensity(midpoint + r[0]) * invRange,
                evalLabScanCurveNetDensity(midpoint + r[1]) * invRange,
                evalLabScanCurveNetDensity(midpoint + r[2]) * invRange
            };
        };

        auto evalResponseRec2020 = [&](const std::array<float, 3>& r20) noexcept -> std::array<float, 3> {
            const auto ap0d = rec2020ToAP0D65({r20[0], r20[1], r20[2]});
            return evalResponseAP0({static_cast<float>(ap0d[0]), static_cast<float>(ap0d[1]), static_cast<float>(ap0d[2])});
        };

        constexpr float kP3Wr = 0.228974564f, kP3Wg = 0.691738522f, kP3Wb = 0.079286914f;
        auto p3Luma = [](const std::array<float, 3>& v) noexcept -> float {
            return kP3Wr * v[0] + kP3Wg * v[1] + kP3Wb * v[2];
        };

        // Measure actual no-light black floor from the film's finite D-min base response
        // for both Lab Scan and Telecine.
        const auto blk = evalResponseAP0({0.0f, 0.0f, 0.0f});
        const float shadowFloor = p3Luma({
            std::pow(10.0f, -blk[0] * range),
            std::pow(10.0f, -blk[1] * range),
            std::pow(10.0f, -blk[2] * range)
        });

        struct GreyAxisPt {
            float log_luma;
            std::array<float, 3> share;
        };
        std::vector<GreyAxisPt> greyAxis;
        const int maxStopIdx = is_telecine ? 72 : 48; // up to +9 EV for telecine highlight headroom
        greyAxis.reserve(static_cast<size_t>(maxStopIdx + 161));
        for (int s = -160; s <= maxStopIdx; ++s) {
            const float stops = static_cast<float>(s) * 0.125f;
            const float lvlIn = 0.18f * std::exp2(stops);
            const auto read = evalResponseAP0({lvlIn, lvlIn, lvlIn});
            const std::array<float, 3> raw = {
                std::pow(10.0f, -read[0] * range),
                std::pow(10.0f, -read[1] * range),
                std::pow(10.0f, -read[2] * range)
            };
            const float lvl = std::max(p3Luma(raw), 1e-12f);
            greyAxis.push_back({std::log(lvl), {raw[0] / lvl, raw[1] / lvl, raw[2] / lvl}});
        }
        std::sort(greyAxis.begin(), greyAxis.end(), [](const GreyAxisPt& a, const GreyAxisPt& b) {
            return a.log_luma < b.log_luma;
        });

        auto greyShare = [&](float lum) noexcept -> std::array<float, 3> {
            const float x = std::log(std::max(lum, 1e-12f));
            if (x <= greyAxis.front().log_luma) return greyAxis.front().share;
            if (x >= greyAxis.back().log_luma)  return greyAxis.back().share;
            size_t lo = 0, hi = greyAxis.size() - 1;
            while (hi - lo > 1) {
                const size_t mid = (lo + hi) >> 1;
                if (greyAxis[mid].log_luma <= x) lo = mid;
                else hi = mid;
            }
            const auto& a = greyAxis[lo];
            const auto& b = greyAxis[hi];
            const float t = (x - a.log_luma) / std::max(b.log_luma - a.log_luma, 1e-9f);
            return {
                a.share[0] + t * (b.share[0] - a.share[0]),
                a.share[1] + t * (b.share[1] - a.share[1]),
                a.share[2] + t * (b.share[2] - a.share[2])
            };
        };

        const float solveHigh = is_telecine ? std::log(16.0f) : 0.0f; // +6.5 EV film shoulder headroom for telecine highlights
        auto solveInverse = [&](const std::array<float, 3>& target,
                                const std::array<float, 3>& initial) noexcept -> std::array<float, 3> {
            constexpr float kFloor = 1e-6f;
            const float low = std::log(kFloor);
            constexpr float kWeight = 0.005f * 0.005f;
            auto bounded = [&](const std::array<float, 3>& x) noexcept -> std::array<float, 3> {
                return {std::clamp(x[0], low, solveHigh), std::clamp(x[1], low, solveHigh), std::clamp(x[2], low, solveHigh)};
            };
            auto evalX = [&](const std::array<float, 3>& x) noexcept -> std::array<float, 3> {
                return evalResponseRec2020({std::exp(x[0]), std::exp(x[1]), std::exp(x[2])});
            };
            auto costFn = [&](const std::array<float, 3>& x, const std::array<float, 3>& res) noexcept -> float {
                const float mean = (x[0] + x[1] + x[2]) * (1.0f / 3.0f);
                const float c0 = x[0] - mean, c1 = x[1] - mean, c2 = x[2] - mean;
                return (res[0] * res[0] + res[1] * res[1] + res[2] * res[2])
                     + kWeight * (c0 * c0 + c1 * c1 + c2 * c2);
            };
            auto choleskySolve = [](const double A_in[3][3], const double b_in[3], double out[3]) noexcept -> bool {
                double L[3][3] = {};
                for (int j = 0; j < 3; ++j) {
                    double diag = A_in[j][j];
                    for (int k = 0; k < j; ++k) diag -= L[j][k] * L[j][k];
                    if (diag <= 0.0) return false;
                    L[j][j] = std::sqrt(diag);
                    for (int i = j + 1; i < 3; ++i) {
                        double val = A_in[i][j];
                        for (int k = 0; k < j; ++k) val -= L[i][k] * L[j][k];
                        L[i][j] = val / L[j][j];
                    }
                }
                double y[3] = {};
                for (int i = 0; i < 3; ++i) {
                    double val = b_in[i];
                    for (int k = 0; k < i; ++k) val -= L[i][k] * y[k];
                    y[i] = val / L[i][i];
                }
                for (int i = 2; i >= 0; --i) {
                    double val = y[i];
                    for (int k = i + 1; k < 3; ++k) val -= L[k][i] * out[k];
                    out[i] = val / L[i][i];
                }
                return true;
            };

            std::array<float, 3> x = bounded({
                std::log(std::max(initial[0], kFloor)),
                std::log(std::max(initial[1], kFloor)),
                std::log(std::max(initial[2], kFloor))
            });
            auto fx = evalX(x);
            std::array<float, 3> residual = {fx[0] - target[0], fx[1] - target[1], fx[2] - target[2]};
            float current = costFn(x, residual);

            for (int iter = 0; iter < 24; ++iter) {
                constexpr float kEps = 0.01f;
                float cols[3][3];
                for (int ch = 0; ch < 3; ++ch) {
                    auto below = x, above = x;
                    below[ch] = std::max(x[ch] - kEps, low);
                    above[ch] = std::min(x[ch] + kEps, solveHigh);
                    const float invSpan = 1.0f / std::max(above[ch] - below[ch], 1e-6f);
                    const auto fa = evalX(above);
                    const auto fb = evalX(below);
                    cols[ch][0] = (fa[0] - fb[0]) * invSpan;
                    cols[ch][1] = (fa[1] - fb[1]) * invSpan;
                    cols[ch][2] = (fa[2] - fb[2]) * invSpan;
                }
                const float mean = (x[0] + x[1] + x[2]) * (1.0f / 3.0f);
                double grad[3];
                double norm[3][3];
                for (int r = 0; r < 3; ++r) {
                    grad[r] = static_cast<double>(cols[r][0] * residual[0] + cols[r][1] * residual[1] + cols[r][2] * residual[2])
                            + static_cast<double>(kWeight) * static_cast<double>(x[r] - mean);
                    for (int c = 0; c < 3; ++c) {
                        double v = static_cast<double>(cols[r][0] * cols[c][0] + cols[r][1] * cols[c][1] + cols[r][2] * cols[c][2]);
                        v += static_cast<double>(kWeight) * ((r == c ? 1.0 : 0.0) - (1.0 / 3.0));
                        if (r == c) v += 1e-8;
                        norm[r][c] = v;
                    }
                }
                double deltaD[3];
                if (!choleskySolve(norm, grad, deltaD)) break;
                const float delta[3] = {static_cast<float>(deltaD[0]), static_cast<float>(deltaD[1]), static_cast<float>(deltaD[2])};
                float step = 1.0f;
                bool accepted = false;
                for (int ls = 0; ls < 10; ++ls) {
                    const auto cand = bounded({x[0] - step * delta[0], x[1] - step * delta[1], x[2] - step * delta[2]});
                    const auto cf = evalX(cand);
                    const std::array<float, 3> cr = {cf[0] - target[0], cf[1] - target[1], cf[2] - target[2]};
                    const float cc = costFn(cand, cr);
                    if (cc < current) {
                        x = cand;
                        residual = cr;
                        current = cc;
                        accepted = true;
                        break;
                    }
                    step *= 0.5f;
                }
                const float dNorm = std::sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]);
                if (!accepted || step * dNorm < 1e-5f) break;
            }
            return {std::exp(x[0]), std::exp(x[1]), std::exp(x[2])};
        };

        auto evalSliceRange = [&](uint32_t zBegin, uint32_t zEnd) {
            constexpr float kLabBalanceFloor = 0.045f;
            for (uint32_t iz = zBegin; iz < zEnd; ++iz) {
                for (uint32_t iy = 0; iy < kDim; ++iy) {
                    for (uint32_t ix = 0; ix < kDim; ++ix) {
                        const std::array<float, 3> act = {
                            static_cast<float>(ix) * invDim1,
                            static_cast<float>(iy) * invDim1,
                            static_cast<float>(iz) * invDim1
                        };
                        const std::array<float, 3> d = {act[0] * range, act[1] * range, act[2] * range};
                        const std::array<float, 3> uncal = {
                            std::pow(10.0f, -d[0]), std::pow(10.0f, -d[1]), std::pow(10.0f, -d[2])
                        };
                        auto init = linearDisplayP3ToRec2020(uncal);
                        init = {std::clamp(init[0], 0.0f, 1.0f), std::clamp(init[1], 0.0f, 1.0f), std::clamp(init[2], 0.0f, 1.0f)};
                        const auto scene = solveInverse(act, init);
                        auto cal = linearRec2020ToDisplayP3(scene);

                        if (!is_telecine) {
                            // Lab Scan retains its fixed-profile stock neutral cast above the toe floor.
                            // Telecine is subcarrier-balanced (TAF grey scale / Hunt §23.12) so neutrals
                            // track clean D65 from lift through gamma to gain without raw-curve crossover.
                            const float sceneLum = std::clamp(p3Luma(cal), kLabBalanceFloor, 1.0f);
                            const auto neutA = evalResponseAP0({sceneLum, sceneLum, sceneLum});
                            const std::array<float, 3> neutR = {
                                std::pow(10.0f, -neutA[0] * range),
                                std::pow(10.0f, -neutA[1] * range),
                                std::pow(10.0f, -neutA[2] * range)
                            };
                            const float invNeutY = 1.0f / std::max(p3Luma(neutR), 1e-6f);
                            for (int c = 0; c < 3; ++c) cal[c] *= neutR[c] * invNeutY;
                        }

                        const float recLum = p3Luma(cal);
                        std::array<float, 3> outP3{};
                        if (recLum <= 1e-6f) {
                            const float uy = p3Luma(uncal);
                            outP3 = {uy, uy, uy};
                        } else {
                            const float outLum = p3Luma(uncal);
                            const float gain = outLum / recLum;
                            for (int c = 0; c < 3; ++c) cal[c] *= gain;

                            const float above = std::log2(std::max(outLum, 1e-12f) / std::max(shadowFloor, 1e-12f));
                            const float shOnset = is_telecine ? 0.35f : 0.5f;
                            const float shFade  = is_telecine ? 2.2f  : 3.0f;
                            const float flFade  = is_telecine ? 0.35f : 0.25f;
                            const float sh = std::clamp(1.0f - (above - shOnset) / shFade, 0.0f, 1.0f);
                            const float hold = sh * sh * (3.0f - 2.0f * sh);
                            const auto gs = greyShare(outLum);
                            std::array<float, 3> read = {
                                uncal[0] / std::max(gs[0], 1e-12f),
                                uncal[1] / std::max(gs[1], 1e-12f),
                                uncal[2] / std::max(gs[2], 1e-12f)
                            };
                            const float rGain = outLum / std::max(p3Luma(read), 1e-12f);
                            for (int c = 0; c < 3; ++c) read[c] *= rGain;
                            const float wAbove = std::clamp(above / flFade, 0.0f, 1.0f);
                            float totalHold = hold;
                            if (is_telecine) {
                                // Symmetric highlight-knee stabilization: above diffuse white (~+2.7 EV),
                                // where the negative shoulder and telecine knee flatten the 3D Jacobian
                                // and grid corners approach the unreachable act == 0 boundary plane,
                                // blend smoothly from the 3D inverse toward the neutral-referenced raw read.
                                const float uncalPeak = std::max({uncal[0], uncal[1], uncal[2]});
                                const float hiT = std::clamp((uncalPeak - 0.68f) / (0.94f - 0.68f), 0.0f, 1.0f);
                                const float hiHold = hiT * hiT * (3.0f - 2.0f * hiT);
                                totalHold = std::max(hold, hiHold);
                            }
                            std::array<float, 3> scanned{};
                            for (int c = 0; c < 3; ++c) {
                                const float held = outLum + wAbove * (read[c] - outLum);
                                scanned[c] = cal[c] + totalHold * (held - cal[c]);
                            }

                            if (!is_telecine) {
                                float scannedLum = outLum;
                                if (look > 0.0f) {
                                    scanned = applyLabScanFinish(scanned, look, true, shadowFloor);
                                    scannedLum = p3Luma(scanned);
                                }
                                outP3 = compressedToDisplayGamut(scanned, scannedLum, 0.9f);
                            } else {
                                // Smooth Rec.709 broadcast video gamut & highlight-knee compression:
                                // keeps all three linear Rec.709 channels strictly inside (0, 1)
                                // without hard channel clipping or abrupt highlight desaturation cliffs.
                                auto rec709 = linearDisplayP3ToSRGB(scanned);
                                rec709 = compressedToDisplayGamut(rec709, outLum, 0.84f);
                                outP3 = linearSRGBToDisplayP3(rec709);
                            }
                        }

                        const auto r2020 = linearDisplayP3ToRec2020(outP3);
                        table[(static_cast<size_t>(iz) * kDim + iy) * kDim + ix] = {r2020[0], r2020[1], r2020[2], 1.0f};
                    }
                }
            }
        };

#if defined(__EMSCRIPTEN__)
        evalSliceRange(0, kDim);
#else
        const unsigned hw = std::thread::hardware_concurrency();
        const uint32_t nThreads = std::clamp(hw > 0 ? hw : 4u, 1u, kDim);
        if (nThreads <= 1u) {
            evalSliceRange(0, kDim);
        } else {
            std::vector<std::thread> workers;
            workers.reserve(nThreads - 1u);
            for (uint32_t t = 0; t < nThreads; ++t) {
                const uint32_t z0 = (t * kDim) / nThreads;
                const uint32_t z1 = ((t + 1u) * kDim) / nThreads;
                if (t + 1u < nThreads) {
                    workers.emplace_back(evalSliceRange, z0, z1);
                } else {
                    evalSliceRange(z0, z1);
                }
            }
            for (auto& th : workers) th.join();
        }
#endif
    }

    const uint64_t lutBytes = static_cast<uint64_t>(table.size()) * sizeof(Float4);
    TextureDesc td{};
    td.width  = kDim;
    td.height = kDim;
    td.depth  = kDim;
    td.dim    = TextureDim::Tex3D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = is_telecine ? "ScanCalibLUT_Telecine_33" : "ScanCalibLUT_LabScan_33";
    auto tex = device_.createTexture(td);
    if (!tex.valid()) return {};

    auto stageBuf = device_.createBuffer({lutBytes, BufferUsage::CopySrc | BufferUsage::CopyDst, "ScanCalibStage"});
    bool ok = false;
    if (stageBuf.valid()) {
        device_.uploadBuffer(stageBuf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(table.data()), lutBytes));
        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            enc.copyBufferToTexture3D(stageBuf, 0, kDim * sizeof(Float4), kDim * kDim * sizeof(Float4),
                                      tex, kDim, kDim, kDim);
        }, out_build_stats);
        device_.destroyBuffer(stageBuf);
    }
    if (!ok) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

std::array<float, 3> SpectralLUTCache::computeSilverReceiverAttenuation(const FilmMaterial& mat,
                                                                        const std::array<Spectrum81, 3>& recv_sens,
                                                                        const Spectrum81& lamp,
                                                                        float callier_blend) noexcept
{
    if (mat.layout != DensityLayout::ColorCMY_Silver) return {0.0f, 0.0f, 0.0f};
    double qAg = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[3] - 1.0);
    std::array<float, 3> out{0.0f, 0.0f, 0.0f};
    for (int c = 0; c < 3; ++c) {
        double e0 = 0.0, e1 = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D0 = mat.base_mask_spectrum[w]
                      + mat.nominal_midgrey_d[0] * mat.unit_dyes[0][w]
                      + mat.nominal_midgrey_d[1] * mat.unit_dyes[1][w]
                      + mat.nominal_midgrey_d[2] * mat.unit_dyes[2][w];
            double wt = static_cast<double>(lamp[w]) * static_cast<double>(recv_sens[c][w]);
            e0 += wt * std::exp(-D0 * kLn10);
            e1 += wt * std::exp(-(D0 + qAg * mat.unit_dyes[3][w]) * kLn10);
        }
        out[c] = static_cast<float>(std::log10(std::max(e0, 1e-30)) - std::log10(std::max(e1, 1e-30)));
    }
    return out;
}

std::array<float, 3> SpectralLUTCache::computeSilverXYZAttenuation(const FilmMaterial& mat,
                                                                   const Spectrum81& viewing_lamp,
                                                                   float callier_blend) noexcept
{
    const std::array<Spectrum81, 3> cmfs = {cieXBar(), cieYBar(), cieZBar()};
    return computeSilverReceiverAttenuation(mat, cmfs, viewing_lamp, callier_blend);
}

std::array<float, 3> SpectralLUTCache::computeTelecineSlopeBalance(const FilmMaterial& mat,
                                                                   const ResolvedFilmStock* opt_stock,
                                                                   float callier_blend) noexcept
{
    if (mat.polarity != FilmPolarity::Negative ||
        mat.layout == DensityLayout::MonoSilver ||
        !opt_stock ||
        opt_stock->hd_curves[0].log_h.empty() ||
        opt_stock->hd_curves[1].log_h.empty() ||
        opt_stock->hd_curves[2].log_h.empty()) {
        return {1.0f, 1.0f, 1.0f};
    }

    const auto& sens = telecineSensitivities();
    const double cb = std::clamp(static_cast<double>(callier_blend), 0.0, 1.0);
    const double q[3] = {
        1.0 + cb * (static_cast<double>(mat.callier_q[0]) - 1.0),
        1.0 + cb * (static_cast<double>(mat.callier_q[1]) - 1.0),
        1.0 + cb * (static_cast<double>(mat.callier_q[2]) - 1.0)
    };

    auto evalE = [&](const std::array<double, 3>& d) noexcept -> std::array<double, 3> {
        std::array<double, 3> e = {0.0, 0.0, 0.0};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double D = static_cast<double>(mat.base_mask_spectrum[w])
                           + q[0] * d[0] * static_cast<double>(mat.unit_dyes[0][w])
                           + q[1] * d[1] * static_cast<double>(mat.unit_dyes[1][w])
                           + q[2] * d[2] * static_cast<double>(mat.unit_dyes[2][w]);
            const double t = std::exp(-D * kLn10);
            e[0] += t * static_cast<double>(sens[0][w]);
            e[1] += t * static_cast<double>(sens[1][w]);
            e[2] += t * static_cast<double>(sens[2][w]);
        }
        return e;
    };

    const auto midE = evalE({
        static_cast<double>(mat.nominal_midgrey_d[0]),
        static_cast<double>(mat.nominal_midgrey_d[1]),
        static_cast<double>(mat.nominal_midgrey_d[2])
    });

    constexpr double kStops[8] = {-2.0, -1.5, -1.0, -0.5, 0.5, 1.0, 1.5, 2.0};
    constexpr double kLog10Of2 = 0.30102999566398119521;
    std::array<double, 3> sumNegRX = {0.0, 0.0, 0.0};
    double sumXX = 0.0;
    for (double s : kStops) {
        const double x = s * kLog10Of2;
        const float xf = static_cast<float>(x);
        const std::array<double, 3> d = {
            std::max(static_cast<double>(opt_stock->hd_curves[0].evaluate(xf)), 0.0),
            std::max(static_cast<double>(opt_stock->hd_curves[1].evaluate(xf)), 0.0),
            std::max(static_cast<double>(opt_stock->hd_curves[2].evaluate(xf)), 0.0)
        };
        const auto e = evalE(d);
        for (int c = 0; c < 3; ++c) {
            const double r = std::log10(std::max(e[c], 1e-12) / std::max(midE[c], 1e-12));
            sumNegRX[c] += (-r) * x;
        }
        sumXX += x * x;
    }

    if (sumXX <= 1e-12) return {1.0f, 1.0f, 1.0f};
    const double s0 = std::max(sumNegRX[0] / sumXX, 1e-4);
    const double s1 = std::max(sumNegRX[1] / sumXX, 1e-4);
    const double s2 = std::max(sumNegRX[2] / sumXX, 1e-4);
    const double target = 0.2126 * s0 + 0.7152 * s1 + 0.0722 * s2;
    return {
        static_cast<float>(std::clamp(target / s0, 0.65, 1.55)),
        static_cast<float>(std::clamp(target / s1, 0.65, 1.55)),
        static_cast<float>(std::clamp(target / s2, 0.65, 1.55))
    };
}

GpuTextureHandle SpectralLUTCache::getOrBuildGamutHullTexture(uint32_t limit_gamut,
                                                              float box_lo,
                                                              float box_hi,
                                                              bool active)
{
    if (!active) {
        constexpr uint64_t kDummyKey = 0x6A407D0000000001ull;
        if (auto hit = lookupLru(kDummyKey); hit.valid()) return hit;
        TextureDesc td{};
        td.width  = 1;
        td.height = 1;
        td.depth  = 1;
        td.dim    = TextureDim::Tex2D;
        td.format = PixelFormat::RGBA32Float;
        td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
        td.debug_label = "GamutHullDummy1x1";
        auto tex = device_.createTexture(td);
        if (!tex.valid()) return {};
        const Float4 zero{0.0f, 0.5f, 0.0f, 0.0f};
        if (!device_.uploadTexture2D(tex, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&zero), sizeof(zero)), sizeof(zero))) {
            device_.destroyTexture(tex);
            return {};
        }
        insertLru(kDummyKey, tex);
        return tex;
    }

    const uint32_t gMode = std::min(limit_gamut, 2u);
    const float lo = std::isfinite(box_lo) ? std::clamp(box_lo, 0.0f, 0.05f) : 0.0020f;
    const float hi = std::isfinite(box_hi) ? std::clamp(box_hi, 0.85f, 1.0f) : 0.990f;
    // Quantize box bounds to 1e-4 so tiny float drift still hits cache
    const uint32_t loQ = static_cast<uint32_t>(std::lround(lo * 10000.0f));
    const uint32_t hiQ = static_cast<uint32_t>(std::lround(hi * 10000.0f));

    uint64_t key = 0x6A407B0100000000ull;
    key = hashPod(gMode, key);
    key = hashPod(loQ, key);
    key = hashPod(hiQ, key);
    if (auto hit = lookupLru(key); hit.valid()) return hit;

    constexpr int kW = 256; // Hue bins [0..2pi)
    constexpr int kH = 128; // Non-uniform lightness bins L = (y / (kH - 1))^1.5 (high shadow precision!)

    auto oklabToTargetRGB = [gMode](double L, double a, double b) noexcept -> std::array<double, 3> {
        const double l_ = L + 0.3963377774 * a + 0.2158037573 * b;
        const double m_ = L - 0.1055613458 * a - 0.0638541728 * b;
        const double s_ = L - 0.0894841775 * a - 1.2914855480 * b;
        const double l = l_ * l_ * l_;
        const double m = m_ * m_ * m_;
        const double s = s_ * s_ * s_;
        const double X =  1.2270138511 * l - 0.5577999807 * m + 0.2812561490 * s;
        const double Y = -0.0405801784 * l + 1.1122568696 * m - 0.0716766787 * s;
        const double Z = -0.0763812845 * l - 0.4214819784 * m + 1.5861632204 * s;
        if (gMode == 0u) {
            return {
                 3.2409699419 * X - 1.5373831776 * Y - 0.4986107603 * Z,
                -0.9692436363 * X + 1.8759675015 * Y + 0.0415550574 * Z,
                 0.0556300797 * X - 0.2039769589 * Y + 1.0569715142 * Z
            };
        }
        if (gMode == 1u) {
            return {
                 2.4934969119 * X - 0.9313836179 * Y - 0.4027107845 * Z,
                -0.8294889696 * X + 1.7626640603 * Y + 0.0236246858 * Z,
                 0.0358458302 * X - 0.0761723893 * Y + 0.9568845240 * Z
            };
        }
        return {
             1.7166511880 * X - 0.3556707838 * Y - 0.2533662814 * Z,
            -0.6666843518 * X + 1.6164812366 * Y + 0.0157685458 * Z,
             0.0176398574 * X - 0.0427706133 * Y + 0.9421031212 * Z
        };
    };

    const double dLo = static_cast<double>(lo);
    const double dHi = static_cast<double>(hi);
    auto insideBox = [dLo, dHi](const std::array<double, 3>& rgb) noexcept -> bool {
        return rgb[0] >= dLo && rgb[1] >= dLo && rgb[2] >= dLo &&
               rgb[0] <= dHi && rgb[1] <= dHi && rgb[2] <= dHi;
    };

    std::vector<float> rawC(kW * kH, 0.0f);
    std::vector<float> cuspL(kW, 0.6f);
    constexpr double kTwoPi = 6.28318530717958647692;

    for (int x = 0; x < kW; ++x) {
        const double angle = (static_cast<double>(x) / static_cast<double>(kW)) * kTwoPi;
        const double cosH = std::cos(angle);
        const double sinH = std::sin(angle);
        double bestC = -1.0;
        double bestL = 0.6;

        for (int y = 0; y < kH; ++y) {
            const double v = static_cast<double>(y) / static_cast<double>(kH - 1);
            const double L = std::pow(v, 1.5);
            if (!insideBox(oklabToTargetRGB(L, 0.0, 0.0))) {
                rawC[y * kW + x] = 0.0f;
                continue;
            }
            // Dense coarse march (step 0.004 up to 0.50) to find exact FIRST exit even if cubic re-enters!
            constexpr double kStep = 0.004;
            constexpr double kMaxC = 0.50;
            double cPrev = 0.0;
            double cCurr = kStep;
            bool exited = false;
            while (cCurr <= kMaxC) {
                if (!insideBox(oklabToTargetRGB(L, cCurr * cosH, cCurr * sinH))) {
                    exited = true;
                    break;
                }
                cPrev = cCurr;
                cCurr += kStep;
            }
            double cLo = cPrev;
            double cHi = exited ? cCurr : kMaxC;
            for (int it = 0; it < 12; ++it) {
                const double mid = 0.5 * (cLo + cHi);
                if (insideBox(oklabToTargetRGB(L, mid * cosH, mid * sinH))) {
                    cLo = mid;
                } else {
                    cHi = mid;
                }
            }
            rawC[y * kW + x] = static_cast<float>(cLo);
            if (cLo > bestC) {
                bestC = cLo;
                bestL = L;
            }
        }
        cuspL[x] = static_cast<float>(bestL);
    }

    // Separable 3x3 min-filter (periodic in H, clamped in L) so manual bilinear .Load NEVER overestimates!
    // Separating the horizontal wrap edges from the interior also avoids an Apple Clang 21 -O3
    // LoopVectorize miscompilation on `(x + dx + kW) & (kW - 1)` that emitted contiguous OOB vector loads.
    std::vector<float> minX(kW * kH, 0.0f);
    for (int y = 0; y < kH; ++y) {
        const float* row = &rawC[y * kW];
        float* dst = &minX[y * kW];
        dst[0] = std::min(row[kW - 1], std::min(row[0], row[1]));
        for (int x = 1; x < kW - 1; ++x) {
            dst[x] = std::min(row[x - 1], std::min(row[x], row[x + 1]));
        }
        dst[kW - 1] = std::min(row[kW - 2], std::min(row[kW - 1], row[0]));
    }

    std::vector<Float4> texData(kW * kH);
    for (int y = 0; y < kH; ++y) {
        const float* rowPrev = &minX[std::max(y - 1, 0) * kW];
        const float* rowCurr = &minX[y * kW];
        const float* rowNext = &minX[std::min(y + 1, kH - 1) * kW];
        Float4* outRow = &texData[y * kW];
        for (int x = 0; x < kW; ++x) {
            const float m = std::min(rowPrev[x], std::min(rowCurr[x], rowNext[x]));
            outRow[x] = {m, cuspL[x], 0.0f, 0.0f};
        }
    }

    TextureDesc td{};
    td.width  = static_cast<uint32_t>(kW);
    td.height = static_cast<uint32_t>(kH);
    td.depth  = 1;
    td.dim    = TextureDim::Tex2D;
    td.format = PixelFormat::RGBA32Float;
    td.usage  = TextureUsage::Sampled | TextureUsage::CopyDst;
    td.debug_label = (gMode == 0u) ? "GamutHullSRGB_256x128"
                   : (gMode == 1u) ? "GamutHullP3_256x128"
                                   : "GamutHullRec2020_256x128";
    auto tex = device_.createTexture(td);
    if (!tex.valid()) return {};

    const uint32_t rowBytes = static_cast<uint32_t>(kW) * sizeof(Float4);
    const auto spanBytes = std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(texData.data()),
                                                    texData.size() * sizeof(Float4));
    if (!device_.uploadTexture2D(tex, spanBytes, rowBytes)) {
        device_.destroyTexture(tex);
        return {};
    }
    insertLru(key, tex);
    return tex;
}

} // namespace film::graph
