#pragma once
// EmulsionGrainEngine: Pure-Slang GPU First-Principles Physical Film Grain Engine for Vogel.
//
// Two-level bounded GPU cache:
//   1. Fine Emulsion Cache (512 x 512 x 16 RGBA16Float Texture3D @ 0.75 um/texel = 384 x 384 um):
//        - Synthesizes 3D depth-stratified half-coat crystal populations on GPU:
//            * Chromogenic dye stocks: discrete crystal Poisson deposit (or compound-Poisson-Gamma
//              for ultra-dense slow sublayers) -> exact 2D 512x512 FFT Jarvis developer diffusion
//              [1 + (2*pi*k_b*f)^2]^(-3/2) -> local coupler saturation C*(1 - exp(-demand/C)).
//            * Silver halide stocks (& optional bleach-bypass metallic silver): 100% GPU opaque
//              filamentary/elliptical Boolean grains with 2x2 (0.375 um) sub-sample supersampling
//              and Beer-Lambert linear transmittance averaging.
//        - Measures exact 48 um circular Bessel-J1 microdensitometer RMS across all 16 density
//          levels via GPU Parseval readout (1 single command buffer + tiny readback!).
//   2. Pitch-Convolved Grain Cache (M x M x 16 RGBA16Float Texture3D, M in {128, 256, 512}):
//        - Pre-convolves the fine transmittance atlas with the exact separable physical optical
//          pixel aperture Box(W) * Gaussian(sigma_opt, c) in linear transmittance, converts via
//          -log10(mean_T), reduces exact centered mean/variance/skewness/cross-level covariance
//          on GPU, and normalizes into a zero-mean unit-variance RGBA16Float Texture3D + 1 KB
//          per-level calibration table (`gGrainTable`) ready for ~6-tap hardware trilinear
//          hexagonal Voronoi sampling at runtime!
//        - Kept up to a byte budget rather than a count: a 4K-class atlas is 2 MB and a >100 MP one
//          32 MB. The sizes one photograph is developed at (draft, settled, zoomed, export) stay
//          cached together, and thumbnails of other films give way before any of them.
//
// Zero steady-state allocations in StreamSession once prepared; strictly bounded VRAM footprint.

#include "film/assets/pack_loader.hpp"
#include "film/compute/backend.hpp"
#include "film/grain/crystal_emulsion.hpp"

#include <array>
#include <cstdint>
#include <list>
#include <mutex>
#include <optional>
#include <unordered_map>

namespace film::grain {

struct EmulsionGrainRequest {
    const assets::ResolvedFilmStock* stock           = nullptr;
    const assets::ResolvedFilmStock* reference_stock = nullptr; // Unpushed reference when push/pull != 0
    std::array<float, 3>             extra_fog_d{0.0f, 0.0f, 0.0f};
    float                            px_per_mm_x     = 100.0f;
    float                            px_per_mm_y     = 100.0f;
    float                            grain_size_scale = 1.0f;
    float                            grain_softness  = 1.0f;    // 0.0 = raw geometric box; 1.0 = pleasing optical scanner PSF
    float                            mottle_share    = 0.0f;
    float                            mottle_ratio    = 4.0f;
    bool                             include_bleach_silver = false;
    uint32_t                         emulsion_seed   = 0x517CC1B7u;
};

struct PitchGrainAtlas {
    compute::GpuTextureHandle atlas_tex{};   // M x M x 16 RGBA16Float unit-variance Texture3D
    compute::GpuBufferHandle  table_buf{};   // 64 x float4: [rec*16 + k] = (sigma_full, rho_next, skew_half, 0)
    compute::GpuSamplerHandle sampler{};     // Linear filter, repeat XY wrap
    std::array<float, 4>      d_max{2.0f, 2.0f, 2.0f, 2.0f};
    std::array<std::array<float, kEmulsionLevels>, 4> sigma_full{};
    bool                      is_monochrome          = false;
    bool                      has_bleach_silver      = false;
    bool                      isotropic_rot          = true;
    float                     coarse_footprint_scale = 1.0f;
    uint32_t                  grid_side              = 256u;
    double                    build_gpu_ms           = 0.0;
    bool                      fine_cache_hit         = false;
    bool                      pitch_cache_hit        = false;

    bool valid() const noexcept { return atlas_tex.valid() && table_buf.valid() && sampler.valid(); }
};

class EmulsionGrainEngine {
public:
    // Pitch atlases a cache of any budget keeps, so a preview and its export never rebuild each other.
    static constexpr size_t kMinPitchEntries = 2;
    static constexpr uint64_t kDefaultPitchBudgetBytes = 48ull << 20;

    explicit EmulsionGrainEngine(compute::IGpuDevice& device,
                                 size_t max_fine_entries = 1,
                                 uint64_t pitch_budget_bytes = kDefaultPitchBudgetBytes);
    ~EmulsionGrainEngine();

    EmulsionGrainEngine(const EmulsionGrainEngine&) = delete;
    EmulsionGrainEngine& operator=(const EmulsionGrainEngine&) = delete;

    bool prewarmPipelines(bool fail_on_archive_miss = false);

    // Prepare or fetch from cache the unit-variance pitch-convolved 3D grain atlas and calibration table.
    // Returns a lightweight view of handles owned by the cache (safe across frames until evicted/cleared).
    std::optional<PitchGrainAtlas> preparePitchAtlas(const EmulsionGrainRequest& req);

    // Lightweight 1x1x1 dummy atlas + zero table for grain-disabled DevelopFinalizeEmulsion dispatches.
    std::optional<PitchGrainAtlas> dummyPitchAtlas();

    // Release all cached fine & pitch atlases (leaving pinned pitch atlases intact until unpinned).
    void clearCache();

    // Pin a pitch atlas handle so LRU eviction or clearCache() cannot destroy it while referenced
    // by a long-lived session (e.g. StreamSession running alongside StillSession strip renders).
    void pinPitch(compute::GpuTextureHandle atlas_tex) noexcept;
    void unpinPitch(compute::GpuTextureHandle atlas_tex) noexcept;
    bool isPitchAlive(compute::GpuTextureHandle atlas_tex) const noexcept;

    class ScopedPitchPin {
    public:
        ScopedPitchPin() = default;
        ScopedPitchPin(EmulsionGrainEngine& engine, compute::GpuTextureHandle atlas_tex) noexcept
            : engine_(&engine), tex_(atlas_tex) { engine_->pinPitch(tex_); }
        ~ScopedPitchPin() { release(); }
        ScopedPitchPin(ScopedPitchPin&& o) noexcept : engine_(o.engine_), tex_(o.tex_) {
            o.engine_ = nullptr; o.tex_ = {};
        }
        ScopedPitchPin& operator=(ScopedPitchPin&& o) noexcept {
            if (this != &o) {
                release();
                engine_ = o.engine_;
                tex_ = o.tex_;
                o.engine_ = nullptr;
                o.tex_ = {};
            }
            return *this;
        }
        ScopedPitchPin(const ScopedPitchPin&) = delete;
        ScopedPitchPin& operator=(const ScopedPitchPin&) = delete;
        compute::GpuTextureHandle handle() const noexcept { return tex_; }
        void release() noexcept {
            if (engine_ && tex_.valid()) { engine_->unpinPitch(tex_); tex_ = {}; engine_ = nullptr; }
        }
    private:
        EmulsionGrainEngine*      engine_ = nullptr;
        compute::GpuTextureHandle tex_{};
    };

    uint64_t fineBuilds() const noexcept { return fine_builds_; }
    uint64_t pitchBuilds() const noexcept { return pitch_builds_; }
    size_t   pitchEntries() const noexcept;
    uint64_t pitchBytes() const noexcept;

private:
    struct FineEntry {
        uint64_t                  key = 0;
        compute::GpuTextureHandle fine_atlas{}; // 512 x 512 x 16 RGBA16Float linear transmittance
        CrystalEmulsion           emulsion{};
        std::array<std::array<float, kEmulsionLevels>, 4> sim_sigma48{};
        double                    build_gpu_ms = 0.0;
    };

    struct PitchEntry {
        uint64_t        key = 0;
        PitchGrainAtlas atlas{};
        uint32_t        pin_count = 0;
        bool            thumbnail = false; // Pixels too coarse for anything but a small picture
    };

    static uint32_t pitchGridSide(float eff_foot_x_um, float eff_foot_y_um) noexcept;
    static uint64_t pitchAtlasBytes(uint32_t grid_side) noexcept;
    uint64_t pitchBytesLocked() const noexcept;
    // Evicts until `incoming_bytes` more fit: thumbnails first, then the rest, oldest first.
    void evictUnpinnedPitchLocked(uint64_t incoming_bytes);

    bool ensurePipelines(bool fail_on_archive_miss = false);
    uint64_t hashFineKey(const EmulsionGrainRequest& req) const noexcept;
    uint64_t hashPitchKey(uint64_t fine_key,
                          float eff_foot_x_um,
                          float eff_foot_y_um,
                          float grain_softness,
                          const assets::ResolvedFilmStock& stock) const noexcept;

    FineEntry* getOrBuildFine(const EmulsionGrainRequest& req, bool& out_hit);
    bool buildFineEmulsion(const EmulsionGrainRequest& req, FineEntry& out_entry);
    bool buildPitchAtlas(const FineEntry& fine,
                         float eff_foot_x_um,
                         float eff_foot_y_um,
                         float grain_softness,
                         float coarse_scale,
                         PitchGrainAtlas& out_atlas);

    void destroyFineEntry(FineEntry& e);
    void destroyPitchEntry(PitchEntry& e);

    compute::IGpuDevice& device_;
    size_t               max_fine_entries_   = 1;
    uint64_t             pitch_budget_bytes_ = kDefaultPitchBudgetBytes;

    mutable std::mutex                mtx_;
    bool                              pipelines_ready_ = false;
    compute::GpuComputePipelineHandle pso_deposit_dye_{};
    compute::GpuComputePipelineHandle pso_fft_512_{};
    compute::GpuComputePipelineHandle pso_synth_silver_{};
    compute::GpuComputePipelineHandle pso_pack_fine_{};
    compute::GpuComputePipelineHandle pso_aperture_{};
    compute::GpuComputePipelineHandle pso_pitch_stats_{};
    compute::GpuComputePipelineHandle pso_pitch_norm_{};
    compute::GpuSamplerHandle         repeat_linear_sampler_{};

    std::list<FineEntry>  fine_lru_;
    std::list<PitchEntry> pitch_lru_;
    PitchGrainAtlas       dummy_atlas_{};
    uint64_t              fine_builds_  = 0;
    uint64_t              pitch_builds_ = 0;
};

} // namespace film::grain
