#pragma once
// §6.2 FilmScanner (All 3 Calibration Tiers) + VirtualForwardScanner Synthetic Round-Trip Harness.
// Emits the EXACT same canonical DevelopedFilm contract as FilmSimulator (tagged UnknownUncalibrated),
// feeding all 4 producer-agnostic output mediums seamlessly!

#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/compute/backend.hpp"
#include "film/core/types.hpp"
#include "film/graph/gpu_params.hpp"
#include "film/graph/render_graph.hpp"

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

namespace film::scanner {

enum class ScannerCalibrationTier : uint8_t {
    Tier1_PhysicallyCalibrated = 1,
    Tier2_GuidedSetup          = 2,
    Tier3_StockAgnostic        = 3,
};

enum class ScannerBacklightKind : uint8_t {
    WhiteLED       = 0, // Phosphor-converted ~5200K dual-peak LED
    RGB_LED        = 1, // Narrowband 630/530/455 nm LED backlight
    Halogen3200K   = 2, // 3200K Planckian tungsten-halogen
    DisplayScreen  = 3, // sRGB/P3 display backlight (tablet/phone lightpad)
    CustomSpectrum = 4,
};

enum class ScannerSensorKind : uint8_t {
    GenericBayerCMOS      = 0, // Typical overlapping camera CMOS CFA sensitivities
    NarrowbandFilmScanner = 1, // Dedicated high-separation RGB scanner filters
    CustomSensitivities   = 2,
};

enum class BaseAnchorMode : uint8_t {
    FilmBorderRebate        = 0, // clear_base_rgb measured on unexposed film rebate (base+mask already divided out)
    ClearBacklight          = 1, // clear_base_rgb measured on empty backlight (subtracts modeled D_base integral density)
    PreCalibratedNetDensity = 2, // input RGBA32Float already carries calibrated analytical net dye densities above base
};

enum class GenericFilmFamily : uint8_t {
    MaskedColorNegative = 0,
    MonochromeSilver    = 1,
    ColorReversalSlide  = 2,
};

struct ScannerConfig {
    ScannerCalibrationTier tier = ScannerCalibrationTier::Tier2_GuidedSetup;
    std::string            target_stock_id; // Required for Tier 1/2; ignored for Tier 3
    GenericFilmFamily      generic_family = GenericFilmFamily::MaskedColorNegative;

    ScannerBacklightKind   backlight_kind = ScannerBacklightKind::WhiteLED;
    ScannerSensorKind      sensor_kind    = ScannerSensorKind::GenericBayerCMOS;
    core::Spectrum81       custom_lamp{};
    std::array<core::Spectrum81, 3> custom_sensor{};

    BaseAnchorMode         anchor_mode = BaseAnchorMode::FilmBorderRebate;
    std::array<float, 3>   flat_field_gain{1.0f, 1.0f, 1.0f};
    std::array<float, 3>   stray_light_rgb{0.0f, 0.0f, 0.0f};
    std::array<float, 3>   clear_base_rgb{1.0f, 1.0f, 1.0f};
    float                  scanner_callier_alpha = 0.0f; // 0 = diffuse backlight, 1 = specular condenser scanner
    float                  color_separation      = 1.0f; // [0..1]: 1.0 = exact unmix, <1.0 bounds dense D>2 noise or blends diagonal!
    float                  gate_width_mm         = 36.0f;
    float                  gate_height_mm        = 24.0f;
    // The whole frame's size in the input's pixels, which the gate spans, where the input is only part of the
    // frame. 0 means the input is the whole frame.
    uint32_t               frame_width_px        = 0u;
    uint32_t               frame_height_px       = 0u;

    // Extended nonlinear signed-lobe & calibrated scan reading controls:
    // Optional exact 3x81 signed effective channel spectral response (camera CMOS + lamp + RAW decoder matrix).
    bool                            use_custom_effective_response = false;
    std::array<core::Spectrum81, 3> custom_effective_response{};

    // Optional explicit 3x3 linear unmix matrix (in caller/Halide density units) when force_linear_unmix is true.
    bool                 use_custom_unmix_matrix = false;
    std::array<float, 9> custom_unmix_matrix{1,0,0, 0,1,0, 0,0,1};
    bool                 force_linear_unmix = false;

    // true: uniform blend [0..1] from diagonal grey-matched to full nonlinear unmix;
    // false: density-adaptive noise regularization only in dense highlights (D > 1.6).
    bool                 uniform_separation_blend = false;
    float                unmix_density_scale = 1.0f;

    // Per-record gains and Halide->Vogel dye peak scale (1,1,1 for native Vogel densities).
    std::array<float, 3> record_gains{1.0f, 1.0f, 1.0f};
    std::array<float, 3> dye_peaks_scale{1.0f, 1.0f, 1.0f};

    // Optional 65-sample curve-based exposure color balance LUT over [0, balance_max_d] (in caller density units).
    bool                                 has_balance_lut = false;
    float                                balance_max_d = 4.0f;
    std::array<std::array<float, 65>, 3> balance_lut{};

    // Optional sample validity bounds (net of stray_light_rgb) for opaque holder vs bare-light classification.
    bool                 use_sample_bounds = false;
    std::array<float, 3> min_sample_rgb{0.0f, 0.0f, 0.0f};
    std::array<float, 3> max_sample_rgb{1e30f, 1e30f, 1e30f};
    float                opaque_density = 4.0f;

    // Density-space scanned negative noise reduction (0 chroma & 0 luma = off, zero GPU cost).
    float                chroma_denoise  = 0.0f;
    float                luma_denoise    = 0.0f;
    float                denoise_detail  = 0.5f; // [0..1] edge & texture protection (default 0.5)
    float                denoise_size    = 0.5f; // [0..1] spatial grain/blotch reach (default 0.5)
};

// Total spatial halo radius (in full-frame pixels) required by active scan denoise passes.
uint32_t scannerDenoiseRadiusPx(uint32_t full_w, uint32_t full_h, const ScannerConfig& cfg, bool is_mono = false) noexcept;

struct PictureAreaRect {
    uint32_t x0 = 0, y0 = 0, x1 = 0, y1 = 0;
};

// Built-in physical backlight & capture sensor spectral presets
core::Spectrum81                scannerBacklightSpectrum(ScannerBacklightKind kind) noexcept;
std::array<core::Spectrum81, 3> scannerSensorSensitivities(ScannerSensorKind kind) noexcept;

// Canonical Tier 3 generic FilmMaterial (when physical film stock is unknown)
std::shared_ptr<core::FilmMaterial> buildGenericFilmMaterial(GenericFilmFamily family) noexcept;

// Whole-frame PictureAreaDetect & StrayLightEstimate helpers on proxy linear scan buffers
PictureAreaRect detectPictureArea(std::span<const float> rgba32f, uint32_t width, uint32_t height,
                                  float border_bright_threshold = 0.92f) noexcept;
std::array<float, 3> estimateStrayLightFromDarkMask(std::span<const float> rgba32f, uint32_t width, uint32_t height,
                                                    PictureAreaRect picture_area) noexcept;

// VirtualForwardScanner: exact 81-band FP64 physical forward scanner model for synthetic round-trip testing
struct VirtualScanSample {
    std::array<float, 3> linear_rgb{0.0f, 0.0f, 0.0f};
    std::array<float, 3> clear_rebate_rgb{1.0f, 1.0f, 1.0f};
    std::array<float, 3> clear_backlight_rgb{1.0f, 1.0f, 1.0f};
};

VirtualScanSample virtualScanFilmPoint(const core::FilmMaterial& true_mat,
                                       const std::array<double, 4>& true_net_d,
                                       const core::Spectrum81& lamp,
                                       const std::array<core::Spectrum81, 3>& sensor,
                                       double scanner_callier_alpha = 0.0,
                                       std::array<double, 3> stray_light_rgb = {0.0, 0.0, 0.0}) noexcept;

struct ScanResult {
    bool                 ok = false;
    double               gpu_ms = 0.0;
    core::DevelopedFilm  developed{}; // Caller owns developed.density_tex (destroy via IGpuDevice)
};

// Precomputed scan unmix & optional denoise dispatch state for zero-alloc LiveScanSession frames.
struct PreparedScanUnmix {
    bool                                     ok = false;
    bool                                     is_mono = false;
    std::shared_ptr<core::FilmMaterial>      material{};
    compute::GpuComputePipelineHandle        pso_unmix{};
    compute::GpuTextureHandle                lut_3d_tex{}; // Cached 33^3 or 1x1x1 dummy LUT (owned by FilmScanner)
    std::vector<float>                       mono_lut_1d;  // 256-sample 1D LUT when is_mono == true
    graph::ScanUnmixColorParamsGPU           color_params{};
    graph::ScanUnmixMonoParamsGPU            mono_params{};
    compute::GpuComputePipelineHandle        pso_denoise{};
    std::vector<graph::ScanDenoiseParamsGPU> denoise_params;
};

class FilmScanner {
public:
    FilmScanner(compute::IGpuDevice& device, const assets::AssetPackView& pack);
    ~FilmScanner();

    FilmScanner(const FilmScanner&) = delete;
    FilmScanner& operator=(const FilmScanner&) = delete;

    bool initPipelines(bool fail_on_archive_miss = false);

    // Resolves material, builds/fetches cached 33^3 unmix LUT, and populates GPU uniform payloads
    // without allocating per-frame textures or submitting GPU work.
    // srgb_input == true sets input_transfer = 1 (sRGB RGBA8Unorm -> linear Rec.2020 on GPU).
    PreparedScanUnmix prepareScanUnmix(uint32_t src_width,
                                       uint32_t src_height,
                                       const ScannerConfig& cfg,
                                       graph::RoiRect roi = {},
                                       bool srgb_input = false);

    // Unmix a linear RGBA32Float physical scan texture on GPU into canonical DevelopedFilm
    // (RGBA16Uint for color, R32Float for mono; ExposureReference::UnknownUncalibrated).
    // Optional `roi` crops the unmixed output cleanly to [roi.x, roi.y, roi.w, roi.h].
    ScanResult scanToDevelopedFilm(compute::GpuTextureHandle scan_linear_tex,
                                   const ScannerConfig& cfg,
                                   graph::RoiRect roi = {});

    // Exact single-point FP64 signed-lobe nonlinear unmix (returns Vogel unit-peak analytical net dye densities).
    static std::array<float, 3> unmixSignedNetDensity(
        const core::FilmMaterial& mat,
        const std::array<core::Spectrum81, 3>& effective_response,
        const std::array<float, 3>& raw_net_d) noexcept;

    // Exact batch FP64 signed-lobe nonlinear unmix (constructs BaseAwareDyeUnmixer once for all points).
    static void unmixSignedNetDensities(
        const core::FilmMaterial& mat,
        const std::array<core::Spectrum81, 3>& effective_response,
        const float* raw_net_d_xyz,
        float* out_analytical_d_xyz,
        uint32_t count) noexcept;

private:
    struct CachedColorUnmix {
        compute::GpuTextureHandle lut_tex{};
        std::array<float, 3>      lut_d_max{3.6f, 3.6f, 3.6f};
        std::array<float, 9>      extrap_mat{1,0,0, 0,1,0, 0,0,1};
        std::array<float, 9>      own_diag_mat{1,0,0, 0,1,0, 0,0,1};
        std::array<float, 3>      base_d_sub{0.0f, 0.0f, 0.0f};
        uint64_t                  last_use = 0;
    };
    // One film's table is 0.6 MB and takes tens of thousands of solves, so a whole list of films keeps its own.
    static constexpr size_t kMaxColorUnmix = 64;

    compute::IGpuDevice&              device_;
    assets::AssetPackView             pack_;
    compute::GpuComputePipelineHandle pso_scan_color_{};
    compute::GpuComputePipelineHandle pso_scan_mono_{};
    compute::GpuComputePipelineHandle pso_denoise_color_{};
    compute::GpuComputePipelineHandle pso_denoise_mono_{};
    std::unordered_map<uint64_t, CachedColorUnmix> color_unmix_cache_;
    uint64_t                          color_unmix_uses_ = 0;
};

} // namespace film::scanner
