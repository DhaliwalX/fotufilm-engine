#pragma once
// First-principles physical crystal emulsion model for Vogel's GPU film grain engine.
//
// Fits a multi-sublayer silver halide crystal population to each record's characteristic curve
// (35 log-exposure speed classes, 3-photon Poisson latent-image threshold, Mees & James r ~ 10^(-E0/3)
// size ladder, finite sublayer coupler pools, surface-area fog, and real push/pull tank refitting),
// then shapes each sublayer into either:
//   - Jarvis (1992/1995) exponential-diffusion chromogenic dye clouds with sublayer-dependent
//     coupler diffusion length k_b (coupler-starved fast top sublayers to coupler-rich slow sublayers)
//     and local coupler saturation C * (1 - exp(-demand / C)), OR
//   - Opaque metallic silver halide grains (Nutting projected area read from the stock's 48 um RMS
//     granularity, floored by the crystal size ladder, with area-preserving organic eccentricity).
//
// Each record is decomposed into two equal 3D depth strata (Upper & Lower Half-Coats: lambda/2, C/2)
// so superposing two independent random placements in density preserves 100% of ALL statistical
// cumulants (mean, variance, skewness, kurtosis) while eliminating any single-tile repetition.

#include "film/assets/pack_loader.hpp"

#include <array>
#include <cstdint>
#include <vector>

namespace film::grain {

constexpr uint32_t kEmulsionTileSide     = 512u;     // Base periodic emulsion tile side (texels)
constexpr float    kEmulsionTexelMM      = 0.00075f; // 0.75 um per base texel -> 384 um = 0.384 mm period!
constexpr float    kEmulsionPeriodMM     = static_cast<float>(kEmulsionTileSide) * kEmulsionTexelMM;
constexpr uint32_t kEmulsionLevels       = 16u;      // Power-spaced density levels per record
constexpr float    kEmulsionLevelPower   = 1.35f;    // D_k = D_max * (k / 15)^1.35 (dense toe sampling!)
constexpr uint32_t kEmulsionSublayers    = 4u;       // Coated speed/size sublayers per record
constexpr uint32_t kEmulsionMaxCount     = 32u;      // Max Poisson crystal count per hash cell
constexpr uint32_t kEmulsionMarkShape    = 3u;       // Gamma(3) AgX crystal volume dispersion (second moment = 4/3)
constexpr uint32_t kEmulsionStrata       = 2u;       // 3D depth-stratified half-coats (exact cumulants!)
constexpr float    kEmulsionHexSpacingMM = 0.175f;   // 175 um hexagonal Voronoi cell spacing
constexpr float    kAperture48RadiusMM   = 0.024f;   // Standard 48 um circular microdensitometer radius

struct EmulsionSublayer {
    bool  active                 = false;
    bool  is_silver              = false;
    bool  use_continuous_deposit = false; // True when >18 crystals/texel -> exact monotonic compound-Poisson-Gamma
    float coated_per_mm2         = 0.0f;  // Half-coat crystal density (lambda / 2)
    float decay_or_sigma_mm      = 0.0f;  // Base Jarvis diffusion length k_b (dye) or per-filament sigma (silver), mm
    float capacity               = 0.0f;  // Half-coat coupler pool C / 2 (dye) or per-stratum silver D_max (silver)
    float edge                   = 1.0f;  // Peak demand / capacity for a mark-1 crystal
    float smallest_sigma_mm      = 0.0f;  // Physical lower bound on cloud/crystal length, mm
    float dye_per_cloud_mm2      = 0.0f;  // Densitometric density-area of one mark-1 crystal (D * mm^2)
    float eccentricity_max       = 1.0f;  // Area-preserving organic aspect ratio bound (1.0 for dye, ~1.3..1.6 for silver)
    float lobe_offset_mm         = 0.0f;  // Sub-crystal nucleation spread (dye) or Neyman-Scott filament cluster radius (silver), mm
    uint32_t cells               = 32u;   // Periodic hash cells along one tile side (divides kEmulsionPeriodMM)
    std::array<float, kEmulsionMaxCount> count_thresholds{}; // Exact Poisson CDF thresholds for half-coat cell
    std::array<float, kEmulsionLevels>   forming_fractions{}; // Developed fraction at each of the 16 density levels
    std::array<float, kEmulsionLevels>   level_decay_mm{};    // Reaction-diffusion coupler-depletion k_eff(level) for dye clouds, mm
};

struct EmulsionRecord {
    bool  is_silver   = false;
    bool  is_reversal = false;
    float d_max       = 2.0f;
    float anchor_net_d = 1.0f;
    float anchor_sigma48 = 0.01f;
    float developability = 1.0f;
    float curve_fit_error = 0.0f;
    std::array<float, kEmulsionLevels> level_net_d{};
    std::array<float, kEmulsionLevels> target_sigma48{}; // Calibrated 48 um RMS target at each density level
    std::array<EmulsionSublayer, kEmulsionSublayers> sublayers{};
};

struct CrystalEmulsion {
    bool is_monochrome = false;
    bool has_bleach_silver = false;
    // Records 0..2 = R, G, B (for mono, record 0 holds the silver emulsion).
    // Record 3 = optional opaque metallic silver emulsion for bleach-bypass color negatives.
    std::array<EmulsionRecord, 4> records{};

    // Build the physical crystal emulsion population for `stock`.
    // When `reference_stock` is non-null (push/pull != 0), holds the unpushed coating and solves
    // tank developability + per-sublayer gain against `stock`'s developed curves.
    static CrystalEmulsion build(const assets::ResolvedFilmStock& stock,
                                 const assets::ResolvedFilmStock* reference_stock = nullptr,
                                 const std::array<float, 3>& extra_fog_d = {0.0f, 0.0f, 0.0f},
                                 float grain_size_scale = 1.0f,
                                 bool include_bleach_silver = false);

    // Rescale crystal dye/mass by `factor` and count by `1 / factor` on record `r` while keeping
    // the exact cell grid (used during GPU 48 um anchor refinement).
    void rescaleRecord(int record_index, float factor);

    // Map net density -> continuous level index t in [0, kEmulsionLevels - 1].
    static inline float densityToLevelT(float net_d, float d_max) noexcept {
        const float u = (d_max > 1e-6f) ? std::max(0.0f, std::min(net_d / d_max, 1.0f)) : 0.0f;
        return std::pow(u, 1.0f / kEmulsionLevelPower) * static_cast<float>(kEmulsionLevels - 1u);
    }

    static inline float levelIndexToDensity(uint32_t k, float d_max) noexcept {
        const float u = static_cast<float>(k) / static_cast<float>(kEmulsionLevels - 1u);
        return d_max * std::pow(u, kEmulsionLevelPower);
    }

    // Exact 48 um circular aperture response to a Gaussian clump of sigma `clump_sigma_mm`
    // (sqrt(1 - exp(-z)*(I0(z) + I1(z))), z = R48^2 / (2 * sigma^2)).
    static float aperture48Response(float clump_sigma_mm) noexcept;

    // Reshapes sublayer edge/sigma & refreshes its Poisson CDF thresholds.
    static void shapeSublayer(EmulsionSublayer& sub);
};

} // namespace film::grain
