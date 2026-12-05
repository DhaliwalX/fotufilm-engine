#pragma once
// SpectralLUTCache: Bounded GPU LRU cache building 3x97x97 ExposureLUTs and 33^3 Film->Receiver
// and Film/Print->log10(XYZ_D65) LUTs entirely on GPU via BuildSpectralLUT Slang passes.

#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/compute/backend.hpp"
#include "film/core/types.hpp"

#include <array>
#include <cstdint>
#include <list>
#include <unordered_map>

namespace film::graph {

struct LutCacheStats {
    uint64_t hits   = 0;
    uint64_t misses = 0;
    size_t   entries = 0;
};

class SpectralLUTCache {
public:
    SpectralLUTCache(compute::IGpuDevice& device, size_t max_entries = 16);
    ~SpectralLUTCache();

    SpectralLUTCache(const SpectralLUTCache&) = delete;
    SpectralLUTCache& operator=(const SpectralLUTCache&) = delete;

    // Prewarm the 3 GPU spectral LUT builder pipelines (respecting binary archive)
    bool initPipelines(bool fail_on_archive_miss = false);

    // 3 x 97 x 97 positive-spectrum max-entropy AP0-D65 ExposureLUT (441 KB RGBA32Float Texture3D)
    compute::GpuTextureHandle getOrBuildExposureLUT(const assets::ResolvedFilmStock& stock,
                                                    bool match_working_white_balance = true,
                                                    compute::DispatchStats* out_build_stats = nullptr);

    // 33^3 DevelopedFilm -> Receiver log10(H) LUT (RGBA32Float Texture3D)
    compute::GpuTextureHandle getOrBuildFilmToReceiverLUT(const core::FilmMaterial& mat,
                                                          const std::array<core::Spectrum81, 3>& recv_sens,
                                                          const core::Spectrum81& lamp,
                                                          const std::array<float, 3>& timing_offset,
                                                          float callier_blend = 0.0f,
                                                          compute::DispatchStats* out_build_stats = nullptr);

    // 33^3 DevelopedFilm / Print -> log10(XYZ_D65) Bradford-adapted viewing LUT (RGBA32Float Texture3D)
    // When adapt_to_lad_white == true, adapts to projected LAD patch white XYZ(viewing_lamp * T(nominal_midgrey_d))
    // with peak-preserving gain 1 / max(Rec2020(d=0)) matching darkened-theatre cinema projection.
    compute::GpuTextureHandle getOrBuildPrintToXYZLUT(const core::FilmMaterial& mat,
                                                      const core::Spectrum81& viewing_lamp,
                                                      bool normalize_to_clear_base = false,
                                                      bool adapt_to_d65 = true,
                                                      float callier_blend = 0.0f,
                                                      compute::DispatchStats* out_build_stats = nullptr,
                                                      bool adapt_to_lad_white = false,
                                                      bool unmix_status_a_3d = false);

    // Compute per-unit-silver log10 attenuation vector (used for multiplicative 4th-channel silver factorization)
    static std::array<float, 3> computeSilverReceiverAttenuation(const core::FilmMaterial& mat,
                                                                 const std::array<core::Spectrum81, 3>& recv_sens,
                                                                 const core::Spectrum81& lamp,
                                                                 float callier_blend = 0.0f) noexcept;

    static std::array<float, 3> computeSilverXYZAttenuation(const core::FilmMaterial& mat,
                                                            const core::Spectrum81& viewing_lamp,
                                                            float callier_blend = 0.0f) noexcept;

    // Pin a LUT handle so LRU eviction cannot destroy it while referenced in an active multi-pass command batch.
    void pin(compute::GpuTextureHandle tex) noexcept;
    void unpin(compute::GpuTextureHandle tex) noexcept;

    class ScopedPin {
    public:
        ScopedPin() = default;
        ScopedPin(SpectralLUTCache& cache, compute::GpuTextureHandle tex) noexcept
            : cache_(&cache), tex_(tex) { cache_->pin(tex_); }
        ~ScopedPin() { release(); }
        ScopedPin(ScopedPin&& o) noexcept : cache_(o.cache_), tex_(o.tex_) { o.cache_ = nullptr; o.tex_ = {}; }
        ScopedPin& operator=(ScopedPin&& o) noexcept {
            if (this != &o) { release(); cache_ = o.cache_; tex_ = o.tex_; o.cache_ = nullptr; o.tex_ = {}; }
            return *this;
        }
        ScopedPin(const ScopedPin&) = delete;
        ScopedPin& operator=(const ScopedPin&) = delete;
        compute::GpuTextureHandle handle() const noexcept { return tex_; }
        void release() noexcept {
            if (cache_ && tex_.valid()) { cache_->unpin(tex_); tex_ = {}; cache_ = nullptr; }
        }
    private:
        SpectralLUTCache*         cache_ = nullptr;
        compute::GpuTextureHandle tex_{};
    };

    LutCacheStats stats() const noexcept { return {hits_, misses_, map_.size()}; }
    void clear();

private:
    struct Entry {
        uint64_t                  key = 0;
        compute::GpuTextureHandle tex{};
        uint32_t                  pin_count = 0;
    };

    void evictIfNeeded();
    compute::GpuTextureHandle lookupLru(uint64_t key);
    void insertLru(uint64_t key, compute::GpuTextureHandle tex);

    compute::IGpuDevice&                    device_;
    size_t                                  max_entries_ = 16;
    compute::GpuComputePipelineHandle       pso_exposure_{};
    compute::GpuComputePipelineHandle       pso_film_to_recv_{};
    compute::GpuComputePipelineHandle       pso_print_to_xyz_{};

    std::list<Entry>                                         lru_;
    std::unordered_map<uint64_t, std::list<Entry>::iterator> map_;
    uint64_t                                                 hits_   = 0;
    uint64_t                                                 misses_ = 0;
};

} // namespace film::graph
