#include "film/print/optical_print.hpp"
#include "film/assets/spectral.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <optional>
#include <vector>

namespace film::print {

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;
using namespace film::graph;

constexpr double kLn10     = 2.30258509299404568402;
constexpr float  kLog10Of2 = 0.3010299956639812f;

struct alignas(16) PrintExposeParamsGPU {
    uint32_t width = 0, height = 0, lut_dim = 33, pad0 = 0;
    Float4   d_max{};
    Float4   silver_recv_attn{};
    Float4   logh_shift{};
};
static_assert(sizeof(PrintExposeParamsGPU) == 64);

struct alignas(16) PrintExposeMonoVCParamsGPU {
    uint32_t width = 0, height = 0, lut_dim = 33;
    float    d_max_mono = 3.5f;
    Float4   logh_shift{};
};
static_assert(sizeof(PrintExposeMonoVCParamsGPU) == 32);

struct alignas(16) LinearSumParamsGPU {
    uint32_t width = 0, height = 0;
    float    weight_a = 1.0f, weight_b = 1.0f;
};
static_assert(sizeof(LinearSumParamsGPU) == 16);

uint64_t fnv1a(const void* data, size_t n, uint64_t h = 14695981039346656037ull) noexcept {
    const auto* p = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < n; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

template <typename T>
GpuBufferHandle uploadPod(IGpuDevice& dev, const T& pod, const char* label) {
    auto buf = dev.createBuffer({sizeof(T), BufferUsage::Uniform | BufferUsage::CopyDst, label});
    if (!buf.valid()) return {};
    dev.uploadBuffer(buf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&pod), sizeof(T)));
    return buf;
}

Spectrum81 viewingLampForKelvin(float kelvin) noexcept {
    if (kelvin <= 0.0f) return illuminantDaylightNorm(5003.0f); // CIE Daylight D50 default
    if (std::abs(kelvin - 6504.0f) < 5.0f || std::abs(kelvin - 6500.0f) < 5.0f) {
        return illuminantD65Norm();
    }
    return (kelvin >= 4000.0f) ? illuminantDaylightNorm(kelvin) : planckianIlluminantNorm(kelvin);
}

std::vector<Float4> buildCurveTable256(const std::array<SampledCurve1D, 3>& curves,
                                       float& out_min, float& out_max)
{
    out_min = -3.0f;
    out_max =  3.0f;
    if (!curves[0].log_h.empty()) {
        out_min = std::min({curves[0].log_h.front(), curves[1].log_h.front(), curves[2].log_h.front()});
        out_max = std::max({curves[0].log_h.back(),  curves[1].log_h.back(),  curves[2].log_h.back()});
    }
    std::vector<Float4> tbl(256);
    for (int i = 0; i < 256; ++i) {
        float lh = out_min + (out_max - out_min) * (static_cast<float>(i) / 255.0f);
        tbl[i] = {curves[0].evaluate(lh), curves[1].evaluate(lh), curves[2].evaluate(lh), 0.0f};
    }
    return tbl;
}

std::vector<Float4> buildVcCurveTable256(const SampledCurve1D& soft_c,
                                         const SampledCurve1D& hard_c,
                                         float& out_min, float& out_max)
{
    out_min = std::min(soft_c.log_h.front(), hard_c.log_h.front());
    out_max = std::max(soft_c.log_h.back(),  hard_c.log_h.back());
    std::vector<Float4> tbl(256);
    for (int i = 0; i < 256; ++i) {
        float lh = out_min + (out_max - out_min) * (static_cast<float>(i) / 255.0f);
        tbl[i] = {soft_c.evaluate(lh), hard_c.evaluate(lh), 0.0f, 0.0f};
    }
    return tbl;
}

float computeSceneKPerStop(const FilmMaterial& src) noexcept {
    if (src.polarity == FilmPolarity::Positive) {
        const float g = (src.nominal_midtone_gamma > 0.1f)
            ? std::clamp(src.nominal_midtone_gamma, 0.85f, 1.95f) : 1.85f;
        return std::clamp(g * kLog10Of2, 0.25f, 0.58f);
    }
    const float g = (src.nominal_midtone_gamma > 0.1f)
        ? std::clamp(src.nominal_midtone_gamma, 0.45f, 0.95f) : 0.65f;
    return std::clamp(g * kLog10Of2, 0.13f, 0.28f);
}

} // namespace

std::shared_ptr<FilmMaterial> buildReflectionPaperMaterial(const ResolvedReflectionPaper& paper,
                                                           bool include_substrate) {
    auto mat = std::make_shared<FilmMaterial>();
    mat->id       = "paper_" + paper.id;
    mat->polarity = FilmPolarity::Positive;
    mat->layout   = paper.is_monochrome ? DensityLayout::MonoSilver : DensityLayout::ColorCMY;
    const bool useSub = include_substrate || !paper.curves_exclude_base;
    if (useSub) {
        for (size_t w = 0; w < kSpectralBands; ++w) {
            mat->base_mask_spectrum[w] = -std::log10(std::max(paper.substrate_reflectance[w], 1e-6f));
        }
    } else {
        mat->base_mask_spectrum.fill(0.0f);
    }
    for (int c = 0; c < 3; ++c) mat->unit_dyes[c] = paper.unit_dyes[c];
    mat->callier_q = {1.0f, 1.0f, 1.0f, 1.0f};
    if (paper.is_monochrome) {
        float dMaxSum = 0.0f;
        for (const auto& comp : paper.components) {
            if (!comp.curves.empty()) dMaxSum += comp.curves[0].dMax();
        }
        float dm = std::max(dMaxSum, 2.5f);
        mat->nominal_dmax = {dm, dm, dm, dm};
    } else if (!paper.components.empty() && paper.components[0].curves.size() >= 3) {
        for (int c = 0; c < 3; ++c) {
            mat->nominal_dmax[c] = std::max(paper.components[0].curves[c].dMax(), 2.2f);
        }
    }
    uint64_t h = fnv1a(mat->id.data(), mat->id.size());
    h = fnv1a(&mat->layout, sizeof(mat->layout), h);
    h = fnv1a(&paper.curves_exclude_base, sizeof(paper.curves_exclude_base), h);
    h = fnv1a(&useSub, sizeof(useSub), h);
    h = fnv1a(mat->base_mask_spectrum.data(), sizeof(mat->base_mask_spectrum), h);
    h = fnv1a(mat->unit_dyes.data(), sizeof(mat->unit_dyes), h);
    h = fnv1a(mat->nominal_dmax.data(), sizeof(mat->nominal_dmax), h);
    mat->content_hash = h;
    return mat;
}

Spectrum81 resolveTransmissionPrinterLamp(const FilmMaterial& source_mat,
                                          const ResolvedTransmissionPrint& print_stock,
                                          const TransmissionPrintConfig& cfg,
                                          std::array<float, 3>* out_reference_timing_offset)
{
    if (cfg.use_custom_printer_lamp) {
        if (out_reference_timing_offset) {
            *out_reference_timing_offset = computeSourceToPrintTimingOffset(
                source_mat, print_stock, cfg.custom_printer_lamp, cfg.callier_blend);
        }
        return cfg.custom_printer_lamp;
    }
    if (!cfg.use_additive_printer) {
        auto lamp = planckianIlluminantNorm(3200.0f);
        if (out_reference_timing_offset) {
            *out_reference_timing_offset = computeSourceToPrintTimingOffset(
                source_mat, print_stock, lamp, cfg.callier_blend);
        }
        return lamp;
    }

    const std::array<double, 3> beamGain = {
        std::pow(10.0, static_cast<double>(cfg.printer_lights_rgb[0] - 25.0f) * 0.025),
        std::pow(10.0, static_cast<double>(cfg.printer_lights_rgb[1] - 25.0f) * 0.025),
        std::pow(10.0, static_cast<double>(cfg.printer_lights_rgb[2] - 25.0f) * 0.025)
    };
    if (!print_stock.has_lad_aim && !print_stock.is_intermediate) {
        // A silver print states no LAD aim to balance the beams to: its one record is exposed at
        // equal settings, and the timing offset puts the negative's mid-grey at logH = 0.
        if (out_reference_timing_offset) {
            *out_reference_timing_offset = computeSourceToPrintTimingOffset(
                source_mat, print_stock, fixedReleasePrinterLamp({1.0, 1.0, 1.0}), cfg.callier_blend);
        }
        return fixedReleasePrinterLamp(beamGain);
    }

    Spectrum81 mgTrans{};
    const int kMax = (source_mat.layout == DensityLayout::MonoSilver) ? 1 : 3;
    for (size_t w = 0; w < kSpectralBands; ++w) {
        double D = static_cast<double>(source_mat.base_mask_spectrum[w]);
        for (int k = 0; k < kMax; ++k) {
            double qk = 1.0 + std::clamp(cfg.callier_blend, 0.0f, 1.0f) * (source_mat.callier_q[k] - 1.0);
            D += qk * static_cast<double>(source_mat.nominal_midgrey_d[k]) * static_cast<double>(source_mat.unit_dyes[k][w]);
        }
        mgTrans[w] = static_cast<float>(std::exp(-D * kLn10));
    }

    std::array<double, 3> targetRelE = {1.0, 1.0, 1.0};
    if (print_stock.has_lad_aim && print_stock.material) {
        auto invCurve = [&](int c, double targetD) {
            double lo = -1.5, hi = 1.5;
            for (int it = 0; it < 48; ++it) {
                double m = 0.5 * (lo + hi);
                if (print_stock.hd_curves[c].evaluate(static_cast<float>(m)) < targetD) lo = m;
                else hi = m;
            }
            return 0.5 * (lo + hi);
        };
        if (print_stock.curves_are_status_a || print_stock.curves_exclude_base) {
            // The sheet states its sensitivities at a Status A density of 1.0, gross or above minimum.
            const bool sensAboveMin = (print_stock.id.find("eterna") != std::string::npos);
            std::array<double, 3> netLad{}, refNet{};
            for (int c = 0; c < 3; ++c) netLad[c] = static_cast<double>(print_stock.hd_curves[c].evaluate(0.0f));
            const auto statusA = BaseAwareDyeUnmixer::forBasis(
                {print_stock.material->unit_dyes[0], print_stock.material->unit_dyes[1], print_stock.material->unit_dyes[2]},
                Spectrum81{}, IntegralBasis::StatusA);
            if (print_stock.curves_exclude_base) netLad = statusA.forwardNetDensity(netLad);
            for (int c = 0; c < 3; ++c) {
                const double dMin = std::max(static_cast<double>(print_stock.nominal_lad_status_a[c]) - netLad[c], 0.0);
                refNet[c] = sensAboveMin ? 1.0 : std::max(1.0 - dMin, 0.05);
            }
            if (print_stock.curves_exclude_base) refNet = statusA.unmixNetDensity(refNet, false).analytical_net_d;
            for (int c = 0; c < 3; ++c) {
                const double ladLh = 0.0; // ffpack centers release curves at lad_lh
                targetRelE[c] = std::pow(10.0, ladLh - invCurve(c, refNet[c]));
            }
        } else {
            std::array<Spectrum81, 3> dPrint = {
                print_stock.material->unit_dyes[0],
                print_stock.material->unit_dyes[1],
                print_stock.material->unit_dyes[2]
            };
            auto sa = BaseAwareDyeUnmixer::forBasis(dPrint, print_stock.material->base_mask_spectrum, IntegralBasis::StatusA);
            auto refAnal = sa.unmixGrossDensity({1.0, 1.0, 1.0}, false).analytical_net_d;
            for (int c = 0; c < 3; ++c) {
                double ladLh = invCurve(c, print_stock.material->nominal_midgrey_d[c]);
                double refLh = invCurve(c, refAnal[c]);
                targetRelE[c] = std::pow(10.0, ladLh - refLh);
            }
        }
    }
    double untimedPeak = 1.0;
    auto lamp = solveAdditiveReleasePrinterLamp(mgTrans, print_stock.spectral_sensitivities,
                                                targetRelE, beamGain, &untimedPeak);
    if (out_reference_timing_offset) {
        if (print_stock.has_lad_aim && !print_stock.is_intermediate && untimedPeak > 1e-18) {
            for (int c = 0; c < 3; ++c) {
                (*out_reference_timing_offset)[c] = static_cast<float>(
                    -std::log10(std::max(targetRelE[c] / untimedPeak, 1e-12)));
            }
        } else {
            auto untimedLamp = solveAdditiveReleasePrinterLamp(mgTrans, print_stock.spectral_sensitivities, targetRelE);
            *out_reference_timing_offset = computeSourceToPrintTimingOffset(
                source_mat, print_stock, untimedLamp, cfg.callier_blend);
        }
    }
    return lamp;
}

std::array<float, 3> computeSourceToPrintTimingOffset(const FilmMaterial& source_mat,
                                                      const ResolvedTransmissionPrint& print_stock,
                                                      const Spectrum81& printer_lamp,
                                                      float callier_blend) noexcept
{
    std::array<float, 3> off{};
    const int kMax = (source_mat.layout == DensityLayout::MonoSilver) ? 1 : 3;
    for (int c = 0; c < 3; ++c) {
        double e = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D = static_cast<double>(source_mat.base_mask_spectrum[w]);
            for (int k = 0; k < kMax; ++k) {
                double qk = 1.0 + std::clamp(callier_blend, 0.0f, 1.0f) * (source_mat.callier_q[k] - 1.0);
                D += qk * static_cast<double>(source_mat.nominal_midgrey_d[k]) * static_cast<double>(source_mat.unit_dyes[k][w]);
            }
            e += static_cast<double>(printer_lamp[w]) * std::exp(-D * kLn10)
               * static_cast<double>(print_stock.spectral_sensitivities[c][w]);
        }
        off[c] = static_cast<float>(-std::log10(std::max(e, 1e-12)));
    }
    return off;
}

// Compute neutral default timing offset for RA-4 Color Reflection Paper:
// anchors source_mat nominal mid-grey onto achromatic 18% reflectance neutral grey (|a*|, |b*| < 0.2) under view_lamp!
std::array<float, 3> computeSourceToRa4TimingOffset(const FilmMaterial& source_mat,
                                                    const FilmMaterial& paper_mat,
                                                    const std::array<SampledCurve1D, 3>& paper_curves,
                                                    const std::array<Spectrum81, 3>& paper_sens,
                                                    const Spectrum81& enlarger_lamp,
                                                    const Spectrum81& view_lamp,
                                                    float callier_blend,
                                                    bool paper_curves_exclude_base,
                                                    float* out_paper_mid_logh,
                                                    std::array<float, 3>* out_src_mid_log_e,
                                                    std::array<float, 3>* out_target_log_h) noexcept
{
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();
    // Measured reflection papers always solve their visual 18% grey setup once under CIE D50
    // on clean unit reflectance (matching Halide solveReflectionPrintSetup); viewing lamp & surface
    // reflectance remain physical changes rather than re-timing the darkroom enlarger.
    const Spectrum81 setupLamp = paper_curves_exclude_base ? illuminantDaylightNorm(5003.0f) : view_lamp;
    const bool useBaseInSetup  = !paper_curves_exclude_base;
    auto evalPaperXYZ = [&](const std::array<double, 3>& d) {
        double X = 0.0, Y = 0.0, Z = 0.0, Yw = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D = (useBaseInSetup ? static_cast<double>(paper_mat.base_mask_spectrum[w]) : 0.0)
                     + d[0] * paper_mat.unit_dyes[0][w]
                     + d[1] * paper_mat.unit_dyes[1][w]
                     + d[2] * paper_mat.unit_dyes[2][w];
            double R = std::exp(-D * kLn10);
            double L = setupLamp[w];
            X  += L * R * xBar[w];
            Y  += L * R * yBar[w];
            Z  += L * R * zBar[w];
            Yw += L * yBar[w];
        }
        double inv = 1.0 / std::max(Yw, 1e-12);
        return std::array<double, 3>{X * inv, Y * inv, Z * inv};
    };

    // White point of setupLamp (matches Bradford target white in BuildPrintToXYZLUT)
    double Xn = 0.0, Yn = 0.0, Zn = 0.0;
    for (size_t w = 0; w < kSpectralBands; ++w) {
        Xn += setupLamp[w] * xBar[w];
        Yn += setupLamp[w] * yBar[w];
        Zn += setupLamp[w] * zBar[w];
    }
    const double invYn = 1.0 / std::max(Yn, 1e-12);
    // For measured papers, Halide targets pow(10, -0.744) (~0.18030); analytical uses 0.18.
    const double midY = paper_curves_exclude_base ? std::pow(10.0, -0.744) : 0.18;
    const std::array<double, 3> targetXYZ = {midY * Xn * invYn, midY, midY * Zn * invYn};

    // Solve 3x3 Gauss-Newton for paper analytical dye densities yielding achromatic 18% grey under view_lamp
    std::array<double, 3> dPaper = {0.65, 0.65, 0.65};
    for (int it = 0; it < 20; ++it) {
        auto f = evalPaperXYZ(dPaper);
        std::array<double, 3> r = {
            std::log(std::max(f[0], 1e-9)) - std::log(std::max(targetXYZ[0], 1e-9)),
            std::log(std::max(f[1], 1e-9)) - std::log(std::max(targetXYZ[1], 1e-9)),
            std::log(std::max(f[2], 1e-9)) - std::log(std::max(targetXYZ[2], 1e-9))
        };
        if (std::max({std::abs(r[0]), std::abs(r[1]), std::abs(r[2])}) < 1e-7) break;

        double J[3][3] = {};
        const double eps = 1e-4;
        for (int k = 0; k < 3; ++k) {
            auto dp = dPaper;
            dp[k] += eps;
            auto fp = evalPaperXYZ(dp);
            for (int c = 0; c < 3; ++c) {
                J[c][k] = (std::log(std::max(fp[c], 1e-9)) - std::log(std::max(f[c], 1e-9))) / eps;
            }
        }
        // Invert 3x3 Jacobian
        double det = J[0][0] * (J[1][1] * J[2][2] - J[1][2] * J[2][1])
                   - J[0][1] * (J[1][0] * J[2][2] - J[1][2] * J[2][0])
                   + J[0][2] * (J[1][0] * J[2][1] - J[1][1] * J[2][0]);
        if (std::abs(det) < 1e-12) break;
        double inv[3][3] = {
            { (J[1][1]*J[2][2] - J[1][2]*J[2][1])/det, -(J[0][1]*J[2][2] - J[0][2]*J[2][1])/det,  (J[0][1]*J[1][2] - J[0][2]*J[1][1])/det },
            {-(J[1][0]*J[2][2] - J[1][2]*J[2][0])/det,  (J[0][0]*J[2][2] - J[0][2]*J[2][0])/det, -(J[0][0]*J[1][2] - J[0][2]*J[1][0])/det },
            { (J[1][0]*J[2][1] - J[1][1]*J[2][0])/det, -(J[0][0]*J[2][1] - J[0][1]*J[2][0])/det,  (J[0][0]*J[1][1] - J[0][1]*J[1][0])/det }
        };
        for (int k = 0; k < 3; ++k) {
            double step = inv[k][0] * r[0] + inv[k][1] * r[1] + inv[k][2] * r[2];
            dPaper[k] = std::clamp(dPaper[k] - step, 0.05, static_cast<double>(paper_mat.nominal_dmax[k]) - 0.05);
        }
    }

    std::array<float, 3> off{};
    std::array<double, 3> targetLogHVec{0.0, 0.0, 0.0};
    for (int c = 0; c < 3; ++c) {
        // Invert monotonic reflection paper H&D curve (supports both negative-working RA-4 and positive-working Cibachrome!)
        double lo = paper_curves[c].log_h.empty() ? -3.0 : paper_curves[c].log_h.front();
        double hi = paper_curves[c].log_h.empty() ?  3.0 : paper_curves[c].log_h.back();
        bool increasing = paper_curves[c].density.empty() ||
                          paper_curves[c].density.back() >= paper_curves[c].density.front();
        for (int it = 0; it < 48; ++it) {
            double m = 0.5 * (lo + hi);
            bool less = paper_curves[c].evaluate(static_cast<float>(m)) < dPaper[c];
            if (increasing ? less : !less) lo = m;
            else hi = m;
        }
        double targetLogH = 0.5 * (lo + hi);
        targetLogHVec[c] = targetLogH;

        // Compute raw source mid-grey exposure through enlarger_lamp & paper_sens
        double e = 0.0;
        const int kMax = (source_mat.layout == DensityLayout::MonoSilver) ? 1 : 3;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D = static_cast<double>(source_mat.base_mask_spectrum[w]);
            for (int k = 0; k < kMax; ++k) {
                double qk = 1.0 + std::clamp(callier_blend, 0.0f, 1.0f) * (source_mat.callier_q[k] - 1.0);
                D += qk * static_cast<double>(source_mat.nominal_midgrey_d[k]) * static_cast<double>(source_mat.unit_dyes[k][w]);
            }
            e += static_cast<double>(enlarger_lamp[w]) * std::exp(-D * kLn10)
               * static_cast<double>(paper_sens[c][w]);
        }
        double srcLogH = std::log10(std::max(e, 1e-12));
        off[c] = static_cast<float>(targetLogH - srcLogH);
        if (out_src_mid_log_e) (*out_src_mid_log_e)[c] = static_cast<float>(srcLogH);
        if (out_target_log_h)  (*out_target_log_h)[c]  = static_cast<float>(targetLogH);
    }
    if (out_paper_mid_logh) {
        *out_paper_mid_logh = static_cast<float>(
            0.25 * targetLogHVec[0] + 0.65 * targetLogHVec[1] + 0.10 * targetLogHVec[2]);
    }
    return off;
}

std::array<float, 3> computeNeutralPrintingBalance(const FilmMaterial& source_mat,
                                                   const ResolvedFilmStock* opt_stock,
                                                   const FilmMaterial& print_mat,
                                                   const std::array<SampledCurve1D, 3>& print_curves,
                                                   const std::array<Spectrum81, 3>& print_sens,
                                                   const Spectrum81& printer_lamp,
                                                   const Spectrum81& ref_view_lamp,
                                                   const std::array<float, 3>& print_x_mids,
                                                   float callier_blend,
                                                   bool print_curves_are_status_a,
                                                   bool print_curves_exclude_base,
                                                   bool adapt_to_lad_white,
                                                   float print_correction) noexcept
{
    const float pc = std::clamp(print_correction, 0.0f, 1.0f);
    if (pc <= 1e-5f || source_mat.polarity != FilmPolarity::Negative ||
        source_mat.layout == DensityLayout::MonoSilver ||
        print_mat.layout == DensityLayout::MonoSilver) {
        return {1.0f, 1.0f, 1.0f};
    }
    if (print_curves[0].density.size() >= 2 &&
        print_curves[0].density.back() < print_curves[0].density.front()) {
        return {1.0f, 1.0f, 1.0f};
    }

    const double q0 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (source_mat.callier_q[0] - 1.0);
    const double q1 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (source_mat.callier_q[1] - 1.0);
    const double q2 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (source_mat.callier_q[2] - 1.0);

    auto evalSrcE = [&](const std::array<double, 3>& d) -> std::array<double, 3> {
        std::array<double, 3> e{0.0, 0.0, 0.0};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double D = static_cast<double>(source_mat.base_mask_spectrum[w])
                           + q0 * d[0] * static_cast<double>(source_mat.unit_dyes[0][w])
                           + q1 * d[1] * static_cast<double>(source_mat.unit_dyes[1][w])
                           + q2 * d[2] * static_cast<double>(source_mat.unit_dyes[2][w]);
            const double t = static_cast<double>(printer_lamp[w]) * std::exp(-D * kLn10);
            e[0] += t * static_cast<double>(print_sens[0][w]);
            e[1] += t * static_cast<double>(print_sens[1][w]);
            e[2] += t * static_cast<double>(print_sens[2][w]);
        }
        return e;
    };

    const auto midE = evalSrcE({
        static_cast<double>(source_mat.nominal_midgrey_d[0]),
        static_cast<double>(source_mat.nominal_midgrey_d[1]),
        static_cast<double>(source_mat.nominal_midgrey_d[2])
    });

    const bool hasCurves = (opt_stock != nullptr) && !opt_stock->hd_curves[0].log_h.empty();
    std::array<std::array<double, 3>, 41> relatives{};
    for (int i = 0; i < 41; ++i) {
        const double stops = -5.0 + 0.25 * static_cast<double>(i);
        const float lh = static_cast<float>(stops * static_cast<double>(kLog10Of2));
        std::array<double, 3> d{};
        for (int c = 0; c < 3; ++c) {
            if (hasCurves) {
                d[c] = std::max(static_cast<double>(opt_stock->hd_curves[c].evaluate(lh)), 0.0);
            } else {
                d[c] = std::clamp(static_cast<double>(source_mat.nominal_midgrey_d[c]) +
                                  static_cast<double>(source_mat.nominal_midtone_gamma) * static_cast<double>(lh),
                                  0.0, static_cast<double>(source_mat.nominal_dmax[c]));
            }
        }
        const auto e = evalSrcE(d);
        for (int c = 0; c < 3; ++c) {
            relatives[i][c] = std::log10(std::max(e[c], 1e-12) / std::max(midE[c], 1e-12));
        }
    }

    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();

    std::optional<BaseAwareDyeUnmixer> statusA;
    if (print_curves_are_status_a) {
        std::array<Spectrum81, 3> dyes = {print_mat.unit_dyes[0], print_mat.unit_dyes[1], print_mat.unit_dyes[2]};
        Spectrum81 zeroBase{};
        statusA.emplace(BaseAwareDyeUnmixer::forBasis(dyes, zeroBase, IntegralBasis::StatusA));
    }

    auto evalRawXYZ = [&](const std::array<double, 3>& dIn) -> std::array<double, 3> {
        std::array<double, 3> d = statusA ? statusA->unmixNetDensity(dIn, false).analytical_net_d : dIn;
        double X = 0.0, Y = 0.0, Z = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            const double D = (print_curves_exclude_base ? 0.0 : static_cast<double>(print_mat.base_mask_spectrum[w]))
                           + d[0] * static_cast<double>(print_mat.unit_dyes[0][w])
                           + d[1] * static_cast<double>(print_mat.unit_dyes[1][w])
                           + d[2] * static_cast<double>(print_mat.unit_dyes[2][w]);
            const double s = static_cast<double>(ref_view_lamp[w]) * std::exp(-D * kLn10);
            X += s * static_cast<double>(xBar[w]);
            Y += s * static_cast<double>(yBar[w]);
            Z += s * static_cast<double>(zBar[w]);
        }
        return {X, Y, Z};
    };

    std::array<double, 3> srcW = whitePointD65XYZ();
    double normScale = 1.0;
    if (adapt_to_lad_white) {
        auto rawLad = evalRawXYZ({print_mat.nominal_midgrey_d[0], print_mat.nominal_midgrey_d[1], print_mat.nominal_midgrey_d[2]});
        double ny = std::max(rawLad[1], 1e-12);
        srcW = {rawLad[0] / ny, 1.0, rawLad[2] / ny};
        normScale = 1.0 / ny;
    } else {
        double wx = 0.0, wy = 0.0, wz = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            wx += static_cast<double>(ref_view_lamp[w]) * static_cast<double>(xBar[w]);
            wy += static_cast<double>(ref_view_lamp[w]) * static_cast<double>(yBar[w]);
            wz += static_cast<double>(ref_view_lamp[w]) * static_cast<double>(zBar[w]);
        }
        double ny = std::max(wy, 1e-12);
        srcW = {wx / ny, 1.0, wz / ny};
        normScale = 1.0 / ny;
    }

    auto col0 = bradfordAdaptXYZ({1.0, 0.0, 0.0}, srcW, whitePointD65XYZ());
    auto col1 = bradfordAdaptXYZ({0.0, 1.0, 0.0}, srcW, whitePointD65XYZ());
    auto col2 = bradfordAdaptXYZ({0.0, 0.0, 1.0}, srcW, whitePointD65XYZ());
    auto xyzD65ToP3 = [](const std::array<double, 3>& xyz) -> std::array<double, 3> {
        return {
             2.4934969119 * xyz[0] - 0.9313836179 * xyz[1] - 0.4027107845 * xyz[2],
            -0.8294889696 * xyz[0] + 1.7626640603 * xyz[1] + 0.0236246858 * xyz[2],
             0.0358458302 * xyz[0] - 0.0761723893 * xyz[1] + 0.9568845240 * xyz[2]
        };
    };

    auto evalViewedP3 = [&](const std::array<double, 3>& rel, const std::array<double, 3>& scale) -> std::array<double, 3> {
        std::array<double, 3> dPrint{};
        for (int c = 0; c < 3; ++c) {
            const float x = print_x_mids[c] + static_cast<float>(scale[c] * rel[c]);
            dPrint[c] = std::max(static_cast<double>(print_curves[c].evaluate(x)), 0.0);
        }
        const auto raw = evalRawXYZ(dPrint);
        const std::array<double, 3> adapted = {
            (col0[0] * raw[0] + col1[0] * raw[1] + col2[0] * raw[2]) * normScale,
            (col0[1] * raw[0] + col1[1] * raw[1] + col2[1] * raw[2]) * normScale,
            (col0[2] * raw[0] + col1[2] * raw[1] + col2[2] * raw[2]) * normScale
        };
        return xyzD65ToP3(adapted);
    };

    auto cost = [&](const std::array<double, 3>& scale) -> double {
        double total = 0.0;
        for (const auto& rel : relatives) {
            const auto rgb = evalViewedP3(rel, scale);
            const double g  = std::log10(std::max(rgb[1], 1e-6));
            const double dr = std::log10(std::max(rgb[0], 1e-6)) - g;
            const double db = std::log10(std::max(rgb[2], 1e-6)) - g;
            total += dr * dr + db * db;
        }
        return total;
    };

    std::array<double, 3> solved = {1.0, 1.0, 1.0};
    auto minimise = [&](int channel, double centre, double span) {
        auto at = [&](double s) -> double {
            auto trial = solved;
            trial[channel] = s;
            return cost(trial);
        };
        double bestScale = centre;
        double bestCost  = 1e30;
        const double loSweep = std::max(centre - span, 0.2);
        const double hiSweep = centre + span;
        for (double s = loSweep; s <= hiSweep + 1e-9; s += 0.01) {
            const double c = at(s);
            if (c < bestCost) { bestCost = c; bestScale = s; }
        }
        double lo = std::max(bestScale - 0.01, 0.2);
        double hi = bestScale + 0.01;
        constexpr double kPhi = 0.6180339887498949;
        double c1 = hi - kPhi * (hi - lo);
        double c2 = lo + kPhi * (hi - lo);
        double f1 = at(c1);
        double f2 = at(c2);
        for (int it = 0; it < 48; ++it) {
            if (f1 < f2) {
                hi = c2; c2 = c1; f2 = f1;
                c1 = hi - kPhi * (hi - lo);
                f1 = at(c1);
            } else {
                lo = c1; c1 = c2; f1 = f2;
                c2 = lo + kPhi * (hi - lo);
                f2 = at(c2);
            }
        }
        solved[channel] = 0.5 * (lo + hi);
    };

    minimise(0, 1.0, 0.6);
    minimise(2, 1.0, 0.6);
    for (int pass = 0; pass < 2; ++pass) {
        minimise(0, solved[0], 0.1);
        minimise(2, solved[2], 0.1);
    }

    return {
        static_cast<float>(1.0 + static_cast<double>(pc) * (solved[0] - 1.0)),
        1.0f,
        static_cast<float>(1.0 + static_cast<double>(pc) * (solved[2] - 1.0))
    };
}

OpticalPrintPipeline::OpticalPrintPipeline(IGpuDevice& device,
                                           const AssetPackView& pack,
                                           SpectralLUTCache& lut_cache,
                                           TransientTexturePool& pool)
    : device_(device)
    , pack_(pack)
    , lut_cache_(lut_cache)
    , pool_(pool)
{}

OpticalPrintPipeline::~OpticalPrintPipeline() {
    if (stats_hist_buf_.valid()) {
        device_.destroyBuffer(stats_hist_buf_);
    }
    if (calib_probe_buf_.valid()) {
        device_.destroyBuffer(calib_probe_buf_);
    }
    if (meter_grid_buf_.valid()) {
        device_.destroyBuffer(meter_grid_buf_);
    }
}

GpuRenderPipelineHandle OpticalPrintPipeline::getOrCreateRenderPipeline(const std::string& fs_stem,
                                                                        const std::string& fs_entry,
                                                                        PixelFormat fmt,
                                                                        bool fail_on_archive_miss)
{
    uint64_t key = fnv1a(fs_stem.data(), fs_stem.size(), 0x55AA1234ull);
    key = fnv1a(&fmt, sizeof(fmt), key);
    auto it = render_psos_.find(key);
    if (it != render_psos_.end()) return it->second;
    auto pso = device_.createFullscreenRenderPipeline("fullscreen_vs", "fullscreenVS",
                                                      fs_stem, fs_entry, fmt, fail_on_archive_miss);
    if (pso.valid()) render_psos_[key] = pso;
    return pso;
}

bool OpticalPrintPipeline::initPipelines(bool fail_on_archive_miss) {
    pso_stats_u16_            = device_.createComputePipeline("film_stats_reduce_u16",      "filmStatsReduceU16",     fail_on_archive_miss);
    pso_stats_mono_           = device_.createComputePipeline("film_stats_reduce_mono",     "filmStatsReduceMono",    fail_on_archive_miss);
    pso_print_expose_color_   = device_.createComputePipeline("print_expose_color",         "printExposeColor",       fail_on_archive_miss);
    pso_print_expose_vc_      = device_.createComputePipeline("print_expose_mono_vc",       "printExposeMonoVC",      fail_on_archive_miss);
    pso_linear_sum_           = device_.createComputePipeline("linear_sum_pass",            "linearSumPass",          fail_on_archive_miss);
    pso_print_develop_u16_    = device_.createComputePipeline("print_develop_u16",          "printDevelopU16",        fail_on_archive_miss);
    pso_blur_                 = device_.createComputePipeline("separable_blur",             "separableBlur",          fail_on_archive_miss);
    pso_medium_mtf_u16_       = device_.createComputePipeline("medium_mtf_density_2d",      "mediumMtfDensity2D",     fail_on_archive_miss);
    pso_medium_mtf_mono_      = device_.createComputePipeline("medium_mtf_density_mono_2d", "mediumMtfDensityMono2D", fail_on_archive_miss);
    pso_dv_linear_                 = device_.createComputePipeline("direct_view_to_linear",        "directViewToLinear",       fail_on_archive_miss);
    pso_dv_mono_linear_            = device_.createComputePipeline("direct_view_mono_to_linear",   "directViewMonoToLinear",   fail_on_archive_miss);
    pso_print_display_linear_      = device_.createComputePipeline("print_display_to_linear",      "printDisplayToLinear",     fail_on_archive_miss);
    pso_print_display_mono_linear_ = device_.createComputePipeline("print_display_mono_to_linear", "printDisplayMonoToLinear", fail_on_archive_miss);
    pso_effects_                   = device_.createComputePipeline("output_effects",               "outputEffects",            fail_on_archive_miss);
    pso_calib_probe_               = device_.createComputePipeline("print_calib_probe",            "printCalibProbe",          fail_on_archive_miss);
    pso_meter_grid_                = device_.createComputePipeline("print_meter_grid",             "printMeterGrid",           fail_on_archive_miss);
    pso_meter_grid_mono_           = device_.createComputePipeline("print_meter_grid_mono",        "printMeterGridMono",       fail_on_archive_miss);

    bool ok = pso_stats_u16_.valid() && pso_stats_mono_.valid() &&
              pso_print_expose_color_.valid() && pso_print_expose_vc_.valid() &&
              pso_linear_sum_.valid() && pso_print_develop_u16_.valid() && pso_blur_.valid() &&
              pso_medium_mtf_u16_.valid() && pso_medium_mtf_mono_.valid() &&
              pso_dv_linear_.valid() && pso_dv_mono_linear_.valid() &&
              pso_print_display_linear_.valid() && pso_print_display_mono_linear_.valid() && pso_effects_.valid() &&
              pso_calib_probe_.valid() && pso_meter_grid_.valid() && pso_meter_grid_mono_.valid();
    for (PixelFormat fmt : {PixelFormat::RGBA8Unorm, PixelFormat::RGBA16Unorm, PixelFormat::RGBA16Float}) {
        if (fmt == PixelFormat::RGBA16Unorm && !device_.canRenderTo(fmt)) continue;
        ok &= getOrCreateRenderPipeline("fused_print_display_frag",      "fusedPrintDisplayFrag",     fmt, fail_on_archive_miss).valid();
        ok &= getOrCreateRenderPipeline("fused_print_display_mono_frag", "fusedPrintDisplayMonoFrag", fmt, fail_on_archive_miss).valid();
        ok &= getOrCreateRenderPipeline("fused_direct_view_frag",        "fusedDirectViewFrag",       fmt, fail_on_archive_miss).valid();
        ok &= getOrCreateRenderPipeline("fused_direct_view_mono_frag",   "fusedDirectViewMonoFrag",   fmt, fail_on_archive_miss).valid();
        ok &= getOrCreateRenderPipeline("display_pack_frag",             "displayPackFrag",           fmt, fail_on_archive_miss).valid();
    }
    return ok;
}

bool OpticalPrintPipeline::runEffectsDelivery(
    GpuTextureHandle dev_tex,
    GpuTextureHandle out_display_tex,
    GpuComputePipelineHandle lin_pso,
    const std::function<void(uint32_t, uint32_t)>& upload_lin_ubo,
    const std::function<void(IGpuCommandEncoder&, GpuTextureHandle, GpuTextureHandle, uint32_t, uint32_t)>& encode_lin_pass,
    const OutputEffectsControls& effects,
    const DisplayControls& display,
    uint32_t full_w,
    uint32_t full_h,
    uint32_t roi_x,
    uint32_t roi_y,
    uint32_t dev_apron_x,
    uint32_t dev_apron_y,
    double& out_gpu_ms)
{
    TextureDesc devDesc = device_.textureDesc(dev_tex);
    TextureDesc outDesc = device_.textureDesc(out_display_tex);
    if (devDesc.width == 0 || devDesc.height == 0 || outDesc.width == 0 || outDesc.height == 0) return false;
    if (dev_apron_x + outDesc.width > devDesc.width || dev_apron_y + outDesc.height > devDesc.height) return false;

    auto packPso = getOrCreateRenderPipeline("display_pack_frag", "displayPackFrag", outDesc.format, false);
    if (!packPso.valid() || !lin_pso.valid()) return false;

    const bool hullActive = isSDRBoundedDeliveryActive(display);
    const DisplayGamut limGamut = resolveEffectiveLimitGamut(display);
    auto gamutHullTex = lut_cache_.getOrBuildGamutHullTexture(
        static_cast<uint32_t>(limGamut), display.code_lo, display.code_hi, hullActive);
    if (!gamutHullTex.valid()) return false;
    SpectralLUTCache::ScopedPin pinHull(lut_cache_, gamutHullTex);

    const float sig = std::isfinite(effects.sharpen_sigma_px) ? std::max(effects.sharpen_sigma_px, 0.5f) : 0.5f;
    const int rad = clampCeilToInt(3.0f * sig, 1, 48);
    const uint32_t effFullW = (full_w > 0u) ? full_w : outDesc.width;
    const uint32_t effFullH = (full_h > 0u) ? full_h : outDesc.height;

    constexpr uint32_t kMaxFxTile = 1024u;
    if (outDesc.width <= kMaxFxTile && outDesc.height <= kMaxFxTile) {
        const uint32_t linW = devDesc.width;
        const uint32_t linH = devDesc.height;
        auto linTex  = pool_.acquire({linW, linH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::Storage, "PrintFxLin"});
        auto blurTmp = pool_.acquire({linW, linH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::Storage, "PrintFxBlurTmp"});
        auto blurOut = pool_.acquire({linW, linH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::Storage, "PrintFxBlurOut"});

        upload_lin_ubo(linW, linH);
        BlurParamsGPU bH{linW, linH, 1, 0, {sig, sig, sig, 0.0f}, rad, 0, 0, 0};
        BlurParamsGPU bV{linW, linH, 0, 1, {sig, sig, sig, 0.0f}, rad, 0, 0, 0};
        auto uboBH = uploadPod(device_, bH, "PrintFxBH");
        auto uboBV = uploadPod(device_, bV, "PrintFxBV");

        OutputEffectsParamsGPU fxP{};
        fxP.width             = outDesc.width;
        fxP.height            = outDesc.height;
        fxP.full_width        = effFullW;
        fxP.full_height       = effFullH;
        fxP.roi_x             = roi_x;
        fxP.roi_y             = roi_y;
        fxP.apron_x           = dev_apron_x;
        fxP.apron_y           = dev_apron_y;
        fxP.sharpen_amount    = effects.sharpen_amount;
        fxP.clarity_amount    = effects.clarity_amount;
        fxP.vignette_amount   = effects.vignette_amount;
        fxP.vignette_midpoint = effects.vignette_midpoint;
        fxP.vignette_feather  = effects.vignette_feather;
        auto uboFx = uploadPod(device_, fxP, "PrintFxUBO");
        DisplayPackParamsGPU dp{outDesc.width, outDesc.height, 0, 0, makeDisplayParamsGPU(display, roi_x, roi_y)};
        auto uboDP = uploadPod(device_, dp, "PrintFxPackUBO");

        DispatchStats st{};
        bool ok = linTex.valid() && blurTmp.valid() && blurOut.valid() &&
                  uboBH.valid() && uboBV.valid() && uboFx.valid() && uboDP.valid() &&
                  device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            encode_lin_pass(enc, dev_tex, linTex.handle(), linW, linH);

            BufferBinding bBH[1] = {{uboBH, 0}};
            TextureBinding tBH[2] = {{linTex.handle()}, {blurTmp.handle()}};
            enc.dispatchCompute(pso_blur_, {bBH, tBH, {}}, linW, linH, 1, 16, 16, 1);

            BufferBinding bBV[1] = {{uboBV, 0}};
            TextureBinding tBV[2] = {{blurTmp.handle()}, {blurOut.handle()}};
            enc.dispatchCompute(pso_blur_, {bBV, tBV, {}}, linW, linH, 1, 16, 16, 1);

            BufferBinding bFx[1] = {{uboFx, 0}};
            TextureBinding tFx[3] = {{linTex.handle()}, {blurOut.handle()}, {blurTmp.handle()}};
            enc.dispatchCompute(pso_effects_, {bFx, tFx, {}}, outDesc.width, outDesc.height, 1, 16, 16, 1);

            BufferBinding bDP[1] = {{uboDP, 0}};
            TextureBinding tDP[2] = {{blurTmp.handle()}, {gamutHullTex}};
            enc.drawFullscreenFragment(packPso, out_display_tex, {bDP, tDP, {}});
        }, &st);
        out_gpu_ms = st.gpu_ms;
        if (uboBH.valid()) device_.destroyBuffer(uboBH);
        if (uboBV.valid()) device_.destroyBuffer(uboBV);
        if (uboFx.valid()) device_.destroyBuffer(uboFx);
        if (uboDP.valid()) device_.destroyBuffer(uboDP);
        return ok;
    }

    // Bounded <= 1024^2 tiled effects delivery with fixed scratch (~70 MB constant even at 3072x2048 & 24 MP!)
    pool_.purge();
    const uint32_t radU  = static_cast<uint32_t>(rad);
    const uint32_t maxAw = std::min(devDesc.width,  kMaxFxTile + 2u * radU);
    const uint32_t maxAh = std::min(devDesc.height, kMaxFxTile + 2u * radU);

    auto tileDev = pool_.acquire({maxAw, maxAh, 1, devDesc.format, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::CopyDst, "PrintFxTileDev"});
    auto linTex  = pool_.acquire({maxAw, maxAh, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "PrintFxTileLin"});
    auto blurTmp = pool_.acquire({maxAw, maxAh, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "PrintFxTileBlurTmp"});
    auto blurOut = pool_.acquire({maxAw, maxAh, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "PrintFxTileBlurOut"});

    auto uboBH = device_.createBuffer({sizeof(BlurParamsGPU),          BufferUsage::Uniform | BufferUsage::CopyDst, "PrintFxTileBH"});
    auto uboBV = device_.createBuffer({sizeof(BlurParamsGPU),          BufferUsage::Uniform | BufferUsage::CopyDst, "PrintFxTileBV"});
    auto uboFx = device_.createBuffer({sizeof(OutputEffectsParamsGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "PrintFxTileFx"});
    auto uboDP = device_.createBuffer({sizeof(DisplayPackParamsGPU),   BufferUsage::Uniform | BufferUsage::CopyDst, "PrintFxTileDP"});

    bool ok = tileDev.valid() && linTex.valid() && blurTmp.valid() && blurOut.valid() &&
              uboBH.valid() && uboBV.valid() && uboFx.valid() && uboDP.valid();
    double totalMs = 0.0;

    for (uint32_t ty = 0; ok && ty < outDesc.height; ty += kMaxFxTile) {
        const uint32_t th = std::min(kMaxFxTile, outDesc.height - ty);
        for (uint32_t tx = 0; ok && tx < outDesc.width; tx += kMaxFxTile) {
            const uint32_t tw  = std::min(kMaxFxTile, outDesc.width - tx);
            const uint32_t cx0 = dev_apron_x + tx;
            const uint32_t cy0 = dev_apron_y + ty;
            const uint32_t cx1 = cx0 + tw;
            const uint32_t cy1 = cy0 + th;
            const uint32_t ax0 = (cx0 > radU) ? (cx0 - radU) : 0u;
            const uint32_t ay0 = (cy0 > radU) ? (cy0 - radU) : 0u;
            const uint32_t ax1 = std::min(devDesc.width,  cx1 + radU);
            const uint32_t ay1 = std::min(devDesc.height, cy1 + radU);
            const uint32_t aw  = ax1 - ax0;
            const uint32_t ah  = ay1 - ay0;
            const uint32_t tileApronX = cx0 - ax0;
            const uint32_t tileApronY = cy0 - ay0;

            upload_lin_ubo(aw, ah);
            BlurParamsGPU bH{aw, ah, 1, 0, {sig, sig, sig, 0.0f}, rad, 0, 0, 0};
            BlurParamsGPU bV{aw, ah, 0, 1, {sig, sig, sig, 0.0f}, rad, 0, 0, 0};
            device_.uploadBuffer(uboBH, {reinterpret_cast<const uint8_t*>(&bH), sizeof(bH)});
            device_.uploadBuffer(uboBV, {reinterpret_cast<const uint8_t*>(&bV), sizeof(bV)});

            OutputEffectsParamsGPU fxP{};
            fxP.width             = tw;
            fxP.height            = th;
            fxP.full_width        = effFullW;
            fxP.full_height       = effFullH;
            fxP.roi_x             = roi_x + tx;
            fxP.roi_y             = roi_y + ty;
            fxP.apron_x           = tileApronX;
            fxP.apron_y           = tileApronY;
            fxP.sharpen_amount    = effects.sharpen_amount;
            fxP.clarity_amount    = effects.clarity_amount;
            fxP.vignette_amount   = effects.vignette_amount;
            fxP.vignette_midpoint = effects.vignette_midpoint;
            fxP.vignette_feather  = effects.vignette_feather;
            device_.uploadBuffer(uboFx, {reinterpret_cast<const uint8_t*>(&fxP), sizeof(fxP)});

            DisplayPackParamsGPU dp{tw, th, tx, ty, makeDisplayParamsGPU(display, roi_x + tx, roi_y + ty)};
            device_.uploadBuffer(uboDP, {reinterpret_cast<const uint8_t*>(&dp), sizeof(dp)});

            DispatchStats st{};
            ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyTexture2DRegion(dev_tex, ax0, ay0, tileDev.handle(), 0u, 0u, aw, ah);
                encode_lin_pass(enc, tileDev.handle(), linTex.handle(), aw, ah);

                BufferBinding bBH[1] = {{uboBH, 0}};
                TextureBinding tBH[2] = {{linTex.handle()}, {blurTmp.handle()}};
                enc.dispatchCompute(pso_blur_, {bBH, tBH, {}}, aw, ah, 1, 16, 16, 1);

                BufferBinding bBV[1] = {{uboBV, 0}};
                TextureBinding tBV[2] = {{blurTmp.handle()}, {blurOut.handle()}};
                enc.dispatchCompute(pso_blur_, {bBV, tBV, {}}, aw, ah, 1, 16, 16, 1);

                BufferBinding bFx[1] = {{uboFx, 0}};
                TextureBinding tFx[3] = {{linTex.handle()}, {blurOut.handle()}, {blurTmp.handle()}};
                enc.dispatchCompute(pso_effects_, {bFx, tFx, {}}, tw, th, 1, 16, 16, 1);

                BufferBinding bDP[1] = {{uboDP, 0}};
                TextureBinding tDP[2] = {{blurTmp.handle()}, {gamutHullTex}};
                enc.drawSubrectFragment(packPso, out_display_tex, tx, ty, tw, th, {bDP, tDP, {}});
            }, &st);
            totalMs += st.gpu_ms;
        }
    }

    if (uboBH.valid()) device_.destroyBuffer(uboBH);
    if (uboBV.valid()) device_.destroyBuffer(uboBV);
    if (uboFx.valid()) device_.destroyBuffer(uboFx);
    if (uboDP.valid()) device_.destroyBuffer(uboDP);
    out_gpu_ms = totalMs;
    return ok;
}

bool OpticalPrintPipeline::computeFilmStats(const DevelopedFilm& film,
                                            FilmStats& out_stats,
                                            uint32_t valid_x0, uint32_t valid_y0,
                                            uint32_t valid_x1, uint32_t valid_y1)
{
    if (!film.density_tex.valid() || !film.material) return false;
    if (!pso_stats_u16_.valid() && !initPipelines(false)) return false;

    GpuTextureHandle tex{film.density_tex.id};
    TextureDesc td = device_.textureDesc(tex);
    if (td.width == 0 || td.height == 0) return false;

    uint32_t vx1 = (valid_x1 == 0 || valid_x1 > td.width)  ? td.width  : valid_x1;
    uint32_t vy1 = (valid_y1 == 0 || valid_y1 > td.height) ? td.height : valid_y1;

    bool isMono = (film.material->layout == DensityLayout::MonoSilver && td.format == PixelFormat::R32Float);
    FilmStatsParamsGPU params{};
    params.width     = td.width;
    params.height    = td.height;
    params.valid_x0  = std::min(valid_x0, vx1);
    params.valid_y0  = std::min(valid_y0, vy1);
    params.valid_x1  = vx1;
    params.valid_y1  = vy1;
    params.bin_min_d = isMono ? -0.34f : film.encoding.bias_d;
    params.bin_max_d = isMono ?  4.76f : (film.encoding.bias_d + film.encoding.span_d);

    constexpr size_t kHistUints = 4 * 256 + 1;
    constexpr uint64_t kHistBytes = kHistUints * sizeof(uint32_t);
    if (!stats_hist_buf_.valid()) {
        stats_hist_buf_ = device_.createBuffer({kHistBytes,
                                                BufferUsage::Storage | BufferUsage::CopyDst | BufferUsage::CopySrc,
                                                "FilmStatsHist"});
        if (!stats_hist_buf_.valid()) return false;
    }

    auto pso = isMono ? pso_stats_mono_ : pso_stats_u16_;

    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        enc.clearBuffer(stats_hist_buf_, 0, kHistBytes);
        BufferBinding bufs[2] = {BufferBinding::inlineBytes(&params, sizeof(params)), {stats_hist_buf_, 0}};
        TextureBinding texs[1] = {{tex}};
        enc.dispatchCompute(pso, {bufs, texs, {}}, td.width, td.height, 1, 16, 16, 1);
    });

    std::array<uint32_t, kHistUints> raw{};
    if (ok) {
        ok = device_.readbackBuffer(stats_hist_buf_, std::span<uint8_t>(reinterpret_cast<uint8_t*>(raw.data()),
                                                                        kHistBytes));
    }
    if (!ok) return false;

    std::array<std::array<uint32_t, 256>, 4> hist{};
    for (int c = 0; c < 4; ++c) {
        std::memcpy(hist[c].data(), raw.data() + c * 256, 256 * sizeof(uint32_t));
    }
    out_stats = finalizeFilmStatsFromHistogram(hist, raw[1024], td.width * td.height,
                                               params.bin_min_d, params.bin_max_d);
    return true;
}

PaperCalibration OpticalPrintPipeline::probePaperCalibration(GpuTextureHandle lut_print_to_xyz,
                                                             std::span<const Float4> hd_table_256,
                                                             const std::array<float, 3>& print_d_max,
                                                             float k_origin,
                                                             float sign_dir,
                                                             float logh_min,
                                                             float logh_max,
                                                             float viewing_flare,
                                                             bool is_linear_rec2020_lut)
{
    if (!lut_print_to_xyz.valid() || hd_table_256.size() < 256u) return {};
    if (!pso_calib_probe_.valid() && !initPipelines(false)) return {};

    uint64_t key = fnv1a(&lut_print_to_xyz.id, sizeof(lut_print_to_xyz.id), 0xCA11B001ull);
    key = fnv1a(hd_table_256.data(), 256u * sizeof(Float4), key);
    key = fnv1a(print_d_max.data(), sizeof(print_d_max), key);
    key = fnv1a(&k_origin, sizeof(k_origin), key);
    key = fnv1a(&sign_dir, sizeof(sign_dir), key);
    key = fnv1a(&logh_min, sizeof(logh_min), key);
    key = fnv1a(&logh_max, sizeof(logh_max), key);
    key = fnv1a(&viewing_flare, sizeof(viewing_flare), key);
    key = fnv1a(&is_linear_rec2020_lut, sizeof(is_linear_rec2020_lut), key);

    if (auto it = paper_calib_cache_.find(key); it != paper_calib_cache_.end()) {
        return it->second;
    }

    constexpr uint64_t kProbeBytes = 256u * sizeof(Float4);
    if (!calib_probe_buf_.valid()) {
        calib_probe_buf_ = device_.createBuffer({kProbeBytes,
                                                 BufferUsage::Storage | BufferUsage::CopySrc,
                                                 "PaperCalibProbe256"});
        if (!calib_probe_buf_.valid()) return {};
    }

    PrintCalibProbeParamsGPU params{};
    params.curve_n          = 256u;
    params.lut_dim          = 33u;
    params.logh_min         = logh_min;
    params.logh_max         = logh_max;
    params.print_d_max[0]   = print_d_max[0];
    params.print_d_max[1]   = print_d_max[1];
    params.print_d_max[2]   = print_d_max[2];
    params.print_d_max[3]   = is_linear_rec2020_lut ? 1.0f : 0.0f;
    params.viewing_flare[0] = viewing_flare;

    const BufferBinding hdBind = BufferBinding::inlineBytes(
        hd_table_256.data(), static_cast<uint32_t>(256u * sizeof(Float4)));

    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        BufferBinding bufs[3] = {
            BufferBinding::inlineBytes(&params, sizeof(params)),
            hdBind,
            {calib_probe_buf_, 0}
        };
        TextureBinding texs[1] = {{lut_print_to_xyz}};
        enc.dispatchCompute(pso_calib_probe_, {bufs, texs, {}}, 256u, 1u, 1u, 256u, 1u, 1u);
    });
    if (!ok) return {};

    std::array<Float4, 256> probe{};
    if (!device_.readbackBuffer(calib_probe_buf_,
                                std::span<uint8_t>(reinterpret_cast<uint8_t*>(probe.data()), kProbeBytes))) {
        return {};
    }

    PaperCalibration cal = PaperCalibration::fromProbe256(probe, k_origin, sign_dir, logh_min, logh_max, viewing_flare);
    if (cal.valid) {
        if (paper_calib_cache_.size() >= 128) paper_calib_cache_.clear();
        paper_calib_cache_.emplace(key, cal);
    }
    return cal;
}

PrintToneSceneMetrics OpticalPrintPipeline::meterPrintGrid(const DevelopedFilm& source_film,
                                                           GpuTextureHandle lut_film_to_recv,
                                                           const std::array<float, 3>& silver_recv_attn,
                                                           const std::array<float, 3>& base_logh_shift,
                                                           const PaperCalibration& cal,
                                                           bool is_scan,
                                                           float opaque_density,
                                                           const std::array<float, 4>& meter_rect_px,
                                                           bool explicit_meter_rect)
{
    if (!source_film.density_tex.valid() || !source_film.material || !lut_film_to_recv.valid() || !cal.valid) {
        return {};
    }
    if (!pso_meter_grid_.valid() && !initPipelines(false)) return {};

    GpuTextureHandle srcTex{source_film.density_tex.id};
    TextureDesc td = device_.textureDesc(srcTex);
    if (td.width < 2u || td.height < 2u) return {};

    const bool isMono = (source_film.material->layout == DensityLayout::MonoSilver && td.format == PixelFormat::R32Float);
    if (!isMono && (source_film.material->layout == DensityLayout::MonoSilver || td.format != PixelFormat::RGBA16Uint)) {
        return {};
    }

    uint32_t rx0 = 0u, ry0 = 0u, rx1 = td.width, ry1 = td.height;
    if (meter_rect_px[2] > 1.0f && meter_rect_px[3] > 1.0f &&
        std::isfinite(meter_rect_px[0]) && std::isfinite(meter_rect_px[1]) &&
        std::isfinite(meter_rect_px[2]) && std::isfinite(meter_rect_px[3])) {
        rx0 = static_cast<uint32_t>(std::clamp(std::floor(meter_rect_px[0]), 0.0f, static_cast<float>(td.width - 2u)));
        ry0 = static_cast<uint32_t>(std::clamp(std::floor(meter_rect_px[1]), 0.0f, static_cast<float>(td.height - 2u)));
        rx1 = static_cast<uint32_t>(std::clamp(std::ceil(meter_rect_px[0] + meter_rect_px[2]),
                                               static_cast<float>(rx0 + 2u), static_cast<float>(td.width)));
        ry1 = static_cast<uint32_t>(std::clamp(std::ceil(meter_rect_px[1] + meter_rect_px[3]),
                                               static_cast<float>(ry0 + 2u), static_cast<float>(td.height)));
    }
    const uint32_t rw = rx1 - rx0;
    const uint32_t rh = ry1 - ry0;

    uint32_t gridW = 64u, gridH = 64u;
    if (rw >= rh) {
        gridW = std::clamp(rw, 2u, 64u);
        gridH = std::clamp(static_cast<uint32_t>(std::lround(
            static_cast<double>(gridW) * static_cast<double>(rh) / std::max<double>(rw, 1.0))), 2u, 64u);
    } else {
        gridH = std::clamp(rh, 2u, 64u);
        gridW = std::clamp(static_cast<uint32_t>(std::lround(
            static_cast<double>(gridH) * static_cast<double>(rw) / std::max<double>(rh, 1.0))), 2u, 64u);
    }

    constexpr uint64_t kMaxGridBytes = (64u * 64u + 1u) * sizeof(Float4);
    if (!meter_grid_buf_.valid()) {
        meter_grid_buf_ = device_.createBuffer({kMaxGridBytes,
                                                BufferUsage::Storage | BufferUsage::CopySrc,
                                                "PrintMeterGrid64"});
        if (!meter_grid_buf_.valid()) return {};
    }

    PrintMeterGridParamsGPU params{};
    params.width    = td.width;
    params.height   = td.height;
    params.grid_w   = gridW;
    params.grid_h   = gridH;
    params.rect_x0  = rx0;
    params.rect_y0  = ry0;
    params.rect_x1  = rx1;
    params.rect_y1  = ry1;
    params.lut_dim  = 33u;
    params.is_scan  = is_scan ? 1u : 0u;
    params.opaque_d = (opaque_density > 1.0f) ? opaque_density : 4.0f;
    for (int i = 0; i < 3; ++i) {
        params.src_d_max[i]        = source_film.material->nominal_dmax[i];
        params.silver_recv_attn[i] = silver_recv_attn[i];
        params.base_logh_shift[i]  = base_logh_shift[i];
    }

    auto pso = isMono ? pso_meter_grid_mono_ : pso_meter_grid_;
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        BufferBinding bufs[2] = {
            BufferBinding::inlineBytes(&params, sizeof(params)),
            {meter_grid_buf_, 0}
        };
        TextureBinding texs[2] = {{srcTex}, {lut_film_to_recv}};
        enc.dispatchCompute(pso, {bufs, texs, {}}, gridW * 8u, gridH * 8u, 1u, 8u, 8u, 1u);
    });
    if (!ok) return {};

    const size_t nFloats4 = static_cast<size_t>(gridW) * static_cast<size_t>(gridH) + 1u;
    std::vector<Float4> grid(nFloats4);
    if (!device_.readbackBuffer(meter_grid_buf_,
                                std::span<uint8_t>(reinterpret_cast<uint8_t*>(grid.data()),
                                                   nFloats4 * sizeof(Float4)))) {
        return {};
    }
    return PrintToneSolver::extractMetricsFromGrid(grid, gridW, gridH, cal, is_scan, explicit_meter_rect);
}

PrintToneState OpticalPrintPipeline::solveTransmissionPrintTone(const DevelopedFilm& meter_film,
                                                                const TransmissionPrintConfig& cfg,
                                                                const PrintToneControls& tone_ctrl,
                                                                bool is_scan,
                                                                float opaque_density,
                                                                PrintToneSceneMetrics* out_metrics,
                                                                PaperCalibration* out_cal)
{
    if (!meter_film.density_tex.valid() || !meter_film.material) return {};
    auto printStock = pack_.resolveTransmissionPrint(cfg.print_id);
    if (!printStock || !printStock->material) return {};

    std::array<float, 3> baseTiming{};
    Spectrum81 printerLamp = resolveTransmissionPrinterLamp(*meter_film.material, *printStock, cfg, &baseTiming);
    Spectrum81 viewLamp = cfg.use_xenon_viewing_lamp
        ? illuminantXenonProjectionNorm()
        : viewingLampForKelvin(cfg.viewing_kelvin);

    const bool useLadWhite = cfg.adapt_to_lad_white && printStock->has_lad_aim && !printStock->is_intermediate;
    std::array<float, 3> contrastScale = {1.0f, 1.0f, 1.0f};
    if (cfg.print_correction > 1e-5f) {
        auto optStock = pack_.resolveFilmStock(meter_film.material->id, 0.0f);
        const auto refViewLamp = illuminantXenonProjectionNorm();
        contrastScale = computeNeutralPrintingBalance(
            *meter_film.material, optStock ? &(*optStock) : nullptr,
            *printStock->material, printStock->hd_curves, printStock->spectral_sensitivities,
            printerLamp, refViewLamp, {0.0f, 0.0f, 0.0f}, cfg.callier_blend,
            printStock->curves_are_status_a, printStock->curves_are_status_a || printStock->curves_exclude_base, useLadWhite, cfg.print_correction);
    }
    std::array<float, 3> effTiming = {
        contrastScale[0] * baseTiming[0],
        contrastScale[1] * baseTiming[1],
        contrastScale[2] * baseTiming[2]
    };
    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*meter_film.material,
                                                                printStock->spectral_sensitivities,
                                                                printerLamp,
                                                                effTiming,
                                                                cfg.callier_blend,
                                                                nullptr,
                                                                contrastScale);
    if (!lutFilmToRecv.valid()) return {};
    SpectralLUTCache::ScopedPin pin1(lut_cache_, lutFilmToRecv);
    auto lutPrintToXYZ = lut_cache_.getOrBuildPrintToXYZLUT(*printStock->material,
                                                            viewLamp,
                                                            false,
                                                            true,
                                                            0.0f,
                                                            nullptr,
                                                            useLadWhite,
                                                            printStock->curves_are_status_a);
    if (!lutPrintToXYZ.valid()) return {};
    SpectralLUTCache::ScopedPin pin2(lut_cache_, lutPrintToXYZ);

    float lhMin = -1.5f, lhMax = 1.5f;
    auto hdTable = buildCurveTable256(printStock->hd_curves, lhMin, lhMax);
    const bool printPosWorking = (printStock->hd_curves[0].density.size() >= 2 &&
                                  printStock->hd_curves[0].density.back() < printStock->hd_curves[0].density.front());
    const float signDir = printPosWorking ? -1.0f : 1.0f;

    std::array<float, 3> printDMax = {
        printStock->material->nominal_dmax[0],
        printStock->material->nominal_dmax[1],
        printStock->material->nominal_dmax[2]
    };
    PaperCalibration cal = probePaperCalibration(lutPrintToXYZ, hdTable, printDMax,
                                                 0.0f, signDir, lhMin, lhMax,
                                                 cfg.viewing_flare, false);
    if (!cal.valid) return {};
    cal.scene_k_per_stop = computeSceneKPerStop(*meter_film.material);

    // Timing Authority (Blocker 3): when Stage 1 print tone is active, the solver is the sole base
    // exposure authority (legacy print_exposure_ev is ignored; user trim arrives exclusively via user_trim_ev).
    PrintToneSceneMetrics metrics{};
    if (tone_ctrl.mode != PrintToneMode::Off && tone_ctrl.mode != PrintToneMode::Fixed) {
        auto silverAttn = SpectralLUTCache::computeSilverReceiverAttenuation(*meter_film.material,
                                                                             printStock->spectral_sensitivities,
                                                                             printerLamp,
                                                                             cfg.callier_blend);
        for (int i = 0; i < 3; ++i) silverAttn[i] *= contrastScale[i];

        // Trim-neutral metering shift: preserve color balance while excluding luminance exposure trim!
        const bool beamsCarriedLights = cfg.use_additive_printer && !cfg.use_custom_printer_lamp;
        const float dR = (cfg.printer_lights_rgb[0] - 25.0f) * 0.025f;
        const float dG = (cfg.printer_lights_rgb[1] - 25.0f) * 0.025f;
        const float dB = (cfg.printer_lights_rgb[2] - 25.0f) * 0.025f;
        const float lumaLightShift = 0.25f * dR + 0.65f * dG + 0.10f * dB;
        std::array<float, 3> baseShift = beamsCarriedLights
            ? std::array<float, 3>{-lumaLightShift, -lumaLightShift, -lumaLightShift}
            : std::array<float, 3>{dR - lumaLightShift, dG - lumaLightShift, dB - lumaLightShift};

        metrics = meterPrintGrid(meter_film, lutFilmToRecv, silverAttn, baseShift, cal,
                                 is_scan, opaque_density, tone_ctrl.meter_rect_px,
                                 tone_ctrl.explicit_meter_rect);
    }
    if (out_metrics) *out_metrics = metrics;
    if (out_cal) *out_cal = cal;
    return PrintToneSolver::solveFromMetrics(metrics, cal, tone_ctrl,
                                             cfg.shadow_detail, cfg.highlight_detail,
                                             0.0f, false, is_scan);
}

PrintToneState OpticalPrintPipeline::solveReflectionPaperColorTone(const DevelopedFilm& meter_film,
                                                                   const ReflectionPaperColorConfig& cfg,
                                                                   const PrintToneControls& tone_ctrl,
                                                                   bool is_scan,
                                                                   float opaque_density,
                                                                   PrintToneSceneMetrics* out_metrics,
                                                                   PaperCalibration* out_cal)
{
    if (!meter_film.density_tex.valid() || !meter_film.material) return {};
    auto paper = pack_.resolveReflectionPaper(cfg.paper_id);
    if (!paper || paper->is_monochrome || paper->components.empty() ||
        paper->components[0].spectral_sensitivities.size() < 3 ||
        paper->components[0].curves.size() < 3) {
        return {};
    }

    std::array<Spectrum81, 3> paperSens = {
        paper->components[0].spectral_sensitivities[0],
        paper->components[0].spectral_sensitivities[1],
        paper->components[0].spectral_sensitivities[2]
    };
    std::array<SampledCurve1D, 3> paperCurves = {
        paper->components[0].curves[0],
        paper->components[0].curves[1],
        paper->components[0].curves[2]
    };

    const bool usePrinter = cfg.use_printer_profile;
    Spectrum81 enlargerLamp = usePrinter
        ? evaluatePrinterProfileSpectrum(cfg.enlarger_kelvin, cfg.printer_magenta, cfg.printer_yellow)
        : planckianIlluminantNorm(cfg.enlarger_kelvin);
    Spectrum81 timingLamp = usePrinter
        ? evaluatePrinterProfileSpectrum(3200.0f, 0.4f, 0.5f)
        : enlargerLamp;
    Spectrum81 viewLamp = viewingLampForKelvin(cfg.viewing_kelvin);
    const bool useSubstrate = cfg.use_paper_substrate || (cfg.surface_reflectance > 0.0f);
    const float effSurfaceRefl = std::clamp(cfg.surface_reflectance, 0.0f, 0.25f);

    uint64_t calKey = fnv1a(&meter_film.material->content_hash, sizeof(meter_film.material->content_hash), 0x8A41C0E1ull);
    calKey = fnv1a(cfg.paper_id.data(), cfg.paper_id.size(), calKey);
    calKey = fnv1a(&cfg.enlarger_kelvin, sizeof(cfg.enlarger_kelvin), calKey);
    calKey = fnv1a(&cfg.viewing_kelvin, sizeof(cfg.viewing_kelvin), calKey);
    calKey = fnv1a(&cfg.callier_blend, sizeof(cfg.callier_blend), calKey);
    calKey = fnv1a(&cfg.print_correction, sizeof(cfg.print_correction), calKey);
    calKey = fnv1a(&useSubstrate, sizeof(useSubstrate), calKey);
    calKey = fnv1a(&usePrinter, sizeof(usePrinter), calKey);

    std::shared_ptr<FilmMaterial> paperMat;
    std::array<float, 3> ra4BaseTiming{};
    std::array<float, 3> contrastScale{1.0f, 1.0f, 1.0f};
    float paperMidLogH = 0.0f;
    if (auto it = ra4_cal_cache_.find(calKey); it != ra4_cal_cache_.end()) {
        paperMat      = it->second.paper_mat;
        ra4BaseTiming = it->second.base_timing;
        contrastScale = it->second.contrast_scale;
        paperMidLogH  = it->second.paper_mid_logh;
    } else {
        paperMat = buildReflectionPaperMaterial(*paper, useSubstrate);
        std::array<float, 3> srcMidLogE{0.0f, 0.0f, 0.0f};
        std::array<float, 3> targetLogH{0.0f, 0.0f, 0.0f};
        (void)computeSourceToRa4TimingOffset(*meter_film.material, *paperMat, paperCurves, paperSens,
                                             timingLamp, viewLamp, cfg.callier_blend,
                                             paper->curves_exclude_base, &paperMidLogH,
                                             &srcMidLogE, &targetLogH);
        if (!usePrinter && cfg.print_correction > 1e-5f) {
            auto optStock = pack_.resolveFilmStock(meter_film.material->id, 0.0f);
            const Spectrum81 refView = paper->curves_exclude_base ? illuminantDaylightNorm(5003.0f) : viewLamp;
            contrastScale = computeNeutralPrintingBalance(
                *meter_film.material, optStock ? &(*optStock) : nullptr,
                *paperMat, paperCurves, paperSens,
                timingLamp, refView, targetLogH, cfg.callier_blend,
                false, paper->curves_exclude_base, false, cfg.print_correction);
        }
        for (int c = 0; c < 3; ++c) {
            ra4BaseTiming[c] = targetLogH[c] - contrastScale[c] * srcMidLogE[c];
        }
        if (ra4_cal_cache_.size() >= 64) ra4_cal_cache_.clear();
        ra4_cal_cache_.emplace(calKey, CachedRa4Calibration{paperMat, ra4BaseTiming, contrastScale, paperMidLogH});
    }

    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*meter_film.material, paperSens, enlargerLamp,
                                                                ra4BaseTiming, cfg.callier_blend,
                                                                nullptr, contrastScale);
    if (!lutFilmToRecv.valid()) return {};
    SpectralLUTCache::ScopedPin pin1(lut_cache_, lutFilmToRecv);
    auto lutPaperToXYZ = lut_cache_.getOrBuildPrintToXYZLUT(*paperMat, viewLamp, false, true, 0.0f, nullptr, false,
                                                            false, false, effSurfaceRefl);
    if (!lutPaperToXYZ.valid()) return {};
    SpectralLUTCache::ScopedPin pin2(lut_cache_, lutPaperToXYZ);

    float lhMin = -3.0f, lhMax = 3.0f;
    auto hdTable = buildCurveTable256(paperCurves, lhMin, lhMax);
    const bool paperPosWorking = (paperCurves[0].density.size() >= 2 &&
                                  paperCurves[0].density.back() < paperCurves[0].density.front());
    const float signDir = paperPosWorking ? -1.0f : 1.0f;

    std::array<float, 3> paperDMax = {
        paperMat->nominal_dmax[0],
        paperMat->nominal_dmax[1],
        paperMat->nominal_dmax[2]
    };
    const float effViewingFlare = (effSurfaceRefl > 0.0f) ? 0.0f : cfg.viewing_flare;
    PaperCalibration cal = probePaperCalibration(lutPaperToXYZ, hdTable, paperDMax,
                                                 paperMidLogH, signDir, lhMin, lhMax,
                                                 effViewingFlare, false);
    if (!cal.valid) return {};
    cal.scene_k_per_stop = computeSceneKPerStop(*meter_film.material);

    // Timing Authority (Blocker 3): when Stage 1 print tone is active, the solver is the sole base
    // exposure authority (legacy exposure_ev / printerTiming is ignored; user trim arrives via user_trim_ev).
    PrintToneSceneMetrics metrics{};
    if (tone_ctrl.mode != PrintToneMode::Off && tone_ctrl.mode != PrintToneMode::Fixed) {
        auto silverAttn = SpectralLUTCache::computeSilverReceiverAttenuation(*meter_film.material, paperSens,
                                                                             enlargerLamp, cfg.callier_blend);
        for (int i = 0; i < 3; ++i) silverAttn[i] *= contrastScale[i];

        std::array<float, 3> baseShift{0.0f, 0.0f, 0.0f};
        if (!usePrinter) {
            const float c0 = -cfg.dichroic_cmy[0] * 0.003f;
            const float c1 = -cfg.dichroic_cmy[1] * 0.003f;
            const float c2 = -cfg.dichroic_cmy[2] * 0.003f;
            const float lumaCmy = 0.25f * c0 + 0.65f * c1 + 0.10f * c2;
            baseShift = {c0 - lumaCmy, c1 - lumaCmy, c2 - lumaCmy};
        }
        metrics = meterPrintGrid(meter_film, lutFilmToRecv, silverAttn, baseShift, cal,
                                 is_scan, opaque_density, tone_ctrl.meter_rect_px,
                                 tone_ctrl.explicit_meter_rect);
    }
    if (out_metrics) *out_metrics = metrics;
    if (out_cal) *out_cal = cal;
    return PrintToneSolver::solveFromMetrics(metrics, cal, tone_ctrl,
                                             cfg.shadow_detail, cfg.highlight_detail,
                                             effSurfaceRefl, true, is_scan);
}

PrintToneState OpticalPrintPipeline::solveDigitalReferenceTone(const DevelopedFilm& meter_film,
                                                               const DigitalOutputControls& cfg,
                                                               const PrintToneControls& tone_ctrl,
                                                               bool is_scan,
                                                               float opaque_density,
                                                               PrintToneSceneMetrics* out_metrics,
                                                               float* out_k_per_stop)
{
    if (!meter_film.density_tex.valid() || !meter_film.material) return {};
    const auto& mat = *meter_film.material;
    if (mat.polarity != FilmPolarity::Negative || cfg.style == DigitalReferenceStyle::CineonLog) {
        return {};
    }
    if (!pso_meter_grid_.valid() && !initPipelines(false)) return {};

    GpuTextureHandle srcTex{meter_film.density_tex.id};
    TextureDesc td = device_.textureDesc(srcTex);
    if (td.width < 2u || td.height < 2u) return {};
    const bool isMono = (mat.layout == DensityLayout::MonoSilver && td.format == PixelFormat::R32Float);
    if (!isMono && (mat.layout == DensityLayout::MonoSilver || td.format != PixelFormat::RGBA16Uint)) {
        return {};
    }

    auto optStock = pack_.resolveFilmStock(mat.id, 0.0f);
    GpuTextureHandle lutRecv{};
    SpectralLUTCache::ScopedPin lutPin;
    std::array<float, 3> anchorLH{0.0f, 0.0f, 0.0f};
    std::array<float, 3> agAttn{0.0f, 0.0f, 0.0f};
    float kPerStop = 0.18f;

    if (!isMono) {
        std::array<Spectrum81, 3> paperSens = isoStatusMWeights();
        if (auto edge = pack_.resolveReflectionPaper("ektacolor-edge");
            edge && !edge->components.empty() && edge->components[0].spectral_sensitivities.size() == 3) {
            paperSens = {
                edge->components[0].spectral_sensitivities[0],
                edge->components[0].spectral_sensitivities[1],
                edge->components[0].spectral_sensitivities[2]
            };
        }
        Spectrum81 eqEnergy{};
        eqEnergy.fill(1.0f);
        // Lab-Grade Digital Reference v2 owns its analytical S-curve toe; build clean receiver LUT (applyToe = false).
        lutRecv = lut_cache_.getOrBuildDigitalReferenceLUT(mat, optStock ? &(*optStock) : nullptr,
                                                           paperSens, cfg.callier_blend,
                                                           false, nullptr, cfg.receiver_bands_nm);
        if (!lutRecv.valid()) return {};
        lutPin = SpectralLUTCache::ScopedPin(lut_cache_, lutRecv);
        agAttn = SpectralLUTCache::computeSilverReceiverAttenuation(mat, paperSens, eqEnergy, cfg.callier_blend);
        anchorLH = {0.0f, 0.0f, 0.0f};

        // Measure exact green receiver delta per 1 scene stop around mid-grey through the active DigitalReference receiver!
        const bool hasCustomBands = (cfg.receiver_bands_nm[0] > 0.0f || cfg.receiver_bands_nm[1] > 0.0f || cfg.receiver_bands_nm[2] > 0.0f);
        const auto activeSens = hasCustomBands ? shiftReceiverBands(paperSens, cfg.receiver_bands_nm) : paperSens;
        if (optStock && !optStock->hd_curves[1].log_h.empty()) {
            const double q0 = 1.0 + std::clamp(static_cast<double>(cfg.callier_blend), 0.0, 1.0) * (mat.callier_q[0] - 1.0);
            const double q1 = 1.0 + std::clamp(static_cast<double>(cfg.callier_blend), 0.0, 1.0) * (mat.callier_q[1] - 1.0);
            const double q2 = 1.0 + std::clamp(static_cast<double>(cfg.callier_blend), 0.0, 1.0) * (mat.callier_q[2] - 1.0);
            auto evalE = [&](double d0, double d1, double d2) -> std::array<double, 3> {
                std::array<double, 3> e{0.0, 0.0, 0.0};
                for (size_t w = 0; w < kSpectralBands; ++w) {
                    const double D = static_cast<double>(mat.base_mask_spectrum[w])
                                   + q0 * d0 * static_cast<double>(mat.unit_dyes[0][w])
                                   + q1 * d1 * static_cast<double>(mat.unit_dyes[1][w])
                                   + q2 * d2 * static_cast<double>(mat.unit_dyes[2][w]);
                    const double t = std::exp(-D * kLn10);
                    e[0] += t * static_cast<double>(activeSens[0][w]);
                    e[1] += t * static_cast<double>(activeSens[1][w]);
                    e[2] += t * static_cast<double>(activeSens[2][w]);
                }
                return e;
            };
            const auto midE = evalE(mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]);
            DigitalReferenceUnmixer unmix(activeSens);
            auto readRec = [&](float lh) -> std::array<float, 3> {
                const auto e = evalE(optStock->hd_curves[0].evaluate(lh),
                                     optStock->hd_curves[1].evaluate(lh),
                                     optStock->hd_curves[2].evaluate(lh));
                return unmix.read({
                    static_cast<float>(std::log10(std::max(e[0], 1e-12) / std::max(midE[0], 1e-12))),
                    static_cast<float>(std::log10(std::max(e[1], 1e-12) / std::max(midE[1], 1e-12))),
                    static_cast<float>(std::log10(std::max(e[2], 1e-12) / std::max(midE[2], 1e-12)))
                });
            };
            const auto rPlus  = readRec( 0.30103f);
            const auto rMinus = readRec(-0.30103f);
            kPerStop = std::clamp(0.5f * std::abs(rPlus[1] - rMinus[1]), 0.12f, 0.32f);
        }
    } else {
        auto recvSens = canonicalDigitalReceiverSens(mat.polarity);
        const auto& lamp = illuminantD65Norm();
        lutRecv = lut_cache_.getOrBuildFilmToReceiverLUT(mat, recvSens, lamp, {0.0f, 0.0f, 0.0f}, cfg.callier_blend);
        if (!lutRecv.valid()) return {};
        lutPin = SpectralLUTCache::ScopedPin(lut_cache_, lutRecv);
        agAttn = SpectralLUTCache::computeSilverReceiverAttenuation(mat, recvSens, lamp, cfg.callier_blend);
        float gamma = 0.65f;
        computeDigitalAnchorAndGamma(mat, optStock ? &(*optStock) : nullptr, lamp, recvSens,
                                     cfg.callier_blend, anchorLH, gamma);
        kPerStop = std::clamp(gamma * kLog10Of2, 0.12f, 0.32f);
    }

    if (tone_ctrl.mode == PrintToneMode::Off) {
        PrintToneState idle{};
        idle.digital_k_per_stop = kPerStop;
        idle.valid = true;
        return idle;
    }

    constexpr uint64_t kMaxGridBytes = (64u * 64u + 1u) * sizeof(Float4);
    if (!meter_grid_buf_.valid()) {
        meter_grid_buf_ = device_.createBuffer({kMaxGridBytes,
                                                BufferUsage::Storage | BufferUsage::CopySrc,
                                                "PrintMeterGrid64"});
        if (!meter_grid_buf_.valid()) return {};
    }

    auto dispatchRaw = [&](const std::array<float, 4>& rect,
                           std::vector<Float4>& outGrid,
                           uint32_t& outGW,
                           uint32_t& outGH,
                           float& outAreaFrac) -> bool {
        uint32_t rx0 = 0u, ry0 = 0u, rx1 = td.width, ry1 = td.height;
        if (rect[2] > 1.0f && rect[3] > 1.0f &&
            std::isfinite(rect[0]) && std::isfinite(rect[1]) &&
            std::isfinite(rect[2]) && std::isfinite(rect[3])) {
            rx0 = static_cast<uint32_t>(std::clamp(std::floor(rect[0]), 0.0f, static_cast<float>(td.width - 2u)));
            ry0 = static_cast<uint32_t>(std::clamp(std::floor(rect[1]), 0.0f, static_cast<float>(td.height - 2u)));
            rx1 = static_cast<uint32_t>(std::clamp(std::ceil(rect[0] + rect[2]),
                                                   static_cast<float>(rx0 + 2u), static_cast<float>(td.width)));
            ry1 = static_cast<uint32_t>(std::clamp(std::ceil(rect[1] + rect[3]),
                                                   static_cast<float>(ry0 + 2u), static_cast<float>(td.height)));
        }
        const uint32_t rw = rx1 - rx0;
        const uint32_t rh = ry1 - ry0;
        outAreaFrac = static_cast<float>(static_cast<double>(rw) * static_cast<double>(rh) /
                                         std::max<double>(static_cast<double>(td.width) * static_cast<double>(td.height), 1.0));
        if (rw >= rh) {
            outGW = std::clamp(rw, 2u, 64u);
            outGH = std::clamp(static_cast<uint32_t>(std::lround(
                static_cast<double>(outGW) * static_cast<double>(rh) / std::max<double>(rw, 1.0))), 2u, 64u);
        } else {
            outGH = std::clamp(rh, 2u, 64u);
            outGW = std::clamp(static_cast<uint32_t>(std::lround(
                static_cast<double>(outGH) * static_cast<double>(rw) / std::max<double>(rh, 1.0))), 2u, 64u);
        }

        PrintMeterGridParamsGPU params{};
        params.width    = td.width;
        params.height   = td.height;
        params.grid_w   = outGW;
        params.grid_h   = outGH;
        params.rect_x0  = rx0;
        params.rect_y0  = ry0;
        params.rect_x1  = rx1;
        params.rect_y1  = ry1;
        params.lut_dim  = 33u;
        params.is_scan  = is_scan ? 1u : 0u;
        params.opaque_d = (opaque_density > 1.0f) ? opaque_density : 4.0f;
        for (int i = 0; i < 3; ++i) {
            params.src_d_max[i]        = mat.nominal_dmax[i];
            params.silver_recv_attn[i] = agAttn[i];
            params.base_logh_shift[i]  = 0.0f; // Meter raw receiver logH BEFORE user CMY/warmth/trim!
        }

        auto pso = isMono ? pso_meter_grid_mono_ : pso_meter_grid_;
        const bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bufs[2] = {
                BufferBinding::inlineBytes(&params, sizeof(params)),
                {meter_grid_buf_, 0}
            };
            TextureBinding texs[2] = {{srcTex}, {lutRecv}};
            enc.dispatchCompute(pso, {bufs, texs, {}}, outGW * 8u, outGH * 8u, 1u, 8u, 8u, 1u);
        });
        if (!ok) return false;
        const size_t nFloats4 = static_cast<size_t>(outGW) * static_cast<size_t>(outGH) + 1u;
        outGrid.resize(nFloats4);
        return device_.readbackBuffer(meter_grid_buf_,
                                      std::span<uint8_t>(reinterpret_cast<uint8_t*>(outGrid.data()),
                                                         nFloats4 * sizeof(Float4)));
    };

    std::vector<Float4> primaryGrid;
    uint32_t gw = 0u, gh = 0u;
    float areaFrac = 1.0f;
    if (!dispatchRaw(tone_ctrl.meter_rect_px, primaryGrid, gw, gh, areaFrac)) {
        return {};
    }

    // For tiny spot meter boxes (<40% of frame), also sample full frame for crossover + global black anchor
    // so spot metering on a subject's face keeps natural skin color and velvety global blacks!
    std::vector<Float4> globalGrid;
    uint32_t ggw = 0u, ggh = 0u;
    if (tone_ctrl.explicit_meter_rect && areaFrac < 0.40f) {
        float unusedFrac = 1.0f;
        (void)dispatchRaw({0.0f, 0.0f, 0.0f, 0.0f}, globalGrid, ggw, ggh, unusedFrac);
    }

    PrintToneSceneMetrics metrics = PrintToneSolver::extractDigitalRefMetricsFromGrid(
        primaryGrid, gw, gh, anchorLH, kPerStop, is_scan, isMono,
        tone_ctrl.explicit_meter_rect,
        globalGrid, ggw, ggh);
    if (out_metrics) *out_metrics = metrics;
    if (out_k_per_stop) *out_k_per_stop = kPerStop;
    return PrintToneSolver::solveDigitalReferenceTone(
        metrics, kPerStop, tone_ctrl, cfg.shadow_detail, cfg.highlight_detail, is_scan, isMono);
}

ViewingBpcParamsGPU OpticalPrintPipeline::resolveDirectViewPaperBpc(const FilmMaterial& paper_mat,
                                                                    const Spectrum81& view_lamp,
                                                                    float surface_reflectance,
                                                                    int32_t bpc_mode,
                                                                    std::array<float, 2>* out_white_oklab)
{
    const float effSurfaceRefl = std::clamp(surface_reflectance, 0.0f, 0.25f);
    auto lutXYZ = lut_cache_.getOrBuildPrintToXYZLUT(paper_mat, view_lamp, false, true, 0.0f, nullptr, false,
                                                     false, false, effSurfaceRefl);
    if (!lutXYZ.valid()) return {};
    SpectralLUTCache::ScopedPin pinXYZ(lut_cache_, lutXYZ);

    std::array<Float4, 256> linearRamp{};
    for (int i = 0; i < 256; ++i) {
        const float u = static_cast<float>(i) / 255.0f;
        linearRamp[i] = {
            u * paper_mat.nominal_dmax[0],
            u * paper_mat.nominal_dmax[1],
            u * paper_mat.nominal_dmax[2],
            0.0f
        };
    }
    std::array<float, 3> dMax = {paper_mat.nominal_dmax[0], paper_mat.nominal_dmax[1], paper_mat.nominal_dmax[2]};
    PaperCalibration cal = probePaperCalibration(lutXYZ, linearRamp, dMax, 0.0f, 1.0f, 0.0f, 1.0f, 0.0f, false);
    if (!cal.valid) return {};
    if (out_white_oklab) *out_white_oklab = cal.white_oklab_ab;
    return cal.buildViewingBpc(bpc_mode, effSurfaceRefl, true);
}

PrintRenderResult OpticalPrintPipeline::renderTransmissionPrintFast(const DevelopedFilm& source_film,
                                                                    const TransmissionPrintConfig& cfg,
                                                                    GpuTextureHandle out_display_tex,
                                                                    const OutputEffectsControls& effects,
                                                                    uint32_t full_w,
                                                                    uint32_t full_h,
                                                                    uint32_t roi_x,
                                                                    uint32_t roi_y,
                                                                    uint32_t dev_apron_x,
                                                                    uint32_t dev_apron_y)
{
    PrintRenderResult res{};
    if (!source_film.density_tex.valid() || !source_film.material || !out_display_tex.valid()) return res;
    if (!pso_print_expose_color_.valid() && !initPipelines(false)) return res;

    // Supports both 3-layer color DevelopedFilm (RGBA16Uint) and monochrome MonoSilver DevelopedFilm (R32Float).
    GpuTextureHandle srcTex{source_film.density_tex.id};
    TextureDesc srcDesc = device_.textureDesc(srcTex);
    TextureDesc outDesc = device_.textureDesc(out_display_tex);
    const bool isMonoR32F = (source_film.material->layout == DensityLayout::MonoSilver && srcDesc.format == PixelFormat::R32Float);
    if (!isMonoR32F && (source_film.material->layout == DensityLayout::MonoSilver || srcDesc.format != PixelFormat::RGBA16Uint)) return res;
    if (srcDesc.width == 0 || outDesc.width == 0) return res;
    if (dev_apron_x + outDesc.width > srcDesc.width || dev_apron_y + outDesc.height > srcDesc.height) return res;

    auto printStock = pack_.resolveTransmissionPrint(cfg.print_id);
    if (!printStock || !printStock->material) return res;

    std::array<float, 3> baseTiming{};
    Spectrum81 printerLamp = resolveTransmissionPrinterLamp(*source_film.material, *printStock, cfg, &baseTiming);
    Spectrum81 viewLamp = cfg.use_xenon_viewing_lamp
        ? illuminantXenonProjectionNorm()
        : viewingLampForKelvin(cfg.viewing_kelvin);

    bool useLadWhite = cfg.adapt_to_lad_white && printStock->has_lad_aim && !printStock->is_intermediate;
    std::array<float, 3> contrastScale = {1.0f, 1.0f, 1.0f};
    if (cfg.print_correction > 1e-5f) {
        auto optStock = pack_.resolveFilmStock(source_film.material->id, 0.0f);
        const auto refViewLamp = illuminantXenonProjectionNorm();
        contrastScale = computeNeutralPrintingBalance(
            *source_film.material, optStock ? &(*optStock) : nullptr,
            *printStock->material, printStock->hd_curves, printStock->spectral_sensitivities,
            printerLamp, refViewLamp, {0.0f, 0.0f, 0.0f}, cfg.callier_blend,
            printStock->curves_are_status_a, printStock->curves_are_status_a || printStock->curves_exclude_base, useLadWhite, cfg.print_correction);
    }
    std::array<float, 3> effTiming = {
        contrastScale[0] * baseTiming[0],
        contrastScale[1] * baseTiming[1],
        contrastScale[2] * baseTiming[2]
    };
    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*source_film.material,
                                                                printStock->spectral_sensitivities,
                                                                printerLamp,
                                                                effTiming,
                                                                cfg.callier_blend,
                                                                nullptr,
                                                                contrastScale);
    if (!lutFilmToRecv.valid()) return res;
    SpectralLUTCache::ScopedPin pin1(lut_cache_, lutFilmToRecv);
    auto lutPrintToXYZ = lut_cache_.getOrBuildPrintToXYZLUT(*printStock->material,
                                                            viewLamp,
                                                            false,
                                                            true,
                                                            0.0f,
                                                            nullptr,
                                                            useLadWhite,
                                                            printStock->curves_are_status_a);
    if (!lutPrintToXYZ.valid()) return res;
    SpectralLUTCache::ScopedPin pin2(lut_cache_, lutPrintToXYZ);

    float lhMin = -1.5f, lhMax = 1.5f;
    auto hdTable = buildCurveTable256(printStock->hd_curves, lhMin, lhMax);

    auto silverAttn = SpectralLUTCache::computeSilverReceiverAttenuation(*source_film.material,
                                                                         printStock->spectral_sensitivities,
                                                                         printerLamp,
                                                                         cfg.callier_blend);
    for (int i = 0; i < 3; ++i) silverAttn[i] *= contrastScale[i];

    FusedPrintParamsGPU fp{};
    fp.width              = outDesc.width;
    fp.height             = outDesc.height;
    fp.lut_dim            = 33u;
    fp.curve_n            = 256u;
    fp.logh_min           = lhMin;
    fp.logh_max           = lhMax;
    fp.enable_cholesky_gh = (cfg.enable_cholesky_gh && source_film.missing_grain_var.active) ? 1u : 0u;
    fp.luma_corr_share    = source_film.missing_grain_var.luma_corr_share;
    for (int i = 0; i < 3; ++i) {
        fp.src_d_max[i]        = source_film.material->nominal_dmax[i];
        fp.print_d_max[i]      = printStock->material->nominal_dmax[i];
        fp.silver_recv_attn[i] = silverAttn[i];
    }
    const bool toneActive = cfg.tone_state.valid && ((cfg.tone_state.tone.flags_and_pad[0] & 1u) != 0u);
    float evLogH = toneActive ? 0.0f : (cfg.print_exposure_ev * kLog10Of2);
    const bool beamsCarriedLights = cfg.use_additive_printer && !cfg.use_custom_printer_lamp;
    fp.logh_shift[0] = (beamsCarriedLights ? 0.0f : (cfg.printer_lights_rgb[0] - 25.0f) * 0.025f) + evLogH;
    fp.logh_shift[1] = (beamsCarriedLights ? 0.0f : (cfg.printer_lights_rgb[1] - 25.0f) * 0.025f) + evLogH;
    fp.logh_shift[2] = (beamsCarriedLights ? 0.0f : (cfg.printer_lights_rgb[2] - 25.0f) * 0.025f) + evLogH;
    fp.logh_shift[3] = std::max(cfg.preflash_linear_h, 0.0f);
    fp.viewing_flare[0] = cfg.viewing_flare;
    fp.viewing_flare[1] = std::clamp(cfg.shadow_detail, 0.0f, 1.0f);
    fp.viewing_flare[2] = std::clamp(cfg.highlight_detail, 0.0f, 1.0f);
    const bool printPosWorking = (printStock->hd_curves[0].density.size() >= 2 &&
                                  printStock->hd_curves[0].density.back() < printStock->hd_curves[0].density.front());
    fp.viewing_flare[3] = printPosWorking ? -1.0f : 1.0f;
    const float printMtfMM = resolveMediumMtfMM(cfg.print_mtf_sigma_mm, kDefaultTransmissionPrintMtfMM);
    const float ghVarScale = mediumMtfGrainVarScale(printMtfMM, 0.0f);
    for (int i = 0; i < 16; ++i) {
        fp.missing_var[i][0] = source_film.missing_grain_var.var_by_density[0][i] * ghVarScale;
        fp.missing_var[i][1] = source_film.missing_grain_var.var_by_density[1][i] * ghVarScale;
        fp.missing_var[i][2] = source_film.missing_grain_var.var_by_density[2][i] * ghVarScale;
    }
    fp.full_and_roi[0] = (full_w > 0u) ? full_w : outDesc.width;
    fp.full_and_roi[1] = (full_h > 0u) ? full_h : outDesc.height;
    fp.full_and_roi[2] = roi_x;
    fp.full_and_roi[3] = roi_y;
    DisplayControls effDisplay = cfg.display;
    if (cfg.tone_state.valid) {
        fp.tone = cfg.tone_state.tone;
        fp.bpc  = cfg.tone_state.bpc;
        if (effDisplay.medium_white_a == 0.0f && effDisplay.medium_white_b == 0.0f) {
            effDisplay.medium_white_a = cfg.tone_state.medium_white_oklab[0];
            effDisplay.medium_white_b = cfg.tone_state.medium_white_oklab[1];
        }
    }
    fp.grade   = makeOutputGradeGPU(cfg.grade);
    fp.display = makeDisplayParamsGPU(effDisplay, roi_x, roi_y);

    double gpuMs = 0.0;
    const BufferBinding hdBind = BufferBinding::inlineBytes(hdTable.data(),
                                                            static_cast<uint32_t>(hdTable.size() * sizeof(Float4)));
    const float pxPerMM = (source_film.domain.px_per_mm_x > 0.0f)
        ? source_film.domain.px_per_mm_x
        : (static_cast<float>(srcDesc.width) / 36.0f);

    if (!effects.isActive()) {
        std::string fsStem  = isMonoR32F ? "fused_print_display_mono_frag" : "fused_print_display_frag";
        std::string fsEntry = isMonoR32F ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag";
        auto pso = getOrCreateRenderPipeline(fsStem, fsEntry, outDesc.format, false);
        if (!pso.valid()) {
            return res;
        }
        const bool hullActive = isSDRBoundedDeliveryActive(effDisplay);
        auto gamutHullTex = lut_cache_.getOrBuildGamutHullTexture(
            static_cast<uint32_t>(resolveEffectiveLimitGamut(effDisplay)),
            effDisplay.code_lo, effDisplay.code_hi, hullActive);
        if (!gamutHullTex.valid()) return res;
        SpectralLUTCache::ScopedPin pinHull(lut_cache_, gamutHullTex);
        const MediumMtf2DParamsGPU mtfP = buildMediumMtf2DParams(
            srcDesc.width, srcDesc.height, outDesc.width, outDesc.height,
            dev_apron_x, dev_apron_y, printMtfMM, pxPerMM, 0.0f);
        const bool runMediumMtf = (mtfP.radius > 0);
        const bool needsCrop = !runMediumMtf &&
            (srcDesc.width != outDesc.width || srcDesc.height != outDesc.height ||
             dev_apron_x != 0u || dev_apron_y != 0u);
        std::optional<TransientTexturePool::Lease> mediumSrcLease;
        GpuTextureHandle sampleSrcTex = srcTex;
        if (runMediumMtf) {
            mediumSrcLease.emplace(pool_.acquire({outDesc.width, outDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                                  TextureUsage::Sampled | TextureUsage::Storage, "PrintMediumMtfOut"}));
            if (!mediumSrcLease->valid()) return res;
            sampleSrcTex = mediumSrcLease->handle();
        } else if (needsCrop) {
            mediumSrcLease.emplace(pool_.acquire({outDesc.width, outDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                                  TextureUsage::Sampled | TextureUsage::CopyDst, "PrintCroppedSrc"}));
            if (!mediumSrcLease->valid()) return res;
            sampleSrcTex = mediumSrcLease->handle();
        }
        DispatchStats st{};
        res.ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            if (runMediumMtf) {
                BufferBinding bM[1] = {BufferBinding::inlineBytes(&mtfP, sizeof(mtfP))};
                TextureBinding tM[2] = {{srcTex}, {sampleSrcTex}};
                enc.dispatchCompute(isMonoR32F ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                    {bM, tM, {}}, outDesc.width, outDesc.height, 1, 16, 16, 1);
            } else if (needsCrop) {
                enc.copyTexture2DRegion(srcTex, dev_apron_x, dev_apron_y, sampleSrcTex, 0u, 0u, outDesc.width, outDesc.height);
            }
            BufferBinding bufs[2] = {BufferBinding::inlineBytes(&fp, sizeof(fp)), hdBind};
            TextureBinding texs[4] = {{sampleSrcTex}, {lutFilmToRecv}, {lutPrintToXYZ}, {gamutHullTex}};
            enc.drawFullscreenFragment(pso, out_display_tex, {bufs, texs, {}});
        }, &st);
        gpuMs = st.gpu_ms;
    } else {
        std::optional<TransientTexturePool::Lease> mtfLease;
        GpuTextureHandle fxDevSrc = srcTex;
        const MediumMtf2DParamsGPU mtfP = buildMediumMtf2DParams(
            srcDesc.width, srcDesc.height, srcDesc.width, srcDesc.height,
            0u, 0u, printMtfMM, pxPerMM, 0.0f);
        if (mtfP.radius > 0) {
            mtfLease.emplace(pool_.acquire({srcDesc.width, srcDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
                                            "PrintFxMediumMtf"}));
            if (!mtfLease->valid()) return res;
            DispatchStats stM{};
            bool mOk = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                BufferBinding bM[1] = {BufferBinding::inlineBytes(&mtfP, sizeof(mtfP))};
                TextureBinding tM[2] = {{srcTex}, {mtfLease->handle()}};
                enc.dispatchCompute(isMonoR32F ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                    {bM, tM, {}}, srcDesc.width, srcDesc.height, 1, 16, 16, 1);
            }, &stM);
            if (!mOk) return res;
            gpuMs += stM.gpu_ms;
            fxDevSrc = mtfLease->handle();
        }
        auto ubo = uploadPod(device_, fp, "FusedPrintUBO");
        auto linPso = isMonoR32F ? pso_print_display_mono_linear_ : pso_print_display_linear_;
        double fxMs = 0.0;
        res.ok = runEffectsDelivery(
            fxDevSrc, out_display_tex, linPso,
            [&](uint32_t w, uint32_t h) {
                fp.width  = w;
                fp.height = h;
                device_.uploadBuffer(ubo, {reinterpret_cast<const uint8_t*>(&fp), sizeof(fp)});
            },
            [&](IGpuCommandEncoder& enc, GpuTextureHandle devIn, GpuTextureHandle linOut, uint32_t w, uint32_t h) {
                BufferBinding bL[2] = {{ubo, 0}, hdBind};
                TextureBinding tL[4] = {{devIn}, {lutFilmToRecv}, {lutPrintToXYZ}, {linOut}};
                enc.dispatchCompute(linPso, {bL, tL, {}}, w, h, 1, 16, 16, 1);
            },
            effects, effDisplay, full_w, full_h, roi_x, roi_y, dev_apron_x, dev_apron_y, fxMs);
        gpuMs += fxMs;
        device_.destroyBuffer(ubo);
    }

    res.gpu_ms = gpuMs;
    return res;
}

IntermediateDevelopResult OpticalPrintPipeline::developTransmissionPrintSpatial(const DevelopedFilm& source_film,
                                                                                const TransmissionPrintConfig& cfg)
{
    IntermediateDevelopResult res{};
    if (!source_film.density_tex.valid() || !source_film.material) return res;
    if (!pso_print_expose_color_.valid() && !initPipelines(false)) return res;

    GpuTextureHandle srcTex{source_film.density_tex.id};
    TextureDesc sd = device_.textureDesc(srcTex);
    if (source_film.material->layout == DensityLayout::MonoSilver || sd.format != PixelFormat::RGBA16Uint) return res;
    if (sd.width == 0 || sd.height == 0) return res;

    auto printStock = pack_.resolveTransmissionPrint(cfg.print_id);
    if (!printStock || !printStock->material) return res;

    std::array<float, 3> baseTiming{};
    Spectrum81 printerLamp = resolveTransmissionPrinterLamp(*source_film.material, *printStock, cfg, &baseTiming);
    std::array<float, 3> contrastScale = {1.0f, 1.0f, 1.0f};
    if (cfg.print_correction > 1e-5f) {
        auto optStock = pack_.resolveFilmStock(source_film.material->id, 0.0f);
        const bool useLadW = cfg.adapt_to_lad_white && printStock->has_lad_aim && !printStock->is_intermediate;
        contrastScale = computeNeutralPrintingBalance(
            *source_film.material, optStock ? &(*optStock) : nullptr,
            *printStock->material, printStock->hd_curves, printStock->spectral_sensitivities,
            printerLamp, illuminantXenonProjectionNorm(), {0.0f, 0.0f, 0.0f}, cfg.callier_blend,
            printStock->curves_are_status_a, printStock->curves_are_status_a || printStock->curves_exclude_base, useLadW, cfg.print_correction);
    }
    std::array<float, 3> effTiming = {
        contrastScale[0] * baseTiming[0],
        contrastScale[1] * baseTiming[1],
        contrastScale[2] * baseTiming[2]
    };
    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*source_film.material,
                                                                printStock->spectral_sensitivities,
                                                                printerLamp,
                                                                effTiming,
                                                                cfg.callier_blend,
                                                                nullptr,
                                                                contrastScale);
    if (!lutFilmToRecv.valid()) return res;
    SpectralLUTCache::ScopedPin pin1(lut_cache_, lutFilmToRecv);

    auto expTex = pool_.acquire({sd.width, sd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                 TextureUsage::Sampled | TextureUsage::Storage, "PrintExpLinear"});
    auto tmpTex = pool_.acquire({sd.width, sd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                 TextureUsage::Sampled | TextureUsage::Storage, "PrintMtfTmp"});
    auto mtfTex = pool_.acquire({sd.width, sd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                 TextureUsage::Sampled | TextureUsage::Storage, "PrintMtfOut"});

    GpuTextureHandle outDevTex = device_.createTexture({
        sd.width, sd.height, 1, PixelFormat::RGBA16Uint, TextureDim::Tex2D,
        TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
        "DevelopedPrintU16"
    });
    if (!outDevTex.valid()) return res;

    auto silverAttn = SpectralLUTCache::computeSilverReceiverAttenuation(*source_film.material,
                                                                         printStock->spectral_sensitivities,
                                                                         printerLamp,
                                                                         cfg.callier_blend);
    for (int i = 0; i < 3; ++i) silverAttn[i] *= contrastScale[i];
    const bool isFinalGen = !printStock->is_intermediate;
    const bool toneActive = isFinalGen && cfg.tone_state.valid && ((cfg.tone_state.tone.flags_and_pad[0] & 1u) != 0u);
    float evLogH = toneActive ? 0.0f : (cfg.print_exposure_ev * kLog10Of2);
    float toneShiftLogH = 0.0f;
    if (toneActive) {
        const float signDir = (cfg.tone_state.tone.anchors[1] < 0.0f) ? -1.0f : 1.0f;
        toneShiftLogH = -signDir * cfg.tone_state.tone.anchors[0];
    }
    PrintExposeParamsGPU ep{};
    ep.width            = sd.width;
    ep.height           = sd.height;
    ep.lut_dim          = 33u;
    ep.d_max            = {source_film.material->nominal_dmax[0], source_film.material->nominal_dmax[1],
                           source_film.material->nominal_dmax[2], 0.0f};
    ep.silver_recv_attn = {silverAttn[0], silverAttn[1], silverAttn[2], 0.0f};
    const bool beamsCarriedLights = cfg.use_additive_printer && !cfg.use_custom_printer_lamp;
    ep.logh_shift       = {
        (beamsCarriedLights ? 0.0f : (cfg.printer_lights_rgb[0] - 25.0f) * 0.025f) + evLogH + toneShiftLogH,
        (beamsCarriedLights ? 0.0f : (cfg.printer_lights_rgb[1] - 25.0f) * 0.025f) + evLogH + toneShiftLogH,
        (beamsCarriedLights ? 0.0f : (cfg.printer_lights_rgb[2] - 25.0f) * 0.025f) + evLogH + toneShiftLogH,
        std::max(cfg.preflash_linear_h, 0.0f)
    };
    auto uboExp = uploadPod(device_, ep, "PrintExposeUBO");

    float pxPerMM = (source_film.domain.px_per_mm_x > 0.0f) ? source_film.domain.px_per_mm_x : (static_cast<float>(sd.width) / 24.89f);
    const float effPrintMtfMM = resolveMediumMtfMM(cfg.print_mtf_sigma_mm, kDefaultTransmissionPrintMtfMM);
    float mtfSigPx = (effPrintMtfMM > 0.0f) ? (effPrintMtfMM * pxPerMM) : 0.0f;
    int mtfRad = (mtfSigPx > 0.05f) ? clampCeilToInt(3.0f * mtfSigPx, 1, 48) : 0;
    BlurParamsGPU bh{sd.width, sd.height, 1, 0, {mtfSigPx, mtfSigPx, mtfSigPx, 0.0f}, mtfRad, 0, 0, 0};
    BlurParamsGPU bv{sd.width, sd.height, 0, 1, {mtfSigPx, mtfSigPx, mtfSigPx, 0.0f}, mtfRad, 0, 0, 0};
    auto uboBh = uploadPod(device_, bh, "PrintBlurH");
    auto uboBv = uploadPod(device_, bv, "PrintBlurV");

    float lhMin = -1.5f, lhMax = 1.5f;
    auto hdTable = buildCurveTable256(printStock->hd_curves, lhMin, lhMax);
    auto bufHd = device_.createBuffer({hdTable.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "PrintDevHd256"});
    device_.uploadBuffer(bufHd, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(hdTable.data()),
                                                         hdTable.size() * sizeof(Float4)));

    PrintDevelopParamsGPU dp{};
    dp.width         = sd.width;
    dp.height        = sd.height;
    dp.curve_n       = 256u;
    dp.mode          = 0u;
    dp.logh_min      = lhMin;
    dp.logh_max      = lhMax;
    dp.frame_seed    = cfg.frame_seed;
    dp.grain_sigma48 = cfg.print_grain_sigma48;
    dp.grain_geom[0] = pxPerMM;
    dp.grain_geom[1] = pxPerMM;
    dp.grain_geom[2] = 0.002f;
    dp.grain_geom[3] = 0.60f;
    dp.origin_x      = source_film.domain.roi_x;
    dp.origin_y      = source_film.domain.roi_y;
    dp.full_width    = (source_film.domain.full_width_px  > 0) ? source_film.domain.full_width_px  : sd.width;
    dp.full_height   = (source_film.domain.full_height_px > 0) ? source_film.domain.full_height_px : sd.height;
    if (toneActive) {
        dp.flags_and_pad[0] = 1u;
        dp.tone             = cfg.tone_state.tone;
    }
    auto uboDev = uploadPod(device_, dp, "PrintDevUBO");

    DispatchStats st{};
    res.ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        BufferBinding bE[1] = {{uboExp, 0}};
        TextureBinding tE[3] = {{srcTex}, {lutFilmToRecv}, {expTex.handle()}};
        enc.dispatchCompute(pso_print_expose_color_, {bE, tE, {}}, sd.width, sd.height, 1, 16, 16, 1);

        GpuTextureHandle devIn = expTex.handle();
        if (mtfRad > 0) {
            BufferBinding bH[1] = {{uboBh, 0}};
            TextureBinding tH[2] = {{expTex.handle()}, {tmpTex.handle()}};
            enc.dispatchCompute(pso_blur_, {bH, tH, {}}, sd.width, sd.height, 1, 16, 16, 1);
            BufferBinding bV[1] = {{uboBv, 0}};
            TextureBinding tV[2] = {{tmpTex.handle()}, {mtfTex.handle()}};
            enc.dispatchCompute(pso_blur_, {bV, tV, {}}, sd.width, sd.height, 1, 16, 16, 1);
            devIn = mtfTex.handle();
        }

        BufferBinding bD[2] = {{uboDev, 0}, {bufHd, 0}};
        TextureBinding tD[2] = {{devIn}, {outDevTex}};
        enc.dispatchCompute(pso_print_develop_u16_, {bD, tD, {}}, sd.width, sd.height, 1, 16, 16, 1);
    }, &st);

    device_.destroyBuffer(uboExp);
    device_.destroyBuffer(uboBh);
    device_.destroyBuffer(uboBv);
    device_.destroyBuffer(uboDev);
    device_.destroyBuffer(bufHd);

    if (!res.ok) {
        device_.destroyTexture(outDevTex);
        return res;
    }

    res.gpu_ms = st.gpu_ms;
    res.developed.density_tex  = {outDevTex.id};
    res.developed.encoding     = DensityEncoding{};
    res.developed.material     = printStock->material;
    res.developed.domain       = source_film.domain;
    res.developed.exposure_ref = source_film.exposure_ref;
    res.developed.frame_seed   = cfg.frame_seed;
    return res;
}

PrintRenderResult OpticalPrintPipeline::renderDevelopedDirectView(const DevelopedFilm& film,
                                                                  const Spectrum81& viewing_lamp,
                                                                  bool adapt_to_lad_white,
                                                                  bool normalize_to_clear_base,
                                                                  float viewing_flare,
                                                                  const OutputGradeControls& grade,
                                                                  const DisplayControls& display,
                                                                  GpuTextureHandle out_display_tex,
                                                                  float exposure_gain_ev,
                                                                  bool invert_for_inspection,
                                                                  float callier_blend,
                                                                  const OutputEffectsControls& effects,
                                                                  uint32_t full_w,
                                                                  uint32_t full_h,
                                                                  uint32_t roi_x,
                                                                  uint32_t roi_y,
                                                                  uint32_t dev_apron_x,
                                                                  uint32_t dev_apron_y,
                                                                  float shadow_detail,
                                                                  float highlight_detail,
                                                                  float surface_reflectance,
                                                                  const ViewingBpcParamsGPU* optional_bpc)
{
    PrintRenderResult res{};
    if (!film.density_tex.valid() || !film.material || !out_display_tex.valid()) return res;
    if (!pso_dv_linear_.valid() && !initPipelines(false)) return res;

    GpuTextureHandle devTex{film.density_tex.id};
    TextureDesc devDesc = device_.textureDesc(devTex);
    TextureDesc outDesc = device_.textureDesc(out_display_tex);
    if (devDesc.width == 0 || outDesc.width == 0) return res;
    if (dev_apron_x + outDesc.width > devDesc.width || dev_apron_y + outDesc.height > devDesc.height) return res;

    const bool isMonoR32F = (film.material->layout == DensityLayout::MonoSilver && devDesc.format == PixelFormat::R32Float);
    auto lutXYZ = lut_cache_.getOrBuildPrintToXYZLUT(*film.material, viewing_lamp,
                                                     normalize_to_clear_base, true, callier_blend, nullptr,
                                                     adapt_to_lad_white, film.material->curves_are_status_a,
                                                     false, surface_reflectance);
    if (!lutXYZ.valid()) return res;
    SpectralLUTCache::ScopedPin pinXYZ(lut_cache_, lutXYZ);

    auto silverXYZ = SpectralLUTCache::computeSilverXYZAttenuation(*film.material, viewing_lamp, callier_blend);
    DirectViewParamsGPU dv{};
    dv.width                 = outDesc.width;
    dv.height                = outDesc.height;
    dv.lut_dim               = 33u;
    dv.invert_for_inspection = invert_for_inspection ? 1u : 0u;
    for (int i = 0; i < 3; ++i) {
        dv.d_max[i]           = film.material->nominal_dmax[i];
        dv.silver_xyz_attn[i] = silverXYZ[i];
    }
    dv.d_max[3]              = std::clamp(shadow_detail, 0.0f, 1.0f);
    dv.exposure_and_flare[0] = std::pow(2.0f, exposure_gain_ev);
    dv.exposure_and_flare[1] = viewing_flare;
    dv.exposure_and_flare[2] = isMonoR32F ? 1.0f : 0.0f;
    dv.exposure_and_flare[3] = std::clamp(highlight_detail, 0.0f, 1.0f);
    if (optional_bpc) {
        dv.bpc = *optional_bpc;
    }
    dv.grade                 = makeOutputGradeGPU(grade);
    dv.display               = makeDisplayParamsGPU(display, roi_x, roi_y);

    auto ubo = uploadPod(device_, dv, "DirectViewPrintUBO");
    double gpuMs = 0.0;

    if (!effects.isActive()) {
        std::string fsStem  = isMonoR32F ? "fused_direct_view_mono_frag" : "fused_direct_view_frag";
        std::string fsEntry = isMonoR32F ? "fusedDirectViewMonoFrag"     : "fusedDirectViewFrag";
        auto pso = getOrCreateRenderPipeline(fsStem, fsEntry, outDesc.format, false);
        if (!pso.valid()) {
            device_.destroyBuffer(ubo);
            return res;
        }
        const bool hullActive = isSDRBoundedDeliveryActive(display);
        auto gamutHullTex = lut_cache_.getOrBuildGamutHullTexture(
            static_cast<uint32_t>(resolveEffectiveLimitGamut(display)),
            display.code_lo, display.code_hi, hullActive);
        if (!gamutHullTex.valid()) {
            device_.destroyBuffer(ubo);
            return res;
        }
        SpectralLUTCache::ScopedPin pinHull(lut_cache_, gamutHullTex);
        const bool needsCrop = (devDesc.width != outDesc.width || devDesc.height != outDesc.height ||
                                dev_apron_x != 0u || dev_apron_y != 0u);
        std::optional<TransientTexturePool::Lease> croppedDev;
        GpuTextureHandle sampleDevTex = devTex;
        if (needsCrop) {
            croppedDev.emplace(pool_.acquire({outDesc.width, outDesc.height, 1, devDesc.format, TextureDim::Tex2D,
                                              TextureUsage::Sampled | TextureUsage::CopyDst, "DirectViewCroppedDev"}));
            if (!croppedDev->valid()) {
                device_.destroyBuffer(ubo);
                return res;
            }
            sampleDevTex = croppedDev->handle();
        }
        DispatchStats st{};
        res.ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            if (needsCrop) {
                enc.copyTexture2DRegion(devTex, dev_apron_x, dev_apron_y, sampleDevTex, 0u, 0u, outDesc.width, outDesc.height);
            }
            BufferBinding bufs[1] = {{ubo, 0}};
            TextureBinding texs[3] = {{sampleDevTex}, {lutXYZ}, {gamutHullTex}};
            enc.drawFullscreenFragment(pso, out_display_tex, {bufs, texs, {}});
        }, &st);
        gpuMs = st.gpu_ms;
    } else {
        auto linPso = isMonoR32F ? pso_dv_mono_linear_ : pso_dv_linear_;
        res.ok = runEffectsDelivery(
            devTex, out_display_tex, linPso,
            [&](uint32_t w, uint32_t h) {
                dv.width  = w;
                dv.height = h;
                device_.uploadBuffer(ubo, {reinterpret_cast<const uint8_t*>(&dv), sizeof(dv)});
            },
            [&](IGpuCommandEncoder& enc, GpuTextureHandle devIn, GpuTextureHandle linOut, uint32_t w, uint32_t h) {
                BufferBinding bL[1] = {{ubo, 0}};
                TextureBinding tL[3] = {{devIn}, {lutXYZ}, {linOut}};
                enc.dispatchCompute(linPso, {bL, tL, {}}, w, h, 1, 16, 16, 1);
            },
            effects, display, full_w, full_h, roi_x, roi_y, dev_apron_x, dev_apron_y, gpuMs);
    }

    res.gpu_ms = gpuMs;
    device_.destroyBuffer(ubo);
    return res;
}

PrintRenderResult OpticalPrintPipeline::renderReflectionPaperColorFast(const DevelopedFilm& source_film,
                                                                       const ReflectionPaperColorConfig& cfg,
                                                                       GpuTextureHandle out_display_tex,
                                                                       const OutputEffectsControls& effects,
                                                                       uint32_t full_w,
                                                                       uint32_t full_h,
                                                                       uint32_t roi_x,
                                                                       uint32_t roi_y,
                                                                       uint32_t dev_apron_x,
                                                                       uint32_t dev_apron_y)
{
    PrintRenderResult res{};
    if (!source_film.density_tex.valid() || !source_film.material || !out_display_tex.valid()) return res;
    if (!pso_print_expose_color_.valid() && !initPipelines(false)) return res;

    // Supports both 3-layer color DevelopedFilm (RGBA16Uint) and monochrome MonoSilver DevelopedFilm (R32Float).
    GpuTextureHandle srcTex{source_film.density_tex.id};
    TextureDesc srcDesc = device_.textureDesc(srcTex);
    TextureDesc outDesc = device_.textureDesc(out_display_tex);
    const bool isMonoR32F = (source_film.material->layout == DensityLayout::MonoSilver && srcDesc.format == PixelFormat::R32Float);
    if (!isMonoR32F && (source_film.material->layout == DensityLayout::MonoSilver || srcDesc.format != PixelFormat::RGBA16Uint)) return res;
    if (srcDesc.width == 0 || outDesc.width == 0) return res;
    if (dev_apron_x + outDesc.width > srcDesc.width || dev_apron_y + outDesc.height > srcDesc.height) return res;

    auto paper = pack_.resolveReflectionPaper(cfg.paper_id);
    if (!paper || paper->is_monochrome || paper->components.empty() ||
        paper->components[0].spectral_sensitivities.size() < 3 ||
        paper->components[0].curves.size() < 3) {
        return res;
    }

    std::array<Spectrum81, 3> paperSens = {
        paper->components[0].spectral_sensitivities[0],
        paper->components[0].spectral_sensitivities[1],
        paper->components[0].spectral_sensitivities[2]
    };
    std::array<SampledCurve1D, 3> paperCurves = {
        paper->components[0].curves[0],
        paper->components[0].curves[1],
        paper->components[0].curves[2]
    };

    const bool usePrinter = cfg.use_printer_profile;
    Spectrum81 enlargerLamp = usePrinter
        ? evaluatePrinterProfileSpectrum(cfg.enlarger_kelvin, cfg.printer_magenta, cfg.printer_yellow)
        : planckianIlluminantNorm(cfg.enlarger_kelvin);
    Spectrum81 timingLamp = usePrinter
        ? evaluatePrinterProfileSpectrum(3200.0f, 0.4f, 0.5f)
        : enlargerLamp;
    Spectrum81 viewLamp = viewingLampForKelvin(cfg.viewing_kelvin);
    const bool useSubstrate = cfg.use_paper_substrate || (cfg.surface_reflectance > 0.0f);
    const float effSurfaceRefl = std::clamp(cfg.surface_reflectance, 0.0f, 0.25f);

    uint64_t calKey = fnv1a(&source_film.material->content_hash, sizeof(source_film.material->content_hash), 0x8A41C0E1ull);
    calKey = fnv1a(cfg.paper_id.data(), cfg.paper_id.size(), calKey);
    calKey = fnv1a(&cfg.enlarger_kelvin, sizeof(cfg.enlarger_kelvin), calKey);
    calKey = fnv1a(&cfg.viewing_kelvin, sizeof(cfg.viewing_kelvin), calKey);
    calKey = fnv1a(&cfg.callier_blend, sizeof(cfg.callier_blend), calKey);
    calKey = fnv1a(&cfg.print_correction, sizeof(cfg.print_correction), calKey);
    calKey = fnv1a(&useSubstrate, sizeof(useSubstrate), calKey);
    calKey = fnv1a(&usePrinter, sizeof(usePrinter), calKey);

    std::shared_ptr<FilmMaterial> paperMat;
    std::array<float, 3> ra4BaseTiming{};
    std::array<float, 3> contrastScale{1.0f, 1.0f, 1.0f};
    float paperMidLogH = 0.0f;
    if (auto it = ra4_cal_cache_.find(calKey); it != ra4_cal_cache_.end()) {
        paperMat      = it->second.paper_mat;
        ra4BaseTiming = it->second.base_timing;
        contrastScale = it->second.contrast_scale;
        paperMidLogH  = it->second.paper_mid_logh;
    } else {
        paperMat = buildReflectionPaperMaterial(*paper, useSubstrate);
        std::array<float, 3> srcMidLogE{0.0f, 0.0f, 0.0f};
        std::array<float, 3> targetLogH{0.0f, 0.0f, 0.0f};
        auto rawTiming = computeSourceToRa4TimingOffset(*source_film.material, *paperMat, paperCurves, paperSens,
                                                        timingLamp, viewLamp, cfg.callier_blend,
                                                        paper->curves_exclude_base, &paperMidLogH,
                                                        &srcMidLogE, &targetLogH);
        if (!usePrinter && cfg.print_correction > 1e-5f) {
            auto optStock = pack_.resolveFilmStock(source_film.material->id, 0.0f);
            const Spectrum81 refView = paper->curves_exclude_base ? illuminantDaylightNorm(5003.0f) : viewLamp;
            contrastScale = computeNeutralPrintingBalance(
                *source_film.material, optStock ? &(*optStock) : nullptr,
                *paperMat, paperCurves, paperSens,
                timingLamp, refView, targetLogH, cfg.callier_blend,
                false, paper->curves_exclude_base, false, cfg.print_correction);
        }
        for (int c = 0; c < 3; ++c) {
            ra4BaseTiming[c] = targetLogH[c] - contrastScale[c] * srcMidLogE[c];
        }
        (void)rawTiming;
        if (ra4_cal_cache_.size() >= 64) ra4_cal_cache_.clear();
        ra4_cal_cache_.emplace(calKey, CachedRa4Calibration{paperMat, ra4BaseTiming, contrastScale, paperMidLogH});
    }
    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*source_film.material, paperSens, enlargerLamp,
                                                                ra4BaseTiming, cfg.callier_blend,
                                                                nullptr, contrastScale);
    if (!lutFilmToRecv.valid()) return res;
    SpectralLUTCache::ScopedPin pin1(lut_cache_, lutFilmToRecv);
    auto lutPaperToXYZ = lut_cache_.getOrBuildPrintToXYZLUT(*paperMat, viewLamp, false, true, 0.0f, nullptr, false,
                                                            false, false, effSurfaceRefl);
    if (!lutPaperToXYZ.valid()) return res;
    SpectralLUTCache::ScopedPin pin2(lut_cache_, lutPaperToXYZ);

    float lhMin = -3.0f, lhMax = 3.0f;
    auto hdTable = buildCurveTable256(paperCurves, lhMin, lhMax);

    auto silverAttn = SpectralLUTCache::computeSilverReceiverAttenuation(*source_film.material, paperSens,
                                                                         enlargerLamp, cfg.callier_blend);
    for (int i = 0; i < 3; ++i) silverAttn[i] *= contrastScale[i];

    const bool toneActive = cfg.tone_state.valid && ((cfg.tone_state.tone.flags_and_pad[0] & 1u) != 0u);
    float evLogH = toneActive ? 0.0f : (cfg.exposure_ev * kLog10Of2);
    FusedPrintParamsGPU fp{};
    fp.width              = outDesc.width;
    fp.height             = outDesc.height;
    fp.lut_dim            = 33u;
    fp.curve_n            = 256u;
    fp.logh_min           = lhMin;
    fp.logh_max           = lhMax;
    fp.enable_cholesky_gh = (cfg.enable_cholesky_gh && source_film.missing_grain_var.active) ? 1u : 0u;
    fp.luma_corr_share    = source_film.missing_grain_var.luma_corr_share;
    for (int i = 0; i < 3; ++i) {
        fp.src_d_max[i]        = source_film.material->nominal_dmax[i];
        fp.print_d_max[i]      = paperMat->nominal_dmax[i];
        fp.silver_recv_attn[i] = silverAttn[i];
    }
    fp.silver_recv_attn[3] = paperMidLogH;
    fp.logh_shift[0] = evLogH - (usePrinter ? 0.0f : cfg.dichroic_cmy[0] * 0.003f);
    fp.logh_shift[1] = evLogH - (usePrinter ? 0.0f : cfg.dichroic_cmy[1] * 0.003f);
    fp.logh_shift[2] = evLogH - (usePrinter ? 0.0f : cfg.dichroic_cmy[2] * 0.003f);
    fp.logh_shift[3] = std::max(cfg.preflash_linear_h, 0.0f);
    fp.viewing_flare[0] = (effSurfaceRefl > 0.0f) ? 0.0f : cfg.viewing_flare;
    fp.viewing_flare[1] = std::clamp(cfg.shadow_detail, 0.0f, 1.0f);
    fp.viewing_flare[2] = std::clamp(cfg.highlight_detail, 0.0f, 1.0f);
    const bool paperPosWorking = (paperCurves[0].density.size() >= 2 &&
                                  paperCurves[0].density.back() < paperCurves[0].density.front());
    fp.viewing_flare[3] = paperPosWorking ? -1.0f : 1.0f;
    const float defaultPaperMtfMM = (paper->paper_mtf_sigma_mm > 0.0f) ? paper->paper_mtf_sigma_mm : kDefaultReflectionPaperMtfMM;
    const float paperMtfMM = resolveMediumMtfMM(cfg.paper_mtf_sigma_mm, defaultPaperMtfMM);
    const float ghVarScale = mediumMtfGrainVarScale(paperMtfMM, 0.0f);
    for (int i = 0; i < 16; ++i) {
        fp.missing_var[i][0] = source_film.missing_grain_var.var_by_density[0][i] * ghVarScale;
        fp.missing_var[i][1] = source_film.missing_grain_var.var_by_density[1][i] * ghVarScale;
        fp.missing_var[i][2] = source_film.missing_grain_var.var_by_density[2][i] * ghVarScale;
    }
    fp.full_and_roi[0] = (full_w > 0u) ? full_w : outDesc.width;
    fp.full_and_roi[1] = (full_h > 0u) ? full_h : outDesc.height;
    fp.full_and_roi[2] = roi_x;
    fp.full_and_roi[3] = roi_y;
    DisplayControls effDisplay = cfg.display;
    if (cfg.tone_state.valid) {
        fp.tone = cfg.tone_state.tone;
        fp.bpc  = cfg.tone_state.bpc;
        if (effDisplay.medium_white_a == 0.0f && effDisplay.medium_white_b == 0.0f) {
            effDisplay.medium_white_a = cfg.tone_state.medium_white_oklab[0];
            effDisplay.medium_white_b = cfg.tone_state.medium_white_oklab[1];
        }
    }
    fp.grade   = makeOutputGradeGPU(cfg.grade);
    fp.display = makeDisplayParamsGPU(effDisplay, roi_x, roi_y);

    double gpuMs = 0.0;
    const BufferBinding hdBind = BufferBinding::inlineBytes(hdTable.data(),
                                                            static_cast<uint32_t>(hdTable.size() * sizeof(Float4)));
    const float pxPerMM = (source_film.domain.px_per_mm_x > 0.0f)
        ? source_film.domain.px_per_mm_x
        : (static_cast<float>(srcDesc.width) / 36.0f);

    if (!effects.isActive()) {
        std::string fsStem  = isMonoR32F ? "fused_print_display_mono_frag" : "fused_print_display_frag";
        std::string fsEntry = isMonoR32F ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag";
        auto pso = getOrCreateRenderPipeline(fsStem, fsEntry, outDesc.format, false);
        if (!pso.valid()) {
            return res;
        }
        const bool hullActive = isSDRBoundedDeliveryActive(effDisplay);
        auto gamutHullTex = lut_cache_.getOrBuildGamutHullTexture(
            static_cast<uint32_t>(resolveEffectiveLimitGamut(effDisplay)),
            effDisplay.code_lo, effDisplay.code_hi, hullActive);
        if (!gamutHullTex.valid()) return res;
        SpectralLUTCache::ScopedPin pinHull(lut_cache_, gamutHullTex);
        const MediumMtf2DParamsGPU mtfP = buildMediumMtf2DParams(
            srcDesc.width, srcDesc.height, outDesc.width, outDesc.height,
            dev_apron_x, dev_apron_y, paperMtfMM, pxPerMM, 0.0f);
        const bool runMediumMtf = (mtfP.radius > 0);
        const bool needsCrop = !runMediumMtf &&
            (srcDesc.width != outDesc.width || srcDesc.height != outDesc.height ||
             dev_apron_x != 0u || dev_apron_y != 0u);
        std::optional<TransientTexturePool::Lease> mediumSrcLease;
        GpuTextureHandle sampleSrcTex = srcTex;
        if (runMediumMtf) {
            mediumSrcLease.emplace(pool_.acquire({outDesc.width, outDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                                  TextureUsage::Sampled | TextureUsage::Storage, "Ra4MediumMtfOut"}));
            if (!mediumSrcLease->valid()) return res;
            sampleSrcTex = mediumSrcLease->handle();
        } else if (needsCrop) {
            mediumSrcLease.emplace(pool_.acquire({outDesc.width, outDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                                  TextureUsage::Sampled | TextureUsage::CopyDst, "Ra4CroppedSrc"}));
            if (!mediumSrcLease->valid()) return res;
            sampleSrcTex = mediumSrcLease->handle();
        }
        DispatchStats st{};
        res.ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            if (runMediumMtf) {
                BufferBinding bM[1] = {BufferBinding::inlineBytes(&mtfP, sizeof(mtfP))};
                TextureBinding tM[2] = {{srcTex}, {sampleSrcTex}};
                enc.dispatchCompute(isMonoR32F ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                    {bM, tM, {}}, outDesc.width, outDesc.height, 1, 16, 16, 1);
            } else if (needsCrop) {
                enc.copyTexture2DRegion(srcTex, dev_apron_x, dev_apron_y, sampleSrcTex, 0u, 0u, outDesc.width, outDesc.height);
            }
            BufferBinding bufs[2] = {BufferBinding::inlineBytes(&fp, sizeof(fp)), hdBind};
            TextureBinding texs[4] = {{sampleSrcTex}, {lutFilmToRecv}, {lutPaperToXYZ}, {gamutHullTex}};
            enc.drawFullscreenFragment(pso, out_display_tex, {bufs, texs, {}});
        }, &st);
        gpuMs = st.gpu_ms;
    } else {
        std::optional<TransientTexturePool::Lease> mtfLease;
        GpuTextureHandle fxDevSrc = srcTex;
        const MediumMtf2DParamsGPU mtfP = buildMediumMtf2DParams(
            srcDesc.width, srcDesc.height, srcDesc.width, srcDesc.height,
            0u, 0u, paperMtfMM, pxPerMM, 0.0f);
        if (mtfP.radius > 0) {
            mtfLease.emplace(pool_.acquire({srcDesc.width, srcDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
                                            "Ra4FxMediumMtf"}));
            if (!mtfLease->valid()) return res;
            DispatchStats stM{};
            bool mOk = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                BufferBinding bM[1] = {BufferBinding::inlineBytes(&mtfP, sizeof(mtfP))};
                TextureBinding tM[2] = {{srcTex}, {mtfLease->handle()}};
                enc.dispatchCompute(isMonoR32F ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                    {bM, tM, {}}, srcDesc.width, srcDesc.height, 1, 16, 16, 1);
            }, &stM);
            if (!mOk) return res;
            gpuMs += stM.gpu_ms;
            fxDevSrc = mtfLease->handle();
        }
        auto ubo = uploadPod(device_, fp, "Ra4PrintUBO");
        auto linPso = isMonoR32F ? pso_print_display_mono_linear_ : pso_print_display_linear_;
        double fxMs = 0.0;
        res.ok = runEffectsDelivery(
            fxDevSrc, out_display_tex, linPso,
            [&](uint32_t w, uint32_t h) {
                fp.width  = w;
                fp.height = h;
                device_.uploadBuffer(ubo, {reinterpret_cast<const uint8_t*>(&fp), sizeof(fp)});
            },
            [&](IGpuCommandEncoder& enc, GpuTextureHandle devIn, GpuTextureHandle linOut, uint32_t w, uint32_t h) {
                BufferBinding bL[2] = {{ubo, 0}, hdBind};
                TextureBinding tL[4] = {{devIn}, {lutFilmToRecv}, {lutPaperToXYZ}, {linOut}};
                enc.dispatchCompute(linPso, {bL, tL, {}}, w, h, 1, 16, 16, 1);
            },
            effects, effDisplay, full_w, full_h, roi_x, roi_y, dev_apron_x, dev_apron_y, fxMs);
        gpuMs += fxMs;
        device_.destroyBuffer(ubo);
    }

    res.gpu_ms = gpuMs;
    return res;
}

PrintRenderResult OpticalPrintPipeline::renderReflectionPaperSplitGradeVC(const DevelopedFilm& source_mono_film,
                                                                          const ReflectionPaperVcConfig& cfg,
                                                                          std::span<const VcEnlargerPassConfig> passes,
                                                                          GpuTextureHandle out_display_tex,
                                                                          GpuTextureHandle* out_paper_density_tex,
                                                                          const OutputEffectsControls& effects,
                                                                          uint32_t full_w,
                                                                          uint32_t full_h,
                                                                          uint32_t roi_x,
                                                                          uint32_t roi_y,
                                                                          uint32_t dev_apron_x,
                                                                          uint32_t dev_apron_y)
{
    PrintRenderResult res{};
    if (!source_mono_film.density_tex.valid() || !source_mono_film.material ||
        !out_display_tex.valid() || passes.empty()) {
        return res;
    }
    if (!pso_print_expose_vc_.valid() && !initPipelines(false)) return res;

    auto paper = pack_.resolveReflectionPaper(cfg.paper_id);
    if (!paper || !paper->is_monochrome || paper->components.size() < 2) return res;

    GpuTextureHandle srcTex{source_mono_film.density_tex.id};
    TextureDesc sd = device_.textureDesc(srcTex);
    TextureDesc outDesc = device_.textureDesc(out_display_tex);
    if (sd.width == 0 || sd.height == 0 || sd.format != PixelFormat::R32Float) return res;
    if (dev_apron_x + outDesc.width > sd.width || dev_apron_y + outDesc.height > sd.height) return res;

    Spectrum81 zeroSpec{};
    std::array<Spectrum81, 3> vcSens = {
        paper->components[0].spectral_sensitivities[0],
        paper->components[1].spectral_sensitivities[0],
        zeroSpec
    };

    auto accumA = pool_.acquire({sd.width, sd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                 TextureUsage::Sampled | TextureUsage::Storage, "VcExpAccumA"});
    auto accumB = pool_.acquire({sd.width, sd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                 TextureUsage::Sampled | TextureUsage::Storage, "VcExpAccumB"});
    auto passTmp = pool_.acquire({sd.width, sd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "VcExpPassTmp"});

    std::vector<GpuTextureHandle>            passLuts;
    std::vector<SpectralLUTCache::ScopedPin> passLutPins;
    std::vector<GpuBufferHandle>             passUbos;
    passLuts.reserve(passes.size());
    passLutPins.reserve(passes.size());
    passUbos.reserve(passes.size());

    for (const auto& pass : passes) {
        Spectrum81 lamp = planckianIlluminantNorm(pass.enlarger_kelvin);
        Spectrum81 filteredLamp{};
        for (size_t w = 0; w < kSpectralBands; ++w) {
            filteredLamp[w] = lamp[w] * pass.filter_transmittance[w];
        }
        auto lut = lut_cache_.getOrBuildFilmToReceiverLUT(*source_mono_film.material, vcSens, filteredLamp,
                                                          {0.0f, 0.0f, 0.0f}, pass.callier_blend);
        if (!lut.valid()) {
            for (auto b : passUbos) device_.destroyBuffer(b);
            return res;
        }
        passLuts.push_back(lut);
        passLutPins.emplace_back(lut_cache_, lut);

        float shift = pass.exposure_stops * kLog10Of2;
        PrintExposeMonoVCParamsGPU ep{};
        ep.width      = sd.width;
        ep.height     = sd.height;
        ep.lut_dim    = 33u;
        ep.d_max_mono = source_mono_film.material->nominal_dmax[0];
        ep.logh_shift = {shift, shift, 0.0f, std::max(pass.preflash_linear_h, 0.0f)};
        passUbos.push_back(uploadPod(device_, ep, "VcPassExpUBO"));
    }

    LinearSumParamsGPU sumP{sd.width, sd.height, 1.0f, 1.0f};
    auto uboSum = uploadPod(device_, sumP, "VcLinearSumUBO");

    float lhMin = -3.0f, lhMax = 3.0f;
    auto vcHdTbl = buildVcCurveTable256(paper->components[0].curves[0], paper->components[1].curves[0], lhMin, lhMax);
    auto bufHd = device_.createBuffer({vcHdTbl.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "VcHd256"});
    device_.uploadBuffer(bufHd, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(vcHdTbl.data()),
                                                         vcHdTbl.size() * sizeof(Float4)));

    PrintDevelopParamsGPU dp{};
    dp.width       = sd.width;
    dp.height      = sd.height;
    dp.curve_n     = 256u;
    dp.mode        = 1u;
    dp.logh_min    = lhMin;
    dp.logh_max    = lhMax;
    dp.origin_x    = source_mono_film.domain.roi_x;
    dp.origin_y    = source_mono_film.domain.roi_y;
    dp.full_width  = (source_mono_film.domain.full_width_px  > 0) ? source_mono_film.domain.full_width_px  : sd.width;
    dp.full_height = (source_mono_film.domain.full_height_px > 0) ? source_mono_film.domain.full_height_px : sd.height;
    auto uboDev = uploadPod(device_, dp, "VcDevUBO");

    auto paperMat = buildReflectionPaperMaterial(*paper, cfg.use_paper_substrate || cfg.surface_reflectance > 0.0f);
    Spectrum81 viewLamp = viewingLampForKelvin(cfg.viewing_kelvin);

    GpuTextureHandle paperDevTex{};
    std::optional<TransientTexturePool::Lease> pooledPaperDev;
    if (out_paper_density_tex) {
        paperDevTex = device_.createTexture({
            sd.width, sd.height, 1, PixelFormat::RGBA16Uint, TextureDim::Tex2D,
            TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
            "VcPaperDensityU16"
        });
    } else {
        pooledPaperDev.emplace(pool_.acquire({
            sd.width, sd.height, 1, PixelFormat::RGBA16Uint, TextureDim::Tex2D,
            TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc, "VcPaperDensityPooled"
        }));
        paperDevTex = pooledPaperDev->handle();
    }

    float pxPerMM = (source_mono_film.domain.px_per_mm_x > 0.0f) ? source_mono_film.domain.px_per_mm_x : (static_cast<float>(sd.width) / 36.0f);
    const float defaultVcMtfMM = (paper->paper_mtf_sigma_mm > 0.0f) ? paper->paper_mtf_sigma_mm : kDefaultReflectionPaperMtfMM;
    const float effVcMtfMM = resolveMediumMtfMM(cfg.paper_mtf_sigma_mm, defaultVcMtfMM);
    float mtfSigPx = (effVcMtfMM > 0.0f) ? (effVcMtfMM * pxPerMM) : 0.0f;
    int mtfRad = (mtfSigPx > 0.05f) ? clampCeilToInt(3.0f * mtfSigPx, 1, 48) : 0;
    BlurParamsGPU bh{sd.width, sd.height, 1, 0, {mtfSigPx, mtfSigPx, mtfSigPx, 0.0f}, mtfRad, 0, 0, 0};
    BlurParamsGPU bv{sd.width, sd.height, 0, 1, {mtfSigPx, mtfSigPx, mtfSigPx, 0.0f}, mtfRad, 0, 0, 0};
    auto uboBh = uploadPod(device_, bh, "VcBlurH");
    auto uboBv = uploadPod(device_, bv, "VcBlurV");

    DispatchStats st{};
    bool devOk = paperDevTex.valid() && device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        BufferBinding b0[1] = {{passUbos[0], 0}};
        TextureBinding t0[3] = {{srcTex}, {passLuts[0]}, {accumA.handle()}};
        enc.dispatchCompute(pso_print_expose_vc_, {b0, t0, {}}, sd.width, sd.height, 1, 16, 16, 1);

        GpuTextureHandle curAccum = accumA.handle();
        GpuTextureHandle altAccum = accumB.handle();
        for (size_t p = 1; p < passes.size(); ++p) {
            BufferBinding bp[1] = {{passUbos[p], 0}};
            TextureBinding tp[3] = {{srcTex}, {passLuts[p]}, {passTmp.handle()}};
            enc.dispatchCompute(pso_print_expose_vc_, {bp, tp, {}}, sd.width, sd.height, 1, 16, 16, 1);

            BufferBinding bs[1] = {{uboSum, 0}};
            TextureBinding ts[3] = {{curAccum}, {passTmp.handle()}, {altAccum}};
            enc.dispatchCompute(pso_linear_sum_, {bs, ts, {}}, sd.width, sd.height, 1, 16, 16, 1);
            std::swap(curAccum, altAccum);
        }

        if (mtfRad > 0) {
            BufferBinding bH[1] = {{uboBh, 0}};
            TextureBinding tH[2] = {{curAccum}, {passTmp.handle()}};
            enc.dispatchCompute(pso_blur_, {bH, tH, {}}, sd.width, sd.height, 1, 16, 16, 1);
            BufferBinding bV[1] = {{uboBv, 0}};
            TextureBinding tV[2] = {{passTmp.handle()}, {altAccum}};
            enc.dispatchCompute(pso_blur_, {bV, tV, {}}, sd.width, sd.height, 1, 16, 16, 1);
            curAccum = altAccum;
        }

        BufferBinding bD[2] = {{uboDev, 0}, {bufHd, 0}};
        TextureBinding tD[2] = {{curAccum}, {paperDevTex}};
        enc.dispatchCompute(pso_print_develop_u16_, {bD, tD, {}}, sd.width, sd.height, 1, 16, 16, 1);
    }, &st);

    for (auto b : passUbos) device_.destroyBuffer(b);
    device_.destroyBuffer(uboSum);
    device_.destroyBuffer(bufHd);
    device_.destroyBuffer(uboDev);
    device_.destroyBuffer(uboBh);
    device_.destroyBuffer(uboBv);

    // Release pass LUT pins BEFORE DirectView viewing pass so N-pass VC needs only N LRU slots!
    passLutPins.clear();

    if (!devOk) {
        if (out_paper_density_tex && paperDevTex.valid()) device_.destroyTexture(paperDevTex);
        return res;
    }

    // View developed RGBA16Uint VC silver paper through DirectView (with full OutputEffects support!)
    DevelopedFilm paperDev{};
    paperDev.density_tex = {paperDevTex.id};
    paperDev.material    = paperMat;
    paperDev.domain      = source_mono_film.domain;
    const float effVcRefl = std::clamp(cfg.surface_reflectance, 0.0f, 0.25f);
    DisplayControls effVcDisplay = cfg.display;
    const ViewingBpcParamsGPU* optVcBpc = nullptr;
    if (cfg.tone_state.valid) {
        optVcBpc = &cfg.tone_state.bpc;
        if (effVcDisplay.medium_white_a == 0.0f && effVcDisplay.medium_white_b == 0.0f) {
            effVcDisplay.medium_white_a = cfg.tone_state.medium_white_oklab[0];
            effVcDisplay.medium_white_b = cfg.tone_state.medium_white_oklab[1];
        }
    }
    auto viewRes = renderDevelopedDirectView(paperDev, viewLamp, false, false,
                                             effVcRefl > 0.0f ? 0.0f : cfg.viewing_flare,
                                             cfg.grade, effVcDisplay, out_display_tex,
                                             0.0f, false, 0.0f, effects, full_w, full_h, roi_x, roi_y,
                                             dev_apron_x, dev_apron_y,
                                             cfg.shadow_detail, cfg.highlight_detail, effVcRefl, optVcBpc);

    res.ok     = viewRes.ok;
    res.gpu_ms = st.gpu_ms + viewRes.gpu_ms;
    if (out_paper_density_tex) {
        if (res.ok) {
            *out_paper_density_tex = paperDevTex;
        } else {
            device_.destroyTexture(paperDevTex);
            *out_paper_density_tex = {};
        }
    }
    return res;
}

ScanPrintResolvedSetup resolveScanPrintSetup(const FilmMaterial& source_mat,
                                             const ResolvedFilmStock* opt_stock,
                                             const AssetPackView& pack,
                                             const ScanPrintConfig& cfg)
{
    (void)pack;
    ScanPrintResolvedSetup out{};
    const bool isMono = (source_mat.layout == DensityLayout::MonoSilver);
    out.recv_sens = cfg.is_telecine ? telecineSensitivities() : labScanSensitivities();
    out.lamp.fill(1.0f);
    out.curve_range = cfg.is_telecine ? kTelecineRange : kLabScanRange;
    const float midPt = cfg.is_telecine ? telecineCurveMidpoint() : labScanCurveMidpoint();

    // Build 256-sample net density table centered at xMid (logH = 0 => 0.744 D mid-grey).
    // Both Lab Scan and Telecine span [-2.5, +2.5] log10(H) so +8 EV highlights and positive
    // timing trims never clamp against the 1D curve table boundary.
    out.curve_lh_min = -2.5f;
    out.curve_lh_max =  2.5f;
    out.hd_table_256.resize(256);
    for (int i = 0; i < 256; ++i) {
        const float u  = out.curve_lh_min + (out.curve_lh_max - out.curve_lh_min) * (static_cast<float>(i) / 255.0f);
        const float dn = cfg.is_telecine
            ? evalTelecineCurveNetDensity(midPt + u)
            : evalLabScanCurveNetDensity(midPt + u);
        out.hd_table_256[i] = {dn, dn, dn, 0.0f};
    }

    // Compute equal-energy mid-grey receiver energy for timing & Lab Scan cast offset
    const float cb = std::clamp(cfg.callier_blend, 0.0f, 1.0f);
    const int kMax = isMono ? 1 : 3;
    std::array<double, 3> midE = {0.0, 0.0, 0.0};
    for (size_t w = 0; w < kSpectralBands; ++w) {
        double D = static_cast<double>(source_mat.base_mask_spectrum[w]);
        for (int k = 0; k < kMax; ++k) {
            const double qk = 1.0 + static_cast<double>(cb) * (static_cast<double>(source_mat.callier_q[k]) - 1.0);
            D += qk * static_cast<double>(source_mat.nominal_midgrey_d[k]) * static_cast<double>(source_mat.unit_dyes[k][w]);
        }
        const double T = std::exp(-D * kLn10);
        for (int c = 0; c < 3; ++c) midE[c] += T * static_cast<double>(out.recv_sens[c][w]);
    }
    const std::array<float, 3> castOffset = cfg.is_telecine
        ? std::array<float, 3>{0.0f, 0.0f, 0.0f}
        : computeLabScanReferenceCastOffset(midE, isMono);

    // Printing contrast scale (masking) from print_correction + per-frame LabScanTiming.scale.
    // Telecine always applies Kodak TAF per-channel RGB slope balance (equalizing the negative's
    // neutral R/G/B RP-180 printing-density gammas while preserving Rec.709 luminance contrast).
    std::array<float, 3> masking = {1.0f, 1.0f, 1.0f};
    const float pc = std::clamp(cfg.print_correction, 0.0f, 1.0f);
    if (!isMono) {
        if (cfg.is_telecine) {
            masking = SpectralLUTCache::computeTelecineSlopeBalance(source_mat, opt_stock, cb);
        } else if (pc > 1e-5f) {
            for (int c = 0; c < 3; ++c) {
                masking[c] = 1.0f + pc * (kLabScanReferenceBalance[c] - 1.0f);
            }
        }
    }

    for (int c = 0; c < 3; ++c) {
        const float sc = std::isfinite(cfg.timing_scale[c]) ? cfg.timing_scale[c] : 1.0f;
        out.contrast_scale[c] = masking[c] * sc;
        out.timing_offset[c]  = out.contrast_scale[c] * (static_cast<float>(-std::log10(std::max(midE[c], 1e-12))) + castOffset[c]);
    }
    return out;
}

PrintRenderResult OpticalPrintPipeline::renderScanPrintFast(const DevelopedFilm& source_film,
                                                            const ScanPrintConfig& cfg,
                                                            GpuTextureHandle out_display_tex,
                                                            const OutputEffectsControls& effects,
                                                            uint32_t full_w,
                                                            uint32_t full_h,
                                                            uint32_t roi_x,
                                                            uint32_t roi_y,
                                                            uint32_t dev_apron_x,
                                                            uint32_t dev_apron_y)
{
    PrintRenderResult res{};
    if (!source_film.density_tex.valid() || !source_film.material || !out_display_tex.valid()) return res;
    if (!pso_print_expose_color_.valid() && !initPipelines(false)) return res;

    GpuTextureHandle srcTex{source_film.density_tex.id};
    TextureDesc srcDesc = device_.textureDesc(srcTex);
    TextureDesc outDesc = device_.textureDesc(out_display_tex);
    const bool isMonoR32F = (source_film.material->layout == DensityLayout::MonoSilver && srcDesc.format == PixelFormat::R32Float);
    if (!isMonoR32F && (source_film.material->layout == DensityLayout::MonoSilver || srcDesc.format != PixelFormat::RGBA16Uint)) return res;
    if (srcDesc.width == 0 || outDesc.width == 0) return res;
    if (dev_apron_x + outDesc.width > srcDesc.width || dev_apron_y + outDesc.height > srcDesc.height) return res;

    auto optStock = pack_.resolveFilmStock(source_film.material->id, 0.0f);
    ResolvedFilmStock calibStock{};
    if (optStock && optStock->material) {
        calibStock = *optStock;
        // Preserve caller's actual DevelopedFilm material (e.g. pushed/pulled or scanned stock)
        calibStock.material = std::const_pointer_cast<FilmMaterial>(source_film.material);
    } else if (isMonoR32F) {
        calibStock.id       = source_film.material->id;
        calibStock.material = std::const_pointer_cast<FilmMaterial>(source_film.material);
    } else if (auto refPortra = pack_.resolveFilmStock("portra400", 0.0f); refPortra && refPortra->material) {
        calibStock = *refPortra;
    } else {
        return res;
    }

    auto setup = resolveScanPrintSetup(*source_film.material,
                                       isMonoR32F ? nullptr : &calibStock,
                                       pack_, cfg);

    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*source_film.material,
                                                                setup.recv_sens,
                                                                setup.lamp,
                                                                setup.timing_offset,
                                                                cfg.callier_blend,
                                                                nullptr,
                                                                setup.contrast_scale);
    if (!lutFilmToRecv.valid()) return res;
    SpectralLUTCache::ScopedPin pin1(lut_cache_, lutFilmToRecv);

    auto lutScanCalib = lut_cache_.getOrBuildScanCalibrationLUT(calibStock,
                                                                cfg.is_telecine,
                                                                cfg.lab_scan_look,
                                                                cfg.callier_blend,
                                                                cfg.match_working_white_balance);
    if (!lutScanCalib.valid()) return res;
    SpectralLUTCache::ScopedPin pin2(lut_cache_, lutScanCalib);

    auto silverAttn = SpectralLUTCache::computeSilverReceiverAttenuation(*source_film.material,
                                                                         setup.recv_sens,
                                                                         setup.lamp,
                                                                         cfg.callier_blend);
    for (int i = 0; i < 3; ++i) silverAttn[i] *= setup.contrast_scale[i];

    FusedPrintParamsGPU fp{};
    fp.width              = outDesc.width;
    fp.height             = outDesc.height;
    fp.lut_dim            = 33u;
    fp.curve_n            = 256u;
    fp.logh_min           = setup.curve_lh_min;
    fp.logh_max           = setup.curve_lh_max;
    fp.enable_cholesky_gh = (cfg.enable_cholesky_gh && source_film.missing_grain_var.active) ? 1u : 0u;
    fp.luma_corr_share    = source_film.missing_grain_var.luma_corr_share;
    for (int i = 0; i < 3; ++i) {
        fp.src_d_max[i]        = source_film.material->nominal_dmax[i];
        fp.print_d_max[i]      = setup.curve_range;
        fp.silver_recv_attn[i] = silverAttn[i];
    }
    // src_d_max.w = 1.0f signals direct linear-Rec.2020 3D LUT output in FusedPrintDisplay* / PrintDisplayToLinear!
    fp.src_d_max[3] = 1.0f;
    fp.silver_recv_attn[3] = 0.0f; // curve table is already centered on xMid (logH == 0 => mid-grey)
    const float evLogH = cfg.exposure_ev * kLog10Of2;
    for (int i = 0; i < 3; ++i) {
        const float sh = std::isfinite(cfg.timing_shift[i]) ? cfg.timing_shift[i] : 0.0f;
        fp.logh_shift[i] = sh + evLogH;
    }
    fp.logh_shift[3]    = 0.0f;
    fp.viewing_flare[0] = 0.0f;
    fp.viewing_flare[1] = std::clamp(cfg.shadow_detail, 0.0f, 1.0f);
    fp.viewing_flare[2] = std::clamp(cfg.highlight_detail, 0.0f, 1.0f);
    fp.viewing_flare[3] = 1.0f;
    const float scanMtfMM = resolveMediumMtfMM(
        cfg.scan_mtf_sigma_mm, cfg.is_telecine ? kDefaultTelecineMtfMM : kDefaultLabScanMtfMM);
    const float scanSharp = resolveMediumSharpen(
        cfg.scan_sharpening, cfg.is_telecine ? kDefaultTelecineSharpen : kDefaultLabScanSharpen);
    const float ghVarScale = mediumMtfGrainVarScale(scanMtfMM, scanSharp);
    for (int i = 0; i < 16; ++i) {
        fp.missing_var[i][0] = source_film.missing_grain_var.var_by_density[0][i] * ghVarScale;
        fp.missing_var[i][1] = source_film.missing_grain_var.var_by_density[1][i] * ghVarScale;
        fp.missing_var[i][2] = source_film.missing_grain_var.var_by_density[2][i] * ghVarScale;
    }
    fp.grade   = makeOutputGradeGPU(cfg.grade);
    fp.display = makeDisplayParamsGPU(cfg.display, roi_x, roi_y);

    double gpuMs = 0.0;
    const BufferBinding hdBind = BufferBinding::inlineBytes(
        setup.hd_table_256.data(), static_cast<uint32_t>(setup.hd_table_256.size() * sizeof(Float4)));
    const float pxPerMM = (source_film.domain.px_per_mm_x > 0.0f)
        ? source_film.domain.px_per_mm_x
        : (static_cast<float>(srcDesc.width) / 36.0f);

    if (!effects.isActive()) {
        std::string fsStem  = isMonoR32F ? "fused_print_display_mono_frag" : "fused_print_display_frag";
        std::string fsEntry = isMonoR32F ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag";
        auto pso = getOrCreateRenderPipeline(fsStem, fsEntry, outDesc.format, false);
        if (!pso.valid()) return res;
        const bool hullActive = isSDRBoundedDeliveryActive(cfg.display);
        auto gamutHullTex = lut_cache_.getOrBuildGamutHullTexture(
            static_cast<uint32_t>(resolveEffectiveLimitGamut(cfg.display)),
            cfg.display.code_lo, cfg.display.code_hi, hullActive);
        if (!gamutHullTex.valid()) return res;
        SpectralLUTCache::ScopedPin pinHull(lut_cache_, gamutHullTex);
        const MediumMtf2DParamsGPU mtfP = buildMediumMtf2DParams(
            srcDesc.width, srcDesc.height, outDesc.width, outDesc.height,
            dev_apron_x, dev_apron_y, scanMtfMM, pxPerMM, scanSharp);
        const bool runMediumMtf = (mtfP.radius > 0);
        const bool needsCrop = !runMediumMtf &&
            (srcDesc.width != outDesc.width || srcDesc.height != outDesc.height ||
             dev_apron_x != 0u || dev_apron_y != 0u);
        std::optional<TransientTexturePool::Lease> mediumSrcLease;
        GpuTextureHandle sampleSrcTex = srcTex;
        if (runMediumMtf) {
            mediumSrcLease.emplace(pool_.acquire({outDesc.width, outDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                                  TextureUsage::Sampled | TextureUsage::Storage, "ScanPrintMediumMtfOut"}));
            if (!mediumSrcLease->valid()) return res;
            sampleSrcTex = mediumSrcLease->handle();
        } else if (needsCrop) {
            mediumSrcLease.emplace(pool_.acquire({outDesc.width, outDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                                  TextureUsage::Sampled | TextureUsage::CopyDst, "ScanPrintCroppedSrc"}));
            if (!mediumSrcLease->valid()) return res;
            sampleSrcTex = mediumSrcLease->handle();
        }
        DispatchStats st{};
        res.ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            if (runMediumMtf) {
                BufferBinding bM[1] = {BufferBinding::inlineBytes(&mtfP, sizeof(mtfP))};
                TextureBinding tM[2] = {{srcTex}, {sampleSrcTex}};
                enc.dispatchCompute(isMonoR32F ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                    {bM, tM, {}}, outDesc.width, outDesc.height, 1, 16, 16, 1);
            } else if (needsCrop) {
                enc.copyTexture2DRegion(srcTex, dev_apron_x, dev_apron_y, sampleSrcTex, 0u, 0u, outDesc.width, outDesc.height);
            }
            BufferBinding bufs[2] = {BufferBinding::inlineBytes(&fp, sizeof(fp)), hdBind};
            TextureBinding texs[4] = {{sampleSrcTex}, {lutFilmToRecv}, {lutScanCalib}, {gamutHullTex}};
            enc.drawFullscreenFragment(pso, out_display_tex, {bufs, texs, {}});
        }, &st);
        gpuMs = st.gpu_ms;
    } else {
        std::optional<TransientTexturePool::Lease> mtfLease;
        GpuTextureHandle fxDevSrc = srcTex;
        const MediumMtf2DParamsGPU mtfP = buildMediumMtf2DParams(
            srcDesc.width, srcDesc.height, srcDesc.width, srcDesc.height,
            0u, 0u, scanMtfMM, pxPerMM, scanSharp);
        if (mtfP.radius > 0) {
            mtfLease.emplace(pool_.acquire({srcDesc.width, srcDesc.height, 1, srcDesc.format, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
                                            "ScanPrintFxMediumMtf"}));
            if (!mtfLease->valid()) return res;
            DispatchStats stM{};
            bool mOk = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                BufferBinding bM[1] = {BufferBinding::inlineBytes(&mtfP, sizeof(mtfP))};
                TextureBinding tM[2] = {{srcTex}, {mtfLease->handle()}};
                enc.dispatchCompute(isMonoR32F ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                    {bM, tM, {}}, srcDesc.width, srcDesc.height, 1, 16, 16, 1);
            }, &stM);
            if (!mOk) return res;
            gpuMs += stM.gpu_ms;
            fxDevSrc = mtfLease->handle();
        }
        auto ubo = uploadPod(device_, fp, "FusedScanPrintUBO");
        auto linPso = isMonoR32F ? pso_print_display_mono_linear_ : pso_print_display_linear_;
        double fxMs = 0.0;
        res.ok = runEffectsDelivery(
            fxDevSrc, out_display_tex, linPso,
            [&](uint32_t w, uint32_t h) {
                fp.width  = w;
                fp.height = h;
                device_.uploadBuffer(ubo, {reinterpret_cast<const uint8_t*>(&fp), sizeof(fp)});
            },
            [&](IGpuCommandEncoder& enc, GpuTextureHandle devIn, GpuTextureHandle linOut, uint32_t w, uint32_t h) {
                BufferBinding bL[2] = {{ubo, 0}, hdBind};
                TextureBinding tL[4] = {{devIn}, {lutFilmToRecv}, {lutScanCalib}, {linOut}};
                enc.dispatchCompute(linPso, {bL, tL, {}}, w, h, 1, 16, 16, 1);
            },
            effects, cfg.display, full_w, full_h, roi_x, roi_y, dev_apron_x, dev_apron_y, fxMs);
        gpuMs += fxMs;
        device_.destroyBuffer(ubo);
    }

    res.gpu_ms = gpuMs;
    return res;
}

core::SolverMediumProfile makeSolverMediumProfile(const core::FilmMaterial& source_mat,
                                                  const assets::ResolvedTransmissionPrint& print_stock,
                                                  const TransmissionPrintConfig& cfg) noexcept
{
    core::SolverMediumProfile prof{};
    prof.has_receiver    = true;
    prof.lamp            = resolveTransmissionPrinterLamp(source_mat, print_stock, cfg);
    prof.sens            = print_stock.spectral_sensitivities;
    prof.callier_blend = cfg.callier_blend;
    // Negative-working print stocks (e.g. Vision 2383) have rising H&D curves; positive-working have falling H&D curves
    bool isPosWorking = false;
    const auto& d = print_stock.hd_curves[0].density;
    if (d.size() >= 2 && d.front() > d.back()) isPosWorking = true;
    prof.medium_polarity = isPosWorking ? core::FilmPolarity::Positive : core::FilmPolarity::Negative;
    return prof;
}

core::SolverMediumProfile makeSolverMediumProfile(const assets::ResolvedReflectionPaper& paper,
                                                  const ReflectionPaperColorConfig& cfg) noexcept
{
    core::SolverMediumProfile prof{};
    if (!paper.components.empty() && paper.components[0].spectral_sensitivities.size() >= 3) {
        prof.has_receiver = true;
        prof.lamp         = assets::planckianIlluminantNorm(cfg.enlarger_kelvin);
        for (int c = 0; c < 3; ++c) prof.sens[c] = paper.components[0].spectral_sensitivities[c];
        prof.callier_blend = cfg.callier_blend;
    }
    // Positive-working papers (e.g. Ilfochrome) have decreasing H&D curves (first density > last density)
    bool isPos = false;
    if (!paper.components.empty() && !paper.components[0].curves.empty()) {
        const auto& d = paper.components[0].curves[0].density;
        if (d.size() >= 2 && d.front() > d.back()) isPos = true;
    }
    prof.medium_polarity = isPos ? core::FilmPolarity::Positive : core::FilmPolarity::Negative;
    return prof;
}

core::SolverMediumProfile makeSolverMediumProfile(const assets::ResolvedReflectionPaper& paper,
                                                  const ReflectionPaperVcConfig& /*cfg*/) noexcept
{
    core::SolverMediumProfile prof{};
    if (!paper.components.empty() && !paper.components[0].spectral_sensitivities.empty()) {
        prof.has_receiver = true;
        prof.lamp         = assets::planckianIlluminantNorm(3200.0f);
        const auto& s0 = paper.components[0].spectral_sensitivities[0];
        prof.sens = {s0, s0, s0};
    }
    prof.medium_polarity = core::FilmPolarity::Negative;
    return prof;
}

} // namespace film::print
