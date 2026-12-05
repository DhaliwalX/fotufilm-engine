#pragma once
// Measured Rec.2020 reflectance prior (RPR1 binary table, rec2020-reflectance-prior.coeff)
// and AP0-D65 / exposure-domain spectral exposure evaluator matching SpectralModel.domainExposure.

#include "film/core/types.hpp"

#include <array>
#include <cstdint>
#include <memory>
#include <span>
#include <vector>

namespace film::assets {

using core::kSpectralBands;
using core::Spectrum81;

class ReflectancePriorRPR1 {
public:
    static std::shared_ptr<ReflectancePriorRPR1> loadFile(const char* path);
    static std::shared_ptr<ReflectancePriorRPR1> loadBuffer(std::span<const uint8_t> bytes);

    uint32_t dimension() const noexcept { return dimension_; }
    uint32_t sourceCount() const noexcept { return source_count_; }
    float    anchor() const noexcept { return anchor_; }
    uint64_t contentHash() const noexcept { return content_hash_; }

    // Recover 81-band reflectance for an in-gamut linear Rec.2020 RGB triplet.
    Spectrum81 evalReflectance(const std::array<float, 3>& linear_rec2020) const noexcept;

    // Evaluate per-unit-AP0-peak film layer exposure for a single AP0-D65 cube-face node,
    // handling in-gamut Rec.2020 reflectance, margin slope extrapolation, and spectral locus
    // monochromatic blending identically to SpectralRuntime.domainExposure.
    std::array<float, 3> evalDomainExposure(const std::array<float, 3>& ap0_unit,
                                            const std::array<Spectrum81, 3>& film_sens,
                                            const Spectrum81& scene_illum,
                                            const Spectrum81& ref_illum,
                                            float projection_margin = 1.5f / 32.0f) const noexcept;

    // Batch-evaluate an entire 3 x grid_n x grid_n AP0-D65 cube-face exposure LUT, precomputing
    // illuminant/sensitivity normalizers once and executing rows across CPU cores.
    void evalDomainExposureTable(uint32_t grid_n,
                                 const std::array<Spectrum81, 3>& film_sens,
                                 const Spectrum81& scene_illum,
                                 const Spectrum81& ref_illum,
                                 float projection_margin,
                                 float* out_rgba4) const noexcept;

private:
    uint32_t           dimension_    = 0;
    uint32_t           source_count_ = 0;
    float              anchor_       = 0.25f;
    uint64_t           content_hash_ = 0;
    std::vector<float> data_;
};

} // namespace film::assets
