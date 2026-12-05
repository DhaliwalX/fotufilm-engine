#pragma once
// FilmLens: Optional pre-gate optical lens pipeline operating on linear Rec.2020 scene radiance BEFORE FilmSimulator.
// Covers 81-band Wratten spectral filters, optical diffusion / Pro-Mist bloom, natural cos^4 vignetting, and veiling glare.

#include "film/assets/spectral.hpp"
#include "film/compute/backend.hpp"
#include "film/compute/transient_pool.hpp"

#include <array>
#include <cstdint>

namespace film::lens {

enum class WrattenFilterPreset : uint8_t {
    None           = 0,
    Wratten85B     = 1, // Daylight (5500K) -> Tungsten (3200K) amber conversion (~2/3 stop)
    Wratten80A     = 2, // Tungsten (3200K) -> Daylight (5500K) cooling conversion (~2 stops)
    Wratten25Red   = 3, // Deep red B&W contrast filter (cuts < 585 nm)
    Wratten8Yellow = 4, // Medium yellow B&W sky contrast filter (cuts < 470 nm)
    Wratten11Green = 5, // Yellow-green B&W foliage/portrait filter
    CustomSpectrum = 6, // Caller-provided 81-band transmittance in [0, 1]
};

struct FilmLensConfig {
    WrattenFilterPreset filter_preset        = WrattenFilterPreset::None;
    assets::Spectrum81  custom_filter_trans  = {};
    bool                compensate_filter_factor = false; // If true, normalize Y luminance loss back to 1.0

    float               bloom_strength       = 0.0f;  // [0..1] Pro-Mist optical diffusion blend
    float               bloom_sigma_px       = 8.0f;  // Gaussian diffusion blur radius in pixels
    float               bloom_threshold      = 0.0f;  // 0 = pure energy-conserving optical PSF scatter; >0 = highlight-only bloom
    float               veiling_glare        = 0.0f;  // [0..0.1] pre-gate veiling glare floor
    float               vignette_cos4_power  = 0.0f;  // [0..3] natural optical cos^4 falloff strength
    std::array<float, 3> mean_scene_rgb      = {0.18f, 0.18f, 0.18f};

    bool isActive() const noexcept {
        return filter_preset != WrattenFilterPreset::None ||
               bloom_strength > 1e-6f ||
               veiling_glare > 1e-7f ||
               vignette_cos4_power > 1e-6f;
    }
};

// Returns canonical 81-band transmittance spectrum in [0, 1] for built-in Wratten optical filters.
assets::Spectrum81 wrattenFilterTransmittance(WrattenFilterPreset preset) noexcept;

// Computes linear Rec.2020 spectral transmittance gains (and physical filter factor in stops) from an 81-band filter.
std::array<float, 3> computeRec2020FilterGains(const assets::Spectrum81& filter_transmittance,
                                               bool compensate_luminance = false,
                                               float* out_filter_factor_stops = nullptr) noexcept;

class FilmLensPipeline {
public:
    FilmLensPipeline(compute::IGpuDevice& device, compute::TransientTexturePool& pool);

    bool initPipelines(bool fail_on_archive_miss = false);

    // Apply pre-gate lens effects from `scene_in` -> `scene_out` (both linear Rec.2020 2D textures of identical WxH).
    // When `reference_width_px > 0`, `cfg.bloom_sigma_px` is scaled proportionally to `scene_w / reference_width_px`
    // so preview and full-resolution export maintain identical physical optical diffusion angular radius.
    bool apply(compute::GpuTextureHandle scene_in,
               const FilmLensConfig& cfg,
               compute::GpuTextureHandle scene_out,
               double* out_gpu_ms = nullptr,
               uint32_t reference_width_px = 0);

private:
    compute::IGpuDevice&              device_;
    compute::TransientTexturePool&    pool_;
    compute::GpuComputePipelineHandle pso_lens_{};
    compute::GpuComputePipelineHandle pso_blur_{};
};

} // namespace film::lens
