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
    if (std::abs(kelvin - 6504.0f) < 5.0f || std::abs(kelvin - 6500.0f) < 5.0f) {
        return illuminantD65Norm();
    }
    return planckianIlluminantNorm(kelvin);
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

} // namespace

std::shared_ptr<FilmMaterial> buildReflectionPaperMaterial(const ResolvedReflectionPaper& paper) {
    auto mat = std::make_shared<FilmMaterial>();
    mat->id       = "paper_" + paper.id;
    mat->polarity = FilmPolarity::Positive;
    mat->layout   = paper.is_monochrome ? DensityLayout::MonoSilver : DensityLayout::ColorCMY;
    for (size_t w = 0; w < kSpectralBands; ++w) {
        mat->base_mask_spectrum[w] = -std::log10(std::max(paper.substrate_reflectance[w], 1e-6f));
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
    h = fnv1a(&paper.curves_are_status_a, sizeof(paper.curves_are_status_a), h);
    h = fnv1a(mat->base_mask_spectrum.data(), sizeof(mat->base_mask_spectrum), h);
    h = fnv1a(mat->unit_dyes.data(), sizeof(mat->unit_dyes), h);
    h = fnv1a(mat->nominal_dmax.data(), sizeof(mat->nominal_dmax), h);
    mat->content_hash = h;
    return mat;
}

Spectrum81 resolveTransmissionPrinterLamp(const FilmMaterial& source_mat,
                                          const ResolvedTransmissionPrint& print_stock,
                                          const TransmissionPrintConfig& cfg)
{
    if (cfg.use_custom_printer_lamp) return cfg.custom_printer_lamp;
    if (!cfg.use_additive_printer) return planckianIlluminantNorm(3200.0f);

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
        std::array<Spectrum81, 3> dPrint = {
            print_stock.material->unit_dyes[0],
            print_stock.material->unit_dyes[1],
            print_stock.material->unit_dyes[2]
        };
        auto sa = BaseAwareDyeUnmixer::forBasis(dPrint, print_stock.material->base_mask_spectrum, IntegralBasis::StatusA);
        auto refAnal = sa.unmixGrossDensity({1.0, 1.0, 1.0}, false).analytical_net_d;
        auto invCurve = [&](int c, double targetD) {
            double lo = -1.5, hi = 1.5;
            for (int it = 0; it < 48; ++it) {
                double m = 0.5 * (lo + hi);
                if (print_stock.hd_curves[c].evaluate(static_cast<float>(m)) < targetD) lo = m;
                else hi = m;
            }
            return 0.5 * (lo + hi);
        };
        for (int c = 0; c < 3; ++c) {
            double ladLh = invCurve(c, print_stock.material->nominal_midgrey_d[c]);
            double refLh = invCurve(c, refAnal[c]);
            targetRelE[c] = std::pow(10.0, ladLh - refLh);
        }
    }
    return solveAdditiveReleasePrinterLamp(mgTrans, print_stock.spectral_sensitivities, targetRelE);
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
                                                    bool paper_curves_are_status_a,
                                                    float* out_paper_mid_logh) noexcept
{
    const auto& xBar = cieXBar();
    const auto& yBar = cieYBar();
    const auto& zBar = cieZBar();
    auto evalPaperXYZ = [&](const std::array<double, 3>& d) {
        double X = 0.0, Y = 0.0, Z = 0.0, Yw = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D = paper_mat.base_mask_spectrum[w]
                     + d[0] * paper_mat.unit_dyes[0][w]
                     + d[1] * paper_mat.unit_dyes[1][w]
                     + d[2] * paper_mat.unit_dyes[2][w];
            double R = std::exp(-D * kLn10);
            double L = view_lamp[w];
            X  += L * R * xBar[w];
            Y  += L * R * yBar[w];
            Z  += L * R * zBar[w];
            Yw += L * yBar[w];
        }
        double inv = 1.0 / std::max(Yw, 1e-12);
        return std::array<double, 3>{X * inv, Y * inv, Z * inv};
    };

    // White point of view_lamp (matches Bradford target white in BuildPrintToXYZLUT)
    double Xn = 0.0, Yn = 0.0, Zn = 0.0;
    for (size_t w = 0; w < kSpectralBands; ++w) {
        Xn += view_lamp[w] * xBar[w];
        Yn += view_lamp[w] * yBar[w];
        Zn += view_lamp[w] * zBar[w];
    }
    const double invYn = 1.0 / std::max(Yn, 1e-12);
    const std::array<double, 3> targetXYZ = {0.18 * Xn * invYn, 0.18, 0.18 * Zn * invYn};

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

    std::array<double, 3> targetCurveD = dPaper;
    if (paper_curves_are_status_a) {
        std::array<Spectrum81, 3> dyes = {paper_mat.unit_dyes[0], paper_mat.unit_dyes[1], paper_mat.unit_dyes[2]};
        auto unmixer = BaseAwareDyeUnmixer::forBasis(dyes, paper_mat.base_mask_spectrum, IntegralBasis::StatusA);
        targetCurveD = unmixer.forwardNetDensity(dPaper);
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
            bool less = paper_curves[c].evaluate(static_cast<float>(m)) < targetCurveD[c];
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
    }
    if (out_paper_mid_logh) {
        *out_paper_mid_logh = static_cast<float>(
            0.25 * targetLogHVec[0] + 0.65 * targetLogHVec[1] + 0.10 * targetLogHVec[2]);
    }
    return off;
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
    pso_dv_linear_                 = device_.createComputePipeline("direct_view_to_linear",        "directViewToLinear",       fail_on_archive_miss);
    pso_dv_mono_linear_            = device_.createComputePipeline("direct_view_mono_to_linear",   "directViewMonoToLinear",   fail_on_archive_miss);
    pso_print_display_linear_      = device_.createComputePipeline("print_display_to_linear",      "printDisplayToLinear",     fail_on_archive_miss);
    pso_print_display_mono_linear_ = device_.createComputePipeline("print_display_mono_to_linear", "printDisplayMonoToLinear", fail_on_archive_miss);
    pso_effects_                   = device_.createComputePipeline("output_effects",               "outputEffects",            fail_on_archive_miss);

    bool ok = pso_stats_u16_.valid() && pso_stats_mono_.valid() &&
              pso_print_expose_color_.valid() && pso_print_expose_vc_.valid() &&
              pso_linear_sum_.valid() && pso_print_develop_u16_.valid() && pso_blur_.valid() &&
              pso_dv_linear_.valid() && pso_dv_mono_linear_.valid() &&
              pso_print_display_linear_.valid() && pso_print_display_mono_linear_.valid() && pso_effects_.valid();
    for (PixelFormat fmt : {PixelFormat::RGBA8Unorm, PixelFormat::RGBA16Unorm, PixelFormat::RGBA16Float}) {
        if (fmt == PixelFormat::RGBA16Unorm && device_.backendKind() == GpuBackendKind::WebGPU) continue;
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
            TextureBinding tDP[1] = {{blurTmp.handle()}};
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
                TextureBinding tDP[1] = {{blurTmp.handle()}};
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
    if (!effects.isActive()) {
        if (srcDesc.width != outDesc.width || srcDesc.height != outDesc.height) return res;
    } else {
        if (dev_apron_x + outDesc.width > srcDesc.width || dev_apron_y + outDesc.height > srcDesc.height) return res;
    }

    auto printStock = pack_.resolveTransmissionPrint(cfg.print_id);
    if (!printStock || !printStock->material) return res;

    Spectrum81 printerLamp = resolveTransmissionPrinterLamp(*source_film.material, *printStock, cfg);
    Spectrum81 viewLamp = cfg.use_xenon_viewing_lamp
        ? illuminantXenonProjectionNorm()
        : viewingLampForKelvin(cfg.viewing_kelvin);

    auto baseTiming = computeSourceToPrintTimingOffset(*source_film.material, *printStock, printerLamp, cfg.callier_blend);
    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*source_film.material,
                                                                printStock->spectral_sensitivities,
                                                                printerLamp,
                                                                baseTiming,
                                                                cfg.callier_blend);
    if (!lutFilmToRecv.valid()) return res;
    SpectralLUTCache::ScopedPin pin1(lut_cache_, lutFilmToRecv);
    bool useLadWhite = cfg.adapt_to_lad_white && printStock->has_lad_aim && !printStock->is_intermediate;
    auto lutPrintToXYZ = lut_cache_.getOrBuildPrintToXYZLUT(*printStock->material,
                                                            viewLamp,
                                                            false,
                                                            true,
                                                            0.0f,
                                                            nullptr,
                                                            useLadWhite);
    if (!lutPrintToXYZ.valid()) return res;
    SpectralLUTCache::ScopedPin pin2(lut_cache_, lutPrintToXYZ);

    float lhMin = -1.5f, lhMax = 1.5f;
    auto hdTable = buildCurveTable256(printStock->hd_curves, lhMin, lhMax);

    auto silverAttn = SpectralLUTCache::computeSilverReceiverAttenuation(*source_film.material,
                                                                         printStock->spectral_sensitivities,
                                                                         printerLamp,
                                                                         cfg.callier_blend);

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
    float evLogH = cfg.print_exposure_ev * kLog10Of2;
    fp.logh_shift[0] = (cfg.printer_lights_rgb[0] - 25.0f) * 0.025f + evLogH;
    fp.logh_shift[1] = (cfg.printer_lights_rgb[1] - 25.0f) * 0.025f + evLogH;
    fp.logh_shift[2] = (cfg.printer_lights_rgb[2] - 25.0f) * 0.025f + evLogH;
    fp.logh_shift[3] = std::max(cfg.preflash_linear_h, 0.0f);
    fp.viewing_flare[0] = cfg.viewing_flare;
    fp.viewing_flare[1] = std::clamp(cfg.shadow_detail, 0.0f, 1.0f);
    fp.viewing_flare[2] = std::clamp(cfg.highlight_detail, 0.0f, 1.0f);
    const bool printPosWorking = (printStock->hd_curves[0].density.size() >= 2 &&
                                  printStock->hd_curves[0].density.back() < printStock->hd_curves[0].density.front());
    fp.viewing_flare[3] = printPosWorking ? -1.0f : 1.0f;
    for (int i = 0; i < 16; ++i) {
        fp.missing_var[i][0] = source_film.missing_grain_var.var_by_density[0][i];
        fp.missing_var[i][1] = source_film.missing_grain_var.var_by_density[1][i];
        fp.missing_var[i][2] = source_film.missing_grain_var.var_by_density[2][i];
    }
    fp.grade   = makeOutputGradeGPU(cfg.grade);
    fp.display = makeDisplayParamsGPU(cfg.display, roi_x, roi_y);

    double gpuMs = 0.0;
    const BufferBinding hdBind = BufferBinding::inlineBytes(hdTable.data(),
                                                            static_cast<uint32_t>(hdTable.size() * sizeof(Float4)));

    if (!effects.isActive()) {
        std::string fsStem  = isMonoR32F ? "fused_print_display_mono_frag" : "fused_print_display_frag";
        std::string fsEntry = isMonoR32F ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag";
        auto pso = getOrCreateRenderPipeline(fsStem, fsEntry, outDesc.format, false);
        if (!pso.valid()) {
            return res;
        }
        DispatchStats st{};
        res.ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bufs[2] = {BufferBinding::inlineBytes(&fp, sizeof(fp)), hdBind};
            TextureBinding texs[3] = {{srcTex}, {lutFilmToRecv}, {lutPrintToXYZ}};
            enc.drawFullscreenFragment(pso, out_display_tex, {bufs, texs, {}});
        }, &st);
        gpuMs = st.gpu_ms;
    } else {
        auto ubo = uploadPod(device_, fp, "FusedPrintUBO");
        auto linPso = isMonoR32F ? pso_print_display_mono_linear_ : pso_print_display_linear_;
        res.ok = runEffectsDelivery(
            srcTex, out_display_tex, linPso,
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
            effects, cfg.display, full_w, full_h, roi_x, roi_y, dev_apron_x, dev_apron_y, gpuMs);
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

    Spectrum81 printerLamp = resolveTransmissionPrinterLamp(*source_film.material, *printStock, cfg);
    auto baseTiming = computeSourceToPrintTimingOffset(*source_film.material, *printStock, printerLamp, cfg.callier_blend);
    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*source_film.material,
                                                                printStock->spectral_sensitivities,
                                                                printerLamp,
                                                                baseTiming,
                                                                cfg.callier_blend);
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
    float evLogH = cfg.print_exposure_ev * kLog10Of2;
    PrintExposeParamsGPU ep{};
    ep.width            = sd.width;
    ep.height           = sd.height;
    ep.lut_dim          = 33u;
    ep.d_max            = {source_film.material->nominal_dmax[0], source_film.material->nominal_dmax[1],
                           source_film.material->nominal_dmax[2], 0.0f};
    ep.silver_recv_attn = {silverAttn[0], silverAttn[1], silverAttn[2], 0.0f};
    ep.logh_shift       = {
        (cfg.printer_lights_rgb[0] - 25.0f) * 0.025f + evLogH,
        (cfg.printer_lights_rgb[1] - 25.0f) * 0.025f + evLogH,
        (cfg.printer_lights_rgb[2] - 25.0f) * 0.025f + evLogH,
        std::max(cfg.preflash_linear_h, 0.0f)
    };
    auto uboExp = uploadPod(device_, ep, "PrintExposeUBO");

    float pxPerMM = (source_film.domain.px_per_mm_x > 0.0f) ? source_film.domain.px_per_mm_x : (static_cast<float>(sd.width) / 24.89f);
    float mtfSigPx = (cfg.print_mtf_sigma_mm > 0.0f) ? (cfg.print_mtf_sigma_mm * pxPerMM) : 0.0f;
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
                                                                  float highlight_detail)
{
    PrintRenderResult res{};
    if (!film.density_tex.valid() || !film.material || !out_display_tex.valid()) return res;
    if (!pso_dv_linear_.valid() && !initPipelines(false)) return res;

    GpuTextureHandle devTex{film.density_tex.id};
    TextureDesc devDesc = device_.textureDesc(devTex);
    TextureDesc outDesc = device_.textureDesc(out_display_tex);
    if (devDesc.width == 0 || outDesc.width == 0) return res;
    if (!effects.isActive()) {
        if (devDesc.width != outDesc.width || devDesc.height != outDesc.height) return res;
    } else {
        if (dev_apron_x + outDesc.width > devDesc.width || dev_apron_y + outDesc.height > devDesc.height) return res;
    }

    const bool isMonoR32F = (film.material->layout == DensityLayout::MonoSilver && devDesc.format == PixelFormat::R32Float);
    auto lutXYZ = lut_cache_.getOrBuildPrintToXYZLUT(*film.material, viewing_lamp,
                                                     normalize_to_clear_base, true, callier_blend, nullptr, adapt_to_lad_white);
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
        DispatchStats st{};
        res.ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bufs[1] = {{ubo, 0}};
            TextureBinding texs[2] = {{devTex}, {lutXYZ}};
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
    if (!effects.isActive()) {
        if (srcDesc.width != outDesc.width || srcDesc.height != outDesc.height) return res;
    } else {
        if (dev_apron_x + outDesc.width > srcDesc.width || dev_apron_y + outDesc.height > srcDesc.height) return res;
    }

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

    Spectrum81 enlargerLamp = planckianIlluminantNorm(cfg.enlarger_kelvin);
    Spectrum81 viewLamp     = viewingLampForKelvin(cfg.viewing_kelvin);

    uint64_t calKey = fnv1a(&source_film.material->content_hash, sizeof(source_film.material->content_hash), 0x8A41C0DEull);
    calKey = fnv1a(cfg.paper_id.data(), cfg.paper_id.size(), calKey);
    calKey = fnv1a(&cfg.enlarger_kelvin, sizeof(cfg.enlarger_kelvin), calKey);
    calKey = fnv1a(&cfg.viewing_kelvin, sizeof(cfg.viewing_kelvin), calKey);
    calKey = fnv1a(&cfg.callier_blend, sizeof(cfg.callier_blend), calKey);

    std::shared_ptr<FilmMaterial> paperMat;
    std::array<float, 3> ra4BaseTiming{};
    float paperMidLogH = 0.0f;
    if (auto it = ra4_cal_cache_.find(calKey); it != ra4_cal_cache_.end()) {
        paperMat      = it->second.paper_mat;
        ra4BaseTiming = it->second.base_timing;
        paperMidLogH  = it->second.paper_mid_logh;
    } else {
        paperMat = buildReflectionPaperMaterial(*paper);
        ra4BaseTiming = computeSourceToRa4TimingOffset(*source_film.material, *paperMat, paperCurves, paperSens,
                                                       enlargerLamp, viewLamp, cfg.callier_blend,
                                                       paper->curves_are_status_a, &paperMidLogH);
        if (ra4_cal_cache_.size() >= 64) ra4_cal_cache_.clear();
        ra4_cal_cache_.emplace(calKey, CachedRa4Calibration{paperMat, ra4BaseTiming, paperMidLogH});
    }
    auto lutFilmToRecv = lut_cache_.getOrBuildFilmToReceiverLUT(*source_film.material, paperSens, enlargerLamp,
                                                                ra4BaseTiming, cfg.callier_blend);
    if (!lutFilmToRecv.valid()) return res;
    SpectralLUTCache::ScopedPin pin1(lut_cache_, lutFilmToRecv);
    auto lutPaperToXYZ = lut_cache_.getOrBuildPrintToXYZLUT(*paperMat, viewLamp, false, true, 0.0f, nullptr, false, paper->curves_are_status_a);
    if (!lutPaperToXYZ.valid()) return res;
    SpectralLUTCache::ScopedPin pin2(lut_cache_, lutPaperToXYZ);

    float lhMin = -3.0f, lhMax = 3.0f;
    auto hdTable = buildCurveTable256(paperCurves, lhMin, lhMax);

    auto silverAttn = SpectralLUTCache::computeSilverReceiverAttenuation(*source_film.material, paperSens,
                                                                         enlargerLamp, cfg.callier_blend);

    float evLogH = cfg.exposure_ev * kLog10Of2;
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
    fp.logh_shift[0] = evLogH - cfg.dichroic_cmy[0] * 0.003f;
    fp.logh_shift[1] = evLogH - cfg.dichroic_cmy[1] * 0.003f;
    fp.logh_shift[2] = evLogH - cfg.dichroic_cmy[2] * 0.003f;
    fp.logh_shift[3] = std::max(cfg.preflash_linear_h, 0.0f);
    fp.viewing_flare[0] = cfg.viewing_flare;
    fp.viewing_flare[1] = std::clamp(cfg.shadow_detail, 0.0f, 1.0f);
    fp.viewing_flare[2] = std::clamp(cfg.highlight_detail, 0.0f, 1.0f);
    const bool paperPosWorking = (paperCurves[0].density.size() >= 2 &&
                                  paperCurves[0].density.back() < paperCurves[0].density.front());
    fp.viewing_flare[3] = paperPosWorking ? -1.0f : 1.0f;
    for (int i = 0; i < 16; ++i) {
        fp.missing_var[i][0] = source_film.missing_grain_var.var_by_density[0][i];
        fp.missing_var[i][1] = source_film.missing_grain_var.var_by_density[1][i];
        fp.missing_var[i][2] = source_film.missing_grain_var.var_by_density[2][i];
    }
    fp.grade   = makeOutputGradeGPU(cfg.grade);
    fp.display = makeDisplayParamsGPU(cfg.display, roi_x, roi_y);

    double gpuMs = 0.0;
    const BufferBinding hdBind = BufferBinding::inlineBytes(hdTable.data(),
                                                            static_cast<uint32_t>(hdTable.size() * sizeof(Float4)));

    if (!effects.isActive()) {
        std::string fsStem  = isMonoR32F ? "fused_print_display_mono_frag" : "fused_print_display_frag";
        std::string fsEntry = isMonoR32F ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag";
        auto pso = getOrCreateRenderPipeline(fsStem, fsEntry, outDesc.format, false);
        if (!pso.valid()) {
            return res;
        }
        DispatchStats st{};
        res.ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bufs[2] = {BufferBinding::inlineBytes(&fp, sizeof(fp)), hdBind};
            TextureBinding texs[3] = {{srcTex}, {lutFilmToRecv}, {lutPaperToXYZ}};
            enc.drawFullscreenFragment(pso, out_display_tex, {bufs, texs, {}});
        }, &st);
        gpuMs = st.gpu_ms;
    } else {
        auto ubo = uploadPod(device_, fp, "Ra4PrintUBO");
        auto linPso = isMonoR32F ? pso_print_display_mono_linear_ : pso_print_display_linear_;
        res.ok = runEffectsDelivery(
            srcTex, out_display_tex, linPso,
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
            effects, cfg.display, full_w, full_h, roi_x, roi_y, dev_apron_x, dev_apron_y, gpuMs);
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
    if (!effects.isActive()) {
        if (outDesc.width != sd.width || outDesc.height != sd.height) return res;
    } else {
        if (dev_apron_x + outDesc.width > sd.width || dev_apron_y + outDesc.height > sd.height) return res;
    }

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

    auto paperMat = buildReflectionPaperMaterial(*paper);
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
            TextureUsage::Sampled | TextureUsage::Storage, "VcPaperDensityPooled"
        }));
        paperDevTex = pooledPaperDev->handle();
    }

    float pxPerMM = (source_mono_film.domain.px_per_mm_x > 0.0f) ? source_mono_film.domain.px_per_mm_x : (static_cast<float>(sd.width) / 36.0f);
    float mtfSigPx = (cfg.paper_mtf_sigma_mm > 0.0f) ? (cfg.paper_mtf_sigma_mm * pxPerMM) : 0.0f;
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
    auto viewRes = renderDevelopedDirectView(paperDev, viewLamp, false, false, cfg.viewing_flare,
                                             cfg.grade, cfg.display, out_display_tex,
                                             0.0f, false, 0.0f, effects, full_w, full_h, roi_x, roi_y,
                                             dev_apron_x, dev_apron_y,
                                             cfg.shadow_detail, cfg.highlight_detail);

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
