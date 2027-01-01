#pragma once
// Measured Rec.2020 reflectance prior (RPR1 legacy 2D & RPR3 Hierarchical Multi-Modal Bayes 3D
// reflectance/emission manifold + embedded generative prior, rec2020-reflectance-prior.coeff)
// and AP0-D65 spectral exposure table evaluators.

#include "film/core/types.hpp"

#include <array>
#include <cstdint>
#include <memory>
#include <span>
#include <vector>

namespace film::assets {

using core::kSpectralBands;
using core::Spectrum81;

// Unpacked RPR3 multi-modal logit-normal generative prior used by GPU Tier 1B
// Sensor-Native Direct Inversion (`BayesSolve.slang`).
struct RPR3GenerativePrior {
    uint32_t           expert_count   = 0;
    uint32_t           subspace_rank  = 0;
    float              passive_ceiling = 0.92f;
    float              floor_frac      = 0.004f;
    float              ceil_soft_band  = 0.16f;
    float              floor_luminance = 2.5e-4f;
    float              emission_span   = 42.0f;
    float              ool_soft_cap    = 0.14f;
    std::vector<float> shared_basis;      // [R * 81]
    std::vector<float> residual_cov;      // [81 * 81] symmetric full
    std::vector<float> expert_log_pi;     // [M]
    std::vector<float> expert_res_scale;  // [M]
    std::vector<float> expert_mean;       // [M * 81]
    std::vector<float> expert_cov_sub;    // [M * R * R] symmetric full per expert
    std::vector<float> locus;             // [2 * 81] tapered emission locus

    bool valid() const noexcept {
        return expert_count > 0 && subspace_rank > 0
            && shared_basis.size() == static_cast<size_t>(subspace_rank) * kSpectralBands
            && residual_cov.size() == kSpectralBands * kSpectralBands
            && expert_log_pi.size() == expert_count
            && expert_res_scale.size() == expert_count
            && expert_mean.size() == static_cast<size_t>(expert_count) * kSpectralBands
            && expert_cov_sub.size() == static_cast<size_t>(expert_count) * subspace_rank * subspace_rank
            && locus.size() == 2u * kSpectralBands;
    }
};

class ReflectancePriorRPR1 {
public:
    static std::shared_ptr<ReflectancePriorRPR1> loadFile(const char* path);
    static std::shared_ptr<ReflectancePriorRPR1> loadBuffer(std::span<const uint8_t> bytes);

    uint32_t formatVersion() const noexcept { return format_version_; } // 1 = RPR1, 3 = RPR3
    bool     isRPR3() const noexcept { return format_version_ == 3u; }
    uint32_t dimension() const noexcept { return dimension_; }
    uint32_t albedoDimension() const noexcept { return albedo_dimension_; } // 1 for RPR1, 10 for RPR3
    uint32_t nullRank() const noexcept { return null_rank_; }
    uint32_t sourceCount() const noexcept { return source_count_; }
    float    anchor() const noexcept { return anchor_; }
    float    passiveCeiling() const noexcept { return passive_ceiling_; }
    float    floorFrac() const noexcept { return floor_frac_; }
    float    ceilSoftBand() const noexcept { return ceil_soft_band_; }
    uint64_t contentHash() const noexcept { return content_hash_; }

    const RPR3GenerativePrior& generativePrior() const noexcept { return gen_prior_; }

    // Recover 81-band effective reflectance/emission spectrum for a linear Rec.2020 RGB triplet.
    Spectrum81 evalReflectance(const std::array<float, 3>& linear_rec2020) const noexcept;

    // Evaluate per-unit-AP0-peak film layer exposure for a single AP0-D65 cube-face node
    // (legacy 2D RPR1 path; for RPR3 evaluates at 18% mid-grey luminance).
    // `lens_filter`, here and below, is multiplied into the light that reaches the film. The scene's luminance and
    // the film's reference exposure stay as they are without it, so a filter costs the film the light it absorbs.
    std::array<float, 3> evalDomainExposure(const std::array<float, 3>& ap0_unit,
                                            const std::array<Spectrum81, 3>& film_sens,
                                            const Spectrum81& scene_illum,
                                            const Spectrum81& ref_illum,
                                            float projection_margin = 1.5f / 32.0f,
                                            const Spectrum81* lens_filter = nullptr) const noexcept;

    // Legacy 2D batch evaluator: fills 3 x grid_n x grid_n RGBA32Float (RPR1).
    void evalDomainExposureTable(uint32_t grid_n,
                                 const std::array<Spectrum81, 3>& film_sens,
                                 const Spectrum81& scene_illum,
                                 const Spectrum81& ref_illum,
                                 float projection_margin,
                                 float* out_rgba4,
                                 const Spectrum81* lens_filter = nullptr) const noexcept;

    // RPR3 3D relative-ceiling batch evaluator: fills 3 x albedo_dim x out_grid_n x out_grid_n RGBA32Float
    // packed as z = face * albedo_dim + slice (slices 0..albedo_dim-2 = pure passive exposure,
    // slice albedo_dim-1 = pure emission exposure; .w = MacAdam passive ceiling on all slices).
    // Performs exact 81-band evaluation on the native RPR3 grid followed by log-domain cross-seam
    // Catmull-Rom bicubic upsampling to `out_grid_n` (default 97).
    void evalDomainExposureTable3D(uint32_t out_grid_n,
                                   const std::array<Spectrum81, 3>& film_sens,
                                   const Spectrum81& scene_illum,
                                   const Spectrum81& ref_illum,
                                   float* out_rgba4,
                                   const Spectrum81* lens_filter = nullptr) const noexcept;

    // Sample a baked 3D RPR3 exposure table (CPU parity helper matching UpstreamExpose.slang).
    static std::array<float, 3> sampleExposureTable3D(const float* table_rgba4,
                                                      uint32_t grid_n,
                                                      uint32_t albedo_dim,
                                                      float ceil_soft_band,
                                                      const std::array<float, 3>& linear_rec2020,
                                                      float gain = 1.0f) noexcept;

private:
    uint32_t           format_version_   = 1u;
    uint32_t           dimension_        = 0u;
    uint32_t           albedo_dimension_ = 1u;
    uint32_t           null_rank_        = 0u;
    uint32_t           source_count_     = 0u;
    float              anchor_           = 0.25f;
    float              passive_ceiling_  = 0.92f;
    float              floor_frac_       = 0.004f;
    float              ceil_soft_band_   = 0.16f;
    float              floor_luminance_  = 2.5e-4f;
    uint64_t           content_hash_     = 0u;

    // RPR1 storage: [3 * dim * dim * 81]
    std::vector<float> data_;

    // RPR3 storage
    std::vector<float>  fundamental_;   // [3 * 81]
    std::vector<float>  psi_;           // [null_rank * 81]
    std::vector<float>  ceiling_;       // [3 * F * F]
    std::vector<float>  locus_;         // [2 * 81]
    std::vector<float>  emission_;      // [3 * F * F * 3]
    std::vector<float>  alpha_;         // [3 * (S-1) * F * F * null_rank] decoded float32
    RPR3GenerativePrior gen_prior_;
};

using ReflectancePrior = ReflectancePriorRPR1;

} // namespace film::assets
