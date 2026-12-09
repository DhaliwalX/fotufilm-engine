#pragma once
// Zero-copy FlatBuffers .ffpack loader, verifier, and resolved physical stock/paper/print structs.

#include "film/assets/film_assets_generated.h"
#include "film/assets/spectral.hpp"
#include "film/core/types.hpp"

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace film::assets {

using core::DensityLayout;
using core::FilmMaterial;
using core::FilmPolarity;
using core::Spectrum81;

struct SampledCurve1D {
    std::vector<float> log_h;
    std::vector<float> density; // Always resolved to canonical AnalyticalNet units!

    float evaluate(float x) const noexcept;
    float dMax() const noexcept;
};

enum class GrainDensityLaw : uint8_t {
    DyeCloud = 0, // Per-record multi-sublayer chromogenic negative curve (Vision3 / C-41)
    Silver   = 1, // Boolean (Siedentopf) opaque silver grain law
    Selwyn   = 2, // Legacy single-population sqrt(D) law
    Reversal = 3, // Saturating power-law dye reversal curve
};

struct ResolvedFilmStock {
    std::string                  id;
    std::string                  display_name;
    std::shared_ptr<FilmMaterial> material;
    float                        iso = 100.0f;
    float                        reference_illuminant_kelvin = 5500.0f;
    std::array<Spectrum81, 3>    spectral_sensitivities{}; // [R, G, B] (for mono, all 3 equal mono sens)
    std::array<SampledCurve1D, 3> hd_curves{};             // Analytical net curves at push_pull == 0
    std::array<float, 9>         dir_matrix_3x3{};
    std::array<float, 3>         dir_release_kappa{1.0f, 1.0f, 1.0f}; // QDI-Hill kappa (1.0 = linear)
    std::array<float, 3>         dir_release_gamma{1.0f, 1.0f, 1.0f}; // QDI-Hill exponent gamma (1.0 = linear, 2.0 = midtone-peaked)
    float                        adjacency_radius_mm = 0.0f;
    std::array<float, 3>         mtf_sigma_mm{};
    std::vector<float>           halo_components_mm;
    std::vector<float>           halo_weights;
    std::array<float, 3>         halo_strength_rgb{0.0f, 0.0f, 0.0f}; // Per-channel returned-to-direct ratio
    bool                         has_halo_strength_rgb = false;
    float                        grain_rms_48um = 0.0f;
    float                        grain_clump_radius_mm = 0.004f;
    float                        grain_mottle_share = 0.0f;
    float                        grain_mottle_radius_ratio = 4.0f;
    float                        grain_luma_corr_share = 0.60f;
    std::array<float, 3>         grain_layer_weights{1.0f, 1.0f, 1.0f};
    GrainDensityLaw              grain_density_law = GrainDensityLaw::DyeCloud;
    float                        grain_fog_density = 0.03f;
    std::array<std::array<float, 6>, 3> grain_density_profile{{
        {20.0f, 0.3373f, 0.2629f, 0.8187f, 1.1811f, 0.3212f},
        {20.0f, 0.3583f, 0.3183f, 1.6514f, 1.4856f, 0.3631f},
        {20.0f, 0.1069f, 0.5457f, 4.2644f, 1.3800f, 0.3446f},
    }};
    float                        grain_reversal_exponent = 1.1f;
    float                        grain_reversal_shoulder = 3.0f;
    float                        crystal_radius_span = 6.0f;
    std::array<float, 4>         crystal_sublayer_shares{0.25f, 0.25f, 0.25f, 0.25f};
    float                        crystal_coating_scale = 1.0f;
    float                        default_gauge_mm_w = 36.0f;
    float                        default_gauge_mm_h = 24.0f;

    // Granularity anchor net density (1.0 above base for negative/silver; gross 1.0 -> net ~1.0 - dMin for reversal).
    float granularityAnchorNetDensity(int channel) const noexcept;
    // Physical sigma(D) / sigma(D_anchor) modulation ratio for record `channel` at net density `net_d`.
    float evaluateGranularityModulation(int channel, float net_d) const noexcept;
};

struct ResolvedPaperComponent {
    std::string                   name;
    std::vector<Spectrum81>       spectral_sensitivities; // 3 for RA-4 color, 1 for B&W VC component
    std::vector<SampledCurve1D>   curves;                 // Analytical net density curves
};

struct ResolvedReflectionPaper {
    std::string                        id;
    std::string                        display_name;
    bool                               is_monochrome = false;
    bool                               curves_are_status_a = false; // True => curves are net Status A; unmix in 3D inside PrintToXYZLUT!
    Spectrum81                         substrate_reflectance{};
    std::array<Spectrum81, 3>          unit_dyes{}; // [C, M, Y] or [Silver, 0, 0]
    std::vector<ResolvedPaperComponent> components; // 1 for color/graded, 2+ for B&W VC split-grade!
    float                              paper_mtf_sigma_mm = 0.0f;
};

struct ResolvedTransmissionPrint {
    std::string                   id;
    std::string                   display_name;
    bool                          is_intermediate = false;
    bool                          curves_are_status_a = false; // True => curves are net Status A; unmix in 3D inside PrintToXYZLUT!
    std::shared_ptr<FilmMaterial> material;
    std::array<Spectrum81, 3>     spectral_sensitivities{};
    std::array<SampledCurve1D, 3> hd_curves{};
    std::array<float, 3>          timing_offset_logh{0.0f, 0.0f, 0.0f};
    std::array<float, 3>          nominal_lad_status_a{0.0f, 0.0f, 0.0f};
    bool                          has_lad_aim = false;
};

// Evaluate any FlatBuffers SpectralCurve union onto the canonical 81-band (380..780 nm, 5 nm) grid
Spectrum81 evaluateSpectralCurve(const SpectralCurve* curve) noexcept;

// Zero-copy verified view over an mmap'd or memory-backed .ffpack binary buffer
class AssetPackView {
public:
    // Verifies FlatBuffers magic identifier ("FFPK"), bounds, and schema version before exposing pointers.
    static std::optional<AssetPackView> mountBuffer(std::span<const uint8_t> bytes) noexcept;
    static std::optional<AssetPackView> loadFile(const std::string& path);

    const AssetPack* root() const noexcept { return root_; }
    uint32_t schemaVersion() const noexcept { return root_ ? root_->schema_version() : 0u; }

    std::vector<std::string> listFilmStockIds() const;
    std::vector<std::string> listReflectionPaperIds() const;
    std::vector<std::string> listTransmissionPrintIds() const;

    std::optional<ResolvedFilmStock>       resolveFilmStock(std::string_view id,
                                                            float push_pull_stops = 0.0f,
                                                            bool preserve_status_a_positive = false) const;
    std::optional<ResolvedReflectionPaper> resolveReflectionPaper(std::string_view id) const;
    std::optional<ResolvedTransmissionPrint> resolveTransmissionPrint(std::string_view id) const;

private:
    const AssetPack* root_ = nullptr;
    std::shared_ptr<std::vector<uint8_t>> owned_storage_; // Populated only for loadFile(); empty for zero-copy mmap
};

} // namespace film::assets
