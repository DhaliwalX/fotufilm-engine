#pragma once
// FilmFinishing: Optional post-display presentation layer (paper gloss/lustre/matte scatter + darkroom easel/rebate borders).
// Format-agnostic fullscreen fragment shader supporting RGBA8Unorm, BGRA8Unorm, RGB10A2Unorm, and RGBA16Float.

#include "film/compute/backend.hpp"

#include <array>
#include <cstdint>
#include <unordered_map>

namespace film::finishing {

enum class PaperSurfaceFinish : uint8_t {
    Glossy   = 0, // Zero matte lift
    Lustre   = 1, // Gentle semi-gloss scatter (~0.015 black floor)
    MatteRag = 2, // Fine-art matte cotton rag (~0.035 black floor + subtle fiber texture)
};

struct FilmFinishingConfig {
    PaperSurfaceFinish   surface             = PaperSurfaceFinish::Glossy;
    float                surface_matte_lift  = -1.0f; // < 0 => derive from surface preset; >= 0 => explicit override
    float                surface_texture_amp = -1.0f; // < 0 => derive from surface preset; >= 0 => explicit override
    float                border_fraction     = 0.0f;  // [0..0.25] easel/rebate border fraction of min(W, H)
    float                border_feather_px   = 1.5f;  // Smooth border edge feather in pixels
    std::array<float, 3> border_color        = {0.96f, 0.95f, 0.92f}; // Warm fiber paper white default
    uint32_t             frame_seed          = 1u;

    bool isActive() const noexcept {
        return surface != PaperSurfaceFinish::Glossy ||
               surface_matte_lift > 1e-6f ||
               surface_texture_amp > 1e-6f ||
               border_fraction > 1e-6f;
    }
};

class FilmFinishingPipeline {
public:
    explicit FilmFinishingPipeline(compute::IGpuDevice& device);

    bool initPipelines(bool fail_on_archive_miss = false);

    // Apply post-display finishing from `display_in` (Sampled) -> `display_out` (RenderTarget).
    // Optional full-frame & ROI coords ensure easel borders stay in global coordinates (never drawn inside 1:1 ROI tiles!).
    bool apply(compute::GpuTextureHandle display_in,
               const FilmFinishingConfig& cfg,
               compute::GpuTextureHandle display_out,
               double* out_gpu_ms = nullptr,
               uint32_t full_w = 0,
               uint32_t full_h = 0,
               uint32_t roi_x = 0,
               uint32_t roi_y = 0,
               bool bounded_sdr = false);

private:
    compute::GpuRenderPipelineHandle getOrCreatePipeline(compute::PixelFormat fmt, bool fail_on_archive_miss);

    compute::IGpuDevice& device_;
    std::unordered_map<uint32_t, compute::GpuRenderPipelineHandle> psos_;
};

} // namespace film::finishing
