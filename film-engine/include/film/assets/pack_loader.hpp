#pragma once
// Zero-copy FlatBuffers .ffpack loader, verifier, and resolved physical stock/paper/print structs.

#include "film/assets/film_assets_generated.h"
#include "film/assets/spectral.hpp"
#include "film/core/types.hpp"

#include <array>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <unordered_map>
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

struct ResolvedDonorLayer {
    std::string          name;
    Spectrum81           spectral_sensitivity{};
    std::array<float, 3> inhibition{0.0f, 0.0f, 0.0f}; // [toR, toG, toB] in log-exposure units
    float                release_kappa = 1.0f;
    float                release_gamma = 1.0f;
    SampledCurve1D       activation_curve; // Normalized formation activation a(logH) in [0, 1]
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
    float                        adjacency_strength  = 0.0f; // Intra-layer Eberhard/Mackie chemical adjacency strength
    std::vector<ResolvedDonorLayer> donor_layers;            // Up to 3 spectral color-correction donor layers (MCCL / 4th layer)
    std::array<float, 3>         mtf_sigma_mm{};
    // Two-scale emulsion MTF: share * G(mtf_sigma_mm) + (1 - share) * G(mtf_secondary_sigma_mm).
    std::array<float, 3>         mtf_secondary_sigma_mm{};
    std::array<float, 3>         mtf_primary_share{1.0f, 1.0f, 1.0f};
    // Frieser two-tier emulsion turbidity / irradiation skirt (pure emulsion light scatter, R > G > B by depth).
    std::array<float, 3>         turb_near_sigma_mm{};
    std::array<float, 3>         turb_wide_sigma_mm{};
    std::array<float, 3>         turb_near_share{0.65f, 0.65f, 0.65f};
    std::array<float, 3>         turb_strength_rgb{0.0f, 0.0f, 0.0f};
    std::vector<float>           halo_components_mm;
    std::vector<float>           halo_weights;
    std::array<float, 3>         halo_strength_rgb{0.0f, 0.0f, 0.0f}; // Per-channel returned-to-direct ratio
    bool                         has_halo_strength_rgb = false;
    std::array<float, 9>         halo_return_matrix_3x3{
        1.0f, 0.0f, 0.0f,
        0.0f, 1.0f, 0.0f,
        0.0f, 0.0f, 1.0f
    };
    bool                         has_halo_return_matrix = false;
    // Physical base support & optical stack properties for the multi-layer halation solver.
    float                        base_thickness_um     = 130.0f;
    float                        base_refractive_index = 1.49f;
    float                        base_haze_sigma_mm    = 0.002f;
    bool                         has_backing_absorber  = false;
    Spectrum81                   backing_absorber_od{};
    std::array<float, 3>         emulsion_depths_um{14.0f, 8.0f, 3.0f};
    uint8_t                      backing_kind          = 0u; // film::physics::BackingKind
    bool                         has_halo_stack_params = false;
    std::array<float, 14>        halo_stack_params{};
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
    GranularityReadBasis         granularity_read_basis = GranularityReadBasis::Auto;
    std::array<float, 3>         granularity_anchor_net_d{1.0f, 1.0f, 1.0f};
    float                        granularity_target_vis_d = 1.0f;
    float                        default_gauge_mm_w = 36.0f;
    float                        default_gauge_mm_h = 24.0f;
    // 0 for a stock from the mounted pack; for a stock registered at run time, the registry
    // revision of the definition this record was resolved from.
    uint64_t                     runtime_revision = 0;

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
    bool                               curves_exclude_base = false; // True => curves are dye amounts above a measured sheet's own base; set up on clean white under D50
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
    bool                          curves_exclude_base = false; // True => curves are dye amounts above the sheet's own base
    std::shared_ptr<FilmMaterial> material;
    std::array<Spectrum81, 3>     spectral_sensitivities{};
    std::array<SampledCurve1D, 3> hd_curves{};
    std::array<float, 3>          timing_offset_logh{0.0f, 0.0f, 0.0f};
    std::array<float, 3>          nominal_lad_status_a{0.0f, 0.0f, 0.0f};
    bool                          has_lad_aim = false;
};

// Evaluate any FlatBuffers SpectralCurve union onto the canonical 81-band (380..780 nm, 5 nm) grid
Spectrum81 evaluateSpectralCurve(const SpectralCurve* curve) noexcept;

// Film stocks registered at run time from stock JSON documents (see stock_json_import.hpp).
// One registry is shared by every copy of the AssetPackView it is attached to, so a stock added
// through any copy resolves through all of them. All members are safe to call from any thread.
//
// Each stock is held as an immutable, validated single-stock AssetPack. Replacing or removing a
// stock never disturbs a resolve already in progress: that resolve keeps its own reference.
class RuntimeStockRegistry {
public:
    struct Entry {
        std::string          id;
        std::vector<uint8_t> pack_bytes;   // Verified single-stock AssetPack buffer
        const AssetPack*     root = nullptr; // Points into pack_bytes
        uint64_t             revision = 0; // Hash of pack_bytes; never 0
    };

    std::shared_ptr<const Entry> find(std::string_view id) const;
    std::vector<std::string>     ids() const;

    // Advances whenever a registered stock's definition changes or a stock is removed. Sessions
    // compare it against the value they last saw to know their stock-derived caches are stale.
    uint64_t generation() const noexcept { return generation_.load(std::memory_order_acquire); }

private:
    friend class AssetPackView;

    mutable std::mutex                                             mtx_;
    std::unordered_map<std::string, std::shared_ptr<const Entry>>  entries_;
    std::atomic<uint64_t>                                          generation_{0};
};

struct RuntimeStockAddResult {
    bool                     ok = false;
    bool                     id_conflict = false; // Refused because of the id (taken, reserved or malformed), not the document
    bool                     replaced = false;  // An earlier definition under this id was superseded
    bool                     unchanged = false; // The id already held exactly this definition
    std::string              stock_id;
    std::string              error;             // Reason when ok == false
    std::vector<std::string> warnings;          // Accepted, but something was ignored or defaulted
    std::vector<std::string> ignored_fields;    // See StockJsonImportResult::ignored_fields
};

// Zero-copy verified view over an mmap'd or memory-backed .ffpack binary buffer
class AssetPackView {
public:
    // Verifies FlatBuffers magic identifier ("FFPK"), bounds, and schema version before exposing pointers.
    // When the buffer is rejected and `out_reason` is given, it receives a short explanation.
    static std::optional<AssetPackView> mountBuffer(std::span<const uint8_t> bytes,
                                                    std::string* out_reason = nullptr) noexcept;
    static std::optional<AssetPackView> loadFile(const std::string& path);

    const AssetPack* root() const noexcept { return root_; }
    uint32_t schemaVersion() const noexcept { return root_ ? root_->schema_version() : 0u; }

    std::vector<std::string> listFilmStockIds() const;
    std::vector<std::string> listReflectionPaperIds() const;
    std::vector<std::string> listTransmissionPrintIds() const;

    std::optional<ResolvedFilmStock>       resolveFilmStock(std::string_view id,
                                                            float push_pull_stops = 0.0f) const;
    std::optional<ResolvedReflectionPaper> resolveReflectionPaper(std::string_view id) const;
    std::optional<ResolvedTransmissionPrint> resolveTransmissionPrint(std::string_view id) const;

    // ---- Run-time film stocks ------------------------------------------------------------------
    // resolveFilmStock() looks in the mounted pack first and then in the run-time registry, so a
    // registered stock is used exactly like a pack stock. A run-time stock can never stand in for
    // a pack stock: registering an id the pack already defines is refused.
    //
    // These members are const because they act on the shared registry, not on the pack bytes.

    // Imports one film stock JSON document and registers it under its own id, or under
    // `id_override` when that is not empty. An id that is already registered is an error unless
    // `replace_existing` is set, in which case the new definition supersedes the old one.
    RuntimeStockAddResult addFilmStockJson(std::string_view json_utf8,
                                           std::string_view id_override = {},
                                           bool replace_existing = false) const;
    // Returns false when `id` is not a registered run-time stock (pack stocks cannot be removed).
    bool removeFilmStock(std::string_view id) const;
    bool isRuntimeFilmStock(std::string_view id) const;
    std::vector<std::string> listRuntimeFilmStockIds() const;
    // Identifies the definition currently registered under `id`: 0 for a pack stock or an unknown
    // id, otherwise a value that changes whenever the registered definition changes.
    uint64_t filmStockRevision(std::string_view id) const;
    uint64_t runtimeStockGeneration() const noexcept;

    // Makes this view (and copies made from it afterwards) use `registry` instead of its own.
    void attachRuntimeStocks(std::shared_ptr<RuntimeStockRegistry> registry) noexcept;
    const std::shared_ptr<RuntimeStockRegistry>& runtimeStocks() const noexcept { return runtime_; }

private:
    const AssetPack* root_ = nullptr;
    std::shared_ptr<std::vector<uint8_t>> owned_storage_; // Populated only for loadFile(); empty for zero-copy mmap
    std::shared_ptr<RuntimeStockRegistry> runtime_;       // Shared by copies of this view
};

} // namespace film::assets
