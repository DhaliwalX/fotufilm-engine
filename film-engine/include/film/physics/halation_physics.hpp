#pragma once
// Physical multi-layer film-stack halation solver:
//   - 81-band (380..780 nm, 5 nm) pre-exposure emulsion chemistry:
//       * Unexposed colored masking couplers (RO in Red layer, YC in Green layer)
//       * Carey Lea colloidal-silver yellow filter layer (Blue/Green barrier)
//       * Intrinsic AgBr/AgBrI blue absorption + sensitizing-dye self-absorption + gelatin extinction
//       * Bottom-up Fast-over-Slow sublayer re-entry weighting
//   - Cauchy refractive index dispersion n_base(lambda), n_em(lambda)
//   - Five physical antihalation backing architectures:
//       AHU (undercoat), Remjet (index-matched carbon complex Fresnel), GreyBase (bulk dyed support),
//       Unbacked (clear base/air TIR waveguide), RearDye (clear/ESTAR + dyed gelatin backing)
//   - Sub-critical air-gap camera pressure plate reflection (specular + Lambertian diffuse, p < 1 only)
//   - 10-bounce s/p polarized Fresnel+TIR radial transport decomposed per channel into:
//       w_inner * G(sigma_ring) + w_ring * (G(sigma_ring) * delta(r - r_ring)) + w_tail * G(sigma_tail)
//   - 81-band spectral halation launch sensitivities S_c^halo(lambda) = S_c(lambda) * F_c(lambda)

#include "film/core/types.hpp"

#include <array>
#include <cstddef>
#include <cstdint>

namespace film::physics {

enum class BackingKind : uint8_t {
    Auto     = 0,
    AHU      = 1,
    Remjet   = 2,
    GreyBase = 3,
    Unbacked = 4,
    RearDye  = 5,
};

enum class BaseSupportMode : uint32_t {
    StockNative  = 0,
    ClearRearAH  = 1, // Clear support + rear water-soluble AH dye (120 / 4x5 B&W)
    GreyBulkBase = 2, // Bulk neutral-grey dyed support (35mm B&W)
};

inline constexpr size_t kHaloStackParamCount = 14u;

// Bit flags stored in halo_stack_params[12] (packed as integer in float)
inline constexpr uint32_t kHaloFlagMasked          = 1u << 0;
inline constexpr uint32_t kHaloFlagYellowFilter    = 1u << 1;
inline constexpr uint32_t kHaloFlagTabularGrain    = 1u << 2;
inline constexpr uint32_t kHaloFlagReflectionPrint = 1u << 3;
inline constexpr uint32_t kHaloFlagFixedRearRefl   = 1u << 4;

struct FilmOpticalStackSpec {
    uint64_t stock_hash                   = 0;
    bool     is_monochrome                = false;
    bool     is_reversal                  = false;
    float    reference_illuminant_kelvin  = 5500.0f;
    BackingKind backing_kind              = BackingKind::Auto;
    float    base_thickness_um            = 130.0f;
    float    base_refractive_index        = 1.49f;
    float    base_haze_sigma_mm           = 0.002f;
    std::array<float, 3> nominal_halo_strength{0.0f, 0.0f, 0.0f};
    std::array<float, 3> emulsion_depths_um{14.0f, 8.0f, 3.0f};
    bool     has_backing_absorber         = false;
    core::Spectrum81 backing_absorber_od{}; // 81-band single-pass optical density OD(lambda)
    core::Spectrum81 base_mask_spectrum{};
    std::array<core::Spectrum81, 3> spectral_sensitivities{};
    bool     has_stack_params             = false;
    std::array<float, kHaloStackParamCount> stack_params{};
    // Legacy pack fallback geometry when stack_params is absent
    float    legacy_near_mm               = 0.0f;
    float    legacy_base_mm               = 0.14f;
    float    legacy_near_share            = 0.0f;
};

struct HalationLiveControls {
    float anti_halation_scale            = 1.0f;  // [0..4]
    float base_thickness_scale           = 1.0f;  // [0.25..4]
    float pressure_plate_reflectance     = 0.0f;  // [0..1]
    float halation_haze_mm               = 0.0f;  // >= 0
    float halation_scale                 = 1.0f;  // [0..100]
    float halation_return_ratio          = -1.0f; // < 0 => stock default
    float halation_source_colour         = 0.0f;  // [0..1]
    float halation_near_share            = -1.0f; // < 0 => physics solved
    std::array<float, 3> halation_rgb_gain{1.0f, 1.0f, 1.0f};
    float base_thickness_um_override     = 0.0f;  // <= 0 => stock native
    float base_refractive_index_override = 0.0f;  // <= 0 => stock native
    BaseSupportMode base_support_mode    = BaseSupportMode::StockNative;
};

struct SolvedHalationPhysics {
    // Baseline calibrated nominal return ratio r_0 (for baseline-normalized additive return)
    std::array<float, 3> r_nominal{0.0f, 0.0f, 0.0f};
    // Live solved returned-to-direct ratio r_live (after physical backing/plate + user scaling)
    std::array<float, 3> r_live{0.0f, 0.0f, 0.0f};

    // Per-channel 3-component PSF shares (w_inner + w_ring + w_tail == 1.0)
    std::array<float, 3> w_inner{0.0f, 0.0f, 0.0f};
    std::array<float, 3> w_ring{0.0f, 0.0f, 0.0f};
    std::array<float, 3> w_tail{1.0f, 1.0f, 1.0f};

    // Per-channel physical radii / Gaussian sigmas in millimetres
    std::array<float, 3> r_ring_mm{0.0f, 0.0f, 0.0f};
    std::array<float, 3> sigma_ring_mm{0.0f, 0.0f, 0.0f};
    std::array<float, 3> sigma_tail_mm{0.14f, 0.14f, 0.14f};

    // 81-band spectral halation launch sensitivities S_c(lambda) * F_c(lambda) (unit peak per active channel)
    std::array<core::Spectrum81, 3> halo_spectral_sensitivities{};
    uint64_t halo_sens_hash       = 0;
    bool     use_spectral_halo_lut = false;

    bool     ring_active          = false;
    bool     near_lobe_active     = false;
    bool     base_lobe_active     = false;
};

// Uncached deterministic solve (~0.15 ms)
SolvedHalationPhysics solvePhysicalHalation(const FilmOpticalStackSpec& spec,
                                            const HalationLiveControls& ctrl) noexcept;

// Thread-safe bounded LRU-cached solve (64 entries; 0 ms on steady-state streaming frames)
SolvedHalationPhysics solvePhysicalHalationCached(const FilmOpticalStackSpec& spec,
                                                  const HalationLiveControls& ctrl);

} // namespace film::physics
