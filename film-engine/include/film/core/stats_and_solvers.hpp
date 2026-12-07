#pragma once
// §7.3 Proxy-Anchored FilmStats & Stateless Deterministic OutputSolvers.
// Preview/Export Timing Invariance Rule: OutputSolvers ALWAYS consume FilmStats computed
// from the canonical full-frame proxy (max 1024 px long edge), respecting ExposureReference.

#include "film/core/types.hpp"

#include <array>
#include <cstdint>

namespace film::core {

struct FilmStats {
    uint32_t                             valid_pixel_count = 0;
    uint32_t                             total_pixel_count = 0;
    std::array<float, 4>                 mean_d{};
    std::array<float, 4>                 log_mean_d{}; // Geometric-transmittance density (-log10(mean(10^-D)))
    std::array<float, 4>                 p01_d{}, p05_d{}, p25_d{}, p50_d{}, p75_d{}, p95_d{}, p99_d{};
    std::array<std::array<uint32_t, 256>, 4> histogram{};
    std::array<float, 3>                 estimated_flare_rgb{};
};

// Reconstruct quantiles & means from GPU-reduced 256-bin density histograms (bins span [bin_min_d, bin_max_d])
FilmStats finalizeFilmStatsFromHistogram(const std::array<std::array<uint32_t, 256>, 4>& hist,
                                         uint32_t valid_pixels,
                                         uint32_t total_pixels,
                                         float bin_min_d = -0.34f,
                                         float bin_max_d =  4.76f) noexcept;

enum class SolverMediumKind : uint8_t {
    ReflectionPaper   = 0,
    TransmissionPrint = 1,
    DigitalOutput     = 2,
    DirectView        = 3,
};

struct MediumSolverControls {
    SolverMediumKind     kind = SolverMediumKind::DigitalOutput;
    // ReflectionPaper native controls
    float                paper_exposure_ev = 0.0f;
    std::array<float, 3> dichroic_cmy{0.0f, 0.0f, 0.0f};      // Cyan/Magenta/Yellow enlarger filter units (0..170 CC)
    // TransmissionPrint native controls (0..50 cinema printer points, nominal 25.0 = 0.025 logH/pt)
    std::array<float, 3> printer_lights_rgb{25.0f, 25.0f, 25.0f};
    float                print_exposure_ev = 0.0f;
    // DigitalOutput native controls
    float                digital_exposure_ev = 0.0f;
    std::array<float, 3> digital_cmy_balance{0.0f, 0.0f, 0.0f}; // Stops per channel
    // DirectView native controls
    float                direct_view_gain_ev = 0.0f;
};

struct SolverMediumProfile {
    bool                      has_receiver    = false;
    Spectrum81                lamp{};
    std::array<Spectrum81, 3> sens{};
    float                     callier_blend   = 0.0f;
    FilmPolarity              medium_polarity = FilmPolarity::Negative; // Positive for direct-positive papers (e.g. Ilfochrome)
};

struct OutputSolvers {
    // Respects ExposureReference:
    //   - KnownCalibrated (and !force_meter): anchors to material.nominal_midgrey_d (zero drift on dark/bright scenes!)
    //   - UnknownUncalibrated (or force_meter): meters from proxy_stats.p50_d relative to nominal_midgrey_d
    // Passing nominal_gamma <= 0.0f uses material.nominal_midtone_gamma (with polarity fallback).
    // Passing target_medium uses the target print/paper stock's exact spectral receiver & lamp (recommended for optical prints).
    static void solveAutoExposure(const FilmStats& proxy_stats,
                                  const FilmMaterial& material,
                                  ExposureReference exp_ref,
                                  bool force_meter,
                                  MediumSolverControls& in_out_controls,
                                  float nominal_gamma = 0.0f,
                                  const SolverMediumProfile* target_medium = nullptr) noexcept;

    // Analytically solves green-anchored medium-native color balance so `sampled_net_density` renders neutral
    // without shifting green midtone brightness!
    // Passing nominal_gamma <= 0.0f uses material.nominal_midtone_gamma (with polarity fallback).
    // Passing target_medium uses the target print/paper stock's exact spectral receiver & lamp.
    static void solvePickNeutral(std::array<float, 3> sampled_net_density,
                                 const FilmMaterial& material,
                                 MediumSolverControls& in_out_controls,
                                 float nominal_gamma = 0.0f,
                                 const SolverMediumProfile* target_medium = nullptr) noexcept;

    // Preserves approximate print brightness & neutral color intent when switching output mediums.
    // Uses from_medium / target_medium polarity when supplied; defaults ReflectionPaper to Positive for reversal slides.
    static MediumSolverControls transferIntent(const MediumSolverControls& from_controls,
                                               SolverMediumKind target_kind,
                                               const FilmMaterial& material,
                                               const SolverMediumProfile* from_medium = nullptr,
                                               const SolverMediumProfile* target_medium = nullptr) noexcept;
};

} // namespace film::core
