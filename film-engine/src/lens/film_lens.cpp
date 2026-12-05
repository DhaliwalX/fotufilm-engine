#include "film/lens/film_lens.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <cmath>
#include <span>

namespace film::lens {

namespace {

using namespace film::assets;
using namespace film::compute;
using namespace film::graph;

template <typename T>
GpuBufferHandle uploadPod(IGpuDevice& dev, const T& pod, const char* label) {
    auto buf = dev.createBuffer({sizeof(T), BufferUsage::Uniform | BufferUsage::CopyDst, label});
    if (!buf.valid()) return {};
    dev.uploadBuffer(buf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&pod), sizeof(T)));
    return buf;
}

double sigmoid(double x) noexcept {
    if (x > 30.0) return 1.0;
    if (x < -30.0) return 0.0;
    return 1.0 / (1.0 + std::exp(-x));
}

} // namespace

Spectrum81 wrattenFilterTransmittance(WrattenFilterPreset preset) noexcept {
    Spectrum81 out{};
    if (preset == WrattenFilterPreset::None) {
        out.fill(1.0f);
        return out;
    }

    if (preset == WrattenFilterPreset::Wratten85B) {
        auto s3200 = planckianIlluminantNorm(3200.0f);
        auto s5500 = planckianIlluminantNorm(5500.0f);
        constexpr size_t kRefIdx = 50; // 630 nm
        double refR = static_cast<double>(s3200[kRefIdx]) / std::max(static_cast<double>(s5500[kRefIdx]), 1e-9);
        double scale = 0.90 / std::max(refR, 1e-9);
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double r = static_cast<double>(s3200[i]) / std::max(static_cast<double>(s5500[i]), 1e-9);
            out[i] = static_cast<float>(std::clamp(r * scale, 0.0, 0.90));
        }
        return out;
    }

    if (preset == WrattenFilterPreset::Wratten80A) {
        // Blue conversion: 3200K tungsten -> 5500K daylight (~2.0 stops Kodak Wratten 80A filter factor)
        auto s3200 = planckianIlluminantNorm(3200.0f);
        auto s5500 = planckianIlluminantNorm(5500.0f);
        constexpr size_t kRefIdx = 12; // 440 nm peak transmission (~0.56 for real Kodak Wratten 80A)
        double refR = static_cast<double>(s5500[kRefIdx]) / std::max(static_cast<double>(s3200[kRefIdx]), 1e-9);
        double scale = 0.56 / std::max(refR, 1e-9);
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double r = static_cast<double>(s5500[i]) / std::max(static_cast<double>(s3200[i]), 1e-9);
            out[i] = static_cast<float>(std::clamp(r * scale, 0.0, 0.56));
        }
        return out;
    }

    for (size_t i = 0; i < kSpectralBands; ++i) {
        double wl = static_cast<double>(kSpectralMinNm) + static_cast<double>(i) * static_cast<double>(kSpectralStepNm);
        double t = 1.0;
        switch (preset) {
            case WrattenFilterPreset::Wratten25Red:
                t = 0.88 * sigmoid((wl - 595.0) / 8.0);
                break;
            case WrattenFilterPreset::Wratten8Yellow:
                t = 0.90 * sigmoid((wl - 475.0) / 10.0);
                break;
            case WrattenFilterPreset::Wratten11Green:
                t = 0.72 * std::exp(-0.5 * std::pow((wl - 530.0) / 52.0, 2.0));
                break;
            default:
                t = 1.0;
                break;
        }
        out[i] = static_cast<float>(std::clamp(t, 0.0, 1.0));
    }
    return out;
}

std::array<float, 3> computeRec2020FilterGains(const Spectrum81& filter_transmittance,
                                               bool compensate_luminance,
                                               float* out_filter_factor_stops) noexcept
{
    const std::array<Spectrum81, 3> primaryBands = {
        gaussianSpectrum(630.0f, 20.0f, 1.0f),
        gaussianSpectrum(532.0f, 20.0f, 1.0f),
        gaussianSpectrum(467.0f, 20.0f, 1.0f),
    };
    const auto& d65 = illuminantD65Norm();

    std::array<double, 3> gains{1.0, 1.0, 1.0};
    for (int c = 0; c < 3; ++c) {
        double num = 0.0, den = 0.0;
        for (size_t i = 0; i < kSpectralBands; ++i) {
            double wt = static_cast<double>(d65[i]) * static_cast<double>(primaryBands[c][i]);
            float raw = filter_transmittance[i];
            double tf = std::isfinite(raw) ? std::clamp(static_cast<double>(raw), 0.0, 1.0) : 0.0;
            num += wt * tf;
            den += wt;
        }
        gains[c] = (den > 1e-12) ? (num / den) : 1.0;
    }

    // Effective Rec.2020 luminance transmittance matches exact applied neutral luminance attenuation
    double yRec = std::max(0.2627002120 * gains[0] + 0.6779980715 * gains[1] + 0.0593017165 * gains[2], 1e-4);
    if (out_filter_factor_stops) {
        *out_filter_factor_stops = static_cast<float>(-std::log2(yRec));
    }

    if (compensate_luminance) {
        double inv = 1.0 / yRec;
        for (double& g : gains) g *= inv;
    }

    return {static_cast<float>(gains[0]), static_cast<float>(gains[1]), static_cast<float>(gains[2])};
}

FilmLensPipeline::FilmLensPipeline(IGpuDevice& device, TransientTexturePool& pool)
    : device_(device)
    , pool_(pool)
{}

bool FilmLensPipeline::initPipelines(bool fail_on_archive_miss) {
    pso_lens_ = device_.createComputePipeline("lens_pre_gate",  "lensPreGate",   fail_on_archive_miss);
    pso_blur_ = device_.createComputePipeline("separable_blur", "separableBlur", fail_on_archive_miss);
    return pso_lens_.valid() && pso_blur_.valid();
}

bool FilmLensPipeline::apply(GpuTextureHandle scene_in,
                             const FilmLensConfig& cfg,
                             GpuTextureHandle scene_out,
                             double* out_gpu_ms,
                             uint32_t reference_width_px)
{
    if (!scene_in.valid() || !scene_out.valid() || scene_in.id == scene_out.id) return false;
    if (!pso_lens_.valid() && !initPipelines(false)) return false;

    TextureDesc sd = device_.textureDesc(scene_in);
    TextureDesc od = device_.textureDesc(scene_out);
    if (sd.width == 0 || sd.height == 0 || sd.width != od.width || sd.height != od.height) return false;

    Spectrum81 spec = (cfg.filter_preset == WrattenFilterPreset::CustomSpectrum)
        ? cfg.custom_filter_trans
        : wrattenFilterTransmittance(cfg.filter_preset);
    auto gains = computeRec2020FilterGains(spec, cfg.compensate_filter_factor, nullptr);

    // Scale bloom sigma proportionally when rendering at preview scale vs export reference_width_px!
    // Strictly sanitize against Inf/NaN/overflow before any float-to-int cast (zero UBSan!).
    float effBloomSigma = (std::isfinite(cfg.bloom_sigma_px) && cfg.bloom_sigma_px > 0.0f) ? cfg.bloom_sigma_px : 0.0f;
    if (reference_width_px > 0 && reference_width_px != sd.width) {
        effBloomSigma *= static_cast<float>(sd.width) / static_cast<float>(reference_width_px);
    }
    if (!std::isfinite(effBloomSigma)) effBloomSigma = 0.0f;
    effBloomSigma = std::min(effBloomSigma, 256.0f);

    const float safeBloomStr = std::isfinite(cfg.bloom_strength) ? cfg.bloom_strength : 0.0f;
    const bool doBloom = (safeBloomStr > 1e-6f && effBloomSigma > 0.25f);
    TransientTexturePool::Lease tmpLease;
    TransientTexturePool::Lease bloomLease;
    GpuTextureHandle bloomTex = scene_in;

    GpuBufferHandle uboBlurH{}, uboBlurV{};
    if (doBloom) {
        tmpLease = pool_.acquire({sd.width, sd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "LensBloomTmp"});
        bloomLease = pool_.acquire({sd.width, sd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                    TextureUsage::Sampled | TextureUsage::Storage, "LensBloomOut"});
        if (!tmpLease.valid() || !bloomLease.valid()) return false;
        bloomTex = bloomLease.handle();
        int32_t rad = clampCeilToInt(effBloomSigma * 3.0f, 1, 64);
        BlurParamsGPU bh{sd.width, sd.height, 1, 0, {effBloomSigma, effBloomSigma, effBloomSigma, 0.0f}, rad, 0, 0, 0};
        BlurParamsGPU bv{sd.width, sd.height, 0, 1, {effBloomSigma, effBloomSigma, effBloomSigma, 0.0f}, rad, 0, 0, 0};
        uboBlurH = uploadPod(device_, bh, "LensBlurH");
        uboBlurV = uploadPod(device_, bv, "LensBlurV");
    }

    LensPreGateParamsGPU lp{};
    lp.width               = sd.width;
    lp.height              = sd.height;
    lp.bloom_strength      = doBloom ? std::clamp(safeBloomStr, 0.0f, 1.0f) : 0.0f;
    lp.bloom_threshold     = std::isfinite(cfg.bloom_threshold) ? std::max(cfg.bloom_threshold, 0.0f) : 0.0f;
    lp.veiling_glare       = std::isfinite(cfg.veiling_glare) ? std::clamp(cfg.veiling_glare, 0.0f, 0.5f) : 0.0f;
    lp.vignette_cos4_power = std::isfinite(cfg.vignette_cos4_power) ? std::clamp(cfg.vignette_cos4_power, 0.0f, 3.0f) : 0.0f;
    lp.aspect_ratio        = static_cast<float>(sd.width) / std::max(static_cast<float>(sd.height), 1.0f);
    lp.filter_row0[0]      = gains[0];
    lp.filter_row1[1]      = gains[1];
    lp.filter_row2[2]      = gains[2];
    // Pass raw scene mean with w = 1.0 so shader multiplies by filter_row0..2 (zero unfiltered channel bleed!)
    lp.mean_scene_rgb[0]   = std::isfinite(cfg.mean_scene_rgb[0]) ? std::max(cfg.mean_scene_rgb[0], 0.0f) : 0.18f;
    lp.mean_scene_rgb[1]   = std::isfinite(cfg.mean_scene_rgb[1]) ? std::max(cfg.mean_scene_rgb[1], 0.0f) : 0.18f;
    lp.mean_scene_rgb[2]   = std::isfinite(cfg.mean_scene_rgb[2]) ? std::max(cfg.mean_scene_rgb[2], 0.0f) : 0.18f;
    lp.mean_scene_rgb[3]   = 1.0f;
    auto uboLens = uploadPod(device_, lp, "LensPreGateUBO");

    DispatchStats st{};
    bool ok = uboLens.valid() && device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        if (doBloom) {
            BufferBinding bhBuf[1] = {{uboBlurH, 0}};
            TextureBinding bhTex[2] = {{scene_in}, {tmpLease.handle()}};
            enc.dispatchCompute(pso_blur_, {bhBuf, bhTex, {}}, sd.width, sd.height, 1, 16, 16, 1);

            BufferBinding bvBuf[1] = {{uboBlurV, 0}};
            TextureBinding bvTex[2] = {{tmpLease.handle()}, {bloomTex}};
            enc.dispatchCompute(pso_blur_, {bvBuf, bvTex, {}}, sd.width, sd.height, 1, 16, 16, 1);
        }
        BufferBinding lBuf[1] = {{uboLens, 0}};
        TextureBinding lTex[3] = {{scene_in}, {bloomTex}, {scene_out}};
        enc.dispatchCompute(pso_lens_, {lBuf, lTex, {}}, sd.width, sd.height, 1, 16, 16, 1);
    }, &st);

    if (out_gpu_ms) *out_gpu_ms = st.gpu_ms;
    device_.destroyBuffer(uboLens);
    if (uboBlurH.valid()) device_.destroyBuffer(uboBlurH);
    if (uboBlurV.valid()) device_.destroyBuffer(uboBlurV);
    return ok;
}

} // namespace film::lens
