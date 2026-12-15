#pragma once
// Stage 1 Luminous Print Tone Mapping, Real-Path Paper Calibration Probe, Viewing BPC,
// Resolution-Independent 64-Cell Grid Solver, and Temporal Video Smoother.

#include "film/graph/gpu_params.hpp"

#include <array>
#include <cstdint>
#include <span>

namespace film::print {

enum class PrintToneMode : uint32_t {
    Off      = 0,
    Global   = 1,
    Regional = 2, // Reserved
};

struct PrintToneState {
    bool valid = false;
    graph::PrintToneParamsGPU  tone{};
    graph::ViewingBpcParamsGPU bpc{};
    std::array<float, 2>       medium_white_oklab{0.0f, 0.0f};

    // Digital Reference v2 auto-crossover & receiver scale (identity for RA-4/2383 and simulated positives)
    float crossover_slope_r  = 1.0f;
    float crossover_slope_b  = 1.0f;
    float crossover_pivot_g  = 0.0f;
    float crossover_shift_r  = 0.0f;
    float crossover_shift_b  = 0.0f;
    float digital_k_per_stop = 0.18f;
    bool  is_digital_ref_lab = false;

    // Solver diagnostics / telemetry
    float solved_shift_ev  = 0.0f;
    float sky_bias         = 0.0f;
    float scene_key_stops  = 0.0f;
    float scene_p01_stops  = 0.0f;
    float scene_p995_stops = 0.0f;
};

struct PrintToneControls {
    PrintToneMode        mode                          = PrintToneMode::Off;
    float                midtone_bias_ev               = 0.0f;
    float                shoulder_protect              = 1.0f; // [0..1]
    float                shadow_open                   = 1.0f; // [0..1]
    int32_t              bpc_mode                      = -1;   // -1 = auto by surface, 0 = off, 1 = force on
    float                user_trim_ev                  = 0.0f; // Added AFTER solver so sliders move 1:1
    std::array<float, 4> meter_rect_px{0.0f, 0.0f, 0.0f, 0.0f}; // [x, y, w, h] in input px (0 => full)
    bool                 explicit_meter_rect           = false; // True => user-selected meter region (0% inset, no sky heuristic)
    float                auto_crossover_slope_strength = 0.0f;  // [0..1] neutral-weighted R/B slope crossover removal (scans)
    float                auto_crossover_cast_strength  = 0.0f;  // [0..1] neutral-weighted asymmetric cast pull (scans)
    bool                 use_supplied_state            = false;
    PrintToneState       supplied_state{};
};

// Extracted directly from the real 256-sample PrintCalibProbe GPU pass through H&D + PrintToXYZLUT!
struct PaperCalibration {
    bool                 valid      = false;
    float                sign_dir   = 1.0f;  // +1 neg-working print, -1 pos-working print
    float                logh_min   = -3.0f;
    float                logh_max   = 1.0f;
    float                k_origin   = 0.0f;  // Scalar receiver log10(H) origin
    float                k_mid      = 0.0f;  // Y = 0.18 print-light key
    float                k_hi_knee  = 0.20f; // Y = 0.38 (+1.1 stops)
    float                k_white    = 0.55f; // ~97.5% of paper white
    float                k_sh_knee  = -0.20f;// Y = 0.085 (-1.1 stops)
    float                k_black    = -0.55f;// 0.18% above paper D_max
    float                k_per_stop = 0.18f; // log10(H) per visual stop around mid-grey
    std::array<float, 3> white_xyz{0.95045593f, 1.0f, 1.08905775f};
    std::array<float, 3> black_xyz{0.0020f, 0.0020f, 0.0020f};
    std::array<float, 2> white_oklab_ab{0.0f, 0.0f};

    static PaperCalibration fromProbe256(std::span<const graph::Float4> probe256,
                                         float k_origin,
                                         float sign_dir,
                                         float logh_min,
                                         float logh_max,
                                         float viewing_flare = 0.0f) noexcept;

    // Computes per-component affine XYZ BPC compensating dye-body black only while preserving glare pedestal.
    graph::ViewingBpcParamsGPU buildViewingBpc(int32_t bpc_mode,
                                               float surface_reflectance,
                                               bool is_reflection_paper) const noexcept;
};

// Smooth scene descriptors computed from the <= 64-cell GPU PrintMeterGrid readback
struct PrintToneSceneMetrics {
    std::array<float, 48> upper_tail{};
    bool integrate_tail = false;
    float body_span = 0.0f; // Range between robust shadow and light bands, in stops.
    bool  valid    = false;
    float s005     = -3.0f;
    float s01      = -2.8f;
    float s10      = -1.5f;
    float s25      = -0.7f;
    float s50      = 0.0f;
    float s75      = 0.7f;
    float s98      = 2.2f;
    float s995         = 2.6f;
    float trimmed_mean      = 0.0f; // Weighted trimmed mean [15%..85%] of subjectW (eliminates 50/50 bimodal median cliff!)
    float sky_bias          = 0.0f;
    float s_base            = -3.5f; // Film-base anchor (LUT(d=0), or scan fallback)
    float crossover_slope_r = 1.0f;
    float crossover_slope_b = 1.0f;
    float crossover_pivot_g = 0.0f;
    float crossover_shift_r = 0.0f;
    float crossover_shift_b = 0.0f;
};

class PrintToneSolver {
public:
    // Exact weighted percentiles from <= 64x64 cell grid + tail film-base slot [grid_w * grid_h]
    static PrintToneSceneMetrics extractMetricsFromGrid(std::span<const graph::Float4> grid_and_base,
                                                        uint32_t grid_w,
                                                        uint32_t grid_h,
                                                        const PaperCalibration& cal,
                                                        bool is_scan,
                                                        bool explicit_meter_rect = false) noexcept;

    // Digital Reference v2 grid extractor: optional neutral-weighted auto-crossover (scans only)
    // + weighted exposure/black-point quantiles. Optional separate full-frame grid keeps spot
    // meter boxes from pulling skin tones grey or washing out global blacks.
    static PrintToneSceneMetrics extractDigitalRefMetricsFromGrid(
        std::span<const graph::Float4> grid_and_base,
        uint32_t grid_w,
        uint32_t grid_h,
        const std::array<float, 3>& anchor_logh,
        float k_per_stop,
        bool is_scan,
        bool is_mono,
        bool explicit_meter_rect,
        float auto_crossover_slope_strength,
        float auto_crossover_cast_strength,
        std::span<const graph::Float4> opt_global_grid = {},
        uint32_t opt_global_gw = 0,
        uint32_t opt_global_gh = 0) noexcept;

    // Deterministic smooth optical print tone + BPC solver (zero discontinuous branches!)
    static PrintToneState solveFromMetrics(const PrintToneSceneMetrics& m,
                                           const PaperCalibration& cal,
                                           const PrintToneControls& ctrl,
                                           float manual_shadow_detail,
                                           float manual_highlight_detail,
                                           float surface_reflectance,
                                           bool is_reflection_paper,
                                           bool is_scan) noexcept;

    // Deterministic smooth Lab-Grade Digital Reference v2 tone + black-point + crossover solver
    static PrintToneState solveDigitalReferenceTone(const PrintToneSceneMetrics& m,
                                                    float k_per_stop,
                                                    const PrintToneControls& ctrl,
                                                    float manual_shadow_detail,
                                                    float manual_highlight_detail,
                                                    bool is_scan,
                                                    bool is_mono) noexcept;
};

// Shared temporal scene-descriptor smoother for StreamSession & non-realtime video export (with cut reset!)
class PrintToneTemporalSmoother {
public:
    void reset() noexcept { has_state_ = false; }

    PrintToneSceneMetrics update(const PrintToneSceneMetrics& raw, float ema_alpha) noexcept;

private:
    bool                  has_state_ = false;
    PrintToneSceneMetrics ema_{};
};

} // namespace film::print
