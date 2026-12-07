#include "film/scanner/film_scanner.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>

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
                                 std::array<float, 9>& out_mat) noexcept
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
    double reg = 0.002 + (1.0 - sep) * (1.0 - sep) * 0.45;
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

} // namespace

Spectrum81 scannerBacklightSpectrum(ScannerBacklightKind kind) noexcept {
    switch (kind) {
        case ScannerBacklightKind::WhiteLED: {
            auto blue = gaussianSpectrum(452.0f, 22.0f, 1.0f);
            auto phos = gaussianSpectrum(570.0f, 125.0f, 0.85f);
            Spectrum81 out{};
            for (size_t i = 0; i < kSpectralBands; ++i) out[i] = blue[i] + phos[i];
            return out;
        }
        case ScannerBacklightKind::RGB_LED: {
            auto r = gaussianSpectrum(632.0f, 20.0f, 1.0f);
            auto g = gaussianSpectrum(528.0f, 24.0f, 1.0f);
            auto b = gaussianSpectrum(455.0f, 20.0f, 1.0f);
            Spectrum81 out{};
            for (size_t i = 0; i < kSpectralBands; ++i) out[i] = r[i] + g[i] + b[i];
            return out;
        }
        case ScannerBacklightKind::Halogen3200K:
            return planckianIlluminantNorm(3200.0f);
        case ScannerBacklightKind::DisplayScreen: {
            auto r = gaussianSpectrum(618.0f, 38.0f, 1.0f);
            auto g = gaussianSpectrum(535.0f, 42.0f, 1.0f);
            auto b = gaussianSpectrum(452.0f, 28.0f, 1.0f);
            Spectrum81 out{};
            for (size_t i = 0; i < kSpectralBands; ++i) out[i] = r[i] + g[i] + b[i];
            return out;
        }
        default:
            return illuminantD65Norm();
    }
}

std::array<Spectrum81, 3> scannerSensorSensitivities(ScannerSensorKind kind) noexcept {
    if (kind == ScannerSensorKind::NarrowbandFilmScanner) {
        return {
            gaussianSpectrum(635.0f, 36.0f, 1.0f),
            gaussianSpectrum(540.0f, 34.0f, 1.0f),
            gaussianSpectrum(455.0f, 32.0f, 1.0f)
        };
    }
    return {
        gaussianSpectrum(605.0f, 75.0f, 1.0f),
        gaussianSpectrum(535.0f, 80.0f, 1.0f),
        gaussianSpectrum(460.0f, 65.0f, 1.0f)
    };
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
    pso_scan_color_ = device_.createComputePipeline("scan_unmix_color_u16", "scanUnmixColorU16", fail_on_archive_miss);
    pso_scan_mono_  = device_.createComputePipeline("scan_unmix_mono_r32f", "scanUnmixMonoR32F", fail_on_archive_miss);
    return pso_scan_color_.valid() && pso_scan_mono_.valid();
}

ScanResult FilmScanner::scanToDevelopedFilm(GpuTextureHandle scan_linear_tex,
                                            const ScannerConfig& cfg,
                                            RoiRect roi)
{
    ScanResult res{};
    if (!scan_linear_tex.valid()) return res;
    if (!pso_scan_color_.valid() && !initPipelines(false)) return res;

    TextureDesc sd = device_.textureDesc(scan_linear_tex);
    if (sd.width == 0 || sd.height == 0) return res;

    RoiRect effRoi = roi.empty() ? RoiRect{0u, 0u, sd.width, sd.height} : roi;
    if (effRoi.x >= sd.width || effRoi.y >= sd.height ||
        effRoi.w == 0 || effRoi.h == 0 ||
        effRoi.w > sd.width - effRoi.x || effRoi.h > sd.height - effRoi.y) {
        return res;
    }

    // 1. Resolve target FilmMaterial according to calibration tier (Tier 1/2 stock vs Tier 3 generic fallback)
    std::shared_ptr<FilmMaterial> mat;
    if (cfg.tier == ScannerCalibrationTier::Tier3_StockAgnostic || cfg.target_stock_id.empty()) {
        mat = buildGenericFilmMaterial(cfg.generic_family);
    } else {
        auto stockOpt = pack_.resolveFilmStock(cfg.target_stock_id);
        if (!stockOpt || !stockOpt->material) return res;
        mat = stockOpt->material;
    }

    // 2. Resolve lamp & sensor spectral curves (custom lamp/sensor honored across ALL tiers!)
    Spectrum81 lamp = (cfg.backlight_kind == ScannerBacklightKind::CustomSpectrum)
        ? cfg.custom_lamp
        : scannerBacklightSpectrum(cfg.backlight_kind);
    auto sensor = (cfg.sensor_kind == ScannerSensorKind::CustomSensitivities)
        ? cfg.custom_sensor
        : scannerSensorSensitivities(cfg.sensor_kind);

    std::array<Spectrum81, 3> weights{};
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

    const bool isMono = (mat->layout == DensityLayout::MonoSilver);
    float alpha = std::clamp(cfg.scanner_callier_alpha, 0.0f, 1.0f);

    TextureDesc dd{};
    dd.width  = effRoi.w;
    dd.height = effRoi.h;
    dd.format = isMono ? PixelFormat::R32Float : PixelFormat::RGBA16Uint;
    dd.usage  = TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc;
    dd.debug_label = "ScannedDevelopedFilm";
    auto devTex = device_.createTexture(dd);
    if (!devTex.valid()) return res;

    DispatchStats st{};
    bool ok = false;

    const bool preCalibrated = (cfg.anchor_mode == BaseAnchorMode::PreCalibratedNetDensity);
    if (isMono) {
        constexpr uint32_t kN = 256;
        const float dMaxRaw = 3.5f;
        const auto& Wg = weights[1];
        double baseG = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            baseG += static_cast<double>(Wg[w]) * std::exp(-static_cast<double>(mat->base_mask_spectrum[w]) * kLn10);
        }
        double baseD = -std::log10(std::max(baseG, 1e-30));

        std::vector<float> lut1D(preCalibrated ? 2u : kN, 0.0f);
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
                lut1D[i] = static_cast<float>(d);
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
        p.roi_x = effRoi.x;
        p.roi_y = effRoi.y;
        p.pad0  = preCalibrated ? 1u : 0u;

        auto ubo = device_.createBuffer({sizeof(p), BufferUsage::Uniform | BufferUsage::CopyDst, "ScanMonoUBO"});
        auto bufLut = device_.createBuffer({lut1D.size() * sizeof(float), BufferUsage::Storage | BufferUsage::CopyDst, "ScanMonoLut"});
        device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&p), sizeof(p)));
        device_.uploadBuffer(bufLut, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(lut1D.data()), lut1D.size() * sizeof(float)));

        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bufs[2] = {{ubo, 0}, {bufLut, 0}};
            TextureBinding texs[2] = {{scan_linear_tex}, {devTex}};
            enc.dispatchCompute(pso_scan_mono_, {bufs, texs, {}}, effRoi.w, effRoi.h, 1, 16, 16, 1);
        }, &st);
        device_.destroyBuffer(ubo);
        device_.destroyBuffer(bufLut);
    } else if (preCalibrated) {
        // Host-calibrated analytical net dye densities (ApproximateNegativeScan): bypass broadband unmix LUT build.
        constexpr uint64_t kDummyLutKey = 0x5CA00001ull;
        auto it = color_unmix_cache_.find(kDummyLutKey);
        if (it == color_unmix_cache_.end()) {
            CachedColorUnmix entry{};
            entry.lut_tex = device_.createTexture({1u, 1u, 1u, PixelFormat::RGBA32Float, TextureDim::Tex3D,
                                                   TextureUsage::Sampled | TextureUsage::CopyDst, "ScanDummyLut1"});
            if (!entry.lut_tex.valid()) {
                device_.destroyTexture(devTex);
                return res;
            }
            it = color_unmix_cache_.emplace(kDummyLutKey, entry).first;
        }
        ScanUnmixColorParamsGPU p{};
        p.width         = effRoi.w;
        p.height        = effRoi.h;
        p.lut_dim       = 1u;
        p.use_lut_unmix = 2u;
        p.roi_x         = effRoi.x;
        p.roi_y         = effRoi.y;

        auto ubo = device_.createBuffer({sizeof(p), BufferUsage::Uniform | BufferUsage::CopyDst, "ScanPreCalUBO"});
        device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&p), sizeof(p)));
        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bufs[1] = {{ubo, 0}};
            TextureBinding texs[3] = {{scan_linear_tex}, {it->second.lut_tex}, {devTex}};
            enc.dispatchCompute(pso_scan_color_, {bufs, texs, {}}, effRoi.w, effRoi.h, 1, 16, 16, 1);
        }, &st);
        device_.destroyBuffer(ubo);
    } else {
        // Cache 33^3 nonlinear broadband unmix LUT on GPU keyed by (material hash, scanner spectral weights, separation, alpha)!
        constexpr uint32_t kDim = 33;
        float sepClamped = std::clamp(cfg.color_separation, 0.0f, 1.0f);
        uint64_t cacheKey = fnv1a(&mat->content_hash, sizeof(mat->content_hash), 0x5CA03333ull);
        cacheKey = fnv1a(weights.data(), sizeof(weights), cacheKey);
        cacheKey = fnv1a(&sepClamped, sizeof(sepClamped), cacheKey);
        cacheKey = fnv1a(&alpha, sizeof(alpha), cacheKey);

        auto it = color_unmix_cache_.find(cacheKey);
        if (it == color_unmix_cache_.end()) {
            // Bounded LRU-like cap (evict oldest if > 16 distinct scanner profiles cached)
            if (color_unmix_cache_.size() >= 16) {
                auto first = color_unmix_cache_.begin();
                if (first->second.lut_tex.valid()) device_.destroyTexture(first->second.lut_tex);
                color_unmix_cache_.erase(first);
            }

            std::array<Spectrum81, 3> dyes3 = {mat->unit_dyes[0], mat->unit_dyes[1], mat->unit_dyes[2]};
            BaseAwareDyeUnmixer unmixer(dyes3, mat->base_mask_spectrum, weights);
            auto baseD = unmixer.baseIntegralDensity();

            CachedColorUnmix entry{};
            entry.lut_d_max = {3.2f, 3.2f, 3.2f};
            entry.base_d_sub = {static_cast<float>(baseD[0]), static_cast<float>(baseD[1]), static_cast<float>(baseD[2])};
            for (int c = 0; c < 3; ++c) {
                entry.inv_callier_q[c] = 1.0f / (1.0f + alpha * (mat->callier_q[c] - 1.0f));
            }
            buildRegularizedLinearUnmix(unmixer,
                                        {mat->nominal_midgrey_d[0], mat->nominal_midgrey_d[1], mat->nominal_midgrey_d[2]},
                                        sepClamped,
                                        entry.unmix_mat);

            std::vector<Float4> lutData(kDim * kDim * kDim);
            for (uint32_t z = 0; z < kDim; ++z) {
                double dz = (static_cast<double>(z) / (kDim - 1)) * entry.lut_d_max[2];
                for (uint32_t y = 0; y < kDim; ++y) {
                    double dy = (static_cast<double>(y) / (kDim - 1)) * entry.lut_d_max[1];
                    for (uint32_t x = 0; x < kDim; ++x) {
                        double dx = (static_cast<double>(x) / (kDim - 1)) * entry.lut_d_max[0];
                        auto u = unmixer.unmixNetDensity({dx, dy, dz}, false);
                        lutData[(z * kDim + y) * kDim + x] = {
                            static_cast<float>(u.analytical_net_d[0]),
                            static_cast<float>(u.analytical_net_d[1]),
                            static_cast<float>(u.analytical_net_d[2]),
                            0.0f
                        };
                    }
                }
            }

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
                device_.destroyTexture(devTex);
                return res;
            }
            it = color_unmix_cache_.emplace(cacheKey, entry).first;
        }

        const auto& entry = it->second;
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
            p.inv_callier_q[c]    = entry.inv_callier_q[c];
            p.lut_d_max[c]        = entry.lut_d_max[c];
        }
        p.inv_callier_q[3] = sepClamped;
        p.unmix_mat_row0[0] = entry.unmix_mat[0]; p.unmix_mat_row0[1] = entry.unmix_mat[1]; p.unmix_mat_row0[2] = entry.unmix_mat[2];
        p.unmix_mat_row1[0] = entry.unmix_mat[3]; p.unmix_mat_row1[1] = entry.unmix_mat[4]; p.unmix_mat_row1[2] = entry.unmix_mat[5];
        p.unmix_mat_row2[0] = entry.unmix_mat[6]; p.unmix_mat_row2[1] = entry.unmix_mat[7]; p.unmix_mat_row2[2] = entry.unmix_mat[8];
        p.roi_x = effRoi.x;
        p.roi_y = effRoi.y;

        auto ubo = device_.createBuffer({sizeof(p), BufferUsage::Uniform | BufferUsage::CopyDst, "ScanColorUBO"});
        device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&p), sizeof(p)));

        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bufs[1] = {{ubo, 0}};
            TextureBinding texs[3] = {{scan_linear_tex}, {entry.lut_tex}, {devTex}};
            enc.dispatchCompute(pso_scan_color_, {bufs, texs, {}}, effRoi.w, effRoi.h, 1, 16, 16, 1);
        }, &st);
        device_.destroyBuffer(ubo);
    }

    if (!ok) {
        device_.destroyTexture(devTex);
        return res;
    }

    res.ok = true;
    res.gpu_ms = st.gpu_ms;
    res.developed.density_tex           = {devTex.id};
    res.developed.encoding              = isMono ? DensityEncoding{DensityFormat::Float32, -0.34f, 5.10f, 0} : DensityEncoding{};
    res.developed.material              = std::move(mat);
    res.developed.domain.full_width_px  = sd.width;
    res.developed.domain.full_height_px = sd.height;
    res.developed.domain.roi_x          = effRoi.x;
    res.developed.domain.roi_y          = effRoi.y;
    res.developed.domain.roi_w          = effRoi.w;
    res.developed.domain.roi_h          = effRoi.h;
    res.developed.domain.gate_width_mm  = cfg.gate_width_mm;
    res.developed.domain.gate_height_mm = cfg.gate_height_mm;
    res.developed.domain.px_per_mm_x    = static_cast<float>(sd.width)  / std::max(cfg.gate_width_mm, 1.0f);
    res.developed.domain.px_per_mm_y    = static_cast<float>(sd.height) / std::max(cfg.gate_height_mm, 1.0f);
    res.developed.exposure_ref          = ExposureReference::UnknownUncalibrated;
    return res;
}

} // namespace film::scanner
