#pragma once
// §3.2 Base-Aware Integral-to-Analytical Density Unmixing (ISO Status M, Status A, Visual Diffuse)
// Converts broadband integral densities measured through (base + mask + image dyes)
// into canonical analytical net dye amounts d_k (unit peak absorbance = 1.0 D) via
// FP64 active-set nonnegative Gauss-Newton with exact analytic Jacobian and simple-decrease backtracking line search.

#include "film/core/types.hpp"
#include <array>

namespace film::assets {

using core::Spectrum81;

enum class IntegralBasis : uint8_t {
    StatusM       = 0,
    StatusA       = 1,
    VisualDiffuse = 2,
};

struct UnmixResult {
    std::array<double, 3> analytical_net_d{0.0, 0.0, 0.0};
    double                max_residual_d = 0.0;
    int                   iterations     = 0;
};

class BaseAwareDyeUnmixer {
public:
    // unit_dyes[0..2] = (Cyan/Red, Magenta/Green, Yellow/Blue) net spectra (signed coupler depletion allowed!)
    // base_mask       = D_base(lambda) of clear developed base + orange mask + spent fog
    // filter_weights  = 3-channel densitometer spectral products (normalized internally to sum = 1)
    BaseAwareDyeUnmixer(const std::array<Spectrum81, 3>& unit_dyes,
                        const Spectrum81& base_mask,
                        const std::array<Spectrum81, 3>& filter_weights);

    // Convenience factory using built-in Status M or Status A spectral products
    static BaseAwareDyeUnmixer forBasis(const std::array<Spectrum81, 3>& unit_dyes,
                                        const Spectrum81& base_mask,
                                        IntegralBasis basis);

    // Evaluate broadband gross integral density D_integral(d) through (base_mask + sum d_k * unit_dyes[k]).
    // Returns false if any signed channel integral becomes non-positive (<= 1e-12).
    bool evalForwardGrossDensity(const std::array<double, 3>& net_d,
                                 std::array<double, 3>& out_gross_d) const noexcept;

    // Evaluate broadband gross integral density D_integral(d) through (base_mask + sum d_k * unit_dyes[k])
    std::array<double, 3> forwardGrossDensity(const std::array<double, 3>& net_d) const noexcept;

    // Evaluate base-only integral density D_integral(0) (D_min reading of clear developed base + mask)
    std::array<double, 3> baseIntegralDensity() const noexcept { return base_integral_d_; }

    // Evaluate net integral density above base: DeltaD_integral(d) = D_integral(d) - D_integral(0)
    std::array<double, 3> forwardNetDensity(const std::array<double, 3>& net_d) const noexcept;

    // Solve for nonnegative analytical dye amounts d >= 0 matching target NET integral density above base
    // (i.e. D_integral(d) == D_integral(0) + target_net_integral_d).
    UnmixResult unmixNetDensity(const std::array<double, 3>& target_net_integral_d,
                                bool allow_negative_d = false,
                                const std::array<double, 3>* initial_guess = nullptr,
                                double tol = 1e-10) const noexcept;

    // Solve for box-bounded analytical dye amounts d in [min_d, max_d]^3 matching target NET integral density.
    // Supports signed camera-decoder filter weights (negative lobes) with Levenberg-Marquardt damping and
    // positive-transmittance line-search guards so non-physical cube corners stay smooth and finite.
    UnmixResult unmixNetDensityBounded(const std::array<double, 3>& target_net_integral_d,
                                       double min_d,
                                       double max_d,
                                       const std::array<double, 3>* initial_guess = nullptr,
                                       double tol = 1e-10) const noexcept;

    // Solve for analytical dye amounts matching target GROSS integral density D_integral(d) == target_gross_d.
    UnmixResult unmixGrossDensity(const std::array<double, 3>& target_gross_integral_d,
                                  bool allow_negative_d = false,
                                  const std::array<double, 3>* initial_guess = nullptr,
                                  double tol = 1e-10) const noexcept;

    size_t activeBandCount() const noexcept { return active_count_; }
    uint8_t activeBandIndex(size_t k) const noexcept { return active_bands_[k]; }
    double baseTransmittance(size_t band) const noexcept { return base_t_[band]; }
    double normalizedWeight(int ch, size_t band) const noexcept { return weights_[ch][band]; }
    double unitDye(int ch, size_t band) const noexcept { return dyes_[ch][band]; }
    bool hasNegativeWeights() const noexcept { return has_negative_weights_; }

private:
    static constexpr size_t kLaneWidth = 4;
    using Lanes = std::array<double, (core::kSpectralBands + kLaneWidth - 1) / kLaneWidth * kLaneWidth>;

    // Light through base and dyes in each active band, before weighting.
    void transmittances(const std::array<double, 3>& d, Lanes& out_t) const noexcept;

    // How each channel's density bends around a point: its second derivatives (00, 11, 22, 01, 02, 12), and how much
    // its signed weights cancel there, the light it reads with every weight made positive over the light it reads.
    struct Curvature {
        std::array<std::array<double, 6>, 3> second{};
        std::array<double, 3>                cancel{1.0, 1.0, 1.0};
    };
    Curvature curvature(const Lanes& t,
                        const std::array<std::array<double, 3>, 3>& jac) const noexcept;

    // Whether a step is certain to leave a squared residual of at least err2, without evaluating the bands. Without
    // the curvature it can only tell for weights of one sign, and for fewer steps.
    bool cannotImprove(const std::array<double, 3>& from,
                       const std::array<double, 3>& to,
                       const std::array<std::array<double, 3>, 3>& jac,
                       const std::array<double, 3>& res,
                       const Curvature* curve,
                       double err2) const noexcept;

    // The public evaluation, keeping the light through each band for the two below it.
    bool evalForwardGrossDensity(const std::array<double, 3>& net_d,
                                 std::array<double, 3>& out_gross_d,
                                 Lanes& out_t) const noexcept;

    size_t laneCount() const noexcept { return (active_count_ + kLaneWidth - 1) / kLaneWidth * kLaneWidth; }

    std::array<double, 3> dye_range_{};

    // The active bands of the arrays below side by side, padded with zeros to a whole number of vectors.
    std::array<Lanes, 3> lane_dye_{};
    std::array<Lanes, 3> lane_weight_{};
    Lanes                lane_base_t_{};
    std::array<std::array<double, core::kSpectralBands>, 3> dyes_{};
    std::array<double, core::kSpectralBands>                base_{};
    std::array<double, core::kSpectralBands>                base_t_{};
    std::array<std::array<double, core::kSpectralBands>, 3> weights_{};
    std::array<uint8_t, core::kSpectralBands>               active_bands_{};
    size_t                                                  active_count_ = 0;
    bool                                                    has_negative_weights_ = false;
    std::array<double, 3>                                   base_integral_d_{0.0, 0.0, 0.0};

    bool evalWithJacobian(const Lanes& t,
                          std::array<double, 3>& out_gross_d,
                          std::array<std::array<double, 3>, 3>& out_jac) const noexcept;
};

// Monochrome single-channel base-aware integral density -> analytical silver density unmixer
double unmixMonoVisualDensity(const Spectrum81& unit_silver,
                              const Spectrum81& base_mask,
                              double target_net_visual_d) noexcept;

// Nonlinear broadband transmittance unmix against the canonical synthetic negative reference dyes
// (1:1 port of DigitalReferenceReceiver.DensityUnmix). Factoring out mean log energy holds the
// neutral axis exact while damped Gauss-Newton removes broadband Beer-Lambert cross-band compression.
class DigitalReferenceUnmixer {
public:
    explicit DigitalReferenceUnmixer(const std::array<Spectrum81, 3>& paper_sensitivity);

    std::array<float, 3> read(const std::array<float, 3>& relative_log_energy,
                              float tol = 2e-7f) const noexcept;

    const std::array<std::array<float, 3>, 3>& linearRows() const noexcept { return rows_; }
    size_t activeBandCount() const noexcept { return active_count_; }
    uint8_t activeBandIndex(size_t k) const noexcept { return active_bands_[k]; }
    const std::array<float, 3>& bandWeights(size_t band) const noexcept { return band_[band]; }
    const std::array<float, 3>& refDyes(size_t band) const noexcept { return dye_[band]; }

private:
    std::array<std::array<float, 3>, 3> rows_{};
    std::array<std::array<float, 3>, core::kSpectralBands> dye_{};
    std::array<std::array<float, 3>, core::kSpectralBands> band_{};
    std::array<uint8_t, core::kSpectralBands>              active_bands_{};
    size_t                                                 active_count_ = 0;
};

} // namespace film::assets
