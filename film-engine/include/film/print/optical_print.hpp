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
#include "film/graph/render_graph.hpp"
#include "film/graph/spectral_lut_cache.hpp"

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
    bool                  enable_cholesky_gh     = true;           // Uses DevelopedFilm::missing_grain_var when active
    // Spatial release / optical intermediate controls:
    float                 print_mtf_sigma_mm     = 0.0f;           // 0 = disabled
    float                 print_grain_sigma48    = 0.0f;           // 0 = disabled
    uint32_t              frame_seed             = 101u;
    graph::OutputGradeControls grade{};
    graph::DisplayControls     display{};
};

struct ReflectionPaperColorConfig {
    std::string           paper_id           = "ra4_color_paper";
    float                 exposure_ev        = 0.0f;
    std::array<float, 3>  dichroic_cmy{0.0f, 0.0f, 0.0f}; // Cyan/Magenta/Yellow CC filtration units (-170..+170)
    float                 enlarger_kelvin    = 3200.0f;
    float                 viewing_kelvin     = 6504.0f;
    float                 callier_blend      = 0.0f;
    float                 preflash_linear_h  = 0.0f;
    float                 viewing_flare      = 0.0f;
    float                 shadow_detail      = 0.0f;
    float                 highlight_detail   = 0.0f;
    bool                  enable_cholesky_gh = true;
    graph::OutputGradeControls grade{};
    graph::DisplayControls     display{};
};

struct VcEnlargerPassConfig {
    float            enlarger_kelvin  = 3200.0f;
    core::Spectrum81 filter_transmittance{}; // 1.0 = unfiltered; yellow (soft) / magenta (hard)
    float            exposure_stops   = 0.0f;
    float            callier_blend    = 0.0f;
    float            preflash_linear_h = 0.0f;
};

struct ReflectionPaperVcConfig {
    std::string              paper_id        = "vc_bw_multigrade";
    float                    viewing_kelvin  = 6504.0f;
    float                    paper_mtf_sigma_mm = 0.0f;
    float                    viewing_flare   = 0.0f;
    float                    shadow_detail   = 0.0f;
    float                    highlight_detail = 0.0f;
    graph::OutputGradeControls grade{};
    graph::DisplayControls     display{};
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
                                                float highlight_detail = 0.0f);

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
        float                               paper_mid_logh = 0.0f;
    };

    compute::GpuComputePipelineHandle pso_stats_u16_{};
    compute::GpuComputePipelineHandle pso_stats_mono_{};
    compute::GpuComputePipelineHandle pso_print_expose_color_{};
    compute::GpuComputePipelineHandle pso_print_expose_vc_{};
    compute::GpuComputePipelineHandle pso_linear_sum_{};
    compute::GpuComputePipelineHandle pso_print_develop_u16_{};
    compute::GpuComputePipelineHandle pso_blur_{};
    compute::GpuComputePipelineHandle pso_dv_linear_{};
    compute::GpuComputePipelineHandle pso_dv_mono_linear_{};
    compute::GpuComputePipelineHandle pso_print_display_linear_{};
    compute::GpuComputePipelineHandle pso_print_display_mono_linear_{};
    compute::GpuComputePipelineHandle pso_effects_{};
    compute::GpuBufferHandle          stats_hist_buf_{};
    std::unordered_map<uint64_t, compute::GpuRenderPipelineHandle> render_psos_;
    std::unordered_map<uint64_t, CachedRa4Calibration>             ra4_cal_cache_;
};

// Shared optical print & reflection paper calibration helpers (single source of truth for Still & Stream!)
std::shared_ptr<core::FilmMaterial> buildReflectionPaperMaterial(const assets::ResolvedReflectionPaper& paper);
core::Spectrum81 resolveTransmissionPrinterLamp(const core::FilmMaterial& source_mat,
                                                const assets::ResolvedTransmissionPrint& print_stock,
                                                const TransmissionPrintConfig& cfg);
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
                                                    bool paper_curves_are_status_a = false,
                                                    float* out_paper_mid_logh = nullptr) noexcept;

// Build exact target medium spectral receiver + polarity profiles for OutputSolvers
core::SolverMediumProfile makeSolverMediumProfile(const core::FilmMaterial& source_mat,
                                                  const assets::ResolvedTransmissionPrint& print_stock,
                                                  const TransmissionPrintConfig& cfg) noexcept;
core::SolverMediumProfile makeSolverMediumProfile(const assets::ResolvedReflectionPaper& paper,
                                                  const ReflectionPaperColorConfig& cfg) noexcept;
core::SolverMediumProfile makeSolverMediumProfile(const assets::ResolvedReflectionPaper& paper,
                                                  const ReflectionPaperVcConfig& cfg) noexcept;

} // namespace film::print
