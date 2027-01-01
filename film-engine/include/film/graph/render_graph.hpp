#pragma once
// FilmGraph Runtime (Phase 1A):
//   - Content-hashed DevelopedFilm caching (scale + ROI + upstream params)
//   - Dual-scale tiled ROI scheduler (global bounded halation pyramid + <= 1536^2 aproned tiles)
//   - FilmSimulator (MTF + Halation Pyramid + Spatial DIR + Bleach-Bypass Silver + Monotonic Clump/Mottle Grain)
//   - DirectView & DigitalOutput (SDR/HDR) mediums
//   - FilmDisplay (uniform-branched pointwise OutputGrade + optional spatial OutputEffects + format-agnostic Fragment pack)

#include "film/assets/pack_loader.hpp"
#include "film/compute/backend.hpp"
#include "film/compute/transient_pool.hpp"
#include "film/core/types.hpp"
#include "film/grain/emulsion_grain_engine.hpp"
#include "film/graph/light_leak.hpp"
#include "film/graph/spectral_lut_cache.hpp"

#include <array>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace film::graph {

struct RoiRect {
    uint32_t x = 0;
    uint32_t y = 0;
    uint32_t w = 0; // 0 => full width
    uint32_t h = 0; // 0 => full height

    bool empty() const noexcept { return w == 0 || h == 0; }
    bool operator==(const RoiRect& o) const noexcept = default;
};

struct TileRegion {
    uint32_t out_x = 0, out_y = 0, out_w = 0, out_h = 0;       // Output slice in global frame coords
    int32_t  apron_origin_x = 0, apron_origin_y = 0;           // Signed global origin of aproned work buffer
    uint32_t apron_x = 0, apron_y = 0;                         // Offset from work buffer (0,0) to output (0,0)
    uint32_t work_w = 0, work_h = 0;                           // Apron-padded compute work buffer dimensions
};

std::vector<TileRegion> computeTilePlan(uint32_t full_w,
                                        uint32_t full_h,
                                        RoiRect roi = {},
                                        uint32_t max_tile_edge = 1536,
                                        uint32_t apron_px = 32);

struct FilmSimulateParams {
    std::string stock_id;
    float       exposure_ev                 = 0.0f;
    float       push_pull_stops             = 0.0f;
    bool        enable_mtf                  = true;
    bool        enable_halation             = true;
    bool        enable_dir                  = true;
    bool        enable_grain                = true;
    float       bleach_bypass               = 0.0f;  // 0.0 .. 1.0 retained silver on ColorCMY_Silver
    uint32_t    frame_seed                  = 42u;
    float       gate_width_mm               = 0.0f;  // 0 => use stock default_gauge_mm_w
    float       gate_height_mm              = 0.0f;  // 0 => use stock default_gauge_mm_h
    uint32_t    export_width_px             = 0;     // 0 => 1:1 export; > scene_w => preview scale (auto-populates missing_grain_var!)
    bool                 match_working_white_balance = true;
    std::array<float, 3> wb_gains{1.0f, 1.0f, 1.0f}; // Optional linear Rec.2020 scene WB multipliers
    float                grain_scale                 = 1.0f; // [0..2] scales grain_rms_48um
    float                halation_scale              = 1.0f; // [0..100] scales halation return ratio
    float                emulsion_glow_scale         = 1.0f; // [0..2] scales the emulsion turbidity skirt (0 = off)
    float                halation_near_share         = -1.0f; // < 0 => stock default two-lobe split, else [0..0.95]
    float                dir_scale                   = 1.0f; // [0..2] scales DIR matrix off-diagonals
    float                camera_preflash             = 0.0f; // [0..0.25] uniform additive film preflash
    float                hdr_headroom                = 1.0f; // >= 1.0 declared scene headroom
    float                hdr_range                   = 1.0f; // [0..1] fraction of headroom above white kept
    float                hdr_rolloff                 = 0.0f; // [0..2] scene-referred highlight compression
    float                scene_highlights            = 0.0f; // [-1..1] pre-emulsion highlight tone (+/-3 EV smoothstep)
    float                scene_shadows               = 0.0f; // [-1..1] pre-emulsion shadow tone (+/-3 EV smoothstep)
    float                scene_saturation_offset     = 0.0f; // [-1..1] pre-emulsion chroma offset (sat = 1 + offset)
    float                scene_vibrance              = 0.0f; // [-1..1] pre-emulsion selective chroma boost
    float                scene_tone_key              = 0.0f; // Stops pivot for pre-emulsion highlight/shadow masks (0 = mid-grey)
    float                grain_mottle_share_override = -1.0f; // < 0 => stock default, else [0..0.9]
    float                grain_mottle_ratio_override =  0.0f; // <= 0 => stock default, else [1..8]
    float                grain_size_scale            =  1.0f; // scales clump radius / emulsion magnification (default 1.0)
    float                grain_luma_corr_override    = -1.0f; // < 0 => physical emulsion base rho (~0.15) scaled by grain_colour_scale, else [0..0.999]
    float                grain_colour_scale          =  1.0f; // [0..1] chromatic grain independence (1.0 = physical C/M/Y dye clouds, 0.0 = luma-locked)
    std::array<float, 3> grain_layer_weights_scale{1.0f, 1.0f, 1.0f};
    float                grain_softness              =  1.0f; // 0 = raw box aperture, 1 = optical scanner/enlarger PSF
    float                halation_return_ratio       = -1.0f; // < 0 => stock default, else [0..1]
    float                halation_source_colour      =  0.0f; // [0..1] blends G/B halo toward R
    float                halation_haze_mm            =  0.0f; // <= 0 => stock default
    std::array<float, 3> halation_rgb_gain{1.0f, 1.0f, 1.0f};
    float                anti_halation_scale         =  1.0f; // [0..4] anti-halation layer absorption multiplier
    float                base_thickness_scale        =  1.0f; // [0.25..4] support thickness multiplier
    float                pressure_plate_reflectance  =  0.0f; // [0..1] back pressure-plate reflection
    float                base_thickness_um_override     = 0.0f; // <= 0 => stock native base thickness (um)
    float                base_refractive_index_override = 0.0f; // <= 0 => stock native base refractive index
    uint32_t             base_support_mode              = 0u;   // 0=StockNative, 1=ClearRearAH (120/4x5 B&W), 2=GreyBulkBase (35mm B&W)
    float                coupler_self_scale          =  1.0f; // scales diagonal DIR entries
    float                coupler_reach_scale         =  1.0f; // scales off-diagonal DIR entries
    float                coupler_rg_scale            =  1.0f; // scales R<->G DIR entries
    float                coupler_gb_scale            =  1.0f; // scales G<->B DIR entries
    float                chromatic_fringe_amount     =  0.0f; // [0..1] broad DIR transport blend
    float                chromatic_fringe_radius_mm  =  0.0f; // <= 0 => stock default
    std::array<float, 3> curve_logh_shift{0.0f, 0.0f, 0.0f}; // +shift => speed loss (aged/reciprocity)
    std::array<float, 3> curve_fog_d{0.0f, 0.0f, 0.0f};      // +fog => raised base density
    float                print_correction            =  0.0f; // [0..1] balances R/B slope toward G
    // Optional camera aperture gate & enlarger negative carrier (for unexposed film borders / strips).
    // Coordinates are in full-frame input pixels; gate_radius_px < 0 disables gate, carrier_shadow_radius_px < 0 disables carrier.
    std::array<float, 4> gate_rect_px{0.0f, 0.0f, 0.0f, 0.0f}; // left, top, right, bottom
    float                gate_radius_px              = -1.0f;
    float                gate_corner_px              =  0.0f;
    float                gate_tooth_px               =  0.0f; // > 0: a movie camera's aperture plate
    std::array<float, 4> carrier_rect_px{0.0f, 0.0f, 0.0f, 0.0f}; // left, top, right, bottom
    float                carrier_corner_px           =  0.0f;
    float                carrier_shadow_radius_px    = -1.0f;
    float                carrier_filing_depth_px     =  0.0f;
    float                carrier_filing_cell_px      =  1.0f;
    // Optional light leak (light_leak.hpp), resolved by the host; added to the exposure stage's output.
    std::optional<LightLeakParamsGPU> light_leak;
    // The input's left and top pixel on the whole frame, for an input that is only part of it. Places the grain.
    std::array<uint32_t, 2>           frame_origin_px{0u, 0u};
    // Optional RPR3 Tier 1B camera spectral observation (sensor-native direct inversion bypassing 3x3 matrix).
    CameraSensorObservation           camera_sensor{};
    // The filters in front of the lens (lens::lensFilterSpectrum). Applied band by band in the exposure tables.
    LensFilterSpectrum                lens_filter{};
};

enum class OutputMediumKind : uint8_t {
    DirectView    = 0,
    DigitalOutput = 1,
};

struct DirectViewControls {
    float backlight_kelvin        = 0.0f; // <= 0 => CIE D65; > 0 => Planckian blackbody (e.g. 5000K)
    bool  normalize_to_clear_base = true;
    bool  adapt_to_d65            = true;
    bool  adapt_to_midgrey        = false; // True for Digital Reference slides (neutralizes mid-grey, preserves clear-base tint)
    float exposure_gain_ev        = 0.0f;
    float viewing_flare           = 0.0f;
    bool  invert_for_inspection   = false;
    float callier_blend           = 0.0f;
    float    shadow_detail         = 0.0f;
    float    highlight_detail      = 0.0f;
    uint32_t negative_viewing_mode = 0u; // 0 = standard/slide, 1 = lightBox (D65 0.9 peak), 2 = scanner (per-channel clear base)
};

enum class DigitalReferenceStyle : uint32_t {
    Legacy            = 0,
    ReferenceExposure = 1,
    GradedPrint       = 2,
    AutoLevels        = 3,
    CineonLog         = 4,
};

struct DigitalOutputControls {
    float                exposure_ev           = 0.0f;
    std::array<float, 3> cmy_balance_stops{0.0f, 0.0f, 0.0f};
    float                paper_grade           = 1.0f;
    float                highlight_rolloff     = 0.65f; // [0..1] C1 soft-shoulder rolloff
    float                shadow_toe            = 0.15f; // [0..1] smooth shadow toe
    float                black_anchor          = 0.0f;
    float                target_headroom_stops = 0.0f;  // 0.0 = SDR (peak 1.0), >0 = HDR (peak 2^headroom)
    float                callier_blend         = 0.0f;
    bool                 enable_cholesky_gh    = true;  // Adaptive Cholesky 6-pt 3D GH when DevelopedFilm::missing_grain_var.active
    DigitalReferenceStyle style                = DigitalReferenceStyle::Legacy;
    std::array<float, 3> auto_shift_logh{0.0f, 0.0f, 0.0f}; // Populated by Still/Stream sessions or Host for AutoLevels
    bool                 has_external_auto_shift = false;   // True => host supplied metered AutoLevels shift (skip density solver)
    float                base_read             = 0.0f;      // >0 => stock green baseRead (d(0)-dMin) matching DigitalReferenceReceiver
    std::array<float, 3> receiver_bands_nm{0.0f, 0.0f, 0.0f}; // Optional custom Digital Reference ReceiverBands peaks (nm; 0 = paper default)
    float                shadow_detail         = 0.0f;
    float                highlight_detail      = 0.0f;
    float                cineon_mtf_sigma_mm   = -1.0f;     // CineonLog only: < 0 = default 0.003 mm scanner MTF, 0 = disabled (non-Cineon always 0)

    // Optional Stage 1 Lab-Grade Digital Reference v2 tone payload (populated by Still/StreamSession)
    bool                 lab_tone_active          = false;
    uint32_t             lab_tone_flags           = 0u;
    std::array<float, 4> lab_tone_anchors{0.0f, 1.0f, 0.0f, 0.0f};
    std::array<float, 4> lab_tone_hi_curve{0.20f, 0.50f, 4.2f, 0.18f};
    std::array<float, 4> lab_tone_sh_curve{0.0f, 0.50f, 1.0f, -0.50f};
    std::array<float, 4> lab_tone_sh_guard{-0.55f, 0.0f, 0.0f, 0.0f};
    float                lab_k_per_stop           = 0.18f;
    float                lab_color_finish_str     = 1.0f;
};

struct OutputGradeControls {
    bool                 enable       = false;
    float                exposure_ev  = 0.0f;
    float                contrast     = 0.0f;
    float                highlights   = 0.0f;
    float                shadows      = 0.0f;
    float                whites       = 0.0f;
    float                blacks       = 0.0f;
    float                temperature  = 0.0f;
    float                tint         = 0.0f;
    float                saturation   = 0.0f;
    float                vibrance     = 0.0f;
    std::array<float, 3> lift_rgb{0.0f, 0.0f, 0.0f};
    std::array<float, 3> gamma_rgb{0.0f, 0.0f, 0.0f};
    std::array<float, 3> gain_rgb{0.0f, 0.0f, 0.0f};
    // Optional 5-point Tone Curve (Y values at perceptual X = 0.25, 0.50, 0.75; strength 0 = off)
    std::array<float, 3> tone_curve_knots{0.25f, 0.50f, 0.75f};
    float                tone_curve_strength = 0.0f;
    // Optional 3x3 Color Mixer matrix in linear Rec.2020
    bool                 enable_color_mixer = false;
    std::array<float, 9> color_mixer_3x3{1.0f, 0.0f, 0.0f,
                                         0.0f, 1.0f, 0.0f,
                                         0.0f, 0.0f, 1.0f};
    uint32_t             grade_mode = 0u; // 0 = legacy 3-way, 1 = ColorGrade linear, 2 = ColorGrade encoded
    // Optional Scanned-Negative PrintFinish in linear Display P3 strictly before OutputGrade
    bool                 enable_print_finish     = false;
    std::array<float, 3> print_finish_gains{1.0f, 1.0f, 1.0f};
    float                print_finish_highlights = 0.0f;
    float                print_finish_shadows    = 0.0f;
    float                print_finish_saturation = 1.0f;
    float                print_finish_vibrance   = 0.0f;
};

struct OutputEffectsControls {
    float sharpen_amount    = 0.0f;
    float sharpen_sigma_px  = 1.2f;
    float clarity_amount    = 0.0f;
    float vignette_amount   = 0.0f; // Stops (< 0 darkens corners)
    float vignette_midpoint = 0.5f;
    float vignette_feather  = 0.5f;

    bool isActive() const noexcept {
        return std::abs(sharpen_amount) > 1e-5f ||
               std::abs(clarity_amount) > 1e-5f ||
               std::abs(vignette_amount) > 1e-5f;
    }
};

enum class DisplayGamut : uint32_t {
    SRGB      = 0,
    DisplayP3 = 1,
    Rec2020   = 2,
};

enum class DisplayTransfer : uint32_t {
    SRGB     = 0,
    Linear   = 1,
    Gamma22  = 2,
    PQ       = 3,
    HLG      = 4,
};

enum class DisplayDeliveryIntent : uint32_t {
    Legacy     = 0,
    SDRBounded = 1,
    HDR        = 2,
};

enum class DisplayLimitGamut : uint32_t {
    MatchContainer = 0,
    SRGB           = 1,
    DisplayP3      = 2,
    Rec2020        = 3,
};

struct DisplayControls {
    DisplayGamut          gamut           = DisplayGamut::SRGB;
    DisplayTransfer       transfer        = DisplayTransfer::SRGB;
    uint32_t              dither_bits     = 0; // 0 = off (deterministic tests), 8 or 10 for display
    float                 white_scale     = 1.0f;
    float                 shoulder_knee   = 0.0f; // >0 and <1 => legacy rational SDR shoulder (intent == Legacy)
    DisplayDeliveryIntent delivery_intent = DisplayDeliveryIntent::Legacy;
    DisplayLimitGamut     limit_gamut     = DisplayLimitGamut::MatchContainer;
    uint32_t              delivery_flags  = 7u;   // bit0=hull_compress, bit1=oklab_ceiling, bit2=black_floor
    float                 ceiling_knee_l  = 0.965f;
    float                 ceiling_max_l   = 0.995f;
    float                 black_floor_l   = 0.126f;
    float                 gamut_knee_frac = 0.80f;
    float                 code_lo         = 0.0020f; // Inner 8-bit SDR/JPEG linear survival lower bound
    float                 code_hi         = 0.990f;  // Inner 8-bit SDR/JPEG linear survival upper bound
    float                 medium_white_a  = 0.0f;    // Oklab 'a' of active paper/medium white
    float                 medium_white_b  = 0.0f;    // Oklab 'b' of active paper/medium white
    float                 hdr_headroom_stops   = 0.0f;  // > 0 enables Print HDR (peak W = 2^stops); 0 = SDR/passthrough
    float                 hdr_shoulder         = 0.5f;  // [0..1] per-channel filmic HDR shoulder knee/softness
    float                 hdr_specular_expand  = 0.0f;  // [-1..+2 EV] highlight & halation lift into HDR
    float                 hdr_highlight_chroma = 0.65f; // [0..1] highlight dye chroma retention vs medium white
};

struct HdrHistogramResult {
    static constexpr uint32_t kExtendedBins = 384u; // 256 SDR [0..1] + 128 HDR (+0..+4+ EV @ 32/stop)
    static constexpr uint32_t kStandardBins = 256u;
    bool ok = false;
    std::array<uint32_t, kExtendedBins> red{};
    std::array<uint32_t, kExtendedBins> green{};
    std::array<uint32_t, kExtendedBins> blue{};
    std::array<uint32_t, kExtendedBins> luma{};
    std::array<uint32_t, kStandardBins> chroma_cb{};
    std::array<uint32_t, kStandardBins> chroma_cr{};
    std::array<uint32_t, kStandardBins> oklab_l{};
    std::array<uint32_t, kStandardBins> oklab_a{};
    std::array<uint32_t, kStandardBins> oklab_b{};
    uint32_t valid_pixel_count = 0u;
    std::array<uint32_t, 3> shadow_clip_rgb{};
    std::array<uint32_t, 3> sdr_clip_rgb{};
    std::array<uint32_t, 3> hdr_target_clip_rgb{};
    std::array<uint32_t, 3> display_clip_rgb{};
    uint32_t hdr_pixel_count = 0u;
    float    max_peak_linear = 0.0f;
    double   gpu_ms          = 0.0;
};

struct HdrPreviewCompositeControls {
    uint32_t overlay_flags          = 0u;    // bit0=HDR zones, bit1=shadow clip, bit2=highlight/HDR clip
    bool     preview_sdr            = false; // Soft-proof exact SDR companion rendition (weight = 0)
    bool     encode_srgb            = false; // Encode output with sRGB transfer (for SDR surfaces)
    bool     is_hdr_mode            = true;  // False => SDR-only image (still supports shadow/highlight clip overlays)
    float    target_headroom_stops  = 3.0f;  // Photo target headroom in EV
    float    display_headroom_stops = 0.0f;  // Active monitor live EDR headroom in EV
    float    sdr_trim_ev            = 0.0f;  // [-1..+1 EV] SDR companion exposure trim
    float    sdr_rolloff            = 0.5f;  // [0..1] SDR companion highlight roll-off
};

inline DisplayGamut resolveEffectiveLimitGamut(const DisplayControls& d) noexcept {
    switch (d.limit_gamut) {
        case DisplayLimitGamut::SRGB:      return DisplayGamut::SRGB;
        case DisplayLimitGamut::DisplayP3: return DisplayGamut::DisplayP3;
        case DisplayLimitGamut::Rec2020:   return DisplayGamut::Rec2020;
        case DisplayLimitGamut::MatchContainer:
        default:                           return d.gamut;
    }
}

inline bool isSDRBoundedDeliveryActive(const DisplayControls& d) noexcept {
    return d.delivery_intent == DisplayDeliveryIntent::SDRBounded &&
           d.transfer != DisplayTransfer::PQ &&
           d.transfer != DisplayTransfer::HLG;
}

struct RenderRequest {
    compute::GpuTextureHandle scene_tex;           // Linear Rec.2020 RGBA32Float or RGBA16Float
    uint64_t                  scene_content_hash = 0;
    RoiRect                   roi{};               // Optional viewport / tile ROI (empty = full frame)

    FilmSimulateParams        simulate;
    OutputMediumKind          medium = OutputMediumKind::DirectView;
    DirectViewControls        direct_view;
    DigitalOutputControls     digital_output;
    OutputGradeControls       output_grade;
    OutputEffectsControls     output_effects;
    DisplayControls           display;

    compute::GpuTextureHandle target_tex;          // RenderTarget (RGBA8Unorm / BGRA8Unorm / RGB10A2Unorm / RGBA16Float)
};

struct RenderResult {
    bool                 ok                  = false;
    bool                 developed_cache_hit = false;
    bool                 used_fused_delivery = false;
    double               develop_gpu_ms      = 0.0;
    double               deliver_gpu_ms      = 0.0;
    uint64_t             peak_vram_bytes     = 0;
    core::DevelopedFilm  developed{};
};

class FilmEngineRuntime {
public:
    FilmEngineRuntime(compute::IGpuDevice& device,
                      const assets::AssetPackView& pack,
                      size_t lut_cache_entries = 16,
                      uint64_t transient_pool_budget_bytes = 96ull * 1024 * 1024);
    ~FilmEngineRuntime();

    FilmEngineRuntime(const FilmEngineRuntime&) = delete;
    FilmEngineRuntime& operator=(const FilmEngineRuntime&) = delete;

    // Prewarm compute + fragment pipelines for target formats (respects binary archive & fail_on_archive_miss)
    bool prewarmPipelines(bool fail_on_archive_miss = false);

    // Execute full DAG (with DevelopedFilm scale+ROI caching and automatic Fused vs OutputEffects routing)
    RenderResult renderStill(const RenderRequest& req);

    // Execute dual-scale tiled render over an arbitrary scene (global bounded halation pyramid built once,
    // then tiles <= max_tile_edge^2 processed via TransientTexturePool with 0-code seams).
    // Invokes `on_tile(tile, tile_target_tex)` after each tile renders so caller can read back or stitch.
    bool renderTiled(const RenderRequest& base_req,
                     uint32_t max_tile_edge,
                     const std::function<void(const TileRegion&, compute::GpuTextureHandle, const core::DevelopedFilm&)>& on_tile,
                     uint64_t* out_peak_vram_bytes = nullptr);

    // Execute FilmSimulator into a caller-owned canonical DevelopedFilm (tiling automatically when > 1280 px
    // to stay strictly within the 256 MB peak VRAM budget!). Caller owns result.developed.density_tex.
    RenderResult developToOwnedFilm(const RenderRequest& req);

    // Producer-agnostic downstream delivery (DirectView or DigitalOutput + OutputGrade + OutputEffects + Display)
    // operating on ANY canonical DevelopedFilm (from FilmSimulator, FilmScanner, FilmLens, or Optical Intermediate).
    bool deliverDevelopedFilm(const core::DevelopedFilm& dev,
                              const RenderRequest& req,
                              uint32_t full_w,
                              uint32_t full_h,
                              uint32_t roi_x,
                              uint32_t roi_y,
                              compute::GpuTextureHandle target_tex,
                              bool& out_used_fused,
                              double& out_gpu_ms,
                              uint32_t dev_apron_x = 0,
                              uint32_t dev_apron_y = 0);

    // Final Stage 2 display pack pass from linear Rec.2020 texture (used after linear FilmFinishing)
    bool packDisplayLinear(compute::GpuTextureHandle linear_rec2020_in,
                           const DisplayControls& display,
                           compute::GpuTextureHandle target_out,
                           uint32_t roi_x = 0,
                           uint32_t roi_y = 0,
                           double* out_gpu_ms = nullptr);

    // GPU Lightroom-style extended-linear SDR+HDR 384-bin histogram + Chroma/OKLab + clipping counts
    HdrHistogramResult computeHdrHistogram(compute::GpuTextureHandle linear_in,
                                           DisplayGamut gamut,
                                           float target_headroom_stops,
                                           float display_headroom_stops,
                                           bool is_hdr,
                                           uint32_t max_sample_edge = 512u);

    // GPU ISO 21496-1 adaptive preview composite + Lightroom HDR Zone & Clipping Overlays
    bool compositeHdrPreview(compute::GpuTextureHandle hdr_linear_in,
                             compute::GpuTextureHandle sdr_linear_in,
                             const HdrPreviewCompositeControls& ctrl,
                             compute::GpuTextureHandle out_rgba16f,
                             double* out_gpu_ms = nullptr);

    void clearDevelopedCache();
    SpectralLUTCache& lutCache() noexcept { return lut_cache_; }
    grain::EmulsionGrainEngine& grainEngine() noexcept { return grain_engine_; }
    compute::TransientTexturePool& transientPool() noexcept { return pool_; }
    LightLeakStage& lightLeak() noexcept { return light_leak_; }
    LutCacheStats lutCacheStats() const noexcept { return lut_cache_.stats(); }
    uint64_t transientPoolAllocations() const noexcept { return pool_.totalAllocations(); }
    uint64_t transientPoolHits() const noexcept { return pool_.cacheHits(); }

    // Prepare or fetch cached physical micro-emulsion 3D pitch grain atlas for (stock, sim, full_w, full_h).
    std::optional<grain::PitchGrainAtlas> prepareEmulsionPitchAtlas(const assets::ResolvedFilmStock& stock,
                                                                    const FilmSimulateParams& sim,
                                                                    uint32_t full_w,
                                                                    uint32_t full_h);

    // Lightweight 1x1x1 dummy atlas for grain-disabled DevelopFinalizeEmulsion dispatches.
    std::optional<grain::PitchGrainAtlas> dummyEmulsionPitchAtlas() { return grain_engine_.dummyPitchAtlas(); }

    // Compute exact missing sub-pixel grain density variance for preview-vs-export Cholesky GH parity
    // (reads exact calibrated PitchGrainAtlas::sigma_full at export vs preview pitch).
    core::MissingGrainVarianceTable computeMissingGrainVarianceForRuntime(const assets::ResolvedFilmStock& stock,
                                                                          const FilmSimulateParams& sim,
                                                                          uint32_t full_w,
                                                                          uint32_t full_h);

private:
    struct CachedDeveloped {
        uint64_t                  key = 0;
        compute::GpuTextureHandle tex{};
        core::DevelopedFilm       film{};
        assets::ResolvedFilmStock stock{};
    };

    compute::GpuRenderPipelineHandle getOrCreateRenderPipeline(const std::string& fs_stem,
                                                               const std::string& fs_entry,
                                                               compute::PixelFormat fmt,
                                                               bool fail_on_archive_miss = false);

    // Build bounded global halation pyramid (max 1024 px base via strided box-expose; <= 14 MB even at 120 MP!)
    compute::TransientTexturePool::Lease buildGlobalHalationPyramid(const assets::ResolvedFilmStock& stock,
                                                                    const FilmSimulateParams& sim,
                                                                    compute::GpuTextureHandle scene_tex,
                                                                    compute::GpuTextureHandle exp_lut,
                                                                    double& accum_gpu_ms);

    // Execute FilmSimulator for a single ROI/tile using a prebuilt global halation pyramid
    bool simulateRegion(const assets::ResolvedFilmStock& stock,
                        const FilmSimulateParams& sim,
                        compute::GpuTextureHandle scene_tex,
                        compute::GpuTextureHandle exp_lut,
                        compute::GpuTextureHandle global_halo_tex,
                        const TileRegion& tile,
                        uint32_t full_w,
                        uint32_t full_h,
                        compute::GpuTextureHandle out_developed_tex,
                        double& out_gpu_ms,
                        uint32_t dst_offset_x = 0,
                        uint32_t dst_offset_y = 0,
                        uint32_t scratch_w = 0,
                        uint32_t scratch_h = 0);

    // Execute downstream OutputMedium + OutputGrade + optional aproned OutputEffects + FilmDisplay
    bool deliverRegion(const core::DevelopedFilm& dev,
                       const RenderRequest& req,
                       uint32_t full_w,
                       uint32_t full_h,
                       uint32_t roi_x,
                       uint32_t roi_y,
                       compute::GpuTextureHandle target_tex,
                       bool& out_used_fused,
                       double& out_gpu_ms,
                       uint32_t dev_apron_x = 0,
                       uint32_t dev_apron_y = 0);

    compute::IGpuDevice&          device_;
    assets::AssetPackView         pack_;
    compute::TransientTexturePool pool_;
    SpectralLUTCache              lut_cache_;
    grain::EmulsionGrainEngine    grain_engine_;
    LightLeakStage                light_leak_;

    compute::GpuComputePipelineHandle pso_upstream_expose_{};
    compute::GpuComputePipelineHandle pso_downsample_{};
    compute::GpuComputePipelineHandle pso_blur_{};
    compute::GpuComputePipelineHandle pso_blur_h16_{};
    compute::GpuComputePipelineHandle pso_blur_v16_{};
    compute::GpuComputePipelineHandle pso_blur_v16_mix_{};
    compute::GpuComputePipelineHandle pso_halation_ring_{};
    compute::GpuComputePipelineHandle pso_scatter_combine_{};
    compute::GpuComputePipelineHandle pso_medium_mtf_u16_{};
    compute::GpuComputePipelineHandle pso_medium_mtf_mono_{};
    compute::GpuComputePipelineHandle pso_dev_pre_dir_{};
    compute::GpuComputePipelineHandle pso_dev_emulsion_u16_{};
    compute::GpuComputePipelineHandle pso_dev_emulsion_mono_{};
    compute::GpuComputePipelineHandle pso_dv_linear_{};
    compute::GpuComputePipelineHandle pso_dv_mono_linear_{};
    compute::GpuComputePipelineHandle pso_dig_linear_{};
    compute::GpuComputePipelineHandle pso_dig_mono_linear_{};
    compute::GpuComputePipelineHandle pso_effects_{};
    compute::GpuComputePipelineHandle pso_hdr_histogram_{};
    compute::GpuComputePipelineHandle pso_hdr_composite_{};

    compute::GpuSamplerHandle                                      linear_clamp_sampler_{};
    std::unordered_map<uint64_t, compute::GpuRenderPipelineHandle> render_psos_;
    CachedDeveloped cached_dev_{};
};

} // namespace film::graph
