#pragma once
// Phase 2 Optical Print Mediums & GPU FilmStats Reducer:
//   - GPU Proxy FilmStats Reducer (RGBA16Uint color & R32Float mono -> 4x256 density histograms)
//   - TransmissionPrint (Fast Fused Colorimetric w/ Cholesky 6-pt GH, Full Spatial Release Print,
//     and Multi-Generation Optical Intermediate Loop Neg -> IP -> IN -> Release Print)
//   - ReflectionPaper (Fast Fused Color RA-4 + Multi-Pass Split-Grade VC B&W with linear exposure sum & Callier)
// Strictly producer-agnostic: consumes ANY canonical DevelopedFilm (from FilmSimulator, FilmScanner, or Intermediate).

#include "film/assets/pack_loader.hpp"
#include "film/compute/backend.hpp"
#include "film/compute/transient_pool.hpp"
#include "film/core/stats_and_solvers.hpp"
#include "film/core/types.hpp"
#include "film/graph/gpu_params.hpp"
#include "film/graph/render_graph.hpp"
#include "film/graph/spectral_lut_cache.hpp"
#include "film/print/print_tone.hpp"

#include <array>
#include <cstdint>
#include <functional>
#include <span>
#include <string>
#include <unordered_map>

namespace film::print {

struct TransmissionPrintConfig {
    std::string           print_id               = "vision2383";
    std::array<float, 3>  printer_lights_rgb{25.0f, 25.0f, 25.0f}; // 0..50 cinema points (0.025 log10 H / pt around 25)
    float                 print_exposure_ev      = 0.0f;
    bool                  use_additive_printer   = true;           // Authentic 3-beam additive release printer lamp
    bool                  use_custom_printer_lamp = false;
    core::Spectrum81      custom_printer_lamp{};                   // Used if use_custom_printer_lamp == true
    bool                  use_xenon_viewing_lamp = true;           // Default calibrated 5400K filtered xenon projection
    float                 viewing_kelvin         = 6504.0f;        // Used if !use_xenon_viewing_lamp
    bool                  adapt_to_lad_white     = true;           // Theatre LAD viewing-white adaptation
    float                 callier_blend          = 0.0f;
    float                 preflash_linear_h      = 0.0f;
    float                 viewing_flare          = 0.0f;
    float                 shadow_detail          = 0.0f;
    float                 highlight_detail       = 0.0f;
    float                 print_correction       = 0.0f;           // [0..1] neutralPrintingBalance interpolation
    bool                  enable_cholesky_gh     = true;           // Uses DevelopedFilm::missing_grain_var when active
    // Spatial release / optical intermediate controls:
    float                 print_mtf_sigma_mm     = -1.0f;          // < 0 = default optical print MTF (0.003 mm), 0 = disabled, > 0 = explicit mm
    float                 print_grain_sigma48    = 0.0f;           // 0 = disabled
    uint32_t              frame_seed             = 101u;
    graph::OutputGradeControls grade{};
    graph::DisplayControls     display{};
    PrintToneState             tone_state{}; // Optional resolved Stage 1 print tone + viewing BPC state
};

struct ReflectionPaperColorConfig {
    std::string           paper_id            = "ra4_color_paper";
    float                 exposure_ev         = 0.0f;
    std::array<float, 3>  dichroic_cmy{0.0f, 0.0f, 0.0f}; // Cyan/Magenta/Yellow CC filtration units (-170..+170)
    float                 enlarger_kelvin     = 3200.0f;
    float                 viewing_kelvin      = 5003.0f;  // CIE Daylight D50 viewing booth default (matches Halide)
    float                 callier_blend       = 0.0f;
    float                 preflash_linear_h   = 0.0f;
    float                 viewing_flare       = 0.0f;
    float                 shadow_detail       = 0.0f;
    float                 highlight_detail    = 0.0f;
    float                 print_correction    = 0.0f;     // [0..1] neutralPrintingBalance interpolation
    bool                  use_paper_substrate = false;    // True for non-clean PrintSurface (glossy/lustre/matte)
    float                 surface_reflectance = 0.0f;     // Physical PrintSurface glare (0=clean, 0.004=glossy, 0.010=lustre, 0.022=matte)
    bool                  use_printer_profile = false;    // True => exact spectral PrinterProfile filtration anchored at simulatedTungsten
    float                 printer_magenta     = 0.4f;     // Synthetic Gaussian M density [0..1.2]
    float                 printer_yellow      = 0.5f;     // Synthetic logistic Y density [0..1.2]
    float                 paper_mtf_sigma_mm  = -1.0f;    // < 0 = paper default MTF (~0.004 mm film plane), 0 = disabled, > 0 = explicit mm
    bool                  enable_cholesky_gh  = true;
    graph::OutputGradeControls grade{};
    graph::DisplayControls     display{};
    PrintToneState             tone_state{}; // Optional resolved Stage 1 print tone + viewing BPC state
};

struct VcEnlargerPassConfig {
    float            enlarger_kelvin  = 3200.0f;
    core::Spectrum81 filter_transmittance{}; // 1.0 = unfiltered; yellow (soft) / magenta (hard)
    float            exposure_stops   = 0.0f;
    float            callier_blend    = 0.0f;
    float            preflash_linear_h = 0.0f;
};

struct ReflectionPaperVcConfig {
    std::string              paper_id            = "vc_bw_multigrade";
    float                    viewing_kelvin      = 5003.0f; // CIE D50 viewing booth default
    float                    paper_mtf_sigma_mm  = -1.0f;   // < 0 = paper default MTF (~0.004 mm film plane), 0 = disabled, > 0 = explicit mm
    float                    viewing_flare       = 0.0f;
    float                    shadow_detail       = 0.0f;
    float                    highlight_detail    = 0.0f;
    bool                     use_paper_substrate = false;
    float                    surface_reflectance = 0.0f;
    graph::OutputGradeControls grade{};
    graph::DisplayControls     display{};
    PrintToneState             tone_state{}; // Optional resolved Stage 1 print tone + viewing BPC state
};

struct ScanPrintConfig {
    bool                 is_telecine                 = false; // false = Lab Scan, true = Telecine
    float                lab_scan_look               = 1.0f;  // [0..1] Oklab LabScanFinish strength (Lab Scan only)
    float                print_correction            = 0.0f;  // [0..1] reference balance (Lab Scan) or neutralPrintingBalance (Telecine)
    std::array<float, 3> timing_scale{1.0f, 1.0f, 1.0f};      // LabScanTiming.setup.scale
    std::array<float, 3> timing_shift{0.0f, 0.0f, 0.0f};      // LabScanTiming.setup.print (log10 receiver exposure)
    float                exposure_ev                 = 0.0f;  // Optional extra exposure EV
    float                callier_blend               = 0.0f;
    float                shadow_detail               = 0.0f;
    float                highlight_detail            = 0.0f;
    bool                 match_working_white_balance = true;
    bool                 enable_cholesky_gh          = true;
    float                scan_mtf_sigma_mm           = -1.0f; // < 0 = auto (0.007 mm LabScan / 0.0065 mm Telecine), 0 = disabled
    float                scan_sharpening             = -1.0f; // < 0 = auto (0.65 LabScan / 0.80 Telecine), 0 = disabled
    graph::OutputGradeControls grade{};
    graph::DisplayControls     display{};
    PrintToneState             tone_state{}; // Optional resolved Stage 1 print tone + viewing BPC state
};

struct PrintRenderResult {
    bool   ok     = false;
    double gpu_ms = 0.0;
};

struct IntermediateDevelopResult {
    bool                ok     = false;
    double              gpu_ms = 0.0;
    core::DevelopedFilm developed{}; // Caller owns developed.density_tex (destroy via IGpuDevice)
};

class OpticalPrintPipeline {
public:
    OpticalPrintPipeline(compute::IGpuDevice& device,
                         const assets::AssetPackView& pack,
                         graph::SpectralLUTCache& lut_cache,
                         compute::TransientTexturePool& pool);
    ~OpticalPrintPipeline();

    OpticalPrintPipeline(const OpticalPrintPipeline&) = delete;
    OpticalPrintPipeline& operator=(const OpticalPrintPipeline&) = delete;

    bool initPipelines(bool fail_on_archive_miss = false);

    // GPU proxy density histogram reducer (works on both RGBA16Uint color and R32Float mono DevelopedFilm)
    bool computeFilmStats(const core::DevelopedFilm& film,
                          core::FilmStats& out_stats,
                          uint32_t valid_x0 = 0, uint32_t valid_y0 = 0,
                          uint32_t valid_x1 = 0, uint32_t valid_y1 = 0);

    // Real-path 256-sample GPU paper calibration probe through active H&D + PrintToXYZLUT (cached by full LUT+H&D key!)
    PaperCalibration probePaperCalibration(compute::GpuTextureHandle lut_print_to_xyz,
                                           std::span<const graph::Float4> hd_table_256,
                                           const std::array<float, 3>& print_d_max,
                                           float k_origin,
                                           float sign_dir,
                                           float logh_min,
                                           float logh_max,
                                           float viewing_flare = 0.0f,
                                           bool is_linear_rec2020_lut = false);

    // Resolution-independent <= 64-cell long-edge GPU print-light meter (zero atomics, meter_rect_px + bare-light mask)
    PrintToneSceneMetrics meterPrintGrid(const core::DevelopedFilm& source_film,
                                         compute::GpuTextureHandle lut_film_to_recv,
                                         const std::array<float, 3>& silver_recv_attn,
                                         const std::array<float, 3>& base_logh_shift,
                                         const PaperCalibration& cal,
                                         bool is_scan,
                                         float opaque_density = 4.0f,
                                         const std::array<float, 4>& meter_rect_px = {0.0f, 0.0f, 0.0f, 0.0f},
                                         bool explicit_meter_rect = false);

    // High-level helper: resolve TransmissionPrint, ReflectionPaperColor, or DigitalReference v2
    // calibration + meter + PrintToneState on a canonical grain-off DevelopedFilm.
    PrintToneState solveTransmissionPrintTone(const core::DevelopedFilm& meter_film,
                                              const TransmissionPrintConfig& cfg,
                                              const PrintToneControls& tone_ctrl,
                                              bool is_scan,
                                              float opaque_density = 4.0f,
                                              PrintToneSceneMetrics* out_metrics = nullptr,
                                              PaperCalibration* out_cal = nullptr);

    PrintToneState solveReflectionPaperColorTone(const core::DevelopedFilm& meter_film,
                                                 const ReflectionPaperColorConfig& cfg,
                                                 const PrintToneControls& tone_ctrl,
                                                 bool is_scan,
                                                 float opaque_density = 4.0f,
                                                 PrintToneSceneMetrics* out_metrics = nullptr,
                                                 PaperCalibration* out_cal = nullptr);

    PrintToneState solveDigitalReferenceTone(const core::DevelopedFilm& meter_film,
                                             const graph::DigitalOutputControls& cfg,
                                             const PrintToneControls& tone_ctrl,
                                             bool is_scan,
                                             float opaque_density = 4.0f,
                                             PrintToneSceneMetrics* out_metrics = nullptr,
                                             float* out_k_per_stop = nullptr);

    // Convenience: build ViewingBpcParamsGPU for DirectView of a developed reflection/VC paper
    graph::ViewingBpcParamsGPU resolveDirectViewPaperBpc(const core::FilmMaterial& paper_mat,
                                                         const core::Spectrum81& view_lamp,
                                                         float surface_reflectance,
                                                         int32_t bpc_mode,
                                                         std::array<float, 2>* out_white_oklab = nullptr);

    // Fast single-pass TransmissionPrint (Vision 2383 release print w/ optional Cholesky 6-pt 3D GH & OutputEffects)
    PrintRenderResult renderTransmissionPrintFast(const core::DevelopedFilm& source_film,
                                                  const TransmissionPrintConfig& cfg,
                                                  compute::GpuTextureHandle out_display_tex,
                                                  const graph::OutputEffectsControls& effects = {},
                                                  uint32_t full_w = 0,
                                                  uint32_t full_h = 0,
                                                  uint32_t roi_x = 0,
                                                  uint32_t roi_y = 0,
                                                  uint32_t dev_apron_x = 0,
                                                  uint32_t dev_apron_y = 0);

    // Full physical Spatial TransmissionPrint / Optical Intermediate pass:
    // source DevelopedFilm -> PrintExposeColor -> Print MTF -> PrintDevelopU16 (+ optional grain) -> DevelopedFilm!
    // Can be chained repeatedly (Neg -> IP -> IN -> Release Print) or viewed via renderDevelopedDirectView().
    IntermediateDevelopResult developTransmissionPrintSpatial(const core::DevelopedFilm& source_film,
                                                              const TransmissionPrintConfig& cfg);

    // Render any DevelopedFilm (Color RGBA16Uint OR Mono R32Float) directly to display using PrintToXYZLUT
    PrintRenderResult renderDevelopedDirectView(const core::DevelopedFilm& film,
                                                const core::Spectrum81& viewing_lamp,
                                                bool adapt_to_lad_white,
                                                bool normalize_to_clear_base,
                                                float viewing_flare,
                                                const graph::OutputGradeControls& grade,
                                                const graph::DisplayControls& display,
                                                compute::GpuTextureHandle out_display_tex,
                                                float exposure_gain_ev = 0.0f,
                                                bool invert_for_inspection = false,
                                                float callier_blend = 0.0f,
                                                const graph::OutputEffectsControls& effects = {},
                                                uint32_t full_w = 0,
                                                uint32_t full_h = 0,
                                                uint32_t roi_x = 0,
                                                uint32_t roi_y = 0,
                                                uint32_t dev_apron_x = 0,
                                                uint32_t dev_apron_y = 0,
                                                float shadow_detail = 0.0f,
                                                float highlight_detail = 0.0f,
                                                float surface_reflectance = 0.0f,
                                                const graph::ViewingBpcParamsGPU* optional_bpc = nullptr);

    // Fast single-pass Color RA-4 ReflectionPaper
    PrintRenderResult renderReflectionPaperColorFast(const core::DevelopedFilm& source_film,
                                                     const ReflectionPaperColorConfig& cfg,
                                                     compute::GpuTextureHandle out_display_tex,
                                                     const graph::OutputEffectsControls& effects = {},
                                                     uint32_t full_w = 0,
                                                     uint32_t full_h = 0,
                                                     uint32_t roi_x = 0,
                                                     uint32_t roi_y = 0,
                                                     uint32_t dev_apron_x = 0,
                                                     uint32_t dev_apron_y = 0);

    // Fast single-pass Lab Scan or Telecine characterized scan delivery
    PrintRenderResult renderScanPrintFast(const core::DevelopedFilm& source_film,
                                          const ScanPrintConfig& cfg,
                                          compute::GpuTextureHandle out_display_tex,
                                          const graph::OutputEffectsControls& effects = {},
                                          uint32_t full_w = 0,
                                          uint32_t full_h = 0,
                                          uint32_t roi_x = 0,
                                          uint32_t roi_y = 0,
                                          uint32_t dev_apron_x = 0,
                                          uint32_t dev_apron_y = 0);

    // Multi-pass Split-Grade B&W Variable-Contrast ReflectionPaper (linear exposure accumulation BEFORE H&D!)
    // Optional `out_paper_density_tex` receives a newly created RGBA16Uint texture of developed silver density if non-null.
    PrintRenderResult renderReflectionPaperSplitGradeVC(const core::DevelopedFilm& source_mono_film,
                                                        const ReflectionPaperVcConfig& cfg,
                                                        std::span<const VcEnlargerPassConfig> passes,
                                                        compute::GpuTextureHandle out_display_tex,
                                                        compute::GpuTextureHandle* out_paper_density_tex = nullptr,
                                                        const graph::OutputEffectsControls& effects = {},
                                                        uint32_t full_w = 0,
                                                        uint32_t full_h = 0,
                                                        uint32_t roi_x = 0,
                                                        uint32_t roi_y = 0,
                                                        uint32_t dev_apron_x = 0,
                                                        uint32_t dev_apron_y = 0);

private:
    bool runEffectsDelivery(compute::GpuTextureHandle dev_tex,
                            compute::GpuTextureHandle out_display_tex,
                            compute::GpuComputePipelineHandle lin_pso,
                            const std::function<void(uint32_t, uint32_t)>& upload_lin_ubo,
                            const std::function<void(compute::IGpuCommandEncoder&, compute::GpuTextureHandle, compute::GpuTextureHandle, uint32_t, uint32_t)>& encode_lin_pass,
                            const graph::OutputEffectsControls& effects,
                            const graph::DisplayControls& display,
                            uint32_t full_w,
                            uint32_t full_h,
                            uint32_t roi_x,
                            uint32_t roi_y,
                            uint32_t dev_apron_x,
                            uint32_t dev_apron_y,
                            double& out_gpu_ms);
    compute::GpuRenderPipelineHandle getOrCreateRenderPipeline(const std::string& fs_stem,
                                                               const std::string& fs_entry,
                                                               compute::PixelFormat fmt,
                                                               bool fail_on_archive_miss);

    compute::IGpuDevice&           device_;
    assets::AssetPackView          pack_;
    graph::SpectralLUTCache&       lut_cache_;
    compute::TransientTexturePool& pool_;

    struct CachedRa4Calibration {
        std::shared_ptr<core::FilmMaterial> paper_mat;
        std::array<float, 3>                base_timing{0.0f, 0.0f, 0.0f};
        std::array<float, 3>                contrast_scale{1.0f, 1.0f, 1.0f};
        float                               paper_mid_logh = 0.0f;
    };

    compute::GpuComputePipelineHandle pso_stats_u16_{};
    compute::GpuComputePipelineHandle pso_stats_mono_{};
    compute::GpuComputePipelineHandle pso_print_expose_color_{};
    compute::GpuComputePipelineHandle pso_print_expose_vc_{};
    compute::GpuComputePipelineHandle pso_linear_sum_{};
    compute::GpuComputePipelineHandle pso_print_develop_u16_{};
    compute::GpuComputePipelineHandle pso_blur_{};
    compute::GpuComputePipelineHandle pso_medium_mtf_u16_{};
    compute::GpuComputePipelineHandle pso_medium_mtf_mono_{};
    compute::GpuComputePipelineHandle pso_dv_linear_{};
    compute::GpuComputePipelineHandle pso_dv_mono_linear_{};
    compute::GpuComputePipelineHandle pso_print_display_linear_{};
    compute::GpuComputePipelineHandle pso_print_display_mono_linear_{};
    compute::GpuComputePipelineHandle pso_effects_{};
    compute::GpuComputePipelineHandle pso_calib_probe_{};
    compute::GpuComputePipelineHandle pso_meter_grid_{};
    compute::GpuComputePipelineHandle pso_meter_grid_mono_{};
    compute::GpuBufferHandle          stats_hist_buf_{};
    compute::GpuBufferHandle          calib_probe_buf_{};
    compute::GpuBufferHandle          meter_grid_buf_{};
    std::unordered_map<uint64_t, compute::GpuRenderPipelineHandle> render_psos_;
    std::unordered_map<uint64_t, CachedRa4Calibration>             ra4_cal_cache_;
    std::unordered_map<uint64_t, PaperCalibration>                 paper_calib_cache_;
};

// Shared optical print & reflection paper calibration helpers (single source of truth for Still & Stream!)
std::shared_ptr<core::FilmMaterial> buildReflectionPaperMaterial(const assets::ResolvedReflectionPaper& paper,
                                                                 bool include_substrate = false);
core::Spectrum81 resolveTransmissionPrinterLamp(const core::FilmMaterial& source_mat,
                                                const assets::ResolvedTransmissionPrint& print_stock,
                                                const TransmissionPrintConfig& cfg,
                                                std::array<float, 3>* out_reference_timing_offset = nullptr);
std::array<float, 3> computeSourceToPrintTimingOffset(const core::FilmMaterial& source_mat,
                                                      const assets::ResolvedTransmissionPrint& print_stock,
                                                      const core::Spectrum81& printer_lamp,
                                                      float callier_blend) noexcept;
std::array<float, 3> computeSourceToRa4TimingOffset(const core::FilmMaterial& source_mat,
                                                    const core::FilmMaterial& paper_mat,
                                                    const std::array<assets::SampledCurve1D, 3>& paper_curves,
                                                    const std::array<core::Spectrum81, 3>& paper_sens,
                                                    const core::Spectrum81& enlarger_lamp,
                                                    const core::Spectrum81& view_lamp,
                                                    float callier_blend,
                                                    bool paper_curves_exclude_base = false,
                                                    float* out_paper_mid_logh = nullptr,
                                                    std::array<float, 3>* out_src_mid_log_e = nullptr,
                                                    std::array<float, 3>* out_target_log_h = nullptr) noexcept;

// Solve per-channel printing contrast scale [s_R, 1, s_B] carrying a negative stock's
// neutral wedge (-5..+5 stops) onto a neutral grey scale through the print medium (matches Halide neutralPrintingBalance).
std::array<float, 3> computeNeutralPrintingBalance(const core::FilmMaterial& source_mat,
                                                   const assets::ResolvedFilmStock* opt_stock,
                                                   const core::FilmMaterial& print_mat,
                                                   const std::array<assets::SampledCurve1D, 3>& print_curves,
                                                   const std::array<core::Spectrum81, 3>& print_sens,
                                                   const core::Spectrum81& printer_lamp,
                                                   const core::Spectrum81& ref_view_lamp,
                                                   const std::array<float, 3>& print_x_mids,
                                                   float callier_blend,
                                                   bool print_curves_are_status_a,
                                                   bool print_curves_exclude_base,
                                                   bool adapt_to_lad_white,
                                                   float print_correction) noexcept;

// Shared Lab Scan / Telecine setup helper (used by both OpticalPrintPipeline and StreamSession)
struct ScanPrintResolvedSetup {
    std::array<core::Spectrum81, 3> recv_sens{};
    core::Spectrum81                lamp{};
    std::array<float, 3>            timing_offset{0.0f, 0.0f, 0.0f};
    std::array<float, 3>            contrast_scale{1.0f, 1.0f, 1.0f};
    float                           curve_range  = assets::kLabScanRange;
    float                           curve_lh_min = -2.5f;
    float                           curve_lh_max =  2.5f;
    std::vector<graph::Float4>      hd_table_256;
};

ScanPrintResolvedSetup resolveScanPrintSetup(const core::FilmMaterial& source_mat,
                                             const assets::ResolvedFilmStock* opt_stock,
                                             const assets::AssetPackView& pack,
                                             const ScanPrintConfig& cfg);

// Build exact target medium spectral receiver + polarity profiles for OutputSolvers
core::SolverMediumProfile makeSolverMediumProfile(const core::FilmMaterial& source_mat,
                                                  const assets::ResolvedTransmissionPrint& print_stock,
                                                  const TransmissionPrintConfig& cfg) noexcept;
core::SolverMediumProfile makeSolverMediumProfile(const assets::ResolvedReflectionPaper& paper,
                                                  const ReflectionPaperColorConfig& cfg) noexcept;
core::SolverMediumProfile makeSolverMediumProfile(const assets::ResolvedReflectionPaper& paper,
                                                  const ReflectionPaperVcConfig& cfg) noexcept;

} // namespace film::print
