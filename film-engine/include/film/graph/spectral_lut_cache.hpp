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
#include <span>
#include <unordered_map>
#include <vector>

namespace film::graph {

struct LutCacheStats {
    uint64_t hits   = 0;
    uint64_t misses = 0;
    size_t   entries = 0;
};

// Optional camera spectral sensitivity observation for RPR3 Tier 1B GPU Sensor-Native Direct Inversion.
// Mode 1 (`active && input_is_camera_linear`): input pixels are white-balanced camera-linear RGB and
//   index the 33x33x10 GPU Bayesian LUT directly.
// Mode 2 (`active && !input_is_camera_linear`): input pixels are scene-linear Rec.2020 produced via a
//   3x3 camera-to-Rec.2020 matrix; UpstreamExpose multiplies by `rec2020_to_cam` (exact inverse) to
//   recover white-balanced camera-linear RGB right before indexing the GPU Bayesian LUT.
struct CameraSensorObservation {
    bool                            active                 = false;
    bool                            input_is_camera_linear = false;
    bool                            has_rec2020_to_cam     = false;
    std::array<core::Spectrum81, 3> camera_ssf{};
    core::Spectrum81                capture_illum{};   // All zero => use active scene illuminant
    std::array<float, 3>            luma_weights{0.2627002120f, 0.6779980715f, 0.0593017165f};
    std::array<float, 9>            rec2020_to_cam{1.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f};
};

// How the exposure was set behind a lens filter.
enum class LensFilterMetering : uint8_t {
    None           = 0, // The film gets only the light the filter lets through
    ThroughTheLens = 1, // A meter cell behind the filter gives back the brightness it loses
    FilmSpeed      = 2, // The film's own filter factor, on its green-sensitive record
};

// The filters in front of the lens. They absorb by wavelength, so the exposure tables take them band by band.
struct LensFilterSpectrum {
    bool               active   = false;
    LensFilterMetering metering = LensFilterMetering::None;
    core::Spectrum81   transmittance{};

    bool operator==(const LensFilterSpectrum&) const = default;
};

// The exposure given for a filter, as LensFilterStack.exposureGain gives it. A filter that passes no visible light
// leaves a meter cell nothing to read, so the film's fastest record sets the exposure, by at most eight stops: an
// ordinary film goes dark behind it, as it does in the camera.
double lensFilterExposureGain(const std::array<core::Spectrum81, 3>& film_sensitivities,
                              const LensFilterSpectrum& filter) noexcept;

// Fit normalized nonnegative luminance weights `luma_weights` (sum == 1) mapping white-balanced
// camera-linear RGB -> CIE luminance Y under `capture_illum`.
std::array<float, 3> fitCameraLumaWeights(const std::array<core::Spectrum81, 3>& camera_ssf,
                                          const core::Spectrum81& capture_illum) noexcept;

// Invert a row-major white-preserving 3x3 camera-to-Rec.2020 matrix in double precision,
// preserving exact neutral mapping (1, 1, 1) -> (1, 1, 1). Returns false if singular.
bool invertWhitePreserving3x3(const float in_m[9], std::array<float, 9>& out_inv) noexcept;

// Fit a white-preserving camera-linear -> Rec.2020 matrix for `camera_ssf` under `capture_illum`
// (using the RPR3 generative prior's expert means when supplied, else analytic smooth basis probes)
// and return its exact row-major inverse `rec2020_to_cam`.
std::array<float, 9> fitRec2020ToCameraMatrix(const std::array<core::Spectrum81, 3>& camera_ssf,
                                              const core::Spectrum81& capture_illum,
                                              const assets::ReflectancePriorRPR1* prior = nullptr) noexcept;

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

    // AP0-D65 (Tier 1A: 3x10x97x97 RPR3, 3x33x33 RPR1, or 3x97x97 GPU MaxEnt) or Camera-Linear
    // (Tier 1B: 3x10x33x33 GPU Hierarchical Bayes direct inversion when `camera_obs` is active).
    compute::GpuTextureHandle getOrBuildExposureLUT(const assets::ResolvedFilmStock& stock,
                                                    bool match_working_white_balance = true,
                                                    compute::DispatchStats* out_build_stats = nullptr,
                                                    const CameraSensorObservation* camera_obs = nullptr,
                                                    const LensFilterSpectrum* lens_filter = nullptr);

    // AP0-D65 / Camera-Linear Spectral Donor Layer ExposureLUT (packs up to 3 donor sensitivities into channels 0..2)
    compute::GpuTextureHandle getOrBuildDonorExposureLUT(const assets::ResolvedFilmStock& stock,
                                                         bool match_working_white_balance = true,
                                                         compute::DispatchStats* out_build_stats = nullptr,
                                                         const CameraSensorObservation* camera_obs = nullptr,
                                                         const LensFilterSpectrum* lens_filter = nullptr);

    // AP0-D65 / Camera-Linear 81-band Spectral Halation Launch ExposureLUT for S_c^halo(lambda) = S_c(lambda) * F_c(lambda).
    // Normalized identically to the direct ExposureLUT under L_ref so neutral uniform fields evaluate to exact 1.0.
    compute::GpuTextureHandle getOrBuildHalationExposureLUT(const assets::ResolvedFilmStock& stock,
                                                            const std::array<core::Spectrum81, 3>& halo_sensitivities,
                                                            bool match_working_white_balance = true,
                                                            compute::DispatchStats* out_build_stats = nullptr,
                                                            const CameraSensorObservation* camera_obs = nullptr,
                                                            const LensFilterSpectrum* lens_filter = nullptr);

    // Tier 1B camera-linear exposure table read back to the CPU, laid out as the GPU texture is:
    // [(face * albedo + slice) * N + v] * N + u with N = kCameraExposureGridN, .xyz = exposure per unit
    // camera peak and, on the last (emission) slice, .w = the passive luminance ceiling.
    static constexpr uint32_t kCameraExposureGridN = 33u;
    bool readCameraExposureTable(const std::array<core::Spectrum81, 3>& sensitivities,
                                 float reference_illuminant_kelvin,
                                 bool match_working_white_balance,
                                 const CameraSensorObservation& camera_obs,
                                 std::vector<std::array<float, 4>>& out_table);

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

    // Kodak TAF per-channel telecine log-slope (RGB gain) balance: equalizes a negative stock's
    // neutral R/G/B SMPTE RP 180 printing-density slopes across [-2, +2] EV while preserving its
    // Rec.709 luminance contrast. Returns {1, 1, 1} for monochrome/reversal or missing H&D curves.
    static std::array<float, 3> computeTelecineSlopeBalance(const core::FilmMaterial& mat,
                                                            const assets::ResolvedFilmStock* opt_stock,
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
    // Frees the kept Tier 1B camera solve; the tables made from it stay.
    void releaseCameraSolve();

private:
    struct Entry {
        uint64_t                  key = 0;
        compute::GpuTextureHandle tex{};
        uint32_t                  pin_count = 0;
    };

    void evictIfNeeded(bool protect_front = false);
    compute::GpuTextureHandle lookupLru(uint64_t key);
    void insertLru(uint64_t key, compute::GpuTextureHandle tex);
    compute::GpuTextureHandle getOrBuildExposureLUTForSensitivities(
        const std::array<core::Spectrum81, 3>& sensitivities,
        float reference_illuminant_kelvin,
        bool match_working_white_balance,
        const char* rpr1_label,
        const char* maxent_label,
        compute::DispatchStats* out_build_stats,
        const CameraSensorObservation* camera_obs = nullptr,
        const core::Spectrum81* filter_light = nullptr);
    static core::Spectrum81 cameraCaptureIlluminant(const CameraSensorObservation& camera_obs,
                                                    float reference_illuminant_kelvin,
                                                    bool match_working_white_balance) noexcept;
    // Runs the Tier 1B solve into `out_buf` and, when `out_tex` is valid, copies it into that 3D texture.
    bool dispatchCameraExposure(const std::array<core::Spectrum81, 3>& sensitivities,
                                float reference_illuminant_kelvin,
                                bool match_working_white_balance,
                                const CameraSensorObservation& camera_obs,
                                compute::GpuBufferHandle out_buf,
                                compute::GpuTextureHandle out_tex,
                                compute::DispatchStats* out_build_stats,
                                const core::Spectrum81* filter_light);
    // Runs a Tier 1B pass over its voxels in short dispatches, adding what they took to `total`.
    bool dispatchBayesRanges(compute::GpuComputePipelineHandle pso,
                             compute::GpuBufferHandle params_ubo,
                             std::span<const compute::GpuBufferHandle> buffers,
                             uint32_t voxels,
                             compute::DispatchStats& total);

    compute::IGpuDevice&                    device_;
    size_t                                  max_entries_ = 64;
    compute::GpuComputePipelineHandle       pso_exposure_{};
    compute::GpuComputePipelineHandle       pso_bayes_colours_{};
    compute::GpuComputePipelineHandle       pso_bayes_solve_{};
    compute::GpuComputePipelineHandle       pso_bayes_expose_{};
    compute::GpuComputePipelineHandle       pso_film_to_recv_{};
    compute::GpuComputePipelineHandle       pso_print_to_xyz_{};
    compute::GpuComputePipelineHandle       pso_print_to_xyz_status_a_{};
    compute::GpuComputePipelineHandle       pso_digital_ref_{};
    std::shared_ptr<const assets::ReflectancePriorRPR1> reflectance_prior_;
    compute::GpuBufferHandle                prior_gpu_buf_{};
    uint64_t                                prior_gpu_hash_ = 0;
    uint32_t                                prior_off_basis_ = 0;
    uint32_t                                prior_off_res_cov_ = 0;
    uint32_t                                prior_off_log_pi_ = 0;
    uint32_t                                prior_off_res_scale_ = 0;
    uint32_t                                prior_off_mean_ = 0;
    uint32_t                                prior_off_cov_sub_ = 0;
    // The Tier 1B solve for the camera and light last asked for (about 70 MB), whichever the film.
    compute::GpuBufferHandle                bayes_colours_buf_{};
    compute::GpuBufferHandle                bayes_posterior_buf_{};
    uint64_t                                bayes_solve_key_ = 0;

    std::list<Entry>                                         lru_;
    std::unordered_map<uint64_t, std::list<Entry>::iterator> map_;
    uint64_t                                                 hits_   = 0;
    uint64_t                                                 misses_ = 0;
};

} // namespace film::graph
