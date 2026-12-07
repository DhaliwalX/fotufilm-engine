#pragma once
// §6.2 FilmScanner (All 3 Calibration Tiers) + VirtualForwardScanner Synthetic Round-Trip Harness.
// Emits the EXACT same canonical DevelopedFilm contract as FilmSimulator (tagged UnknownUncalibrated),
// feeding all 4 producer-agnostic output mediums seamlessly!

#include "film/assets/pack_loader.hpp"
#include "film/assets/spectral.hpp"
#include "film/compute/backend.hpp"
#include "film/core/types.hpp"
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
    float                  color_separation      = 1.0f; // [0..1]: 1.0 = exact unmix, <1.0 bounds dense D>2 noise!
    float                  gate_width_mm         = 36.0f;
    float                  gate_height_mm        = 24.0f;
};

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

class FilmScanner {
public:
    FilmScanner(compute::IGpuDevice& device, const assets::AssetPackView& pack);
    ~FilmScanner();

    FilmScanner(const FilmScanner&) = delete;
    FilmScanner& operator=(const FilmScanner&) = delete;

    bool initPipelines(bool fail_on_archive_miss = false);

    // Unmix a linear RGBA32Float physical scan texture on GPU into canonical DevelopedFilm
    // (RGBA16Uint for color, R32Float for mono; ExposureReference::UnknownUncalibrated).
    // Optional `roi` crops the unmixed output cleanly to [roi.x, roi.y, roi.w, roi.h].
    ScanResult scanToDevelopedFilm(compute::GpuTextureHandle scan_linear_tex,
                                   const ScannerConfig& cfg,
                                   graph::RoiRect roi = {});

private:
    struct CachedColorUnmix {
        compute::GpuTextureHandle lut_tex{};
        std::array<float, 3>      lut_d_max{3.5f, 3.5f, 3.5f};
        std::array<float, 9>      unmix_mat{1,0,0, 0,1,0, 0,0,1};
        std::array<float, 3>      base_d_sub{0.0f, 0.0f, 0.0f};
        std::array<float, 3>      inv_callier_q{1.0f, 1.0f, 1.0f};
    };

    compute::IGpuDevice&              device_;
    assets::AssetPackView             pack_;
    compute::GpuComputePipelineHandle pso_scan_color_{};
    compute::GpuComputePipelineHandle pso_scan_mono_{};
    std::unordered_map<uint64_t, CachedColorUnmix> color_unmix_cache_;
};

} // namespace film::scanner
