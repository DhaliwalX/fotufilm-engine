#pragma once
// SpectralLUTCache: Bounded GPU LRU cache building 3x97x97 ExposureLUTs and 33^3 Film->Receiver
// and Film/Print->log10(XYZ_D65) LUTs entirely on GPU via BuildSpectralLUT Slang passes.

#include "film/assets/pack_loader.hpp"
#include "film/assets/reflectance_prior.hpp"
#include "film/assets/spectral.hpp"
#include "film/compute/backend.hpp"
#include "film/core/types.hpp"

#include <array>
#include <cstdint>
#include <list>
#include <memory>
#include <unordered_map>

namespace film::graph {

struct LutCacheStats {
    uint64_t hits   = 0;
    uint64_t misses = 0;
    size_t   entries = 0;
};

class SpectralLUTCache {
public:
    SpectralLUTCache(compute::IGpuDevice& device, size_t max_entries = 64);
    ~SpectralLUTCache();

    SpectralLUTCache(const SpectralLUTCache&) = delete;
    SpectralLUTCache& operator=(const SpectralLUTCache&) = delete;

    // Prewarm the 3 GPU spectral LUT builder pipelines (respecting binary archive)
    bool initPipelines(bool fail_on_archive_miss = false);

    // Optional measured Rec.2020 reflectance prior (RPR1). When set, getOrBuildExposureLUT builds
    // an exact 3x33x33 RPR1 + spectral-locus ExposureLUT matching Halide/SpectralModel.
    void setReflectancePrior(std::shared_ptr<const assets::ReflectancePriorRPR1> prior) noexcept {
        reflectance_prior_ = std::move(prior);
    }
    const std::shared_ptr<const assets::ReflectancePriorRPR1>& reflectancePrior() const noexcept {
        return reflectance_prior_;
    }

    // AP0-D65 ExposureLUT (3x33x33 RPR1 when reflectance prior is loaded, else 3x97x97 GPU Max-Entropy)
    compute::GpuTextureHandle getOrBuildExposureLUT(const assets::ResolvedFilmStock& stock,
                                                    bool match_working_white_balance = true,
                                                    compute::DispatchStats* out_build_stats = nullptr);

    // 33^3 DevelopedFilm -> Receiver log10(H) LUT (RGBA32Float Texture3D)
    compute::GpuTextureHandle getOrBuildFilmToReceiverLUT(const core::FilmMaterial& mat,
                                                          const std::array<core::Spectrum81, 3>& recv_sens,
                                                          const core::Spectrum81& lamp,
                                                          const std::array<float, 3>& timing_offset,
                                                          float callier_blend = 0.0f,
                                                          compute::DispatchStats* out_build_stats = nullptr,
                                                          const std::array<float, 3>& contrast_scale = {1.0f, 1.0f, 1.0f});

    // 33^3 DevelopedFilm -> Digital Reference unmixed receiver read LUT (RA-4 paper bands or custom ReceiverBands
    // + Equal-Energy + DigitalReferenceUnmixer + optional ReceiverNeutralCalibration + Auto-Levels ScreenToeBalance)
    compute::GpuTextureHandle getOrBuildDigitalReferenceLUT(const core::FilmMaterial& mat,
                                                            const assets::ResolvedFilmStock* opt_stock,
                                                            const std::array<core::Spectrum81, 3>& paper_sens,
                                                            float callier_blend = 0.0f,
                                                            bool apply_toe_balance = false,
                                                            compute::DispatchStats* out_build_stats = nullptr,
                                                            const std::array<float, 3>& custom_bands_nm = {0.0f, 0.0f, 0.0f});

    // 33^3 DevelopedFilm / Print -> log10(XYZ_D65) Bradford-adapted viewing LUT (RGBA32Float Texture3D)
    // When adapt_to_lad_white == true, adapts to projected LAD patch white XYZ(viewing_lamp * T(nominal_midgrey_d))
    // with peak-preserving gain 1 / max(Rec2020(d=0)) matching darkened-theatre cinema projection & graded slides.
    // When adapt_to_midgrey_18pct == true, adapts to mid-grey white with 18% grey placed at Y = 0.18 (reference slide).
    compute::GpuTextureHandle getOrBuildPrintToXYZLUT(const core::FilmMaterial& mat,
                                                      const core::Spectrum81& viewing_lamp,
                                                      bool normalize_to_clear_base = false,
                                                      bool adapt_to_d65 = true,
                                                      float callier_blend = 0.0f,
                                                      compute::DispatchStats* out_build_stats = nullptr,
                                                      bool adapt_to_lad_white = false,
                                                      bool unmix_status_a_3d = false,
                                                      bool adapt_to_midgrey_18pct = false,
                                                      float surface_reflectance = 0.0f,
                                                      uint32_t negative_viewing_mode = 0u);

    // 33^3 Lab Scan / Telecine ScanOutputCalibration LUT -> linear Rec.2020 (RGBA32Float Texture3D)
    // Characterizes the scanner's full response via regularized Gauss-Newton SpectralResponseInverse,
    // reapplies stock neutral balance, applies LabScanFinish / Rec.709 gamut hold, and caches in LRU.
    compute::GpuTextureHandle getOrBuildScanCalibrationLUT(const assets::ResolvedFilmStock& stock,
                                                           bool is_telecine,
                                                           float lab_scan_look = 1.0f,
                                                           float callier_blend = 0.0f,
                                                           bool match_working_white_balance = true,
                                                           compute::DispatchStats* out_build_stats = nullptr);

    // Compute per-unit-silver log10 attenuation vector (used for multiplicative 4th-channel silver factorization)
    static std::array<float, 3> computeSilverReceiverAttenuation(const core::FilmMaterial& mat,
                                                                 const std::array<core::Spectrum81, 3>& recv_sens,
                                                                 const core::Spectrum81& lamp,
                                                                 float callier_blend = 0.0f) noexcept;

    static std::array<float, 3> computeSilverXYZAttenuation(const core::FilmMaterial& mat,
                                                            const core::Spectrum81& viewing_lamp,
                                                            float callier_blend = 0.0f) noexcept;

    // 256 (H) x 64 (L) RGBA32Float precomputed 3x3-min-filtered Oklab gamut hull table:
    //   .x = C_max(L, h) first-exit chroma inside [box_lo, box_hi] for limit_gamut (0=sRGB, 1=DisplayP3, 2=Rec2020)
    //   .y = L_cusp(h) peak chroma lightness along hue h
    // When active == false, returns a cached 1x1 dummy texture with zero CPU build work.
    compute::GpuTextureHandle getOrBuildGamutHullTexture(uint32_t limit_gamut,
                                                         float box_lo,
                                                         float box_hi,
                                                         bool active);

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

    void evictIfNeeded(bool protect_front = false);
    compute::GpuTextureHandle lookupLru(uint64_t key);
    void insertLru(uint64_t key, compute::GpuTextureHandle tex);

    compute::IGpuDevice&                    device_;
    size_t                                  max_entries_ = 64;
    compute::GpuComputePipelineHandle       pso_exposure_{};
    compute::GpuComputePipelineHandle       pso_film_to_recv_{};
    compute::GpuComputePipelineHandle       pso_print_to_xyz_{};
    compute::GpuComputePipelineHandle       pso_print_to_xyz_status_a_{};
    compute::GpuComputePipelineHandle       pso_digital_ref_{};
    std::shared_ptr<const assets::ReflectancePriorRPR1> reflectance_prior_;

    std::list<Entry>                                         lru_;
    std::unordered_map<uint64_t, std::list<Entry>::iterator> map_;
    uint64_t                                                 hits_   = 0;
    uint64_t                                                 misses_ = 0;
};

} // namespace film::graph
