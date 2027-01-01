#include "film/session/sessions.hpp"
#include "film/assets/spectral.hpp"
#include "film/assets/status_unmix.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>

namespace film::session {

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;
using namespace film::graph;
using namespace film::print;
using namespace film::scanner;
using namespace film::lens;
using namespace film::finishing;

constexpr float  kLog10Of2 = 0.3010299956639812f;

uint64_t fnv1a(const void* data, size_t n, uint64_t h = 14695981039346656037ull) noexcept {
    const auto* p = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < n; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

template <typename T>
uint64_t hashPod(const T& v, uint64_t h) noexcept {
    return fnv1a(&v, sizeof(T), h);
}

// `window` at the target's scale when the whole input is resampled to it, else as stated.
FrameWindow scaledWindow(const FrameWindow& window, const TextureDesc& input,
                         uint32_t target_w, uint32_t target_h, bool resampled) noexcept
{
    if (!resampled || !window.isPart()) return window;
    const auto scaled = [](uint32_t v, uint32_t target, uint32_t source) {
        return static_cast<uint32_t>((static_cast<uint64_t>(v) * target + source / 2u) / source);
    };
    return {scaled(window.x, target_w, input.width), scaled(window.y, target_h, input.height),
            std::max(scaled(window.full_w, target_w, input.width), 1u),
            std::max(scaled(window.full_h, target_h, input.height), 1u)};
}

uint64_t hashUpstreamKey(uint64_t input_tex_id, uint64_t input_hash,
                         uint32_t in_w, uint32_t in_h,
                         uint32_t out_w, uint32_t out_h,
                         const UnifiedGraphConfig& g,
                         bool include_roi, RoiRect roi) noexcept
{
    uint64_t h = 0x5E550001ull;
    h = hashPod(input_tex_id, h);
    h = hashPod(input_hash, h);
    h = hashPod(in_w, h);
    h = hashPod(in_h, h);
    h = hashPod(out_w, h);
    h = hashPod(out_h, h);
    h = hashPod(g.producer, h);
    if (include_roi) h = hashPod(g.frame_window, h);
    if (include_roi) h = hashPod(roi, h);

    if (g.producer == ProducerKind::Simulate) {
        h = hashPod(g.lens.filter_preset, h);
        h = hashPod(g.lens.filter_metering, h);
        if (g.lens.filter_preset == WrattenFilterPreset::CustomSpectrum) {
            h = hashPod(g.lens.custom_filter_trans, h);
        }
        h = hashPod(g.lens.bloom_strength, h);
        h = hashPod(g.lens.bloom_sigma_px, h);
        h = hashPod(g.lens.bloom_threshold, h);
        h = hashPod(g.lens.veiling_glare, h);
        h = hashPod(g.lens.vignette_cos4_power, h);
        h = hashPod(g.lens.mean_scene_rgb, h);
        h = hashPod(g.lens.lens_mtf_sigma_mm, h);
        h = hashPod(g.lens.lens_glare_strength, h);
        h = hashPod(g.lens.lens_glare_sigma_mm, h);
        h = hashPod(g.lens.gate_width_mm, h);

        h = fnv1a(g.simulate.stock_id.data(), g.simulate.stock_id.size(), h);
        h = hashPod(g.simulate.exposure_ev, h);
        h = hashPod(g.simulate.push_pull_stops, h);
        h = hashPod(g.simulate.enable_mtf, h);
        h = hashPod(g.simulate.enable_halation, h);
        h = hashPod(g.simulate.enable_dir, h);
        h = hashPod(g.simulate.enable_grain, h);
        h = hashPod(g.simulate.bleach_bypass, h);
        h = hashPod(g.simulate.frame_seed, h);
        h = hashPod(g.simulate.gate_width_mm, h);
        h = hashPod(g.simulate.gate_height_mm, h);
        h = hashPod(g.simulate.export_width_px, h);
        h = hashPod(g.simulate.match_working_white_balance, h);
        if (g.simulate.camera_sensor.active) {
            h = hashPod(g.simulate.camera_sensor.active, h);
            h = hashPod(g.simulate.camera_sensor.input_is_camera_linear, h);
            h = hashPod(g.simulate.camera_sensor.camera_ssf, h);
            h = hashPod(g.simulate.camera_sensor.capture_illum, h);
            h = hashPod(g.simulate.camera_sensor.luma_weights, h);
        }
        h = hashPod(g.simulate.wb_gains, h);
        h = hashPod(g.simulate.grain_scale, h);
        h = hashPod(g.simulate.halation_scale, h);
        h = hashPod(g.simulate.emulsion_glow_scale, h);
        h = hashPod(g.simulate.halation_near_share, h);
        h = hashPod(g.simulate.dir_scale, h);
        h = hashPod(g.simulate.camera_preflash, h);
        h = hashPod(g.simulate.hdr_headroom, h);
        h = hashPod(g.simulate.hdr_range, h);
        h = hashPod(g.simulate.hdr_rolloff, h);
        h = hashPod(g.simulate.scene_highlights, h);
        h = hashPod(g.simulate.scene_shadows, h);
        h = hashPod(g.simulate.scene_saturation_offset, h);
        h = hashPod(g.simulate.scene_vibrance, h);
        h = hashPod(g.simulate.scene_tone_key, h);
        h = hashPod(g.simulate.grain_mottle_share_override, h);
        h = hashPod(g.simulate.grain_mottle_ratio_override, h);
        h = hashPod(g.simulate.grain_size_scale, h);
        h = hashPod(g.simulate.grain_luma_corr_override, h);
        h = hashPod(g.simulate.grain_colour_scale, h);
        h = hashPod(g.simulate.grain_layer_weights_scale, h);
        h = hashPod(g.simulate.grain_softness, h);
        h = hashPod(g.simulate.halation_return_ratio, h);
        h = hashPod(g.simulate.halation_source_colour, h);
        h = hashPod(g.simulate.halation_haze_mm, h);
        h = hashPod(g.simulate.halation_rgb_gain, h);
        h = hashPod(g.simulate.anti_halation_scale, h);
        h = hashPod(g.simulate.base_thickness_scale, h);
        h = hashPod(g.simulate.base_thickness_um_override, h);
        h = hashPod(g.simulate.base_refractive_index_override, h);
        h = hashPod(g.simulate.base_support_mode, h);
        h = hashPod(g.simulate.pressure_plate_reflectance, h);
        h = hashPod(g.simulate.coupler_self_scale, h);
        h = hashPod(g.simulate.coupler_reach_scale, h);
        h = hashPod(g.simulate.coupler_rg_scale, h);
        h = hashPod(g.simulate.coupler_gb_scale, h);
        h = hashPod(g.simulate.chromatic_fringe_amount, h);
        h = hashPod(g.simulate.chromatic_fringe_radius_mm, h);
        h = hashPod(g.simulate.curve_logh_shift, h);
        h = hashPod(g.simulate.curve_fog_d, h);
        h = hashPod(g.simulate.print_correction, h);
        h = hashPod(g.simulate.gate_rect_px, h);
        h = hashPod(g.simulate.gate_radius_px, h);
        h = hashPod(g.simulate.gate_corner_px, h);
        h = hashPod(g.simulate.gate_tooth_px, h);
        h = hashPod(g.simulate.carrier_rect_px, h);
        h = hashPod(g.simulate.carrier_corner_px, h);
        h = hashPod(g.simulate.carrier_shadow_radius_px, h);
        h = hashPod(g.simulate.carrier_filing_depth_px, h);
        h = hashPod(g.simulate.carrier_filing_cell_px, h);
        h = graph::hashLightLeak(g.simulate.light_leak, h);
    } else {
        h = hashPod(g.scanner.tier, h);
        h = fnv1a(g.scanner.target_stock_id.data(), g.scanner.target_stock_id.size(), h);
        h = hashPod(g.scanner.generic_family, h);
        h = hashPod(g.scanner.backlight_kind, h);
        h = hashPod(g.scanner.sensor_kind, h);
        if (g.scanner.backlight_kind == ScannerBacklightKind::CustomSpectrum) {
            h = hashPod(g.scanner.custom_lamp, h);
        }
        if (g.scanner.sensor_kind == ScannerSensorKind::CustomSensitivities) {
            h = hashPod(g.scanner.custom_sensor, h);
        }
        h = hashPod(g.scanner.anchor_mode, h);
        h = hashPod(g.scanner.flat_field_gain, h);
        h = hashPod(g.scanner.stray_light_rgb, h);
        h = hashPod(g.scanner.clear_base_rgb, h);
        h = hashPod(g.scanner.scanner_callier_alpha, h);
        h = hashPod(g.scanner.color_separation, h);
        h = hashPod(g.scanner.gate_width_mm, h);
        h = hashPod(g.scanner.gate_height_mm, h);
        h = hashPod(g.scanner.use_custom_effective_response, h);
        if (g.scanner.use_custom_effective_response) {
            h = hashPod(g.scanner.custom_effective_response, h);
        }
        h = hashPod(g.scanner.use_custom_unmix_matrix, h);
        if (g.scanner.use_custom_unmix_matrix) {
            h = hashPod(g.scanner.custom_unmix_matrix, h);
        }
        h = hashPod(g.scanner.force_linear_unmix, h);
        h = hashPod(g.scanner.uniform_separation_blend, h);
        h = hashPod(g.scanner.unmix_density_scale, h);
        h = hashPod(g.scanner.record_gains, h);
        h = hashPod(g.scanner.dye_peaks_scale, h);
        h = hashPod(g.scanner.has_balance_lut, h);
        if (g.scanner.has_balance_lut) {
            h = hashPod(g.scanner.balance_max_d, h);
            h = hashPod(g.scanner.balance_lut, h);
        }
        h = hashPod(g.scanner.use_sample_bounds, h);
        if (g.scanner.use_sample_bounds) {
            h = hashPod(g.scanner.min_sample_rgb, h);
            h = hashPod(g.scanner.max_sample_rgb, h);
            h = hashPod(g.scanner.opaque_density, h);
        }
        h = hashPod(g.scanner.chroma_denoise, h);
        h = hashPod(g.scanner.luma_denoise, h);
        h = hashPod(g.scanner.denoise_detail, h);
        h = hashPod(g.scanner.denoise_size, h);
    }
    return h;
}

// Grain-off, resolution-independent, seed-independent upstream key for Stage 1 canonical metering!
// Explicitly EXCLUDES out_w, out_h, roi, export_width_px, frame_seed, enable_grain, all grain sliders,
// and scan denoise sliders so preview/export/tiled/grain-on/grain-off always share identical ToneState!
uint64_t hashMeterUpstreamKey(uint64_t input_tex_id, uint64_t input_hash,
                              uint32_t in_w, uint32_t in_h,
                              const UnifiedGraphConfig& g) noexcept
{
    uint64_t h = 0x5E55BEEFull;
    h = hashPod(input_tex_id, h);
    h = hashPod(input_hash, h);
    h = hashPod(in_w, h);
    h = hashPod(in_h, h);
    h = hashPod(g.producer, h);

    if (g.producer == ProducerKind::Simulate) {
        h = hashPod(g.lens.filter_preset, h);
        h = hashPod(g.lens.filter_metering, h);
        if (g.lens.filter_preset == WrattenFilterPreset::CustomSpectrum) {
            h = hashPod(g.lens.custom_filter_trans, h);
        }
        h = hashPod(g.lens.bloom_strength, h);
        h = hashPod(g.lens.bloom_sigma_px, h);
        h = hashPod(g.lens.bloom_threshold, h);
        h = hashPod(g.lens.veiling_glare, h);
        h = hashPod(g.lens.vignette_cos4_power, h);
        h = hashPod(g.lens.mean_scene_rgb, h);
        h = hashPod(g.lens.lens_mtf_sigma_mm, h);
        h = hashPod(g.lens.lens_glare_strength, h);
        h = hashPod(g.lens.lens_glare_sigma_mm, h);
        h = hashPod(g.lens.gate_width_mm, h);

        h = fnv1a(g.simulate.stock_id.data(), g.simulate.stock_id.size(), h);
        h = hashPod(g.simulate.exposure_ev, h);
        h = hashPod(g.simulate.push_pull_stops, h);
        h = hashPod(g.simulate.enable_mtf, h);
        h = hashPod(g.simulate.enable_halation, h);
        h = hashPod(g.simulate.enable_dir, h);
        h = hashPod(g.simulate.bleach_bypass, h);
        h = hashPod(g.simulate.gate_width_mm, h);
        h = hashPod(g.simulate.gate_height_mm, h);
        h = hashPod(g.simulate.match_working_white_balance, h);
        if (g.simulate.camera_sensor.active) {
            h = hashPod(g.simulate.camera_sensor.active, h);
            h = hashPod(g.simulate.camera_sensor.input_is_camera_linear, h);
            h = hashPod(g.simulate.camera_sensor.camera_ssf, h);
            h = hashPod(g.simulate.camera_sensor.capture_illum, h);
            h = hashPod(g.simulate.camera_sensor.luma_weights, h);
        }
        h = hashPod(g.simulate.wb_gains, h);
        h = hashPod(g.simulate.halation_scale, h);
        h = hashPod(g.simulate.emulsion_glow_scale, h);
        h = hashPod(g.simulate.halation_near_share, h);
        h = hashPod(g.simulate.dir_scale, h);
        h = hashPod(g.simulate.camera_preflash, h);
        h = hashPod(g.simulate.hdr_headroom, h);
        h = hashPod(g.simulate.hdr_range, h);
        h = hashPod(g.simulate.hdr_rolloff, h);
        h = hashPod(g.simulate.scene_highlights, h);
        h = hashPod(g.simulate.scene_shadows, h);
        h = hashPod(g.simulate.scene_saturation_offset, h);
        h = hashPod(g.simulate.scene_vibrance, h);
        h = hashPod(g.simulate.scene_tone_key, h);
        h = hashPod(g.simulate.halation_return_ratio, h);
        h = hashPod(g.simulate.halation_source_colour, h);
        h = hashPod(g.simulate.halation_haze_mm, h);
        h = hashPod(g.simulate.halation_rgb_gain, h);
        h = hashPod(g.simulate.anti_halation_scale, h);
        h = hashPod(g.simulate.base_thickness_scale, h);
        h = hashPod(g.simulate.base_thickness_um_override, h);
        h = hashPod(g.simulate.base_refractive_index_override, h);
        h = hashPod(g.simulate.base_support_mode, h);
        h = hashPod(g.simulate.pressure_plate_reflectance, h);
        h = hashPod(g.simulate.coupler_self_scale, h);
        h = hashPod(g.simulate.coupler_reach_scale, h);
        h = hashPod(g.simulate.coupler_rg_scale, h);
        h = hashPod(g.simulate.coupler_gb_scale, h);
        h = hashPod(g.simulate.chromatic_fringe_amount, h);
        h = hashPod(g.simulate.chromatic_fringe_radius_mm, h);
        h = hashPod(g.simulate.curve_logh_shift, h);
        h = hashPod(g.simulate.curve_fog_d, h);
        h = hashPod(g.simulate.print_correction, h);
        h = hashPod(g.simulate.gate_rect_px, h);
        h = hashPod(g.simulate.gate_radius_px, h);
        h = hashPod(g.simulate.gate_corner_px, h);
        h = hashPod(g.simulate.gate_tooth_px, h);
        h = hashPod(g.simulate.carrier_rect_px, h);
        h = hashPod(g.simulate.carrier_corner_px, h);
        h = hashPod(g.simulate.carrier_shadow_radius_px, h);
        h = hashPod(g.simulate.carrier_filing_depth_px, h);
        h = hashPod(g.simulate.carrier_filing_cell_px, h);
        h = graph::hashLightLeak(g.simulate.light_leak, h);
    } else {
        h = hashPod(g.scanner.tier, h);
        h = fnv1a(g.scanner.target_stock_id.data(), g.scanner.target_stock_id.size(), h);
        h = hashPod(g.scanner.generic_family, h);
        h = hashPod(g.scanner.backlight_kind, h);
        h = hashPod(g.scanner.sensor_kind, h);
        if (g.scanner.backlight_kind == ScannerBacklightKind::CustomSpectrum) {
            h = hashPod(g.scanner.custom_lamp, h);
        }
        if (g.scanner.sensor_kind == ScannerSensorKind::CustomSensitivities) {
            h = hashPod(g.scanner.custom_sensor, h);
        }
        h = hashPod(g.scanner.anchor_mode, h);
        h = hashPod(g.scanner.flat_field_gain, h);
        h = hashPod(g.scanner.stray_light_rgb, h);
        h = hashPod(g.scanner.clear_base_rgb, h);
        h = hashPod(g.scanner.scanner_callier_alpha, h);
        h = hashPod(g.scanner.color_separation, h);
        h = hashPod(g.scanner.gate_width_mm, h);
        h = hashPod(g.scanner.gate_height_mm, h);
        h = hashPod(g.scanner.use_custom_effective_response, h);
        if (g.scanner.use_custom_effective_response) {
            h = hashPod(g.scanner.custom_effective_response, h);
        }
        h = hashPod(g.scanner.use_custom_unmix_matrix, h);
        if (g.scanner.use_custom_unmix_matrix) {
            h = hashPod(g.scanner.custom_unmix_matrix, h);
        }
        h = hashPod(g.scanner.force_linear_unmix, h);
        h = hashPod(g.scanner.uniform_separation_blend, h);
        h = hashPod(g.scanner.unmix_density_scale, h);
        h = hashPod(g.scanner.record_gains, h);
        h = hashPod(g.scanner.dye_peaks_scale, h);
        h = hashPod(g.scanner.has_balance_lut, h);
        if (g.scanner.has_balance_lut) {
            h = hashPod(g.scanner.balance_max_d, h);
            h = hashPod(g.scanner.balance_lut, h);
        }
        h = hashPod(g.scanner.use_sample_bounds, h);
        if (g.scanner.use_sample_bounds) {
            h = hashPod(g.scanner.min_sample_rgb, h);
            h = hashPod(g.scanner.max_sample_rgb, h);
            h = hashPod(g.scanner.opaque_density, h);
        }
    }
    return h;
}

SolverMediumKind toSolverMediumKind(SessionMediumKind m) noexcept {
    switch (m) {
        case SessionMediumKind::TransmissionPrint:    return SolverMediumKind::TransmissionPrint;
        case SessionMediumKind::ReflectionPaperColor: return SolverMediumKind::ReflectionPaper;
        case SessionMediumKind::ReflectionPaperVC:    return SolverMediumKind::ReflectionPaper;
        case SessionMediumKind::DigitalOutput:        return SolverMediumKind::DigitalOutput;
        case SessionMediumKind::DirectView:           return SolverMediumKind::DirectView;
        case SessionMediumKind::LabScan:              return SolverMediumKind::ReflectionPaper;
        case SessionMediumKind::Telecine:             return SolverMediumKind::ReflectionPaper;
    }
    return SolverMediumKind::DirectView;
}

float solveSessionAutoExposure(const FilmStats& stats,
                               const FilmMaterial& mat,
                               ExposureReference exp_ref,
                               SessionMediumKind medium,
                               const SolverMediumProfile* target_medium = nullptr,
                               bool force_meter = false) noexcept
{
    MediumSolverControls ctrl{};
    ctrl.kind = toSolverMediumKind(medium);
    OutputSolvers::solveAutoExposure(stats, mat, exp_ref, force_meter, ctrl, 0.0f, target_medium);
    switch (ctrl.kind) {
        case SolverMediumKind::TransmissionPrint: return ctrl.print_exposure_ev;
        case SolverMediumKind::ReflectionPaper:   return ctrl.paper_exposure_ev;
        case SolverMediumKind::DigitalOutput:     return ctrl.digital_exposure_ev;
        case SolverMediumKind::DirectView:        return ctrl.direct_view_gain_ev;
    }
    return 0.0f;
}

std::array<float, 3> evalDigitalReceiverLogH(const FilmMaterial& mat,
                                             const std::array<float, 3>& density,
                                             float callier_blend) noexcept
{
    const auto recv_sens = canonicalDigitalReceiverSens(mat.polarity);
    const auto& lamp = illuminantD65Norm();
    constexpr double kLn10Val = 2.3025850929940457;
    std::array<float, 3> out{0.0f, 0.0f, 0.0f};
    for (int c = 0; c < 3; ++c) {
        double e = 0.0;
        for (size_t w = 0; w < kSpectralBands; ++w) {
            double D = mat.base_mask_spectrum[w];
            if (mat.layout == DensityLayout::MonoSilver) {
                double q0 = 1.0 + callier_blend * (mat.callier_q[0] - 1.0);
                D += q0 * density[0] * mat.unit_dyes[0][w];
            } else {
                for (int k = 0; k < 3; ++k) {
                    double qk = 1.0 + callier_blend * (mat.callier_q[k] - 1.0);
                    D += qk * density[k] * mat.unit_dyes[k][w];
                }
            }
            e += static_cast<double>(lamp[w]) * std::exp(-D * kLn10Val) * static_cast<double>(recv_sens[c][w]);
        }
        out[c] = static_cast<float>(std::log10(std::max(e, 1e-12)));
    }
    return out;
}

// Per-frame Digital Reference Auto Levels solver matching DigitalReferenceReceiver:
// places the frame's highlight (bounded 2.5..3.5 stops above median, max 2.5-stop lift) on gradedWhiteRead
// (-0.5948) and balances color negatives 50% toward neutral at the frame's median.
std::array<float, 3> solveDigitalAutoLevels(const FilmStats& stats,
                                            const FilmMaterial& mat,
                                            const ResolvedFilmStock* opt_stock,
                                            const AssetPackView& pack,
                                            float callier_blend) noexcept
{
    std::array<float, 3> shift{0.0f, 0.0f, 0.0f};
    if (stats.valid_pixel_count == 0 || mat.polarity != FilmPolarity::Negative) return shift;

    const bool isMono = (mat.layout == DensityLayout::MonoSilver);
    const int ch = isMono ? 0 : 1;

    std::array<float, 3> anchorLH{0.0f, 0.0f, 0.0f};
    float nominalGamma = 0.65f;
    std::array<float, 3> baseLH{0.0f, 0.0f, 0.0f};
    std::array<float, 3> medLH{0.0f, 0.0f, 0.0f};
    std::array<float, 3> hiLH{0.0f, 0.0f, 0.0f};

    std::array<float, 3> medD = isMono
        ? std::array<float, 3>{stats.p50_d[0], stats.p50_d[0], stats.p50_d[0]}
        : std::array<float, 3>{stats.p50_d[0], stats.p50_d[1], stats.p50_d[2]};
    std::array<float, 3> hiD = isMono
        ? std::array<float, 3>{stats.p99_d[0], stats.p99_d[0], stats.p99_d[0]}
        : std::array<float, 3>{stats.p99_d[0], stats.p99_d[1], stats.p99_d[2]};

    if (!isMono) {
        std::array<Spectrum81, 3> paperSens = isoStatusMWeights();
        if (auto edge = pack.resolveReflectionPaper("ektacolor-edge");
            edge && !edge->components.empty() && edge->components[0].spectral_sensitivities.size() == 3) {
            paperSens = {
                edge->components[0].spectral_sensitivities[0],
                edge->components[0].spectral_sensitivities[1],
                edge->components[0].spectral_sensitivities[2]
            };
        }
        Spectrum81 eqEnergy{};
        eqEnergy.fill(1.0f);
        std::array<float, 3> unusedAnchor{};
        computeDigitalAnchorAndGamma(mat, opt_stock, eqEnergy, paperSens, callier_blend, unusedAnchor, nominalGamma);

        constexpr double kLn10Val = 2.3025850929940457;
        const double q0 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[0] - 1.0);
        const double q1 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[1] - 1.0);
        const double q2 = 1.0 + std::clamp(static_cast<double>(callier_blend), 0.0, 1.0) * (mat.callier_q[2] - 1.0);
        auto evalPaperE = [&](const std::array<float, 3>& d) -> std::array<double, 3> {
            std::array<double, 3> e{0.0, 0.0, 0.0};
            for (size_t w = 0; w < kSpectralBands; ++w) {
                const double D = static_cast<double>(mat.base_mask_spectrum[w])
                               + q0 * d[0] * static_cast<double>(mat.unit_dyes[0][w])
                               + q1 * d[1] * static_cast<double>(mat.unit_dyes[1][w])
                               + q2 * d[2] * static_cast<double>(mat.unit_dyes[2][w]);
                const double t = std::exp(-D * kLn10Val);
                e[0] += t * static_cast<double>(paperSens[0][w]);
                e[1] += t * static_cast<double>(paperSens[1][w]);
                e[2] += t * static_cast<double>(paperSens[2][w]);
            }
            return e;
        };
        const auto midE = evalPaperE({mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]});
        DigitalReferenceUnmixer unmixer(paperSens);
        auto evalUnmixed = [&](const std::array<float, 3>& d) -> std::array<float, 3> {
            const auto e = evalPaperE(d);
            return unmixer.read({
                static_cast<float>(std::log10(std::max(e[0], 1e-12) / std::max(midE[0], 1e-12))),
                static_cast<float>(std::log10(std::max(e[1], 1e-12) / std::max(midE[1], 1e-12))),
                static_cast<float>(std::log10(std::max(e[2], 1e-12) / std::max(midE[2], 1e-12)))
            });
        };
        anchorLH = {0.0f, 0.0f, 0.0f};
        baseLH   = evalUnmixed({0.0f, 0.0f, 0.0f});
        medLH    = evalUnmixed(medD);
        hiLH     = evalUnmixed(hiD);
    } else {
        computeDigitalAnchorAndGamma(mat, opt_stock, illuminantD65Norm(),
                                     canonicalDigitalReceiverSens(mat.polarity),
                                     callier_blend, anchorLH, nominalGamma);
        baseLH = evalDigitalReceiverLogH(mat, {0.0f, 0.0f, 0.0f}, callier_blend);
        medLH  = evalDigitalReceiverLogH(mat, medD, callier_blend);
        hiLH   = evalDigitalReceiverLogH(mat, hiD, callier_blend);
    }

    const float baseG = std::max(baseLH[ch] - anchorLH[ch], 0.05f);
    const float scale = 0.73f / baseG;
    const float stopLev = scale * std::clamp(nominalGamma, 0.25f, 3.0f) * kLog10Of2;

    const float medLev = scale * (medLH[ch] - anchorLH[ch]);
    const float hiLev  = scale * (hiLH[ch] - anchorLH[ch]);

    // Hold white 2.5..3.5 stops brighter (more negative in read units) than median.
    const float whiteLev = std::clamp(hiLev, medLev - 3.5f * stopLev, medLev - 2.5f * stopLev);
    constexpr float kGradedWhiteRead = (0.02f - 0.46f) * (0.73f / 0.54f); // -0.5948148
    const float retimeShift = std::clamp(kGradedWhiteRead - whiteLev, -2.5f * stopLev, 4.0f * stopLev);

    if (isMono) {
        shift = {retimeShift, retimeShift, retimeShift};
    } else {
        // Pull red and blue 50% toward neutral at the frame's median (capped at +/-2 stops).
        const float castR = std::clamp(scale * ((medLH[0] - anchorLH[0]) - (medLH[1] - anchorLH[1])),
                                       -2.0f * stopLev, 2.0f * stopLev);
        const float castB = std::clamp(scale * ((medLH[2] - anchorLH[2]) - (medLH[1] - anchorLH[1])),
                                       -2.0f * stopLev, 2.0f * stopLev);
        shift[0] = retimeShift - 0.5f * castR;
        shift[1] = retimeShift;
        shift[2] = retimeShift - 0.5f * castB;
    }
    return shift;
}

// Positive slide Auto Levels: lift brightest content (p01_d = lowest density) to display white,
// clamped to [0, +3.0 EV] above clear-base normalization (matches DigitalReferenceReceiver.positiveLiftLimit).
float solvePositiveAutoLevelsEV(const FilmStats& stats, const FilmMaterial& mat) noexcept
{
    if (stats.valid_pixel_count == 0 || mat.polarity != FilmPolarity::Positive) return 0.0f;
    const int ch = (mat.layout == DensityLayout::MonoSilver) ? 0 : 1;
    const float minD = std::max(stats.p01_d[ch], 0.0f);
    return std::clamp(minD / kLog10Of2, 0.0f, 3.0f);
}

SolverMediumProfile resolveSessionSolverProfile(const AssetPackView& pack,
                                                const FilmMaterial& source_mat,
                                                const UnifiedGraphConfig& graph) noexcept
{
    if (graph.medium == SessionMediumKind::TransmissionPrint) {
        if (auto pr = pack.resolveTransmissionPrint(graph.transmission_print.print_id)) {
            return makeSolverMediumProfile(source_mat, *pr, graph.transmission_print);
        }
    } else if (graph.medium == SessionMediumKind::ReflectionPaperColor) {
        if (auto pa = pack.resolveReflectionPaper(graph.paper_color.paper_id)) {
            return makeSolverMediumProfile(*pa, graph.paper_color);
        }
    } else if (graph.medium == SessionMediumKind::ReflectionPaperVC) {
        if (auto pa = pack.resolveReflectionPaper(graph.paper_vc.paper_id)) {
            return makeSolverMediumProfile(*pa, graph.paper_vc);
        }
    }
    return {};
}

float medianOf(std::vector<float>& vals) noexcept {
    if (vals.empty()) return 0.0f;
    std::sort(vals.begin(), vals.end());
    size_t mid = vals.size() / 2;
    if ((vals.size() & 1u) != 0u) return vals[mid];
    return 0.5f * (vals[mid - 1] + vals[mid]);
}

std::vector<Float4> buildPrintCurve256(const std::array<SampledCurve1D, 3>& curves, float& lhMin, float& lhMax) {
    lhMin = -1.5f;
    lhMax =  1.5f;
    if (!curves[0].log_h.empty()) {
        lhMin = std::min({curves[0].log_h.front(), curves[1].log_h.front(), curves[2].log_h.front()});
        lhMax = std::max({curves[0].log_h.back(),  curves[1].log_h.back(),  curves[2].log_h.back()});
    }
    std::vector<Float4> tbl(256);
    for (int i = 0; i < 256; ++i) {
        float lh = lhMin + (lhMax - lhMin) * (static_cast<float>(i) / 255.0f);
        tbl[i] = {curves[0].evaluate(lh), curves[1].evaluate(lh), curves[2].evaluate(lh), 0.0f};
    }
    return tbl;
}

// Table sizes of the real-time stream path (see StreamBake*.slang).
constexpr uint32_t kBakedLumaNodes    = 97u;
constexpr uint32_t kBakedChromaNodes  = 65u;    // odd, so neutral falls on a node
constexpr uint32_t kBakedDeliverSide  = 65u;
constexpr uint32_t kBakedDeliverMono  = 1024u;
constexpr uint32_t kBakedCurveWidth   = 511u;   // twice the 256-entry film curve, sharing its nodes
constexpr uint32_t kBakedDirRows      = 32u;    // steps of coupler inhibition around the pixel, per layer
constexpr uint32_t kGrainLevelSteps   = 16u;    // table entries per grain level
constexpr uint32_t kGrainLevelEntries = 15u * kGrainLevelSteps + 1u;
constexpr float    kGrainHexSpacingMM = 0.34f;  // evalEmulsionVoronoiSimplexStream

// How StreamPackGrain lays the grain out at a given scale (pixels per film millimetre, grain size included).
struct PackedGrainLayout {
    PackGrainParamsGPU pack{};
    bool               fits = false;
};

PackedGrainLayout packedGrainLayout(float px_per_mm_x, float px_per_mm_y, bool isotropic, uint32_t atlas_side) {
    // One grain tile in whole pixels, and enough sub-pixel phases of it to keep the atlas's detail.
    PackedGrainLayout l{};
    l.pack.tile_w = static_cast<uint32_t>(std::lround(px_per_mm_x * grain::kEmulsionPeriodMM));
    l.pack.tile_h = isotropic ? l.pack.tile_w : static_cast<uint32_t>(std::lround(px_per_mm_y * grain::kEmulsionPeriodMM));
    const uint32_t tileMin = std::min(l.pack.tile_w, l.pack.tile_h), tileMax = std::max(l.pack.tile_w, l.pack.tile_h);
    l.pack.phases = std::clamp((atlas_side + tileMin / 2u) / std::max(tileMin, 1u), 1u, 4u);
    // A cell takes the pixels whose barycentric weight for it is above 0.318, and the bend adds 0.16.
    l.pack.border = static_cast<uint32_t>(std::ceil(0.85f * kGrainHexSpacingMM * std::max(px_per_mm_x, px_per_mm_y))) + 1u;
    l.fits = tileMin >= 1u && 4u * l.pack.phases * (tileMax + 2u * l.pack.border) <= 4096u;
    return l;
}

template <typename T>
void uploadExistingPod(IGpuDevice& dev, GpuBufferHandle buf, const T& pod) {
    dev.uploadBuffer(buf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&pod), sizeof(T)));
}

// Arbitrary-scale GPU box/bilinear resampler using ResampleLinear.slang.
// Automatically chains bounded <=16x intermediate passes on extreme downscales (e.g. 16384^2 -> 1x1)
// to maintain exact FP32 accumulation precision and sub-millisecond GPU latency without stalls.
GpuTextureHandle resampleTextureTo(IGpuDevice& dev,
                                   GpuTextureHandle src,
                                   uint32_t dst_w,
                                   uint32_t dst_h,
                                   double& accum_gpu_ms)
{
    TextureDesc sd = dev.textureDesc(src);
    if (sd.width == 0 || sd.height == 0 || dst_w == 0 || dst_h == 0) return {};

    auto pso = dev.createComputePipeline("resample_linear", "resampleLinear", false);
    if (!pso.valid()) return {};

    constexpr uint32_t kMaxStepRatio = 16u;
    struct ResampleStep {
        uint32_t src_w, src_h, dst_w, dst_h;
        GpuTextureHandle dst_tex{};
        GpuBufferHandle  ubo{};
    };
    std::vector<ResampleStep> steps;
    uint32_t curW = sd.width;
    uint32_t curH = sd.height;
    do {
        uint32_t nextW = (curW > dst_w * kMaxStepRatio) ? std::max(dst_w, (curW + kMaxStepRatio - 1u) / kMaxStepRatio) : dst_w;
        uint32_t nextH = (curH > dst_h * kMaxStepRatio) ? std::max(dst_h, (curH + kMaxStepRatio - 1u) / kMaxStepRatio) : dst_h;
        ResampleStep step{curW, curH, nextW, nextH, {}, {}};
        step.dst_tex = dev.createTexture({
            nextW, nextH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
            TextureUsage::Sampled | TextureUsage::Storage, "ResampledInput"
        });
        PyramidDownsampleParamsGPU rp{curW, curH, nextW, nextH};
        step.ubo = dev.createBuffer({sizeof(rp), BufferUsage::Uniform | BufferUsage::CopyDst, "ResampleUBO"});
        if (!step.dst_tex.valid() || !step.ubo.valid()) {
            if (step.dst_tex.valid()) dev.destroyTexture(step.dst_tex);
            if (step.ubo.valid()) dev.destroyBuffer(step.ubo);
            for (auto& prev : steps) {
                dev.destroyTexture(prev.dst_tex);
                dev.destroyBuffer(prev.ubo);
            }
            return {};
        }
        dev.uploadBuffer(step.ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&rp), sizeof(rp)));
        steps.push_back(step);
        curW = nextW;
        curH = nextH;
    } while (curW != dst_w || curH != dst_h);

    DispatchStats st{};
    bool ok = dev.submitAndWait([&](IGpuCommandEncoder& enc) {
        GpuTextureHandle inTex = src;
        for (const auto& step : steps) {
            BufferBinding b[1] = {{step.ubo, 0}};
            TextureBinding t[2] = {{inTex}, {step.dst_tex}};
            enc.dispatchCompute(pso, {b, t, {}}, step.dst_w, step.dst_h, 1, 16, 16, 1);
            inTex = step.dst_tex;
        }
    }, &st);
    accum_gpu_ms += st.gpu_ms;

    for (size_t i = 0; i < steps.size(); ++i) {
        dev.destroyBuffer(steps[i].ubo);
        if (!ok || i + 1 < steps.size()) {
            dev.destroyTexture(steps[i].dst_tex);
        }
    }
    return ok ? steps.back().dst_tex : GpuTextureHandle{};
}

// Downsample input cleanly to max_edge preserving exact aspect ratio (matches canonical proxy rule!)
GpuTextureHandle buildCanonicalProxyInput(IGpuDevice& dev,
                                          GpuTextureHandle src,
                                          uint32_t max_edge,
                                          bool& out_owns_tex,
                                          double& accum_gpu_ms)
{
    TextureDesc sd = dev.textureDesc(src);
    if (sd.width == 0 || sd.height == 0) {
        out_owns_tex = false;
        return {};
    }
    if (sd.width <= max_edge && sd.height <= max_edge) {
        out_owns_tex = false;
        return src;
    }

    double scale = static_cast<double>(max_edge) / static_cast<double>(std::max(sd.width, sd.height));
    uint32_t pw = std::max(1u, static_cast<uint32_t>(std::lround(sd.width  * scale)));
    uint32_t ph = std::max(1u, static_cast<uint32_t>(std::lround(sd.height * scale)));
    auto dst = resampleTextureTo(dev, src, pw, ph, accum_gpu_ms);
    out_owns_tex = dst.valid();
    return dst;
}

float computeSceneKPerStop(const FilmMaterial& src) noexcept {
    if (src.polarity == FilmPolarity::Positive) {
        const float g = (src.nominal_midtone_gamma > 0.1f)
            ? std::clamp(src.nominal_midtone_gamma, 0.85f, 1.95f) : 1.85f;
        return std::clamp(g * kLog10Of2, 0.25f, 0.58f);
    }
    const float g = (src.nominal_midtone_gamma > 0.1f)
        ? std::clamp(src.nominal_midtone_gamma, 0.45f, 0.95f) : 0.65f;
    return std::clamp(g * kLog10Of2, 0.13f, 0.28f);
}

} // namespace

// ============================================================================
// RenderContext
// ============================================================================
RenderContext::RenderContext(std::unique_ptr<IGpuDevice> device,
                             AssetPackView pack,
                             size_t lut_cache_entries,
                             uint64_t transient_pool_budget_bytes)
    : owned_device_(std::move(device))
    , device_(*owned_device_)
    , pack_(std::move(pack))
    , runtime_(device_, pack_, lut_cache_entries, transient_pool_budget_bytes)
    , print_pipe_(device_, pack_, runtime_.lutCache(), runtime_.transientPool())
    , scanner_(device_, pack_)
    , lens_pipe_(device_, runtime_.transientPool())
    , finish_pipe_(device_)
{}

RenderContext::RenderContext(IGpuDevice& device,
                             AssetPackView pack,
                             size_t lut_cache_entries,
                             uint64_t transient_pool_budget_bytes)
    : owned_device_(nullptr)
    , device_(device)
    , pack_(std::move(pack))
    , runtime_(device_, pack_, lut_cache_entries, transient_pool_budget_bytes)
    , print_pipe_(device_, pack_, runtime_.lutCache(), runtime_.transientPool())
    , scanner_(device_, pack_)
    , lens_pipe_(device_, runtime_.transientPool())
    , finish_pipe_(device_)
{}

bool RenderContext::prewarmAllPipelines(bool fail_on_archive_miss) {
    // A pipeline that failed leaves its handle behind, so this context stays unready.
    if (pipelines_failed_) return false;
    // An archive check stays in order, so the first miss is the one named.
    if (!fail_on_archive_miss) device_.beginPipelineBatch();
    bool ok = runtime_.prewarmPipelines(fail_on_archive_miss);
    ok &= print_pipe_.initPipelines(fail_on_archive_miss);
    ok &= scanner_.initPipelines(fail_on_archive_miss);
    ok &= lens_pipe_.initPipelines(fail_on_archive_miss);
    ok &= finish_pipe_.initPipelines(fail_on_archive_miss);
    if (!fail_on_archive_miss && !device_.endPipelineBatch()) {
        pipelines_failed_ = true;
        ok = false;
    }
    return ok;
}

// ============================================================================
// StillSession
// ============================================================================
StillSession::StillSession(RenderContext& ctx, uint32_t max_proxy_edge)
    : ctx_(ctx)
    , max_proxy_edge_(std::clamp(max_proxy_edge, 64u, 4096u))
    , seen_stock_generation_(ctx.pack().runtimeStockGeneration())
{}

StillSession::~StillSession() {
    invalidateCache();
}

void StillSession::invalidateCache() {
    if (owned_dev_tex_.valid()) {
        ctx_.device().destroyTexture(owned_dev_tex_);
    }
    if (owned_meter_tex_.valid()) {
        ctx_.device().destroyTexture(owned_meter_tex_);
    }
    owned_dev_tex_     = {};
    cached_dev_        = {};
    dev_key_           = 0;
    dev_apron_x_       = 0;
    dev_apron_y_       = 0;
    owned_meter_tex_   = {};
    meter_dev_         = {};
    meter_key_         = 0;
    meter_input_w_     = 0;
    meter_input_h_     = 0;
    tone_metrics_key_  = 0;
    cached_tone_metrics_ = {};
    cached_tone_cal_     = {};
    cached_digital_k_per_stop_ = 0.18f;
    cached_tone_surface_refl_  = 0.0f;
    cached_tone_is_mono_       = false;
    last_tone_state_   = {};
    last_auto_shift_   = {};
    proxy_key_         = 0;
    skipped_proxy_key_ = 0;
    proxy_stats_       = {};
    proxy_mat_.reset();
}

bool StillSession::ensureCanonicalProxy(GpuTextureHandle input_tex,
                                        uint64_t input_content_hash,
                                        const UnifiedGraphConfig& graph,
                                        bool& out_hit,
                                        double& accum_gpu_ms)
{
    TextureDesc sd = ctx_.device().textureDesc(input_tex);
    if (sd.width == 0 || sd.height == 0) return false;

    // W12: When the host supplies a non-zero content hash identifying the pixels, omit the
    // ephemeral texture handle ID from the cache key so re-uploaded identical frames hit cache.
    const uint64_t texKey = (input_content_hash != 0) ? 0ull : input_tex.id;
    uint64_t key = hashUpstreamKey(texKey, input_content_hash, sd.width, sd.height, 0u, 0u, graph, false, {});
    if (input_content_hash != 0 && proxy_key_ == key && proxy_mat_ && proxy_stats_.valid_pixel_count > 0) {
        out_hit = true;
        return true;
    }
    out_hit = false;

    bool ownsProxyIn = false;
    GpuTextureHandle proxyIn = buildCanonicalProxyInput(ctx_.device(), input_tex,
                                                        max_proxy_edge_, ownsProxyIn, accum_gpu_ms);
    if (!proxyIn.valid()) return false;

    TextureDesc pd = ctx_.device().textureDesc(proxyIn);
    GpuTextureHandle lensTmp{};
    GpuTextureHandle effectiveIn = proxyIn;

    if (graph.producer == ProducerKind::Simulate && graph.lens.isActive()) {
        lensTmp = ctx_.device().createTexture({
            pd.width, pd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
            TextureUsage::Sampled | TextureUsage::Storage, "ProxyLensOut"
        });
        FilmLensConfig effLens = graph.lens;
        if (graph.simulate.gate_width_mm > 0.5f) {
            effLens.gate_width_mm = graph.simulate.gate_width_mm;
        } else if (effLens.gate_width_mm <= 0.5f) {
            if (auto st = ctx_.pack().resolveFilmStock(graph.simulate.stock_id, graph.simulate.push_pull_stops)) {
                effLens.gate_width_mm = std::max(st->default_gauge_mm_w, 1.0f);
            }
        }
        double lMs = 0.0;
        bool lok = lensTmp.valid() && ctx_.lensPipeline().apply(proxyIn, effLens, lensTmp, &lMs, sd.width);
        accum_gpu_ms += lMs;
        if (!lok) {
            if (lensTmp.valid()) ctx_.device().destroyTexture(lensTmp);
            if (ownsProxyIn) ctx_.device().destroyTexture(proxyIn);
            return false;
        }
        effectiveIn = lensTmp;
    }

    bool ok = false;
    DevelopedFilm proxyDev{};
    GpuTextureHandle ownedProxyDevTex{};

    if (graph.producer == ProducerKind::Scan) {
        // Keep auto-exposure/timing stats invariant to scan denoise sliders.
        auto statsScanner = graph.scanner;
        statsScanner.chroma_denoise = 0.0f;
        statsScanner.luma_denoise   = 0.0f;
        auto sr = ctx_.scannerPipeline().scanToDevelopedFilm(effectiveIn, statsScanner);
        accum_gpu_ms += sr.gpu_ms;
        if (sr.ok && sr.developed.density_tex.valid()) {
            proxyDev = sr.developed;
            ownedProxyDevTex = {sr.developed.density_tex.id};
            ok = ctx_.printPipeline().computeFilmStats(proxyDev, proxy_stats_);
        }
    } else {
        RenderRequest req{};
        req.scene_tex          = effectiveIn;
        req.scene_content_hash = key ^ 0x99990001ull;
        req.simulate           = graph.simulate;
        req.simulate.lens_filter = film::lens::lensFilterSpectrum(graph.lens);
        // Scale camera gate & carrier coordinates when canonical stats run on a downsampled proxy!
        if (pd.width != sd.width || pd.height != sd.height) {
            const float sx = static_cast<float>(pd.width)  / std::max(static_cast<float>(sd.width), 1.0f);
            const float sy = static_cast<float>(pd.height) / std::max(static_cast<float>(sd.height), 1.0f);
            const float sc = 0.5f * (sx + sy);
            req.simulate.gate_rect_px[0] *= sx;
            req.simulate.gate_rect_px[1] *= sy;
            req.simulate.gate_rect_px[2] *= sx;
            req.simulate.gate_rect_px[3] *= sy;
            if (req.simulate.gate_radius_px >= 0.0f) req.simulate.gate_radius_px *= sc;
            req.simulate.gate_corner_px *= sc;
            req.simulate.gate_tooth_px *= sc;
            req.simulate.carrier_rect_px[0] *= sx;
            req.simulate.carrier_rect_px[1] *= sy;
            req.simulate.carrier_rect_px[2] *= sx;
            req.simulate.carrier_rect_px[3] *= sy;
            req.simulate.carrier_corner_px *= sc;
            if (req.simulate.carrier_shadow_radius_px >= 0.0f) req.simulate.carrier_shadow_radius_px *= sc;
            req.simulate.carrier_filing_depth_px *= sc;
            req.simulate.carrier_filing_cell_px  = std::max(req.simulate.carrier_filing_cell_px * sc, 1.0f);
        }
        auto dr = ctx_.runtime().developToOwnedFilm(req);
        accum_gpu_ms += dr.develop_gpu_ms;
        if (dr.ok && dr.developed.density_tex.valid()) {
            proxyDev = dr.developed;
            ownedProxyDevTex = {dr.developed.density_tex.id};
            uint32_t vx0 = 0u, vy0 = 0u, vx1 = pd.width, vy1 = pd.height;
            if (req.simulate.gate_radius_px >= 0.0f) {
                uint32_t gx0 = static_cast<uint32_t>(std::clamp(std::lround(req.simulate.gate_rect_px[0]), 0L, static_cast<long>(pd.width)));
                uint32_t gy0 = static_cast<uint32_t>(std::clamp(std::lround(req.simulate.gate_rect_px[1]), 0L, static_cast<long>(pd.height)));
                uint32_t gx1 = static_cast<uint32_t>(std::clamp(std::lround(req.simulate.gate_rect_px[2]), 0L, static_cast<long>(pd.width)));
                uint32_t gy1 = static_cast<uint32_t>(std::clamp(std::lround(req.simulate.gate_rect_px[3]), 0L, static_cast<long>(pd.height)));
                if (gx1 > gx0 && gy1 > gy0) {
                    vx0 = gx0; vy0 = gy0; vx1 = gx1; vy1 = gy1;
                }
            }
            ok = ctx_.printPipeline().computeFilmStats(proxyDev, proxy_stats_, vx0, vy0, vx1, vy1);
        }
    }

    if (ownedProxyDevTex.valid()) ctx_.device().destroyTexture(ownedProxyDevTex);
    if (lensTmp.valid()) ctx_.device().destroyTexture(lensTmp);
    if (ownsProxyIn) ctx_.device().destroyTexture(proxyIn);

    if (!ok || !proxyDev.material) return false;
    proxy_key_     = key;
    proxy_mat_     = proxyDev.material;
    proxy_exp_ref_ = proxyDev.exposure_ref;
    return true;
}

bool StillSession::ensureCanonicalMeterFilm(GpuTextureHandle input_tex,
                                            uint64_t input_content_hash,
                                            const UnifiedGraphConfig& graph,
                                            double& accum_gpu_ms)
{
    TextureDesc sd = ctx_.device().textureDesc(input_tex);
    if (sd.width == 0 || sd.height == 0) return false;

    const uint64_t texKey = (input_content_hash != 0) ? 0ull : input_tex.id;
    const uint64_t key = hashMeterUpstreamKey(texKey, input_content_hash, sd.width, sd.height, graph);
    if (input_content_hash != 0 && meter_key_ == key && owned_meter_tex_.valid() && meter_dev_.material) {
        return true;
    }

    if (owned_meter_tex_.valid()) {
        ctx_.device().destroyTexture(owned_meter_tex_);
    }
    owned_meter_tex_ = {};
    meter_dev_       = {};
    meter_key_       = 0;

    bool ownsProxyIn = false;
    GpuTextureHandle proxyIn = buildCanonicalProxyInput(ctx_.device(), input_tex,
                                                        max_proxy_edge_, ownsProxyIn, accum_gpu_ms);
    if (!proxyIn.valid()) return false;

    TextureDesc pd = ctx_.device().textureDesc(proxyIn);
    GpuTextureHandle lensTmp{};
    GpuTextureHandle effectiveIn = proxyIn;

    if (graph.producer == ProducerKind::Simulate && graph.lens.isActive()) {
        lensTmp = ctx_.device().createTexture({
            pd.width, pd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
            TextureUsage::Sampled | TextureUsage::Storage, "MeterLensOut"
        });
        FilmLensConfig effLens = graph.lens;
        if (graph.simulate.gate_width_mm > 0.5f) {
            effLens.gate_width_mm = graph.simulate.gate_width_mm;
        } else if (effLens.gate_width_mm <= 0.5f) {
            if (auto st = ctx_.pack().resolveFilmStock(graph.simulate.stock_id, graph.simulate.push_pull_stops)) {
                effLens.gate_width_mm = std::max(st->default_gauge_mm_w, 1.0f);
            }
        }
        double lMs = 0.0;
        bool lok = lensTmp.valid() && ctx_.lensPipeline().apply(proxyIn, effLens, lensTmp, &lMs, sd.width);
        accum_gpu_ms += lMs;
        if (!lok) {
            if (lensTmp.valid()) ctx_.device().destroyTexture(lensTmp);
            if (ownsProxyIn) ctx_.device().destroyTexture(proxyIn);
            return false;
        }
        effectiveIn = lensTmp;
    }

    bool ok = false;
    if (graph.producer == ProducerKind::Scan) {
        auto meterScanner = graph.scanner;
        meterScanner.chroma_denoise = 0.0f;
        meterScanner.luma_denoise   = 0.0f;
        auto sr = ctx_.scannerPipeline().scanToDevelopedFilm(effectiveIn, meterScanner);
        accum_gpu_ms += sr.gpu_ms;
        if (sr.ok && sr.developed.density_tex.valid() && sr.developed.material) {
            meter_dev_       = sr.developed;
            owned_meter_tex_ = {sr.developed.density_tex.id};
            ok = true;
        }
    } else {
        RenderRequest req{};
        req.scene_tex          = effectiveIn;
        req.scene_content_hash = key ^ 0xBEEF0002ull;
        req.simulate           = graph.simulate;
        req.simulate.lens_filter = film::lens::lensFilterSpectrum(graph.lens);
        // Strictly grain-off canonical proxy so grain on/off, seed, and resolution never shift ToneState!
        req.simulate.enable_grain    = false;
        req.simulate.grain_scale     = 0.0f;
        req.simulate.export_width_px = 0u;
        if (pd.width != sd.width || pd.height != sd.height) {
            const float sx = static_cast<float>(pd.width)  / std::max(static_cast<float>(sd.width), 1.0f);
            const float sy = static_cast<float>(pd.height) / std::max(static_cast<float>(sd.height), 1.0f);
            const float sc = 0.5f * (sx + sy);
            req.simulate.gate_rect_px[0] *= sx;
            req.simulate.gate_rect_px[1] *= sy;
            req.simulate.gate_rect_px[2] *= sx;
            req.simulate.gate_rect_px[3] *= sy;
            if (req.simulate.gate_radius_px >= 0.0f) req.simulate.gate_radius_px *= sc;
            req.simulate.gate_corner_px *= sc;
            req.simulate.gate_tooth_px *= sc;
            req.simulate.carrier_rect_px[0] *= sx;
            req.simulate.carrier_rect_px[1] *= sy;
            req.simulate.carrier_rect_px[2] *= sx;
            req.simulate.carrier_rect_px[3] *= sy;
            req.simulate.carrier_corner_px *= sc;
            if (req.simulate.carrier_shadow_radius_px >= 0.0f) req.simulate.carrier_shadow_radius_px *= sc;
            req.simulate.carrier_filing_depth_px *= sc;
            req.simulate.carrier_filing_cell_px  = std::max(req.simulate.carrier_filing_cell_px * sc, 1.0f);
        }
        auto dr = ctx_.runtime().developToOwnedFilm(req);
        accum_gpu_ms += dr.develop_gpu_ms;
        if (dr.ok && dr.developed.density_tex.valid() && dr.developed.material) {
            meter_dev_       = dr.developed;
            owned_meter_tex_ = {dr.developed.density_tex.id};
            ok = true;
        }
    }

    if (lensTmp.valid()) ctx_.device().destroyTexture(lensTmp);
    if (ownsProxyIn) ctx_.device().destroyTexture(proxyIn);

    if (!ok) return false;
    meter_key_     = key;
    meter_input_w_ = sd.width;
    meter_input_h_ = sd.height;
    return true;
}

bool StillSession::ensureDevelopedForTarget(GpuTextureHandle input_tex,
                                            uint64_t input_content_hash,
                                            const UnifiedGraphConfig& graph,
                                            uint32_t target_w,
                                            uint32_t target_h,
                                            RoiRect roi,
                                            bool& out_hit,
                                            double& accum_gpu_ms)
{
    TextureDesc sd = ctx_.device().textureDesc(input_tex);
    if (sd.width == 0 || sd.height == 0 || target_w == 0 || target_h == 0) return false;

    const bool isPreviewScale = roi.empty() && (target_w != sd.width || target_h != sd.height);
    if (!roi.empty()) {
        if (roi.x >= sd.width || roi.y >= sd.height ||
            roi.w == 0 || roi.h == 0 ||
            roi.w > sd.width - roi.x || roi.h > sd.height - roi.y ||
            roi.w != target_w || roi.h != target_h) {
            return false;
        }
    }

    // Expand ROI by OutputEffects + ScanDenoise apron (clamped to input bounds) so sharpening
    // and density-space scan denoise match full-frame export with zero ROI edge seams!
    // Downstream fused delivery without OutputEffects consumes the exact ROI (keepRoi), so
    // any extra scanner-denoise-only apron is trimmed immediately after scanToDevelopedFilm.
    RoiRect devRoi = roi;
    RoiRect keepRoi = roi;
    uint32_t apronX = 0u, apronY = 0u;
    if (!roi.empty()) {
        uint32_t fxApron = 0u;
        const bool isCineonDigital = (graph.medium == SessionMediumKind::DigitalOutput)
            && (graph.digital_output.style == DigitalReferenceStyle::CineonLog);
        if (graph.output_effects.isActive() && !isCineonDigital) {
            const float sig = std::isfinite(graph.output_effects.sharpen_sigma_px)
                ? std::max(graph.output_effects.sharpen_sigma_px, 0.5f) : 0.5f;
            fxApron = static_cast<uint32_t>(clampCeilToInt(3.0f * sig, 1, 48));
        }
        uint32_t medApron = 0u;
        {
            float gateW = 36.0f;
            if (graph.producer == ProducerKind::Scan) {
                gateW = std::max(graph.scanner.gate_width_mm, 1.0f);
            } else if (graph.simulate.gate_width_mm > 0.0f) {
                gateW = graph.simulate.gate_width_mm;
            } else if (auto st = ctx_.pack().resolveFilmStock(graph.simulate.stock_id, graph.simulate.push_pull_stops)) {
                gateW = std::max(st->default_gauge_mm_w, 1.0f);
            }
            const float pxPerMMX = static_cast<float>(sd.width) / std::max(gateW, 1.0f);
            if (graph.medium == SessionMediumKind::TransmissionPrint) {
                medApron = mediumMtfRadiusPx(
                    resolveMediumMtfMM(graph.transmission_print.print_mtf_sigma_mm, kDefaultTransmissionPrintMtfMM),
                    pxPerMMX);
            } else if (graph.medium == SessionMediumKind::ReflectionPaperColor) {
                float defMM = kDefaultReflectionPaperMtfMM;
                if (auto p = ctx_.pack().resolveReflectionPaper(graph.paper_color.paper_id); p && p->paper_mtf_sigma_mm > 0.0f) {
                    defMM = p->paper_mtf_sigma_mm;
                }
                medApron = mediumMtfRadiusPx(resolveMediumMtfMM(graph.paper_color.paper_mtf_sigma_mm, defMM), pxPerMMX);
            } else if (graph.medium == SessionMediumKind::ReflectionPaperVC) {
                float defMM = kDefaultReflectionPaperMtfMM;
                if (auto p = ctx_.pack().resolveReflectionPaper(graph.paper_vc.paper_id); p && p->paper_mtf_sigma_mm > 0.0f) {
                    defMM = p->paper_mtf_sigma_mm;
                }
                const float sigPx = resolveMediumMtfMM(graph.paper_vc.paper_mtf_sigma_mm, defMM) * pxPerMMX;
                medApron = (sigPx > 0.05f) ? static_cast<uint32_t>(clampCeilToInt(3.0f * sigPx, 1, 48)) : 0u;
            } else if (graph.medium == SessionMediumKind::LabScan || graph.medium == SessionMediumKind::Telecine) {
                const bool isTc = (graph.medium == SessionMediumKind::Telecine);
                medApron = mediumMtfRadiusPx(
                    resolveMediumMtfMM(graph.scan_print.scan_mtf_sigma_mm,
                                       isTc ? kDefaultTelecineMtfMM : kDefaultLabScanMtfMM),
                    pxPerMMX,
                    resolveMediumSharpen(graph.scan_print.scan_sharpening,
                                         isTc ? kDefaultTelecineSharpen : kDefaultLabScanSharpen));
            } else if (isCineonDigital) {
                medApron = mediumMtfRadiusPx(
                    resolveMediumMtfMM(graph.digital_output.cineon_mtf_sigma_mm, kDefaultCineonMtfMM),
                    pxPerMMX);
            }
        }
        const uint32_t keepApron = fxApron + medApron;
        if (keepApron > 0u) {
            const uint32_t kx0 = (roi.x > keepApron) ? (roi.x - keepApron) : 0u;
            const uint32_t ky0 = (roi.y > keepApron) ? (roi.y - keepApron) : 0u;
            const uint32_t kx1 = std::min(sd.width,  roi.x + roi.w + keepApron);
            const uint32_t ky1 = std::min(sd.height, roi.y + roi.h + keepApron);
            keepRoi = {kx0, ky0, kx1 - kx0, ky1 - ky0};
            apronX  = roi.x - kx0;
            apronY  = roi.y - ky0;
        }
        uint32_t totalApron = keepApron;
        if (graph.producer == ProducerKind::Scan) {
            totalApron = std::max(totalApron, film::scanner::scannerDenoiseRadiusPx(sd.width, sd.height, graph.scanner, false));
        }
        if (totalApron > keepApron) {
            const uint32_t dx0 = (roi.x > totalApron) ? (roi.x - totalApron) : 0u;
            const uint32_t dy0 = (roi.y > totalApron) ? (roi.y - totalApron) : 0u;
            const uint32_t dx1 = std::min(sd.width,  roi.x + roi.w + totalApron);
            const uint32_t dy1 = std::min(sd.height, roi.y + roi.h + totalApron);
            devRoi = {dx0, dy0, dx1 - dx0, dy1 - dy0};
        } else {
            devRoi = keepRoi;
        }
    }

    const uint32_t expectDevW = isPreviewScale ? target_w : (keepRoi.empty() ? sd.width  : keepRoi.w);
    const uint32_t expectDevH = isPreviewScale ? target_h : (keepRoi.empty() ? sd.height : keepRoi.h);

    const uint64_t texKey = (input_content_hash != 0) ? 0ull : input_tex.id;
    uint64_t key = hashUpstreamKey(texKey, input_content_hash, sd.width, sd.height, target_w, target_h, graph, true, keepRoi);
    if (input_content_hash != 0 && dev_key_ == key && owned_dev_tex_.valid() && cached_dev_.material &&
        ctx_.device().textureDesc(owned_dev_tex_).width == expectDevW &&
        ctx_.device().textureDesc(owned_dev_tex_).height == expectDevH) {
        dev_apron_x_ = apronX;
        dev_apron_y_ = apronY;
        out_hit = true;
        return true;
    }
    out_hit = false;

    if (owned_dev_tex_.valid()) {
        ctx_.device().destroyTexture(owned_dev_tex_);
    }
    owned_dev_tex_ = {};
    cached_dev_    = {};
    dev_key_       = 0;
    dev_apron_x_   = 0;
    dev_apron_y_   = 0;

    // Optional preview-scale resample when roi is empty and target dimensions != input dimensions
    GpuTextureHandle scaledTex{};
    GpuTextureHandle workIn = input_tex;
    if (isPreviewScale) {
        scaledTex = resampleTextureTo(ctx_.device(), input_tex, target_w, target_h, accum_gpu_ms);
        if (!scaledTex.valid()) return false;
        workIn = scaledTex;
    }

    const FrameWindow window = scaledWindow(graph.frame_window, sd, target_w, target_h, isPreviewScale);
    if (graph.producer == ProducerKind::Scan) {
        scanner::ScannerConfig scan = graph.scanner;
        if (window.isPart()) {
            scan.frame_width_px  = window.full_w;
            scan.frame_height_px = window.full_h;
        }
        auto sr = ctx_.scannerPipeline().scanToDevelopedFilm(workIn, scan, isPreviewScale ? RoiRect{} : devRoi);
        accum_gpu_ms += sr.gpu_ms;
        if (scaledTex.valid()) ctx_.device().destroyTexture(scaledTex);
        if (!sr.ok || !sr.developed.density_tex.valid()) return false;
        if (!isPreviewScale && !roi.empty() &&
            (keepRoi.w != devRoi.w || keepRoi.h != devRoi.h || keepRoi.x != devRoi.x || keepRoi.y != devRoi.y)) {
            GpuTextureHandle srcDevTex{sr.developed.density_tex.id};
            TextureDesc srcDesc = ctx_.device().textureDesc(srcDevTex);
            const uint32_t cropX = keepRoi.x - devRoi.x;
            const uint32_t cropY = keepRoi.y - devRoi.y;
            TextureDesc cd{};
            cd.width  = keepRoi.w;
            cd.height = keepRoi.h;
            cd.format = srcDesc.format;
            cd.usage  = TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc | TextureUsage::CopyDst;
            cd.debug_label = "ScannedDevelopedFilmCropped";
            auto croppedTex = ctx_.device().createTexture(cd);
            DispatchStats copySt{};
            bool copyOk = croppedTex.valid() && ctx_.device().submitAndWait([&](IGpuCommandEncoder& enc) {
                enc.copyTexture2DRegion(srcDevTex, cropX, cropY, croppedTex, 0u, 0u, keepRoi.w, keepRoi.h);
            }, &copySt);
            accum_gpu_ms += copySt.gpu_ms;
            ctx_.device().destroyTexture(srcDevTex);
            if (!copyOk) {
                if (croppedTex.valid()) ctx_.device().destroyTexture(croppedTex);
                return false;
            }
            sr.developed.density_tex  = {croppedTex.id};
            sr.developed.domain.roi_x = keepRoi.x;
            sr.developed.domain.roi_y = keepRoi.y;
            sr.developed.domain.roi_w = keepRoi.w;
            sr.developed.domain.roi_h = keepRoi.h;
        }
        cached_dev_    = sr.developed;
        owned_dev_tex_ = {sr.developed.density_tex.id};
        dev_key_       = key;
        dev_apron_x_   = apronX;
        dev_apron_y_   = apronY;
        return true;
    }

    // Simulate path (with optional scale-invariant pre-gate FilmLens)
    TextureDesc wd = ctx_.device().textureDesc(workIn);
    GpuTextureHandle lensTmp{};
    GpuTextureHandle effectiveScene = workIn;
    if (graph.lens.isActive()) {
        lensTmp = ctx_.device().createTexture({
            wd.width, wd.height, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
            TextureUsage::Sampled | TextureUsage::Storage, "StillLensOut"
        });
        FilmLensConfig effLens = graph.lens;
        if (graph.simulate.gate_width_mm > 0.5f) {
            effLens.gate_width_mm = graph.simulate.gate_width_mm;
        } else if (effLens.gate_width_mm <= 0.5f) {
            if (auto st = ctx_.pack().resolveFilmStock(graph.simulate.stock_id, graph.simulate.push_pull_stops)) {
                effLens.gate_width_mm = std::max(st->default_gauge_mm_w, 1.0f);
            }
        }
        double lMs = 0.0;
        bool lok = lensTmp.valid() && ctx_.lensPipeline().apply(workIn, effLens, lensTmp, &lMs, sd.width);
        accum_gpu_ms += lMs;
        if (!lok) {
            if (lensTmp.valid()) ctx_.device().destroyTexture(lensTmp);
            if (scaledTex.valid()) ctx_.device().destroyTexture(scaledTex);
            return false;
        }
        effectiveScene = lensTmp;
    }

    RenderRequest req{};
    req.scene_tex          = effectiveScene;
    req.scene_content_hash = key;
    req.roi                = isPreviewScale ? RoiRect{} : devRoi;
    req.simulate           = graph.simulate;
    req.simulate.lens_filter = film::lens::lensFilterSpectrum(graph.lens);
    if (window.isPart()) req.simulate.frame_origin_px = {window.x, window.y};
    if (isPreviewScale) {
        const float sx = static_cast<float>(wd.width)  / std::max(static_cast<float>(sd.width), 1.0f);
        const float sy = static_cast<float>(wd.height) / std::max(static_cast<float>(sd.height), 1.0f);
        const float sc = 0.5f * (sx + sy);
        req.simulate.gate_rect_px[0] *= sx;
        req.simulate.gate_rect_px[1] *= sy;
        req.simulate.gate_rect_px[2] *= sx;
        req.simulate.gate_rect_px[3] *= sy;
        if (req.simulate.gate_radius_px >= 0.0f) req.simulate.gate_radius_px *= sc;
        req.simulate.gate_corner_px *= sc;
        req.simulate.gate_tooth_px *= sc;
        req.simulate.carrier_rect_px[0] *= sx;
        req.simulate.carrier_rect_px[1] *= sy;
        req.simulate.carrier_rect_px[2] *= sx;
        req.simulate.carrier_rect_px[3] *= sy;
        req.simulate.carrier_corner_px *= sc;
        if (req.simulate.carrier_shadow_radius_px >= 0.0f) req.simulate.carrier_shadow_radius_px *= sc;
        req.simulate.carrier_filing_depth_px *= sc;
        req.simulate.carrier_filing_cell_px  = std::max(req.simulate.carrier_filing_cell_px * sc, 1.0f);
    }
    // Automatically populate export_width_px for preview-scale renders so Cholesky 6-pt GH matches 1:1 export!
    if (isPreviewScale && sd.width > target_w && req.simulate.export_width_px == 0) {
        req.simulate.export_width_px = sd.width;
    }

    auto dr = ctx_.runtime().developToOwnedFilm(req);
    accum_gpu_ms += dr.develop_gpu_ms;
    if (lensTmp.valid()) ctx_.device().destroyTexture(lensTmp);
    if (scaledTex.valid()) ctx_.device().destroyTexture(scaledTex);

    if (!dr.ok || !dr.developed.density_tex.valid()) return false;
    cached_dev_    = dr.developed;
    owned_dev_tex_ = {dr.developed.density_tex.id};
    dev_key_       = key;
    dev_apron_x_   = apronX;
    dev_apron_y_   = apronY;
    return true;
}

bool StillSession::deliverDeveloped(const DevelopedFilm& dev,
                                    const UnifiedGraphConfig& graph,
                                    float solved_ev,
                                    const std::array<float, 3>& digital_auto_shift,
                                    const PrintToneState& tone_state,
                                    GpuTextureHandle target_tex,
                                    RoiRect roi,
                                    uint32_t full_w,
                                    uint32_t full_h,
                                    const FrameWindow& window,
                                    double& accum_gpu_ms)
{
    TextureDesc td = ctx_.device().textureDesc(target_tex);
    if (td.width == 0 || td.height == 0 || !dev.material) return false;

    const bool doFinish = graph.finishing.isActive();
    const bool sdrBounded = isSDRBoundedDeliveryActive(graph.display);
    GpuTextureHandle renderTarget = target_tex;
    GpuTextureHandle finishStage{};
    DisplayControls deliverDisplay = graph.display;
    if (doFinish) {
        // FilmFinishing runs in display-encoded space AFTER Stage 2 so matte lift, texture amplitude,
        // and user-chosen easel border color remain accurate (and bounded_sdr keeps texture inside SDR box!).
        finishStage = ctx_.device().createTexture({
            td.width, td.height, 1, td.format, TextureDim::Tex2D,
            TextureUsage::Sampled | TextureUsage::RenderTarget, "StillFinishStage"
        });
        if (!finishStage.valid()) return false;
        renderTarget = finishStage;
    }

    const bool     isPart   = window.isPart();
    const uint32_t effFullW = isPart ? window.full_w : roi.empty() ? td.width  : full_w;
    const uint32_t effFullH = isPart ? window.full_h : roi.empty() ? td.height : full_h;
    const uint32_t roiX     = (roi.empty() ? 0u : roi.x) + (isPart ? window.x : 0u);
    const uint32_t roiY     = (roi.empty() ? 0u : roi.y) + (isPart ? window.y : 0u);

    bool ok = false;
    switch (graph.medium) {
        case SessionMediumKind::DirectView: {
            // Producer-agnostic DirectView (Color OR Mono, Simulate OR Scan, Lens, OutputEffects, ALL DirectViewControls!)
            RenderRequest req{};
            req.medium         = OutputMediumKind::DirectView;
            req.direct_view    = graph.direct_view;
            req.direct_view.exposure_gain_ev += solved_ev;
            req.output_grade   = graph.output_grade;
            req.output_effects = graph.output_effects;
            req.display        = deliverDisplay;
            bool usedFused = false;
            double delMs = 0.0;
            ok = ctx_.runtime().deliverDevelopedFilm(dev, req, effFullW, effFullH, roiX, roiY, renderTarget, usedFused, delMs,
                                                     dev_apron_x_, dev_apron_y_);
            accum_gpu_ms += delMs;
            break;
        }
        case SessionMediumKind::DigitalOutput: {
            // Producer-agnostic DigitalOutput (works identically for Simulate, Scan, Lens, Color, Mono, and OutputEffects!)
            RenderRequest req{};
            req.medium         = OutputMediumKind::DigitalOutput;
            req.digital_output = graph.digital_output;
            if (graph.producer == ProducerKind::Simulate) {
                req.simulate.bleach_bypass = graph.simulate.bleach_bypass;
            }
            const bool labToneOn = tone_state.valid && tone_state.is_digital_ref_lab &&
                ((tone_state.tone.flags_and_pad[0] & 1u) != 0u) &&
                (req.digital_output.style != DigitalReferenceStyle::CineonLog) &&
                (dev.material->polarity == FilmPolarity::Negative);
            if (labToneOn) {
                req.digital_output.lab_tone_active = true;
                req.digital_output.lab_tone_flags  = tone_state.tone.flags_and_pad[0];
                for (int c = 0; c < 4; ++c) {
                    req.digital_output.lab_tone_anchors[c]  = tone_state.tone.anchors[c];
                    req.digital_output.lab_tone_hi_curve[c] = tone_state.tone.hi_curve[c];
                    req.digital_output.lab_tone_sh_curve[c] = tone_state.tone.sh_curve[c];
                    req.digital_output.lab_tone_sh_guard[c] = tone_state.tone.sh_guard_dodge[c];
                }
                req.digital_output.lab_k_per_stop        = tone_state.digital_k_per_stop;
                req.digital_output.lab_color_finish_str  = 1.0f;
            } else if (req.digital_output.style == DigitalReferenceStyle::AutoLevels &&
                       dev.material->polarity == FilmPolarity::Negative) {
                for (int c = 0; c < 3; ++c) {
                    req.digital_output.auto_shift_logh[c] += digital_auto_shift[c];
                }
            } else if (req.digital_output.style != DigitalReferenceStyle::CineonLog) {
                req.digital_output.exposure_ev += solved_ev;
            }
            req.output_grade   = graph.output_grade;
            req.output_effects = graph.output_effects;
            req.display        = deliverDisplay;
            bool usedFused = false;
            double delMs = 0.0;
            ok = ctx_.runtime().deliverDevelopedFilm(dev, req, effFullW, effFullH, roiX, roiY, renderTarget, usedFused, delMs,
                                                     dev_apron_x_, dev_apron_y_);
            accum_gpu_ms += delMs;
            break;
        }
        case SessionMediumKind::TransmissionPrint: {
            TransmissionPrintConfig pc = graph.transmission_print;
            pc.print_exposure_ev += solved_ev;
            pc.grade      = graph.output_grade;
            pc.display    = deliverDisplay;
            pc.tone_state = tone_state;
            auto pr = ctx_.printPipeline().renderTransmissionPrintFast(
                dev, pc, renderTarget, graph.output_effects, effFullW, effFullH, roiX, roiY, dev_apron_x_, dev_apron_y_);
            accum_gpu_ms += pr.gpu_ms;
            ok = pr.ok;
            break;
        }
        case SessionMediumKind::ReflectionPaperColor: {
            ReflectionPaperColorConfig pc = graph.paper_color;
            pc.exposure_ev += solved_ev;
            pc.grade      = graph.output_grade;
            pc.display    = deliverDisplay;
            pc.tone_state = tone_state;
            auto pr = ctx_.printPipeline().renderReflectionPaperColorFast(
                dev, pc, renderTarget, graph.output_effects, effFullW, effFullH, roiX, roiY, dev_apron_x_, dev_apron_y_);
            accum_gpu_ms += pr.gpu_ms;
            ok = pr.ok;
            break;
        }
        case SessionMediumKind::LabScan:
        case SessionMediumKind::Telecine: {
            ScanPrintConfig sc = graph.scan_print;
            sc.is_telecine = (graph.medium == SessionMediumKind::Telecine);
            sc.exposure_ev += solved_ev;
            sc.match_working_white_balance = graph.simulate.match_working_white_balance;
            sc.grade   = graph.output_grade;
            sc.display = deliverDisplay;
            auto pr = ctx_.printPipeline().renderScanPrintFast(
                dev, sc, renderTarget, graph.output_effects, effFullW, effFullH, roiX, roiY, dev_apron_x_, dev_apron_y_);
            accum_gpu_ms += pr.gpu_ms;
            ok = pr.ok;
            break;
        }
        case SessionMediumKind::ReflectionPaperVC: {
            ReflectionPaperVcConfig vc = graph.paper_vc;
            vc.grade      = graph.output_grade;
            vc.display    = deliverDisplay;
            vc.tone_state = tone_state;
            std::vector<VcEnlargerPassConfig> passes = graph.vc_passes;
            if (passes.empty()) {
                VcEnlargerPassConfig p{};
                p.enlarger_kelvin = 3200.0f;
                p.filter_transmittance.fill(1.0f);
                p.exposure_stops = solved_ev;
                passes.push_back(p);
            } else if (std::abs(solved_ev) > 1e-6f) {
                for (auto& p : passes) p.exposure_stops += solved_ev;
            }
            auto pr = ctx_.printPipeline().renderReflectionPaperSplitGradeVC(
                dev, vc, passes, renderTarget, nullptr, graph.output_effects, effFullW, effFullH, roiX, roiY,
                dev_apron_x_, dev_apron_y_);
            accum_gpu_ms += pr.gpu_ms;
            ok = pr.ok;
            break;
        }
    }

    if (ok && doFinish) {
        double fMs = 0.0;
        ok = ctx_.finishingPipeline().apply(finishStage, graph.finishing, target_tex, &fMs,
                                            effFullW, effFullH, roiX, roiY, sdrBounded);
        accum_gpu_ms += fMs;
    }

    if (finishStage.valid()) ctx_.device().destroyTexture(finishStage);
    return ok;
}

StillRenderResult StillSession::render(GpuTextureHandle input_tex,
                                       uint64_t input_content_hash,
                                       const UnifiedGraphConfig& graph,
                                       GpuTextureHandle target_tex,
                                       RoiRect optional_roi)
{
    StillRenderResult res{};
    if (!input_tex.valid() || !target_tex.valid()) {
        res.error = "invalid input or target texture handle";
        return res;
    }

    // A run-time film stock was superseded or removed since the last render. The proxy, meter
    // and developed-film caches are keyed on the stock id, so none of them can be trusted.
    if (const uint64_t gen = ctx_.pack().runtimeStockGeneration(); gen != seen_stock_generation_) {
        invalidateCache();
        seen_stock_generation_ = gen;
    }

    TextureDesc sd = ctx_.device().textureDesc(input_tex);
    TextureDesc td = ctx_.device().textureDesc(target_tex);
    if (sd.width == 0 || sd.height == 0 || td.width == 0 || td.height == 0) {
        res.error = "zero input or target texture dimension";
        return res;
    }

    // Validate ROI upfront before touching proxy or caches
    if (!optional_roi.empty()) {
        if (optional_roi.x >= sd.width || optional_roi.y >= sd.height ||
            optional_roi.w == 0 || optional_roi.h == 0 ||
            optional_roi.w > sd.width - optional_roi.x || optional_roi.h > sd.height - optional_roi.y ||
            optional_roi.w != td.width || optional_roi.h != td.height) {
            res.error = "ROI out of bounds or mismatched with target dimensions";
            return res;
        }
    }

    const std::string& activeStock = (graph.producer == ProducerKind::Scan)
        ? graph.scanner.target_stock_id
        : graph.simulate.stock_id;

    // Metering (auto exposure, auto levels and print tone) reads the frame without its light leak: a leak is
    // light the camera's meter and the print timing do not see, so it adds exposure instead of being timed away.
    // A frame with a leak therefore meters exactly as the same frame without one.
    const bool hasLightLeak = graph.producer == ProducerKind::Simulate && graph.simulate.light_leak.has_value();
    std::optional<UnifiedGraphConfig> leakFreeGraph;
    if (hasLightLeak) {
        leakFreeGraph.emplace(graph);
        leakFreeGraph->simulate.light_leak.reset();
    }
    const UnifiedGraphConfig& meterGraph = leakFreeGraph ? *leakFreeGraph : graph;

    bool isDigitalNegTone = false;
    if (graph.medium == SessionMediumKind::DigitalOutput &&
        graph.digital_output.style != DigitalReferenceStyle::CineonLog &&
        graph.print_tone.mode != PrintToneMode::Off) {
        if (auto st = ctx_.pack().resolveFilmStock(activeStock, 0.0f);
            st && st->material && st->material->polarity == FilmPolarity::Negative) {
            isDigitalNegTone = true;
        }
    }
    const bool isPrintToneMedium =
        (graph.medium == SessionMediumKind::TransmissionPrint ||
         graph.medium == SessionMediumKind::ReflectionPaperColor ||
         isDigitalNegTone);
    const bool wantsPrintTone = isPrintToneMedium && (graph.print_tone.mode != PrintToneMode::Off);
    // Timing authority contract: when Stage 1 print tone is active, legacy auto_expose NEVER double-times!
    const bool effectiveAutoExpose = graph.auto_expose && !wantsPrintTone;

    const bool needsProxyStats =
        graph.force_proxy_stats ||
        effectiveAutoExpose ||
        (!wantsPrintTone &&
         graph.medium == SessionMediumKind::DigitalOutput &&
         graph.digital_output.style == DigitalReferenceStyle::AutoLevels &&
         !graph.digital_output.has_external_auto_shift);

    const uint64_t texKey = (input_content_hash != 0) ? 0ull : input_tex.id;
    const uint64_t proxyKey = hashUpstreamKey(texKey, input_content_hash, sd.width, sd.height, 0u, 0u, meterGraph, false, {});
    const bool alreadyHaveProxy = (input_content_hash != 0 && proxy_key_ == proxyKey &&
                                   proxy_mat_ && proxy_stats_.valid_pixel_count > 0);
    // When full-frame target is <= max_proxy_edge (or <= 2.6 MP preview) and needs stats,
    // develop ONCE and compute FilmStats straight off cached_dev_ instead of developing twice!
    const bool canReuseTargetForProxy =
        needsProxyStats && !alreadyHaveProxy && optional_roi.empty() && !hasLightLeak &&
        td.width == sd.width && td.height == sd.height &&
        (std::max(sd.width, sd.height) <= max_proxy_edge_ ||
         static_cast<uint64_t>(sd.width) * sd.height <= 2600000ull);

    bool developedReady = false;
    if (!needsProxyStats) {
        res.proxy_cache_hit = (input_content_hash != 0 &&
                               (proxy_key_ == proxyKey || skipped_proxy_key_ == proxyKey));
        skipped_proxy_key_ = proxyKey;
    } else if (canReuseTargetForProxy) {
        if (!ensureDevelopedForTarget(input_tex, input_content_hash, graph, td.width, td.height, optional_roi,
                                      res.developed_cache_hit, res.total_gpu_ms)) {
            res.error = "target develop failed (stock=" + activeStock +
                        ", target=" + std::to_string(td.width) + "x" + std::to_string(td.height) + ")";
            return res;
        }
        developedReady = true;
        uint32_t vx0 = 0u, vy0 = 0u, vx1 = sd.width, vy1 = sd.height;
        if (graph.producer == ProducerKind::Simulate && graph.simulate.gate_radius_px >= 0.0f) {
            uint32_t gx0 = static_cast<uint32_t>(std::clamp(std::lround(graph.simulate.gate_rect_px[0]), 0L, static_cast<long>(sd.width)));
            uint32_t gy0 = static_cast<uint32_t>(std::clamp(std::lround(graph.simulate.gate_rect_px[1]), 0L, static_cast<long>(sd.height)));
            uint32_t gx1 = static_cast<uint32_t>(std::clamp(std::lround(graph.simulate.gate_rect_px[2]), 0L, static_cast<long>(sd.width)));
            uint32_t gy1 = static_cast<uint32_t>(std::clamp(std::lround(graph.simulate.gate_rect_px[3]), 0L, static_cast<long>(sd.height)));
            if (gx1 > gx0 && gy1 > gy0) {
                vx0 = gx0; vy0 = gy0; vx1 = gx1; vy1 = gy1;
            }
        }
        if (!ctx_.printPipeline().computeFilmStats(cached_dev_, proxy_stats_, vx0, vy0, vx1, vy1)) {
            res.error = "canonical proxy stats failed (stock=" + activeStock + ")";
            return res;
        }
        proxy_key_     = proxyKey;
        proxy_mat_     = cached_dev_.material;
        proxy_exp_ref_ = cached_dev_.exposure_ref;
        res.proxy_cache_hit = false;
        res.canonical_proxy_stats = proxy_stats_;
    } else {
        if (!ensureCanonicalProxy(input_tex, input_content_hash, meterGraph, res.proxy_cache_hit, res.total_gpu_ms)) {
            res.error = "canonical proxy develop failed (stock=" + activeStock +
                        ", size=" + std::to_string(sd.width) + "x" + std::to_string(sd.height) + ")";
            return res;
        }
        res.canonical_proxy_stats = proxy_stats_;
    }

    float solvedEv = 0.0f;
    std::array<float, 3> digitalAutoShift{0.0f, 0.0f, 0.0f};
    if (needsProxyStats && proxy_mat_) {
        if (graph.medium == SessionMediumKind::DigitalOutput &&
            graph.digital_output.style == DigitalReferenceStyle::AutoLevels) {
            if (proxy_mat_->polarity == FilmPolarity::Positive) {
                solvedEv = solvePositiveAutoLevelsEV(proxy_stats_, *proxy_mat_);
            } else {
                auto optStock = ctx_.pack().resolveFilmStock(proxy_mat_->id, 0.0f);
                digitalAutoShift = solveDigitalAutoLevels(
                    proxy_stats_, *proxy_mat_, optStock ? &(*optStock) : nullptr,
                    ctx_.pack(), graph.digital_output.callier_blend);
            }
        } else if (graph.medium == SessionMediumKind::DirectView && effectiveAutoExpose &&
                   proxy_mat_->polarity == FilmPolarity::Positive) {
            solvedEv = solvePositiveAutoLevelsEV(proxy_stats_, *proxy_mat_);
        } else if (effectiveAutoExpose) {
            auto prof = resolveSessionSolverProfile(ctx_.pack(), *proxy_mat_, graph);
            // §1.6: When the caller explicitly enables auto_expose (e.g. film-cli --auto-expose),
            // force metering even on simulated film so print/paper exposure actually retimes.
            solvedEv = solveSessionAutoExposure(proxy_stats_, *proxy_mat_, proxy_exp_ref_, graph.medium,
                                                prof.has_receiver ? &prof : nullptr, true);
        }
    }
    res.solved_exposure_ev = solvedEv;

    if (!developedReady) {
        if (!ensureDevelopedForTarget(input_tex, input_content_hash, graph, td.width, td.height, optional_roi,
                                      res.developed_cache_hit, res.total_gpu_ms)) {
            res.error = "target develop failed (stock=" + activeStock +
                        ", target=" + std::to_string(td.width) + "x" + std::to_string(td.height) + ")";
            return res;
        }
    }
    res.developed = cached_dev_;

    // Resolve Stage 1 PrintToneState + Viewing BPC + medium white tint (using canonical grain-off meter cache!)
    PrintToneState activeToneState{};
    const bool isScanProducer = (graph.producer == ProducerKind::Scan);
    const float opaqueD = isScanProducer ? graph.scanner.opaque_density : 4.0f;
    if (graph.print_tone.use_supplied_state && graph.print_tone.supplied_state.valid) {
        activeToneState = graph.print_tone.supplied_state;
    } else if (wantsPrintTone) {
        // PrintToneMode::Fixed on optical papers depends only on paper calibration (zero scene metering!),
        // so bypass the extra grain-off proxy develop & meter grid readback completely!
        const bool isFixedOptical = (graph.print_tone.mode == PrintToneMode::Fixed &&
                                     graph.medium != SessionMediumKind::DigitalOutput);
        const DevelopedFilm* toneSrcFilm = &cached_dev_;
        PrintToneControls scaledTone = graph.print_tone;
        if (!isFixedOptical) {
            if (!ensureCanonicalMeterFilm(input_tex, input_content_hash, meterGraph, res.total_gpu_ms)) {
                res.error = "canonical grain-off meter develop failed (stock=" + activeStock + ")";
                return res;
            }
            toneSrcFilm = &meter_dev_;
            TextureDesc md = ctx_.device().textureDesc({meter_dev_.density_tex.id});
            const float sx = static_cast<float>(md.width)  / std::max(static_cast<float>(sd.width), 1.0f);
            const float sy = static_cast<float>(md.height) / std::max(static_cast<float>(sd.height), 1.0f);
            if (scaledTone.meter_rect_px[2] > 1.0f && scaledTone.meter_rect_px[3] > 1.0f) {
                scaledTone.meter_rect_px[0] *= sx;
                scaledTone.meter_rect_px[1] *= sy;
                scaledTone.meter_rect_px[2] *= sx;
                scaledTone.meter_rect_px[3] *= sy;
            } else if (!isScanProducer && graph.simulate.gate_radius_px >= 0.0f) {
                const float gx0 = graph.simulate.gate_rect_px[0] * sx;
                const float gy0 = graph.simulate.gate_rect_px[1] * sy;
                const float gx1 = graph.simulate.gate_rect_px[2] * sx;
                const float gy1 = graph.simulate.gate_rect_px[3] * sy;
                if (gx1 > gx0 + 2.0f && gy1 > gy0 + 2.0f) {
                    scaledTone.meter_rect_px = {gx0, gy0, gx1 - gx0, gy1 - gy0};
                    scaledTone.explicit_meter_rect = false;
                }
            }
        }
        // Fast tone-metrics & paper-calibration cache: dragging Exposure, Grade, CMY, Highlight/Shadow
        // Detail, or Color Grade skips PrintMeterGrid + PrintCalibProbe GPU sync stalls completely!
        uint64_t toneKey = 0x57A6E1001ull;
        auto mixT = [&](const auto& v) { toneKey = fnv1a(&v, sizeof(v), toneKey); };
        mixT(isFixedOptical);
        if (isFixedOptical) {
            const uint64_t matHash = (cached_dev_.material != nullptr) ? cached_dev_.material->content_hash : 0ull;
            mixT(matHash);
        } else {
            mixT(meter_key_);
            mixT(scaledTone.meter_rect_px);
            mixT(scaledTone.explicit_meter_rect);
        }
        const uint32_t medCode = static_cast<uint32_t>(graph.medium);
        mixT(medCode);
        mixT(isScanProducer);
        mixT(opaqueD);
        if (graph.medium == SessionMediumKind::TransmissionPrint) {
            toneKey = fnv1a(graph.transmission_print.print_id.data(), graph.transmission_print.print_id.size(), toneKey);
            mixT(graph.transmission_print.callier_blend);
            mixT(graph.transmission_print.print_correction);
            mixT(graph.transmission_print.use_additive_printer);
            mixT(graph.transmission_print.use_custom_printer_lamp);
            if (graph.transmission_print.use_custom_printer_lamp) {
                toneKey = fnv1a(graph.transmission_print.custom_printer_lamp.data(),
                                sizeof(graph.transmission_print.custom_printer_lamp), toneKey);
            }
            mixT(graph.transmission_print.use_xenon_viewing_lamp);
            mixT(graph.transmission_print.adapt_to_lad_white);
            mixT(graph.transmission_print.viewing_kelvin);
            mixT(graph.transmission_print.viewing_flare);
            mixT(graph.transmission_print.printer_lights_rgb);
        } else if (graph.medium == SessionMediumKind::DigitalOutput) {
            const uint32_t stCode = static_cast<uint32_t>(graph.digital_output.style);
            mixT(stCode);
            mixT(graph.digital_output.callier_blend);
            mixT(graph.digital_output.receiver_bands_nm);
        } else {
            toneKey = fnv1a(graph.paper_color.paper_id.data(), graph.paper_color.paper_id.size(), toneKey);
            mixT(graph.paper_color.enlarger_kelvin);
            mixT(graph.paper_color.viewing_kelvin);
            mixT(graph.paper_color.callier_blend);
            mixT(graph.paper_color.print_correction);
            mixT(graph.paper_color.use_paper_substrate);
            mixT(graph.paper_color.surface_reflectance);
            mixT(graph.paper_color.viewing_flare);
            mixT(graph.paper_color.use_printer_profile);
            if (graph.paper_color.use_printer_profile) {
                mixT(graph.paper_color.printer_magenta);
                mixT(graph.paper_color.printer_yellow);
            } else {
                mixT(graph.paper_color.dichroic_cmy);
            }
        }

        const bool toneCacheHit = ((isFixedOptical || input_content_hash != 0) &&
                                   tone_metrics_key_ == toneKey &&
                                   (isFixedOptical || cached_tone_metrics_.valid) &&
                                   (graph.medium == SessionMediumKind::DigitalOutput || cached_tone_cal_.valid));
        if (toneCacheHit) {
            if (graph.medium == SessionMediumKind::TransmissionPrint) {
                activeToneState = PrintToneSolver::solveFromMetrics(
                    cached_tone_metrics_, cached_tone_cal_, scaledTone,
                    graph.transmission_print.shadow_detail, graph.transmission_print.highlight_detail,
                    0.0f, false, isScanProducer);
            } else if (graph.medium == SessionMediumKind::DigitalOutput) {
                activeToneState = PrintToneSolver::solveDigitalReferenceTone(
                    cached_tone_metrics_, cached_digital_k_per_stop_, scaledTone,
                    graph.digital_output.shadow_detail, graph.digital_output.highlight_detail,
                    isScanProducer, cached_tone_is_mono_);
            } else {
                activeToneState = PrintToneSolver::solveFromMetrics(
                    cached_tone_metrics_, cached_tone_cal_, scaledTone,
                    graph.paper_color.shadow_detail, graph.paper_color.highlight_detail,
                    cached_tone_surface_refl_, true, isScanProducer);
            }
        } else {
            PrintToneSceneMetrics freshMetrics{};
            PaperCalibration freshCal{};
            float freshK = 0.18f;
            if (graph.medium == SessionMediumKind::TransmissionPrint) {
                activeToneState = ctx_.printPipeline().solveTransmissionPrintTone(
                    *toneSrcFilm, graph.transmission_print, scaledTone, isScanProducer, opaqueD,
                    &freshMetrics, &freshCal);
            } else if (graph.medium == SessionMediumKind::DigitalOutput) {
                activeToneState = ctx_.printPipeline().solveDigitalReferenceTone(
                    *toneSrcFilm, graph.digital_output, scaledTone, isScanProducer, opaqueD,
                    &freshMetrics, &freshK);
            } else {
                activeToneState = ctx_.printPipeline().solveReflectionPaperColorTone(
                    *toneSrcFilm, graph.paper_color, scaledTone, isScanProducer, opaqueD,
                    &freshMetrics, &freshCal);
            }
            if (activeToneState.valid && (isFixedOptical ? freshCal.valid : freshMetrics.valid)) {
                tone_metrics_key_          = toneKey;
                cached_tone_metrics_       = freshMetrics;
                cached_tone_cal_           = freshCal;
                cached_digital_k_per_stop_ = freshK;
                cached_tone_surface_refl_  = std::clamp(graph.paper_color.surface_reflectance, 0.0f, 0.25f);
                cached_tone_is_mono_       = (toneSrcFilm->material &&
                                              toneSrcFilm->material->layout == DensityLayout::MonoSilver);
            }
        }
    } else {
        // Legacy-safe rule: when tone mode is OFF, only probe paper BPC / medium white tint when
        // explicitly requested (bpc_mode == 1) OR when Stage 2 SDRBounded delivery is active (and bpc_mode != 0).
        const bool wantPaperBpcOrWhite =
            (graph.print_tone.bpc_mode == 1) ||
            (isSDRBoundedDeliveryActive(graph.display) && graph.print_tone.bpc_mode != 0);
        if (wantPaperBpcOrWhite) {
            PrintToneControls probeOnly{};
            probeOnly.mode     = PrintToneMode::Off;
            probeOnly.bpc_mode = graph.print_tone.bpc_mode;
            if (graph.medium == SessionMediumKind::ReflectionPaperColor) {
                activeToneState = ctx_.printPipeline().solveReflectionPaperColorTone(
                    cached_dev_, graph.paper_color, probeOnly, isScanProducer, opaqueD);
            } else if (graph.medium == SessionMediumKind::TransmissionPrint) {
                activeToneState = ctx_.printPipeline().solveTransmissionPrintTone(
                    cached_dev_, graph.transmission_print, probeOnly, isScanProducer, opaqueD);
            } else if (graph.medium == SessionMediumKind::ReflectionPaperVC) {
                if (auto paper = ctx_.pack().resolveReflectionPaper(graph.paper_vc.paper_id)) {
                    const bool useSub = graph.paper_vc.use_paper_substrate || (graph.paper_vc.surface_reflectance > 0.0f);
                    auto paperMat = buildReflectionPaperMaterial(*paper, useSub);
                    Spectrum81 viewLamp = viewingLampForKelvin(graph.paper_vc.viewing_kelvin);
                    activeToneState.bpc = ctx_.printPipeline().resolveDirectViewPaperBpc(
                        *paperMat, viewLamp, graph.paper_vc.surface_reflectance,
                        graph.print_tone.bpc_mode, &activeToneState.medium_white_oklab);
                    activeToneState.valid = true;
                }
            }
        }
    }
    last_tone_state_     = activeToneState;
    last_auto_shift_     = digitalAutoShift;
    res.print_tone_state = activeToneState;
    if (wantsPrintTone && activeToneState.valid) {
        res.solved_exposure_ev = activeToneState.solved_shift_ev;
    }

    const bool resampled = optional_roi.empty() && (td.width != sd.width || td.height != sd.height);
    const FrameWindow window = scaledWindow(graph.frame_window, sd, td.width, td.height, resampled);
    DevelopedFilm placed = cached_dev_;
    if (window.isPart()) {
        placed.domain.roi_x         += window.x;
        placed.domain.roi_y         += window.y;
        placed.domain.full_width_px  = window.full_w;
        placed.domain.full_height_px = window.full_h;
    }
    res.ok = deliverDeveloped(placed, graph, solvedEv, digitalAutoShift, activeToneState, target_tex, optional_roi,
                              sd.width, sd.height, window, res.total_gpu_ms);
    if (!res.ok) {
        std::string medDesc;
        switch (graph.medium) {
            case SessionMediumKind::DirectView:           medDesc = "DirectView"; break;
            case SessionMediumKind::DigitalOutput:        medDesc = "DigitalOutput"; break;
            case SessionMediumKind::TransmissionPrint:    medDesc = "TransmissionPrint(" + graph.transmission_print.print_id + ")"; break;
            case SessionMediumKind::ReflectionPaperColor: medDesc = "ReflectionPaperColor(" + graph.paper_color.paper_id + ")"; break;
            case SessionMediumKind::ReflectionPaperVC:
                medDesc = "ReflectionPaperVC(" + graph.paper_vc.paper_id + ")";
                if (cached_dev_.material && cached_dev_.material->layout != DensityLayout::MonoSilver) {
                    res.error = "Monochrome VC paper ('" + graph.paper_vc.paper_id +
                                "') requires a monochrome film stock (got color stock '" + activeStock + "')";
                    return res;
                }
                break;
            case SessionMediumKind::LabScan:              medDesc = "LabScan"; break;
            case SessionMediumKind::Telecine:             medDesc = "Telecine"; break;
        }
        res.error = "deliverDeveloped failed (stock=" + activeStock + ", medium=" + medDesc +
                    ", target=" + std::to_string(td.width) + "x" + std::to_string(td.height) + ")";
    }
    return res;
}

// ============================================================================
// RollSession
// ============================================================================
RollSession::RollSession(RenderContext& ctx)
    : ctx_(ctx)
    , frame_session_(ctx, 1024u)
{}

RollCalibration RollSession::analyzeRoll(std::span<const RollFrameInput> frames,
                                         const UnifiedGraphConfig& base_graph)
{
    cal_ = {};
    if (frames.empty()) return cal_;

    std::array<std::vector<float>, 3> borders{};
    std::array<std::vector<float>, 3> strays{};
    for (const auto& f : frames) {
        if (f.has_border_sample) {
            for (int c = 0; c < 3; ++c) {
                borders[c].push_back(f.border_rgb[c]);
                strays[c].push_back(f.stray_light_rgb[c]);
            }
        }
    }
    if (!borders[0].empty()) {
        for (int c = 0; c < 3; ++c) {
            cal_.median_border_rgb[c]      = medianOf(borders[c]);
            cal_.median_stray_light_rgb[c] = medianOf(strays[c]);
        }
    } else {
        cal_.median_border_rgb      = base_graph.scanner.clear_base_rgb;
        cal_.median_stray_light_rgb = base_graph.scanner.stray_light_rgb;
    }

    UnifiedGraphConfig g = base_graph;
    if (g.producer == ProducerKind::Scan && !borders[0].empty()) {
        g.scanner.clear_base_rgb  = cal_.median_border_rgb;
        g.scanner.stray_light_rgb = cal_.median_stray_light_rgb;
    }

    std::array<std::vector<float>, 4> p01s{}, p05s{}, p25s{}, p50s{}, p75s{}, p95s{}, p99s{}, means{}, logMeans{};
    std::shared_ptr<const FilmMaterial> matRef;
    ExposureReference expRef = (g.producer == ProducerKind::Scan)
        ? ExposureReference::UnknownUncalibrated
        : ExposureReference::KnownCalibrated;

    // Use matching 1024 px canonical proxy edge & preserve exact 1:1 per-frame indexing
    StillSession probeSession(ctx_, 1024u);
    auto dummyOut = ctx_.device().createTexture({16, 16, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                                 TextureUsage::RenderTarget | TextureUsage::CopySrc, "RollProbeOut"});
    cal_.per_frame_stats.resize(frames.size());
    uint32_t validCount = 0;

    for (size_t idx = 0; idx < frames.size(); ++idx) {
        const auto& f = frames[idx];
        if (!f.input_tex.valid()) continue;
        UnifiedGraphConfig probeG = g;
        probeG.auto_expose       = false;
        probeG.force_proxy_stats = true;
        probeG.medium            = SessionMediumKind::DirectView;
        auto rr = probeSession.render(f.input_tex, f.content_hash, probeG, dummyOut);
        if (!rr.ok) continue;

        cal_.per_frame_stats[idx] = rr.canonical_proxy_stats;
        ++validCount;
        if (!matRef && rr.developed.material) {
            matRef = rr.developed.material;
            expRef = rr.developed.exposure_ref;
        }
        const auto& st = rr.canonical_proxy_stats;
        for (int c = 0; c < 4; ++c) {
            p01s[c].push_back(st.p01_d[c]);
            p05s[c].push_back(st.p05_d[c]);
            p25s[c].push_back(st.p25_d[c]);
            p50s[c].push_back(st.p50_d[c]);
            p75s[c].push_back(st.p75_d[c]);
            p95s[c].push_back(st.p95_d[c]);
            p99s[c].push_back(st.p99_d[c]);
            means[c].push_back(st.mean_d[c]);
            logMeans[c].push_back(st.log_mean_d[c]);
        }
    }
    ctx_.device().destroyTexture(dummyOut);

    if (validCount == 0 || !matRef) return cal_;

    cal_.frame_count = validCount;
    for (int c = 0; c < 4; ++c) {
        cal_.roll_median_stats.p01_d[c]      = medianOf(p01s[c]);
        cal_.roll_median_stats.p05_d[c]      = medianOf(p05s[c]);
        cal_.roll_median_stats.p25_d[c]      = medianOf(p25s[c]);
        cal_.roll_median_stats.p50_d[c]      = medianOf(p50s[c]);
        cal_.roll_median_stats.p75_d[c]      = medianOf(p75s[c]);
        cal_.roll_median_stats.p95_d[c]      = medianOf(p95s[c]);
        cal_.roll_median_stats.p99_d[c]      = medianOf(p99s[c]);
        cal_.roll_median_stats.mean_d[c]     = medianOf(means[c]);
        cal_.roll_median_stats.log_mean_d[c] = medianOf(logMeans[c]);
    }
    for (const auto& s : cal_.per_frame_stats) {
        if (s.valid_pixel_count > 0) {
            cal_.roll_median_stats.valid_pixel_count = s.valid_pixel_count;
            cal_.roll_median_stats.total_pixel_count = s.total_pixel_count;
            break;
        }
    }

    auto prof = resolveSessionSolverProfile(ctx_.pack(), *matRef, base_graph);
    cal_.roll_exposure_ev = solveSessionAutoExposure(cal_.roll_median_stats, *matRef, expRef, base_graph.medium,
                                                     prof.has_receiver ? &prof : nullptr);
    cal_.valid = true;
    return cal_;
}

StillRenderResult RollSession::renderFrame(const RollFrameInput& frame,
                                           const UnifiedGraphConfig& base_graph,
                                           GpuTextureHandle target_tex,
                                           RoiRect optional_roi)
{
    UnifiedGraphConfig g = base_graph;
    g.auto_expose = false;
    if (cal_.valid) {
        if (g.producer == ProducerKind::Scan) {
            g.scanner.clear_base_rgb  = cal_.median_border_rgb;
            g.scanner.stray_light_rgb = cal_.median_stray_light_rgb;
        }
        const bool toneOwnsTiming = (g.print_tone.mode != PrintToneMode::Off);
        switch (g.medium) {
            case SessionMediumKind::TransmissionPrint:
                if (!toneOwnsTiming) g.transmission_print.print_exposure_ev += cal_.roll_exposure_ev;
                break;
            case SessionMediumKind::ReflectionPaperColor:
                if (!toneOwnsTiming) g.paper_color.exposure_ev += cal_.roll_exposure_ev;
                break;
            case SessionMediumKind::ReflectionPaperVC:
                if (g.vc_passes.empty()) {
                    VcEnlargerPassConfig p{};
                    p.enlarger_kelvin = 3200.0f;
                    p.filter_transmittance.fill(1.0f);
                    p.exposure_stops = cal_.roll_exposure_ev;
                    g.vc_passes.push_back(p);
                } else {
                    for (auto& p : g.vc_passes) p.exposure_stops += cal_.roll_exposure_ev;
                }
                break;
            case SessionMediumKind::DigitalOutput:
                if (!toneOwnsTiming) g.digital_output.exposure_ev += cal_.roll_exposure_ev;
                break;
            case SessionMediumKind::DirectView:
                g.direct_view.exposure_gain_ev += cal_.roll_exposure_ev;
                break;
            case SessionMediumKind::LabScan:
            case SessionMediumKind::Telecine:
                g.scan_print.exposure_ev += cal_.roll_exposure_ev;
                break;
        }
    }

    // Reuse persistent owned frame_session_ so res.developed stays valid (no dangling handle after return!)
    auto res = frame_session_.render(frame.input_tex, frame.content_hash, g, target_tex, optional_roi);
    res.solved_exposure_ev = cal_.roll_exposure_ev;
    return res;
}

// ============================================================================
// StreamSession (ZERO steady-state GPU allocs + Pinned LUTs + WebGPU-valid RGBA32F!)
// ============================================================================
StreamSession::StreamSession(RenderContext& ctx)
    : ctx_(ctx)
{}

StreamSession::~StreamSession() {
    releaseResources();
}

void StreamSession::resetTemporalState() noexcept {
    frame_index_       = 0;
    has_ema_           = false;
    ema_stats_         = {};
    ema_ev_offset_     = 0.0f;
    ema_digital_shift_ = {0.0f, 0.0f, 0.0f};
    tone_smoother_.reset();
    last_stream_tone_state_ = {};
    for (auto& s : slots_) {
        s.has_pending_stats = false;
        s.has_pending_meter = false;
        s.grain_cells_hash  = 0;
    }
    baked_exposure_hash_ = 0;
    baked_release_hash_  = 0;
    baked_curves_hash_   = 0;
    baked_deliver_hash_  = 0;
    packed_grain_hash_   = 0;
    grain_axes_hash_     = 0;
}

GpuTextureHandle StreamSession::frameTexture(const TextureDesc& desc) {
    for (auto it = spare_textures_.begin(); it != spare_textures_.end(); ++it) {
        const TextureDesc had = ctx_.device().textureDesc(*it);
        if (had.width == desc.width && had.height == desc.height && had.depth == desc.depth &&
            had.format == desc.format && had.dim == desc.dim && had.usage == desc.usage) {
            const GpuTextureHandle texture = *it;
            spare_textures_.erase(it);
            return texture;
        }
    }
    return ctx_.device().createTexture(desc);
}

void StreamSession::retireTexture(GpuTextureHandle texture, bool keep) {
    // Only what the GPU alone writes: nothing uploads into a texture a frame in flight may still read.
    const TextureDesc desc = ctx_.device().textureDesc(texture);
    constexpr uint64_t kWorthKeeping = 1ull << 20;
    if (keep && desc.dim == TextureDim::Tex2D && desc.byteSize() >= kWorthKeeping &&
        !hasUsage(desc.usage, TextureUsage::CopyDst) && !hasUsage(desc.usage, TextureUsage::HostVisible)) {
        spare_textures_.push_back(texture);
    } else {
        ctx_.device().destroyTexture(texture);
    }
}

void StreamSession::dropSpareTextures() {
    for (const GpuTextureHandle texture : spare_textures_) ctx_.device().destroyTexture(texture);
    spare_textures_.clear();
}

void StreamSession::releaseResources(bool keep_textures) {
    auto& dev = ctx_.device();
    dropSpareTextures();
    for (GpuTextureHandle* t : {&tex_exp_packed_, &tex_baked_exposure_, &tex_baked_curves_, &tex_baked_deliver_,
                                &tex_baked_release_, &tex_scatter_c_hn_, &tex_scatter_d_a_, &tex_scatter_d_b_, &tex_grain_packed_, &tex_dir_eighth_a_, &tex_dir_eighth_b_, &tex_baked_density_}) {
        if (t->valid()) { retireTexture(*t, keep_textures); *t = {}; }
    }
    for (GpuBufferHandle* b : {&buf_grain_axes_, &buf_grain_levels_}) {
        if (b->valid()) { dev.destroyBuffer(*b); *b = {}; }
    }
    baked_exposure_hash_ = 0;
    baked_release_hash_  = 0;
    baked_curves_hash_   = 0;
    baked_deliver_hash_  = 0;
    packed_grain_hash_   = 0;
    grain_axes_hash_     = 0;
    // Release LUT cache pins cleanly
    pin_exposure_       = {};
    pin_halo_exposure_  = {};
    pin_donor_exposure_ = {};
    pin_film_to_recv_   = {};
    pin_print_to_xyz_   = {};
    lut_exposure_       = {};
    lut_halo_exposure_  = {};
    lut_donor_exposure_ = {};
    lut_film_to_recv_   = {};
    lut_print_to_xyz_   = {};
    prepared_halo_sens_hash_ = 0;
    if (lut_exposure_f16_.valid())       { retireTexture(lut_exposure_f16_, keep_textures);       lut_exposure_f16_ = {}; }
    if (lut_halo_exposure_f16_.valid())  { retireTexture(lut_halo_exposure_f16_, keep_textures);  lut_halo_exposure_f16_ = {}; }
    if (lut_donor_exposure_f16_.valid()) { retireTexture(lut_donor_exposure_f16_, keep_textures); lut_donor_exposure_f16_ = {}; }
    if (lut_film_to_recv_f16_.valid())   { retireTexture(lut_film_to_recv_f16_, keep_textures);   lut_film_to_recv_f16_ = {}; }
    if (lut_print_to_xyz_f16_.valid())   { retireTexture(lut_print_to_xyz_f16_, keep_textures);   lut_print_to_xyz_f16_ = {}; }

    if (tex_exp_.valid())        { retireTexture(tex_exp_, keep_textures);        tex_exp_ = {}; }
    if (tex_donor_exp_.valid())  { retireTexture(tex_donor_exp_, keep_textures);  tex_donor_exp_ = {}; }
    if (tex_donor_half_.valid()) { retireTexture(tex_donor_half_, keep_textures); tex_donor_half_ = {}; }
    if (tex_donor_qtr_.valid())  { retireTexture(tex_donor_qtr_, keep_textures);  tex_donor_qtr_ = {}; }
    if (tex_tmp_a_.valid())      { retireTexture(tex_tmp_a_, keep_textures);      tex_tmp_a_ = {}; }
    if (tex_tmp_b_.valid())      { retireTexture(tex_tmp_b_, keep_textures);      tex_tmp_b_ = {}; }
    if (tex_mtf_half_.valid())   { retireTexture(tex_mtf_half_, keep_textures);   tex_mtf_half_ = {}; }
    if (tex_dir_half_a_.valid()) { retireTexture(tex_dir_half_a_, keep_textures); tex_dir_half_a_ = {}; }
    if (tex_dir_half_b_.valid()) { retireTexture(tex_dir_half_b_, keep_textures); tex_dir_half_b_ = {}; }
    if (tex_dir_qtr_a_.valid())  { retireTexture(tex_dir_qtr_a_, keep_textures);  tex_dir_qtr_a_ = {}; }
    if (tex_dir_qtr_b_.valid())  { retireTexture(tex_dir_qtr_b_, keep_textures);  tex_dir_qtr_b_ = {}; }
    if (tex_dev_meter_.valid())  { retireTexture(tex_dev_meter_, keep_textures);  tex_dev_meter_ = {}; }
    if (tex_dev_shared_.valid()) { retireTexture(tex_dev_shared_, keep_textures); tex_dev_shared_ = {}; }
    if (tex_dev_mtf_.valid())    { retireTexture(tex_dev_mtf_, keep_textures);    tex_dev_mtf_ = {}; }
    if (tex_flat_dir_.valid())   { retireTexture(tex_flat_dir_, keep_textures);   tex_flat_dir_ = {}; }
    if (tex_flat_dev_.valid())   { retireTexture(tex_flat_dev_, keep_textures);   tex_flat_dev_ = {}; }
    pso_stage_in_ = {};
    pso_stage_out_ = {};
    if (tex_halo_base_.valid())      { retireTexture(tex_halo_base_, keep_textures);      tex_halo_base_ = {}; }
    if (tex_scatter_a_src_.valid())  { retireTexture(tex_scatter_a_src_, keep_textures);  tex_scatter_a_src_ = {}; }
    if (tex_scatter_a_tmp_.valid())  { retireTexture(tex_scatter_a_tmp_, keep_textures);  tex_scatter_a_tmp_ = {}; }
    if (tex_scatter_a_tn_.valid())   { retireTexture(tex_scatter_a_tn_, keep_textures);   tex_scatter_a_tn_ = {}; }
    if (tex_scatter_b_tmp_.valid())  { retireTexture(tex_scatter_b_tmp_, keep_textures);  tex_scatter_b_tmp_ = {}; }
    if (tex_scatter_b_tw_.valid())   { retireTexture(tex_scatter_b_tw_, keep_textures);   tex_scatter_b_tw_ = {}; }
    if (tex_scatter_b_hn_.valid())   { retireTexture(tex_scatter_b_hn_, keep_textures);   tex_scatter_b_hn_ = {}; }
    if (tex_halo_spec_b_.valid())    { retireTexture(tex_halo_spec_b_, keep_textures);    tex_halo_spec_b_ = {}; }
    if (tex_halo_ring_b_.valid())    { retireTexture(tex_halo_ring_b_, keep_textures);    tex_halo_ring_b_ = {}; }
    if (ubo_scatter_ab_ds_.valid())  { dev.destroyBuffer(ubo_scatter_ab_ds_);   ubo_scatter_ab_ds_ = {}; }
    for (auto t : tex_halo_pyr_)  if (t.valid()) retireTexture(t, keep_textures);
    tex_halo_pyr_.clear();
    for (auto b : halo_ds_ubos_)  if (b.valid()) dev.destroyBuffer(b);
    halo_ds_ubos_.clear();
    halo_ds_levels_.clear();
    if (tex_halo_a_.valid())    { retireTexture(tex_halo_a_, keep_textures);    tex_halo_a_ = {}; }
    if (tex_halo_b_.valid())    { retireTexture(tex_halo_b_, keep_textures);    tex_halo_b_ = {}; }
    if (tex_ofx_in_.valid())    { retireTexture(tex_ofx_in_, keep_textures);    tex_ofx_in_ = {}; }
    if (tex_lens_.valid())      { retireTexture(tex_lens_, keep_textures);      tex_lens_ = {}; }
    if (tex_ofx_out_.valid())   { retireTexture(tex_ofx_out_, keep_textures);   tex_ofx_out_ = {}; }

    for (auto& s : slots_) {
        if (s.tex_dev.valid())         retireTexture(s.tex_dev, keep_textures);
        if (s.ubo_expose.valid())       dev.destroyBuffer(s.ubo_expose);
        if (s.ubo_donor_expose.valid()) dev.destroyBuffer(s.ubo_donor_expose);
        if (s.ubo_halo_expose.valid())  dev.destroyBuffer(s.ubo_halo_expose);
        if (s.ubo_mtf_h.valid())       dev.destroyBuffer(s.ubo_mtf_h);
        if (s.ubo_mtf_v.valid())       dev.destroyBuffer(s.ubo_mtf_v);
        if (s.ubo_mtf_h2.valid())      dev.destroyBuffer(s.ubo_mtf_h2);
        if (s.ubo_mtf_mix.valid())     dev.destroyBuffer(s.ubo_mtf_mix);
        if (s.ubo_halo_h.valid())         dev.destroyBuffer(s.ubo_halo_h);
        if (s.ubo_halo_v.valid())         dev.destroyBuffer(s.ubo_halo_v);
        if (s.ubo_scatter_tn_h.valid())   dev.destroyBuffer(s.ubo_scatter_tn_h);
        if (s.ubo_scatter_tn_v.valid())   dev.destroyBuffer(s.ubo_scatter_tn_v);
        if (s.ubo_scatter_tw_h.valid())   dev.destroyBuffer(s.ubo_scatter_tw_h);
        if (s.ubo_scatter_tw_v.valid())   dev.destroyBuffer(s.ubo_scatter_tw_v);
        if (s.ubo_scatter_hn_h.valid())   dev.destroyBuffer(s.ubo_scatter_hn_h);
        if (s.ubo_scatter_hn_v.valid())   dev.destroyBuffer(s.ubo_scatter_hn_v);
        if (s.ubo_scatter_combine.valid()) dev.destroyBuffer(s.ubo_scatter_combine);
        if (s.ubo_pre_dir.valid())        dev.destroyBuffer(s.ubo_pre_dir);
        if (s.ubo_dir_h.valid())       dev.destroyBuffer(s.ubo_dir_h);
        if (s.ubo_dir_v.valid())       dev.destroyBuffer(s.ubo_dir_v);
        if (s.ubo_finalize.valid())    dev.destroyBuffer(s.ubo_finalize);
        if (s.ubo_medium_mtf.valid())  dev.destroyBuffer(s.ubo_medium_mtf);
        if (s.ubo_deliver.valid())     dev.destroyBuffer(s.ubo_deliver);
        if (s.ubo_stats.valid())       dev.destroyBuffer(s.ubo_stats);
        if (s.buf_stats_hist.valid())  dev.destroyBuffer(s.buf_stats_hist);
        if (s.ubo_meter_dev.valid())   dev.destroyBuffer(s.ubo_meter_dev);
        if (s.ubo_meter_grid.valid())  dev.destroyBuffer(s.ubo_meter_grid);
        if (s.buf_meter_grid.valid())  dev.destroyBuffer(s.buf_meter_grid);
        if (s.buf_grain_cells.valid()) dev.destroyBuffer(s.buf_grain_cells);
    }
    slots_.clear();
    if (buf_film_hd_.valid())    { dev.destroyBuffer(buf_film_hd_);    buf_film_hd_ = {}; }
    film_curve_cpu_.clear();
    prepared_neutral_dir_hash_ = 0;
    prepared_digital_lut_hash_ = 0;
    prepared_inline_mtf_hash_ = 0;
    cached_inline_mtf_valid_ = false;
    cached_inline_mtf_ = {0.0f, 0.0f, 0.0f, 0.0f};
    cached_wide_mtf_split_ = {};
    if (buf_print_hd_.valid())   { dev.destroyBuffer(buf_print_hd_);   buf_print_hd_ = {}; }
    if (linear_sampler_.valid()) { dev.destroySampler(linear_sampler_); linear_sampler_ = {}; }
    pin_grain_atlas_ = {};
    prepared_grain_atlas_.reset();
    prepared_grain_key_ = 0;
    print_mat_.reset();
    stream_paper_cal_ = {};
    use_fused_stream_ = false;
    still_quality_    = false;
    prepared_stage_   = PipelineStage::Full;
    prepared_medium_mtf_capable_ = false;
    prepared_paper_mtf_mm_ = 0.0f;
    prepared_ = false;
    resetTemporalState();
}

void StreamSession::updateNeutralInhibIfNeeded(const ResolvedDirParams& dir_eff, bool enable_dir) {
    if (is_mono_ || film_curve_cpu_.size() < 768u || !buf_film_hd_.valid()) return;
    const bool active = enable_dir && dir_eff.active;
    uint64_t h = 0xD1A01002ull;
    h = hashPod(active, h);
    if (active) {
        h = hashPod(dir_eff.row0, h);
        h = hashPod(dir_eff.row1, h);
        h = hashPod(dir_eff.row2, h);
        h = hashPod(dir_eff.donor_count, h);
        if (dir_eff.donor_count > 0u) h = hashPod(dir_eff.donor_w0, h);
        if (dir_eff.donor_count > 1u) h = hashPod(dir_eff.donor_w1, h);
        if (dir_eff.donor_count > 2u) h = hashPod(dir_eff.donor_w2, h);
    }
    if (h == prepared_neutral_dir_hash_) return;

    for (size_t i = 0; i < 256u; ++i) {
        film_curve_cpu_[256u + i].x = 0.0f;
        film_curve_cpu_[256u + i].y = 0.0f;
        film_curve_cpu_[256u + i].z = 0.0f;
        film_curve_cpu_[512u + i]   = {0.0f, 0.0f, 0.0f, 0.0f};
    }
    if (active && stock_.material) {
        const bool isPos = (stock_.material->polarity == FilmPolarity::Positive);
        const float dmaxInv[3] = {
            1.0f / std::max(stock_.hd_curves[0].dMax(), 1e-6f),
            1.0f / std::max(stock_.hd_curves[1].dMax(), 1e-6f),
            1.0f / std::max(stock_.hd_curves[2].dMax(), 1e-6f)
        };
        const size_t nDonors = std::min<size_t>(stock_.donor_layers.size(), static_cast<size_t>(dir_eff.donor_count));
        for (size_t i = 0; i < 256u; ++i) {
            const float lh = film_lh_min_ + (film_lh_max_ - film_lh_min_) * (static_cast<float>(i) / 255.0f);
            const Float4& dN = film_curve_cpu_[i];
            const float dArr[3] = {dN.x, dN.y, dN.z};
            float rN[3] = {};
            for (int c = 0; c < 3; ++c) {
                const float aN = isPos ? std::clamp(1.0f - dArr[c] * dmaxInv[c], 0.0f, 1.0f)
                                       : std::clamp(dArr[c] * dmaxInv[c], 0.0f, 1.0f);
                rN[c] = evalHillReleaseCPU(aN, stock_.dir_release_kappa[c], stock_.dir_release_gamma[c]);
            }
            float rDonorN[3] = {0.0f, 0.0f, 0.0f};
            for (size_t m = 0; m < nDonors; ++m) {
                const auto& dl = stock_.donor_layers[m];
                const float act = std::clamp(dl.activation_curve.evaluate(lh), 0.0f, 1.0f);
                rDonorN[m] = evalHillReleaseCPU(act, dl.release_kappa, dl.release_gamma);
            }
            film_curve_cpu_[512u + i] = {rDonorN[0], rDonorN[1], rDonorN[2], 0.0f};

            float n0 = dir_eff.row0[0] * rN[0] + dir_eff.row0[1] * rN[1] + dir_eff.row0[2] * rN[2];
            float n1 = dir_eff.row1[0] * rN[0] + dir_eff.row1[1] * rN[1] + dir_eff.row1[2] * rN[2];
            float n2 = dir_eff.row2[0] * rN[0] + dir_eff.row2[1] * rN[1] + dir_eff.row2[2] * rN[2];
            if (nDonors > 0u) {
                n0 += dir_eff.donor_w0[0] * rDonorN[0];
                n1 += dir_eff.donor_w0[1] * rDonorN[0];
                n2 += dir_eff.donor_w0[2] * rDonorN[0];
            }
            if (nDonors > 1u) {
                n0 += dir_eff.donor_w1[0] * rDonorN[1];
                n1 += dir_eff.donor_w1[1] * rDonorN[1];
                n2 += dir_eff.donor_w1[2] * rDonorN[1];
            }
            if (nDonors > 2u) {
                n0 += dir_eff.donor_w2[0] * rDonorN[2];
                n1 += dir_eff.donor_w2[1] * rDonorN[2];
                n2 += dir_eff.donor_w2[2] * rDonorN[2];
            }
            film_curve_cpu_[256u + i].x = n0;
            film_curve_cpu_[256u + i].y = n1;
            film_curve_cpu_[256u + i].z = n2;
        }
    }
    ctx_.device().uploadBuffer(
        buf_film_hd_,
        std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&film_curve_cpu_[256u]), 512u * sizeof(Float4)),
        256u * sizeof(Float4));
    prepared_neutral_dir_hash_ = h;
}

bool StreamSession::updateDigitalCurveLutIfNeeded(uint32_t style_code,
                                                  float grade,
                                                  float base_g,
                                                  bool use_shadow_toe,
                                                  bool is_print_hdr,
                                                  float hdr_headroom_stops,
                                                  float hdr_spec_expand,
                                                  float& out_r_min,
                                                  float& out_r_scale)
{
    if (film_curve_cpu_.size() < 512u || !buf_film_hd_.valid()) return false;
    if (style_code < 1u || style_code > 3u) return false;
    if (style_code == 1u && base_g <= 0.01f) return false;

    const float rMin = is_print_hdr ? -2.20f : -1.80f;
    const float rMax = 1.20f;
    const float rScale = 511.0f / (rMax - rMin);

    uint64_t h = 0xD1617A11ull;
    h = hashPod(style_code, h);
    h = hashPod(grade, h);
    h = hashPod(style_code == 1u ? base_g : 0.73f, h);
    h = hashPod(use_shadow_toe, h);
    h = hashPod(is_print_hdr, h);
    if (is_print_hdr) {
        h = hashPod(hdr_headroom_stops, h);
        h = hashPod(hdr_spec_expand, h);
    }
    if (use_shadow_toe && prepared_shadow_toe_.valid) {
        h = hashPod(prepared_shadow_toe_.black_read, h);
        h = fnv1a(prepared_shadow_toe_.table.data(), prepared_shadow_toe_.table.size() * sizeof(float), h);
    }
    if (h == prepared_digital_lut_hash_) {
        out_r_min   = digital_lut_r_min_;
        out_r_scale = digital_lut_r_scale_;
        return true;
    }

    constexpr float kLn10          = 2.30258509299f;
    constexpr float kInvLn10       = 0.43429448190f;
    constexpr float kRefAnchor     = -0.2618395f;
    constexpr float kRefBaseTarget =  1.0248001f;
    constexpr float kRefFloor      =  0.00359749f;
    constexpr float kGradedBase    =  0.73f;
    constexpr float kInvGradedPerV =  0.54f / 0.73f;
    constexpr float kDMid          =  0.7447274949f;

    auto softplus = [](float x) -> float {
        return (x > 0.0f) ? (x + std::log(1.0f + std::exp(-x))) : std::log(1.0f + std::exp(x));
    };
    auto refCurveNetD = [&](float x) -> float {
        const float t = 0.16f * softplus((x + 0.52f) / 0.16f);
        const float s = 0.14f * softplus((x - 0.42f) / 0.14f);
        return 2.60f * std::clamp(t - s, 0.0f, 0.94f);
    };
    auto stretchShadows = [](float v, float base, float scale) -> float {
        if (v <= 0.0f || base <= 0.0f || std::abs(scale - 1.0f) < 1e-6f) return v;
        if (scale <= 0.4f) return v * scale;
        const float width = 0.28f * base;
        const float norm  = 1.0f - std::exp(-(base / width) * (base / width));
        const float ratio = v / width;
        return v + (scale - 1.0f) * v * (1.0f - std::exp(-ratio * ratio)) / std::max(norm, 1e-6f);
    };
    auto stableGenPower4 = [](float t) -> float {
        if (t <= 0.0f) return 0.0f;
        if (t <= 1.0f) {
            const float t2 = t * t;
            return t / std::sqrt(std::sqrt(1.0f + t2 * t2));
        }
        const float inv = 1.0f / t;
        const float inv2 = inv * inv;
        return 1.0f / std::sqrt(std::sqrt(1.0f + inv2 * inv2));
    };
    auto smoothstep01 = [](float edge0, float edge1, float x) -> float {
        const float t = std::clamp((x - edge0) / (edge1 - edge0), 0.0f, 1.0f);
        return t * t * (3.0f - 2.0f * t);
    };
    auto gradedTrans = [&](float val, float k, float pivot) -> float {
        constexpr float vStar   = 0.6955f;
        constexpr float dMinEff = 0.004f;
        constexpr float dMaxEff = 2.295f;
        constexpr float aHl     = 3.0f;
        constexpr float aSh     = 6.0f;
        float v = k * (val - pivot);
        v += 0.05f * 0.6f * std::tanh((v - vStar) * (1.0f / 0.6f));
        const float v1 = dMinEff + softplus(aHl * (v - dMinEff)) * (1.0f / aHl);
        const float d  = dMaxEff - softplus(aSh * (dMaxEff - v1)) * (1.0f / aSh);
        constexpr float black = 0.00501187234f;
        return std::clamp((std::exp(-d * kLn10) - black) * (1.0f / (1.0f - black)), 0.0f, 1.0f);
    };
    auto gradedShadowRead = [](float relative, float black, float ratio) -> float {
        if (std::abs(ratio - 1.0f) < 1e-6f) return relative;
        if (relative <= 0.0f) return ratio * relative;
        if (relative >= black || black <= 0.0f) return relative;
        const float u = relative / black;
        return black * ratio * u / (1.0f + (ratio - 1.0f) * u);
    };
    auto sampleToe64 = [&](float relative, float blackRead) -> float {
        if (relative <= 0.0f) return prepared_shadow_toe_.table[0];
        if (relative >= blackRead || blackRead <= 1e-5f) return 0.0f;
        const float s = std::clamp(relative / blackRead, 0.0f, 1.0f) * 63.0f;
        const int idx = std::min(static_cast<int>(std::floor(s)), 62);
        const float f = s - static_cast<float>(idx);
        return prepared_shadow_toe_.table[static_cast<size_t>(idx)] * (1.0f - f)
             + prepared_shadow_toe_.table[static_cast<size_t>(idx + 1)] * f;
    };

    const float peakExt = is_print_hdr ? (std::exp2(std::clamp(hdr_headroom_stops, 0.0f, 5.0f)) * 2.0f) : 1.0f;
    const float dMinHdr = is_print_hdr ? (-std::log(peakExt) * kInvLn10) : 0.0f;
    const float roomD   = std::max(kDMid - dMinHdr, 0.35f);
    const float specExp = std::clamp(hdr_spec_expand, -1.5f, 2.5f);
    const float gClamp  = std::clamp(grade, 0.0f, 5.0f);
    const float gradeRatio = std::exp(0.225f * (gClamp - 2.0f));
    const float kGraded = 2.894f * gradeRatio;
    const float pivotGraded = 0.46f - 0.6955f / kGraded;
    const float slopeD = 2.14f * gradeRatio;
    const float baseScale = kRefBaseTarget / std::max(base_g, 0.05f);
    const float gradedStretchScale = kRefBaseTarget / kGradedBase;
    const float toeBlack = std::max(prepared_shadow_toe_.valid ? prepared_shadow_toe_.black_read : 0.73f, 0.05f);

    for (size_t i = 0; i < 512u; ++i) {
        const float r = rMin + (rMax - rMin) * (static_cast<float>(i) / 511.0f);
        float outVal = 0.0f;
        if (style_code == 1u) {
            if (is_print_hdr && r < 0.0f) {
                const float hiStops = (-r) * (1.0f / 0.3010299957f);
                const float specShift = specExp * smoothstep01(0.0f, 2.2f, hiStops);
                const float tExp = std::max((-r) + specShift * 0.3010299957f, 0.0f) * 2.20f;
                const float dHdr = std::clamp(kDMid - roomD * stableGenPower4(tExp / roomD), dMinHdr, 4.0f);
                outVal = std::max(std::exp(-dHdr * kLn10), 0.0f);
            } else {
                const float rs = (r > 0.0f) ? stretchShadows(r, base_g, baseScale) : r;
                const float netD = refCurveNetD(kRefAnchor + rs);
                outVal = std::max((std::exp(-netD * kLn10) - kRefFloor) * (1.0f / (1.0f - kRefFloor)), 0.0f);
            }
        } else {
            float hi = 0.0f;
            if (r < 0.04f) {
                const float val = r * kInvGradedPerV + 0.46f;
                if (is_print_hdr && r < 0.0f) {
                    const float hiStops = (-r) * (1.0f / 0.3010299957f);
                    const float specShift = specExp * smoothstep01(0.0f, 2.2f, hiStops);
                    const float tExp = std::max((-r) + specShift * 0.3010299957f, 0.0f) * slopeD;
                    const float dHdr = std::clamp(kDMid - roomD * stableGenPower4(tExp / roomD), dMinHdr, 4.0f);
                    hi = std::max(std::exp(-dHdr * kLn10), 0.0f);
                } else {
                    hi = gradedTrans(val, kGraded, pivotGraded);
                }
            }
            float sh = 0.0f;
            if (r > -0.04f) {
                if (use_shadow_toe && prepared_shadow_toe_.valid) {
                    const float gr = gradedShadowRead(r, toeBlack, gradeRatio);
                    sh = sampleToe64(gr, toeBlack);
                } else {
                    const float gr  = gradedShadowRead(r, kGradedBase, gradeRatio);
                    const float shR = stretchShadows(gr, kGradedBase, gradedStretchScale);
                    const float shD = refCurveNetD(kRefAnchor + shR);
                    sh = std::max((std::exp(-shD * kLn10) - kRefFloor) * (1.0f / (1.0f - kRefFloor)), 0.0f);
                }
            }
            if (r <= -0.04f) {
                outVal = hi;
            } else if (r >= 0.04f) {
                outVal = sh;
            } else {
                const float t = (r + 0.04f) * 12.5f;
                const float b = t * t * (3.0f - 2.0f * t);
                outVal = hi + (sh - hi) * b;
            }
        }
        film_curve_cpu_[i].w = outVal;
    }

    ctx_.device().uploadBuffer(
        buf_film_hd_,
        std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(film_curve_cpu_.data()),
                                 film_curve_cpu_.size() * sizeof(Float4)),
        0);
    prepared_digital_lut_hash_ = h;
    digital_lut_r_min_   = rMin;
    digital_lut_r_scale_ = rScale;
    out_r_min            = rMin;
    out_r_scale          = rScale;
    return true;
}

bool StreamSession::prepare(uint32_t width,
                            uint32_t height,
                            PixelFormat target_format,
                            const StreamConfig& cfg)
{
    last_error_.clear();
    // A clip whose print is timed frame by frame is prepared again for each one: its frame textures stay.
    releaseResources(prepared_ && width == width_ && height == height_ && target_format == target_format_);
    auto fail = [&](std::string msg) {
        releaseResources();
        last_error_ = std::move(msg);
        return false;
    };
    if (width == 0 || height == 0 || width > 16384u || height > 16384u) {
        return fail("invalid dimensions " + std::to_string(width) + "x" + std::to_string(height));
    }
    if (target_format != PixelFormat::RGBA8Unorm &&
        target_format != PixelFormat::BGRA8Unorm &&
        target_format != PixelFormat::RGBA16Float &&
        target_format != PixelFormat::RGBA32Float &&
        target_format != PixelFormat::RGB10A2Unorm &&
        target_format != PixelFormat::RGBA8Srgb) {
        return fail("unsupported target pixel format");
    }

    const uint64_t stockGeneration = ctx_.pack().runtimeStockGeneration();
    auto resolved = ctx_.pack().resolveFilmStock(cfg.simulate.stock_id, cfg.simulate.push_pull_stops);
    if (!resolved || !resolved->material) {
        return fail("film stock '" + cfg.simulate.stock_id + "' not found in pack");
    }
    stock_ = *resolved;
    prepared_stock_revision_   = stock_.runtime_revision;
    prepared_stock_generation_ = stockGeneration;
    is_mono_ = (stock_.material->layout == DensityLayout::MonoSilver);

    auto& dev = ctx_.device();
    auto& lutCache = ctx_.runtime().lutCache();

    // 1. Resolve & cache compute pipelines ONCE
    pso_expose_              = dev.createComputePipeline("upstream_expose",              "upstreamExpose",             false);
    pso_copy_lut3d_f16_      = dev.createComputePipeline("copy_lut3d_to_f16",            "copyLut3DToF16",             false);
    pso_expose_stream_       = dev.createComputePipeline("upstream_expose_stream",       "upstreamExposeStream",       false);
    pso_expose_stream_ycbcr_ = dev.createComputePipeline("upstream_expose_stream_ycbcr", "upstreamExposeStreamYCbCr",  false);
    pso_mtf_2d_fast_         = dev.createComputePipeline("stream_mtf_2d_fast",           "streamMtf2DFast",            false);
    pso_blur_linear_1d_      = dev.createComputePipeline("stream_blur_linear_1d",        "streamBlurLinear1D",         false);
    pso_meter_dev_color_     = dev.createComputePipeline("stream_develop_meter_color",   "streamDevelopMeterColor",    false);
    pso_meter_dev_mono_      = dev.createComputePipeline("stream_develop_meter_mono",    "streamDevelopMeterMono",     false);
    pso_downsample_ = dev.createComputePipeline("pyramid_downsample",        "pyramidDownsample",       false);
    pso_blur_       = dev.createComputePipeline("separable_blur",            "separableBlur",           false);
    pso_blur_h16_   = dev.createComputePipeline("separable_blur_h16",        "separableBlurH16",        false);
    pso_blur_v16_   = dev.createComputePipeline("separable_blur_v16",        "separableBlurV16",        false);
    pso_blur_v16_mix_      = dev.createComputePipeline("separable_blur_v16_mix",  "separableBlurV16Mix",     false);
    pso_halation_ring_     = dev.createComputePipeline("halation_ring",           "halationRing",            false);
    pso_scatter_combine_        = dev.createComputePipeline("scatter_combine",         "scatterCombine",          false);
    pso_stream_scatter_combine_ = dev.createComputePipeline("stream_scatter_combine",  "streamScatterCombine",    false);
    pso_pre_dir_           = dev.createComputePipeline("develop_pre_dir",                    "developPreDir",                   false);
    pso_dev_emulsion_u16_  = dev.createComputePipeline("develop_finalize_emulsion_u16",       "developFinalizeEmulsionU16",      false);
    pso_dev_emulsion_mono_ = dev.createComputePipeline("develop_finalize_emulsion_mono_r32f", "developFinalizeEmulsionMonoR32F", false);
    pso_medium_mtf_u16_    = dev.createComputePipeline("medium_mtf_density_2d",               "mediumMtfDensity2D",              false);
    pso_medium_mtf_mono_   = dev.createComputePipeline("medium_mtf_density_mono_2d",          "mediumMtfDensityMono2D",          false);
    pso_stats_u16_  = dev.createComputePipeline("film_stats_reduce_u16",     "filmStatsReduceU16",      false);
    pso_stats_mono_ = dev.createComputePipeline("film_stats_reduce_mono",    "filmStatsReduceMono",     false);
    pso_meter_grid_      = dev.createComputePipeline("print_meter_grid",      "printMeterGrid",     false);
    pso_meter_grid_mono_ = dev.createComputePipeline("print_meter_grid_mono", "printMeterGridMono", false);

    if (!pso_expose_.valid() || !pso_copy_lut3d_f16_.valid() || !pso_expose_stream_.valid() ||
        !pso_expose_stream_ycbcr_.valid() || !pso_mtf_2d_fast_.valid() || !pso_blur_linear_1d_.valid() ||
        !pso_meter_dev_color_.valid() || !pso_meter_dev_mono_.valid() ||
        !pso_downsample_.valid() || !pso_blur_.valid() ||
        !pso_blur_h16_.valid() || !pso_blur_v16_.valid() || !pso_blur_v16_mix_.valid() ||
        !pso_halation_ring_.valid() ||
        !pso_scatter_combine_.valid() || !pso_stream_scatter_combine_.valid() || !pso_pre_dir_.valid() ||
        !pso_dev_emulsion_u16_.valid() || !pso_dev_emulsion_mono_.valid() ||
        !pso_medium_mtf_u16_.valid() || !pso_medium_mtf_mono_.valid() ||
        !pso_stats_u16_.valid() || !pso_stats_mono_.valid() ||
        !pso_meter_grid_.valid() || !pso_meter_grid_mono_.valid()) {
        return fail("failed to compile or load stream compute pipelines");
    }

    // Pre-build physical micro-emulsion 3D pitch grain atlas ONCE during prepare() so renderFrame()
    // performs ZERO steady-state GPU allocations!
    auto computeGrainKey = [&](const FilmSimulateParams& sim) -> uint64_t {
        uint64_t h = 14695981039346656037ull;
        const float gw = (sim.gate_width_mm  > 0.0f) ? sim.gate_width_mm  : stock_.default_gauge_mm_w;
        const float gh = (sim.gate_height_mm > 0.0f) ? sim.gate_height_mm : stock_.default_gauge_mm_h;
        const bool bleachSilver = (stock_.material && stock_.material->layout == DensityLayout::ColorCMY_Silver
                                   && sim.bleach_bypass > 1e-4f);
        h = hashPod(width, h);
        h = hashPod(height, h);
        h = hashPod(gw, h);
        h = hashPod(gh, h);
        h = hashPod(std::clamp(sim.grain_size_scale, 0.25f, 8.0f), h);
        h = hashPod(std::clamp(sim.grain_softness, 0.0f, 3.0f), h);
        h = hashPod(sim.grain_mottle_share_override, h);
        h = hashPod(sim.grain_mottle_ratio_override, h);
        h = hashPod(bleachSilver, h);
        return h;
    };
    pin_grain_atlas_ = {};
    prepared_grain_atlas_.reset();
    prepared_grain_key_ = 0;
    {
        FilmSimulateParams grainSim = cfg.simulate;
        grainSim.enable_grain = true; // Prepare even if frame 0 starts disabled so toggling live needs 0 allocs!
        if (grainSim.grain_scale <= 0.0f) grainSim.grain_scale = 1.0f;
        prepared_grain_atlas_ = ctx_.runtime().prepareEmulsionPitchAtlas(stock_, grainSim, width, height);
        if (prepared_grain_atlas_ && prepared_grain_atlas_->valid()) {
            pin_grain_atlas_    = grain::EmulsionGrainEngine::ScopedPitchPin(
                ctx_.runtime().grainEngine(), prepared_grain_atlas_->atlas_tex);
            prepared_grain_key_ = computeGrainKey(grainSim);
        }
    }

    // 2. Prewarm & PIN all LUTs so sibling sessions can NEVER evict them under LRU pressure!
    lut_exposure_ = lutCache.getOrBuildExposureLUT(
        stock_, cfg.simulate.match_working_white_balance, nullptr,
        cfg.simulate.camera_sensor.active ? &cfg.simulate.camera_sensor : nullptr,
        &cfg.simulate.lens_filter);
    if (!lut_exposure_.valid()) {
        return fail("failed to build exposure LUT for '" + cfg.simulate.stock_id + "'");
    }
    pin_exposure_ = SpectralLUTCache::ScopedPin(lutCache, lut_exposure_);

    {
        FilmSimulateParams prepHaloSim = cfg.simulate;
        prepHaloSim.enable_halation = true;
        if (prepHaloSim.halation_scale <= 0.0f) prepHaloSim.halation_scale = 1.0f;
        const auto prepScatter = resolveOpticalScatter(stock_, prepHaloSim);
        if (prepScatter.halo.use_spectral_halo_lut) {
            lut_halo_exposure_ = lutCache.getOrBuildHalationExposureLUT(
                stock_, prepScatter.halo.halo_spectral_sensitivities,
                cfg.simulate.match_working_white_balance, nullptr,
                cfg.simulate.camera_sensor.active ? &cfg.simulate.camera_sensor : nullptr,
                &cfg.simulate.lens_filter);
            if (!lut_halo_exposure_.valid()) {
                return fail("failed to build halation exposure LUT for '" + cfg.simulate.stock_id + "'");
            }
            pin_halo_exposure_ = SpectralLUTCache::ScopedPin(lutCache, lut_halo_exposure_);
            prepared_halo_sens_hash_ = prepScatter.halo.halo_sens_hash;
        }
    }

    if (!is_mono_ && !stock_.donor_layers.empty()) {
        lut_donor_exposure_ = lutCache.getOrBuildDonorExposureLUT(
            stock_, cfg.simulate.match_working_white_balance, nullptr,
            cfg.simulate.camera_sensor.active ? &cfg.simulate.camera_sensor : nullptr,
            &cfg.simulate.lens_filter);
        if (!lut_donor_exposure_.valid()) {
            return fail("failed to build donor exposure LUT for '" + cfg.simulate.stock_id + "'");
        }
        pin_donor_exposure_ = SpectralLUTCache::ScopedPin(lutCache, lut_donor_exposure_);
    }

    film_curve_cpu_ = buildEffectiveStockCurve256(stock_, cfg.simulate, film_lh_min_, film_lh_max_);
    film_curve_cpu_.resize(768u, Float4{0.0f, 0.0f, 0.0f, 0.0f});
    // [0..255].xyz = H&D curve, [256..511].xyz = 1D neutral total inhib, [512..767].xyz = donor release, [0..511].w = digital curve!
    buf_film_hd_ = dev.createBuffer({768u * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "StreamFilmHD768"});
    dev.uploadBuffer(buf_film_hd_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(film_curve_cpu_.data()),
                                                            film_curve_cpu_.size() * sizeof(Float4)));
    prepared_neutral_dir_hash_ = 0;
    prepared_digital_lut_hash_ = 0;
    updateNeutralInhibIfNeeded(resolveEffectiveDir(stock_, cfg.simulate), cfg.simulate.enable_dir);

    auto hashCamObs = [](const CameraSensorObservation& c) noexcept -> uint64_t {
        if (!c.active) return 0ull;
        uint64_t h = 0xCA0E7A1Bull;
        h = hashPod(c.input_is_camera_linear, h);
        h = hashPod(c.camera_ssf, h);
        h = hashPod(c.capture_illum, h);
        h = hashPod(c.luma_weights, h);
        return h;
    };
    prepared_stock_id_           = cfg.simulate.stock_id;
    prepared_push_pull_          = cfg.simulate.push_pull_stops;
    prepared_match_wb_           = cfg.simulate.match_working_white_balance;
    prepared_camera_sensor_hash_ = hashCamObs(cfg.simulate.camera_sensor);
    prepared_lens_filter_        = cfg.simulate.lens_filter;
    prepared_curve_logh_shift_ = cfg.simulate.curve_logh_shift;
    prepared_curve_fog_d_      = cfg.simulate.curve_fog_d;
    prepared_print_correction_ = cfg.simulate.print_correction;
    prepared_print_pos_working_ = false;
    prepared_paper_mid_logh_   = 0.0f;
    prepared_paper_mtf_mm_     = 0.0f;
    prepared_medium_           = cfg.medium;
    unpushed_stock_            = ctx_.pack().resolveFilmStock(stock_.material->id, 0.0f);
    prepared_print_id_.clear();
    prepared_paper_id_.clear();
    prepared_solver_profile_ = {};

    if (cfg.medium == SessionMediumKind::DirectView) {
        Spectrum81 lamp = directViewLampForKelvin(cfg.direct_view.backlight_kelvin, stock_.material->polarity);
        const bool useSlideMidgrey = cfg.direct_view.adapt_to_midgrey
            && (stock_.material->polarity == FilmPolarity::Positive) && !is_mono_;
        const bool adaptLad = useSlideMidgrey && cfg.direct_view.normalize_to_clear_base;
        const bool adapt18  = useSlideMidgrey && !cfg.direct_view.normalize_to_clear_base;
        lut_print_to_xyz_ = lutCache.getOrBuildPrintToXYZLUT(*stock_.material, lamp,
                                                             cfg.direct_view.normalize_to_clear_base,
                                                             cfg.direct_view.adapt_to_d65,
                                                             cfg.direct_view.callier_blend,
                                                             nullptr,
                                                             adaptLad,
                                                             stock_.material->curves_are_status_a,
                                                             adapt18,
                                                             0.0f,
                                                             cfg.direct_view.negative_viewing_mode);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build DirectView XYZ LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);

        silver_attn_ = SpectralLUTCache::computeSilverXYZAttenuation(*stock_.material, lamp, cfg.direct_view.callier_blend);
        prepared_backlight_kelvin_ = cfg.direct_view.backlight_kelvin;
        prepared_norm_clear_base_  = cfg.direct_view.normalize_to_clear_base;
        prepared_adapt_d65_        = cfg.direct_view.adapt_to_d65;
        prepared_adapt_midgrey_    = cfg.direct_view.adapt_to_midgrey;
        prepared_neg_view_mode_    = cfg.direct_view.negative_viewing_mode;
        prepared_callier_blend_    = cfg.direct_view.callier_blend;

        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_direct_view_mono_frag" : "fused_direct_view_frag",
            is_mono_ ? "fusedDirectViewMonoFrag"     : "fusedDirectViewFrag",
            target_format, false);
        pso_fused_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "stream_develop_direct_view_mono_frag" : "stream_develop_direct_view_frag",
            is_mono_ ? "streamDevelopDirectViewMonoFrag"      : "streamDevelopDirectViewFrag",
            target_format, false);
        pso_fused_deliver_fast_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_direct_view_fast_frag", "streamDevelopDirectViewFastFrag",
                target_format, false);
        pso_fused_deliver_grain_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_direct_view_grain_frag", "streamDevelopDirectViewGrainFrag",
                target_format, false);
    } else if (cfg.medium == SessionMediumKind::DigitalOutput) {
        auto unpushedStock = ctx_.pack().resolveFilmStock(stock_.material->id, 0.0f);
        const bool isCineonLog = (cfg.digital_output.style == DigitalReferenceStyle::CineonLog)
            && (stock_.material->polarity == FilmPolarity::Negative);
        const bool useLabRefV2 = (cfg.print_tone.mode != PrintToneMode::Off)
            && !isCineonLog && (stock_.material->polarity == FilmPolarity::Negative);
        const bool useDigitalRef = (useLabRefV2 || cfg.digital_output.style != DigitalReferenceStyle::Legacy)
            && !isCineonLog && (stock_.material->polarity == FilmPolarity::Negative) && !is_mono_;
        prepared_digital_lab_tone_   = useLabRefV2;
        prepared_digital_k_per_stop_ = 0.18f;
        if (isCineonLog) {
            const auto& recvSens = smpteRp180TelecineWeights();
            Spectrum81 eqEnergy{};
            eqEnergy.fill(1.0f);
            lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*stock_.material, recvSens, eqEnergy,
                                                                     {0.0f, 0.0f, 0.0f}, cfg.digital_output.callier_blend);
            if (!lut_film_to_recv_.valid()) return fail("failed to build CineonLog receiver LUT");
            pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);
            silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*stock_.material, recvSens, eqEnergy,
                                                                              cfg.digital_output.callier_blend);
            computeDigitalAnchorAndGamma(*stock_.material, unpushedStock ? &(*unpushedStock) : nullptr,
                                         eqEnergy, recvSens, cfg.digital_output.callier_blend,
                                         digital_anchor_lh_, digital_gamma_);
        } else if (useDigitalRef) {
            std::array<Spectrum81, 3> paperSens = isoStatusMWeights();
            if (auto edge = ctx_.pack().resolveReflectionPaper("ektacolor-edge");
                edge && !edge->components.empty() && edge->components[0].spectral_sensitivities.size() == 3) {
                paperSens = {
                    edge->components[0].spectral_sensitivities[0],
                    edge->components[0].spectral_sensitivities[1],
                    edge->components[0].spectral_sensitivities[2]
                };
            }
            Spectrum81 eqEnergy{};
            eqEnergy.fill(1.0f);
            const bool applyToe = !useLabRefV2 && (cfg.digital_output.style == DigitalReferenceStyle::AutoLevels);
            lut_film_to_recv_ = lutCache.getOrBuildDigitalReferenceLUT(*stock_.material,
                                                                       unpushedStock ? &(*unpushedStock) : nullptr,
                                                                       paperSens, cfg.digital_output.callier_blend,
                                                                       applyToe, nullptr,
                                                                       cfg.digital_output.receiver_bands_nm);
            if (!lut_film_to_recv_.valid()) return fail("failed to build DigitalReference receiver LUT");
            pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);
            silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*stock_.material, paperSens, eqEnergy,
                                                                              cfg.digital_output.callier_blend);
            digital_anchor_lh_ = {0.0f, 0.0f, 0.0f};
            std::array<float, 3> unusedAnchor{};
            computeDigitalAnchorAndGamma(*stock_.material, unpushedStock ? &(*unpushedStock) : nullptr,
                                         eqEnergy, paperSens, cfg.digital_output.callier_blend,
                                         unusedAnchor, digital_gamma_);
            prepared_digital_k_per_stop_ = std::clamp(digital_gamma_ * 0.30103f, 0.12f, 0.32f);
            if (useLabRefV2 && unpushedStock && !unpushedStock->hd_curves[1].log_h.empty()) {
                const bool hasCustomBands = (cfg.digital_output.receiver_bands_nm[0] > 0.0f ||
                                             cfg.digital_output.receiver_bands_nm[1] > 0.0f ||
                                             cfg.digital_output.receiver_bands_nm[2] > 0.0f);
                const auto activeSens = hasCustomBands
                    ? shiftReceiverBands(paperSens, cfg.digital_output.receiver_bands_nm)
                    : paperSens;
                const auto& m = *stock_.material;
                const double q0 = 1.0 + std::clamp(static_cast<double>(cfg.digital_output.callier_blend), 0.0, 1.0) * (m.callier_q[0] - 1.0);
                const double q1 = 1.0 + std::clamp(static_cast<double>(cfg.digital_output.callier_blend), 0.0, 1.0) * (m.callier_q[1] - 1.0);
                const double q2 = 1.0 + std::clamp(static_cast<double>(cfg.digital_output.callier_blend), 0.0, 1.0) * (m.callier_q[2] - 1.0);
                auto evalE = [&](double d0, double d1, double d2) -> std::array<double, 3> {
                    std::array<double, 3> e{0.0, 0.0, 0.0};
                    for (size_t w = 0; w < kSpectralBands; ++w) {
                        const double D = static_cast<double>(m.base_mask_spectrum[w])
                                       + q0 * d0 * static_cast<double>(m.unit_dyes[0][w])
                                       + q1 * d1 * static_cast<double>(m.unit_dyes[1][w])
                                       + q2 * d2 * static_cast<double>(m.unit_dyes[2][w]);
                        const double t = std::exp(-D * 2.30258509299404568402);
                        e[0] += t * static_cast<double>(activeSens[0][w]);
                        e[1] += t * static_cast<double>(activeSens[1][w]);
                        e[2] += t * static_cast<double>(activeSens[2][w]);
                    }
                    return e;
                };
                const auto midE = evalE(m.nominal_midgrey_d[0], m.nominal_midgrey_d[1], m.nominal_midgrey_d[2]);
                DigitalReferenceUnmixer unmix(activeSens);
                auto readRec = [&](float lh) -> std::array<float, 3> {
                    const auto e = evalE(unpushedStock->hd_curves[0].evaluate(lh),
                                         unpushedStock->hd_curves[1].evaluate(lh),
                                         unpushedStock->hd_curves[2].evaluate(lh));
                    return unmix.read({
                        static_cast<float>(std::log10(std::max(e[0], 1e-12) / std::max(midE[0], 1e-12))),
                        static_cast<float>(std::log10(std::max(e[1], 1e-12) / std::max(midE[1], 1e-12))),
                        static_cast<float>(std::log10(std::max(e[2], 1e-12) / std::max(midE[2], 1e-12)))
                    });
                };
                const auto rPlus  = readRec( 0.30103f);
                const auto rMinus = readRec(-0.30103f);
                prepared_digital_k_per_stop_ = std::clamp(0.5f * std::abs(rPlus[1] - rMinus[1]), 0.12f, 0.32f);
            }
        } else {
            const auto& d65 = illuminantD65Norm();
            auto recvSens = canonicalDigitalReceiverSens(stock_.material->polarity);
            lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*stock_.material, recvSens, d65,
                                                                     {0.0f, 0.0f, 0.0f}, cfg.digital_output.callier_blend);
            if (!lut_film_to_recv_.valid()) return fail("failed to build DigitalOutput receiver LUT");
            pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);

            silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*stock_.material, recvSens, d65,
                                                                              cfg.digital_output.callier_blend);
            computeDigitalAnchorAndGamma(*stock_.material, unpushedStock ? &(*unpushedStock) : nullptr,
                                         d65, recvSens, cfg.digital_output.callier_blend,
                                         digital_anchor_lh_, digital_gamma_);
            prepared_digital_k_per_stop_ = std::clamp(digital_gamma_ * 0.30103f, 0.12f, 0.32f);
        }
        if (useLabRefV2) {
            stream_paper_cal_            = {};
            stream_paper_cal_.valid      = true;
            stream_paper_cal_.sign_dir   = 1.0f;
            stream_paper_cal_.k_per_stop = prepared_digital_k_per_stop_;
        }
        prepared_digital_style_  = cfg.digital_output.style;
        prepared_callier_blend_  = cfg.digital_output.callier_blend;
        prepared_receiver_bands_ = cfg.digital_output.receiver_bands_nm;
        prepared_shadow_toe_     = (!useLabRefV2 && cfg.digital_output.style == DigitalReferenceStyle::AutoLevels &&
                                    stock_.material->polarity == FilmPolarity::Negative)
            ? computeScreenShadowToe(unpushedStock ? &(*unpushedStock) : &stock_)
            : ScreenShadowToeTable{};

        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_digital_mono_frag" : "fused_digital_frag",
            is_mono_ ? "fusedDigitalMonoFrag"    : "fusedDigitalFrag",
            target_format, false);
        pso_fused_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "stream_develop_digital_mono_frag" : "stream_develop_digital_frag",
            is_mono_ ? "streamDevelopDigitalMonoFrag"     : "streamDevelopDigitalFrag",
            target_format, false);
        pso_fused_deliver_fast_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_digital_fast_frag", "streamDevelopDigitalFastFrag",
                target_format, false);
        pso_fused_deliver_grain_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_digital_grain_frag", "streamDevelopDigitalGrainFrag",
                target_format, false);
    } else if (cfg.medium == SessionMediumKind::TransmissionPrint) {
        auto printStock = ctx_.pack().resolveTransmissionPrint(cfg.transmission_print.print_id);
        if (!printStock || !printStock->material) {
            return fail("transmission print '" + cfg.transmission_print.print_id + "' not found in pack");
        }
        print_mat_ = printStock->material;
        prepared_print_id_         = cfg.transmission_print.print_id;
        prepared_use_additive_     = cfg.transmission_print.use_additive_printer;
        prepared_use_custom_lamp_  = cfg.transmission_print.use_custom_printer_lamp;
        prepared_custom_lamp_hash_ = prepared_use_custom_lamp_
            ? fnv1a(cfg.transmission_print.custom_printer_lamp.data(), sizeof(cfg.transmission_print.custom_printer_lamp))
            : 0ull;
        prepared_use_xenon_        = cfg.transmission_print.use_xenon_viewing_lamp;
        prepared_viewing_kelvin_   = cfg.transmission_print.viewing_kelvin;
        prepared_adapt_lad_        = cfg.transmission_print.adapt_to_lad_white;
        prepared_callier_blend_    = cfg.transmission_print.callier_blend;
        prepared_printer_lights_   = cfg.transmission_print.printer_lights_rgb;

        std::array<float, 3> baseTiming{};
        Spectrum81 printerLamp = resolveTransmissionPrinterLamp(*stock_.material, *printStock, cfg.transmission_print, &baseTiming);
        Spectrum81 viewLamp = cfg.transmission_print.use_xenon_viewing_lamp
            ? illuminantXenonProjectionNorm()
            : viewingLampForKelvin(cfg.transmission_print.viewing_kelvin);

        bool useLadW = cfg.transmission_print.adapt_to_lad_white && printStock->has_lad_aim && !printStock->is_intermediate;
        const float effPc = std::max(cfg.transmission_print.print_correction, cfg.simulate.print_correction);
        std::array<float, 3> cScale = {1.0f, 1.0f, 1.0f};
        if (effPc > 1e-5f) {
            cScale = computeNeutralPrintingBalance(
                *stock_.material, unpushed_stock_ ? &(*unpushed_stock_) : &stock_,
                *printStock->material, printStock->hd_curves, printStock->spectral_sensitivities,
                printerLamp, illuminantXenonProjectionNorm(), {0.0f, 0.0f, 0.0f},
                cfg.transmission_print.callier_blend, printStock->curves_are_status_a, printStock->curves_are_status_a || printStock->curves_exclude_base, useLadW, effPc);
        }
        std::array<float, 3> effTiming = {cScale[0] * baseTiming[0], cScale[1] * baseTiming[1], cScale[2] * baseTiming[2]};
        lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*stock_.material, printStock->spectral_sensitivities,
                                                                 printerLamp, effTiming, cfg.transmission_print.callier_blend,
                                                                 nullptr, cScale);
        if (!lut_film_to_recv_.valid()) return fail("failed to build TransmissionPrint film-to-receiver LUT");
        pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);

        lut_print_to_xyz_ = lutCache.getOrBuildPrintToXYZLUT(*printStock->material, viewLamp, false, true, 0.0f, nullptr,
                                                             useLadW, printStock->curves_are_status_a);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build TransmissionPrint XYZ LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);

        silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*stock_.material, printStock->spectral_sensitivities,
                                                                          printerLamp, cfg.transmission_print.callier_blend);
        for (int i = 0; i < 3; ++i) silver_attn_[i] *= cScale[i];
        prepared_solver_profile_ = makeSolverMediumProfile(*stock_.material, *printStock, cfg.transmission_print);

        auto pCurve = buildPrintCurve256(printStock->hd_curves, print_lh_min_, print_lh_max_);
        prepared_print_pos_working_ = (printStock->hd_curves[0].density.size() >= 2 &&
                                       printStock->hd_curves[0].density.back() < printStock->hd_curves[0].density.front());
        buf_print_hd_ = dev.createBuffer({pCurve.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "StreamPrintHD256"});
        dev.uploadBuffer(buf_print_hd_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(pCurve.data()),
                                                                 pCurve.size() * sizeof(Float4)));
        const bool needStreamCal = (cfg.print_tone.mode != PrintToneMode::Off) ||
                                   isSDRBoundedDeliveryActive(cfg.display) ||
                                   (cfg.print_tone.bpc_mode == 1);
        if (needStreamCal) {
            std::array<float, 3> pDMax = {printStock->material->nominal_dmax[0], printStock->material->nominal_dmax[1], printStock->material->nominal_dmax[2]};
            stream_paper_cal_ = ctx_.printPipeline().probePaperCalibration(
                lut_print_to_xyz_, pCurve, pDMax, 0.0f, prepared_print_pos_working_ ? -1.0f : 1.0f,
                print_lh_min_, print_lh_max_, cfg.transmission_print.viewing_flare, false);
            if (stream_paper_cal_.valid && stock_.material) {
                stream_paper_cal_.scene_k_per_stop = computeSceneKPerStop(*stock_.material);
            }
        } else {
            stream_paper_cal_ = {};
        }
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_print_display_mono_frag" : "fused_print_display_frag",
            is_mono_ ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag",
            target_format, false);
        pso_fused_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "stream_develop_print_mono_frag" : "stream_develop_print_frag",
            is_mono_ ? "streamDevelopPrintMonoFrag"     : "streamDevelopPrintFrag",
            target_format, false);
        pso_fused_deliver_fast_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_print_fast_frag", "streamDevelopPrintFastFrag",
                target_format, false);
        pso_fused_deliver_grain_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_print_grain_frag", "streamDevelopPrintGrainFrag",
                target_format, false);
    } else if (cfg.medium == SessionMediumKind::ReflectionPaperColor) {
        auto paper = ctx_.pack().resolveReflectionPaper(cfg.paper_color.paper_id);
        if (!paper || paper->is_monochrome || paper->components.empty() ||
            paper->components[0].spectral_sensitivities.size() < 3 ||
            paper->components[0].curves.size() < 3) {
            return fail("color reflection paper '" + cfg.paper_color.paper_id + "' not found or invalid");
        }
        const bool useSub = cfg.paper_color.use_paper_substrate || (cfg.paper_color.surface_reflectance > 0.0f);
        const float effSurfRefl = std::clamp(cfg.paper_color.surface_reflectance, 0.0f, 0.25f);
        const bool usePr = cfg.paper_color.use_printer_profile;
        auto paperMat = buildReflectionPaperMaterial(*paper, useSub);
        print_mat_ = paperMat;
        prepared_paper_id_        = cfg.paper_color.paper_id;
        prepared_paper_mtf_mm_    = (paper->paper_mtf_sigma_mm > 0.0f) ? paper->paper_mtf_sigma_mm : kDefaultReflectionPaperMtfMM;
        prepared_enlarger_kelvin_ = cfg.paper_color.enlarger_kelvin;
        prepared_viewing_kelvin_  = cfg.paper_color.viewing_kelvin;
        prepared_callier_blend_   = cfg.paper_color.callier_blend;
        prepared_paper_substrate_ = useSub;
        prepared_surface_refl_    = effSurfRefl;
        prepared_printer_profile_ = usePr;
        prepared_printer_magenta_ = cfg.paper_color.printer_magenta;
        prepared_printer_yellow_  = cfg.paper_color.printer_yellow;

        std::array<Spectrum81, 3> paperSens = {
            paper->components[0].spectral_sensitivities[0],
            paper->components[0].spectral_sensitivities[1],
            paper->components[0].spectral_sensitivities[2]
        };
        std::array<SampledCurve1D, 3> paperCurves = {
            paper->components[0].curves[0],
            paper->components[0].curves[1],
            paper->components[0].curves[2]
        };
        Spectrum81 enlargerLamp = usePr
            ? evaluatePrinterProfileSpectrum(cfg.paper_color.enlarger_kelvin, cfg.paper_color.printer_magenta, cfg.paper_color.printer_yellow)
            : planckianIlluminantNorm(cfg.paper_color.enlarger_kelvin);
        Spectrum81 timingLamp = usePr
            ? evaluatePrinterProfileSpectrum(3200.0f, 0.4f, 0.5f)
            : enlargerLamp;
        Spectrum81 viewLamp     = viewingLampForKelvin(cfg.paper_color.viewing_kelvin);
        std::array<float, 3> srcMidLogE{0.0f, 0.0f, 0.0f};
        std::array<float, 3> targetLogH{0.0f, 0.0f, 0.0f};
        auto ra4Timing = computeSourceToRa4TimingOffset(*stock_.material, *paperMat, paperCurves, paperSens,
                                                        timingLamp, viewLamp, cfg.paper_color.callier_blend,
                                                        paper->curves_exclude_base, &prepared_paper_mid_logh_,
                                                        &srcMidLogE, &targetLogH);
        const float effPc = std::max(cfg.paper_color.print_correction, cfg.simulate.print_correction);
        std::array<float, 3> cScale = {1.0f, 1.0f, 1.0f};
        if (!usePr && effPc > 1e-5f) {
            const Spectrum81 refView = paper->curves_exclude_base ? illuminantDaylightNorm(5003.0f) : viewLamp;
            cScale = computeNeutralPrintingBalance(
                *stock_.material, unpushed_stock_ ? &(*unpushed_stock_) : &stock_,
                *paperMat, paperCurves, paperSens,
                timingLamp, refView, targetLogH, cfg.paper_color.callier_blend,
                false, paper->curves_exclude_base, false, effPc);
            for (int c = 0; c < 3; ++c) {
                ra4Timing[c] = targetLogH[c] - cScale[c] * srcMidLogE[c];
            }
        }

        lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*stock_.material, paperSens, enlargerLamp,
                                                                 ra4Timing, cfg.paper_color.callier_blend,
                                                                 nullptr, cScale);
        if (!lut_film_to_recv_.valid()) return fail("failed to build ReflectionPaperColor film-to-receiver LUT");
        pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);

        lut_print_to_xyz_ = lutCache.getOrBuildPrintToXYZLUT(*paperMat, viewLamp, false, true, 0.0f, nullptr, false,
                                                             false, false, effSurfRefl);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build ReflectionPaperColor XYZ LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);

        silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*stock_.material, paperSens,
                                                                          enlargerLamp, cfg.paper_color.callier_blend);
        for (int i = 0; i < 3; ++i) silver_attn_[i] *= cScale[i];
        prepared_solver_profile_ = makeSolverMediumProfile(*paper, cfg.paper_color);
        auto pCurve = buildPrintCurve256(paperCurves, print_lh_min_, print_lh_max_);
        prepared_print_pos_working_ = (paperCurves[0].density.size() >= 2 &&
                                       paperCurves[0].density.back() < paperCurves[0].density.front());
        buf_print_hd_ = dev.createBuffer({pCurve.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "StreamRa4HD256"});
        dev.uploadBuffer(buf_print_hd_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(pCurve.data()),
                                                                 pCurve.size() * sizeof(Float4)));
        const bool needStreamCal = (cfg.print_tone.mode != PrintToneMode::Off) ||
                                   isSDRBoundedDeliveryActive(cfg.display) ||
                                   (cfg.print_tone.bpc_mode == 1);
        if (needStreamCal) {
            std::array<float, 3> pDMax = {paperMat->nominal_dmax[0], paperMat->nominal_dmax[1], paperMat->nominal_dmax[2]};
            const float effRa4Flare = (effSurfRefl > 0.0f) ? 0.0f : cfg.paper_color.viewing_flare;
            stream_paper_cal_ = ctx_.printPipeline().probePaperCalibration(
                lut_print_to_xyz_, pCurve, pDMax, prepared_paper_mid_logh_, prepared_print_pos_working_ ? -1.0f : 1.0f,
                print_lh_min_, print_lh_max_, effRa4Flare, false);
            if (stream_paper_cal_.valid && stock_.material) {
                stream_paper_cal_.scene_k_per_stop = computeSceneKPerStop(*stock_.material);
            }
        } else {
            stream_paper_cal_ = {};
        }
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_print_display_mono_frag" : "fused_print_display_frag",
            is_mono_ ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag",
            target_format, false);
        pso_fused_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "stream_develop_print_mono_frag" : "stream_develop_print_frag",
            is_mono_ ? "streamDevelopPrintMonoFrag"     : "streamDevelopPrintFrag",
            target_format, false);
        pso_fused_deliver_fast_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_print_fast_frag", "streamDevelopPrintFastFrag",
                target_format, false);
        pso_fused_deliver_grain_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_print_grain_frag", "streamDevelopPrintGrainFrag",
                target_format, false);
    } else if (cfg.medium == SessionMediumKind::LabScan || cfg.medium == SessionMediumKind::Telecine) {
        ScanPrintConfig sc = cfg.scan_print;
        sc.is_telecine = (cfg.medium == SessionMediumKind::Telecine);
        sc.print_correction = std::max(sc.print_correction, cfg.simulate.print_correction);
        sc.match_working_white_balance = cfg.simulate.match_working_white_balance;
        prepared_callier_blend_    = sc.callier_blend;
        prepared_lab_scan_look_    = sc.is_telecine ? 0.0f : std::clamp(sc.lab_scan_look, 0.0f, 1.0f);
        prepared_lab_scan_scale_   = sc.timing_scale;
        prepared_print_pos_working_ = false;
        prepared_paper_mid_logh_   = 0.0f;

        auto setup = resolveScanPrintSetup(*stock_.material,
                                           unpushed_stock_ ? &(*unpushed_stock_) : &stock_,
                                           ctx_.pack(), sc);
        prepared_scan_curve_range_ = setup.curve_range;
        print_lh_min_ = setup.curve_lh_min;
        print_lh_max_ = setup.curve_lh_max;

        lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*stock_.material, setup.recv_sens, setup.lamp,
                                                                 setup.timing_offset, sc.callier_blend, nullptr,
                                                                 setup.contrast_scale);
        if (!lut_film_to_recv_.valid()) return fail("failed to build ScanPrint film-to-receiver LUT");
        pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);

        ResolvedFilmStock calibStock = unpushed_stock_ ? *unpushed_stock_ : stock_;
        calibStock.material = stock_.material;
        lut_print_to_xyz_ = lutCache.getOrBuildScanCalibrationLUT(calibStock, sc.is_telecine, sc.lab_scan_look,
                                                                  sc.callier_blend, sc.match_working_white_balance);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build ScanOutputCalibration LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);

        silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*stock_.material, setup.recv_sens,
                                                                          setup.lamp, sc.callier_blend);
        for (int i = 0; i < 3; ++i) silver_attn_[i] *= setup.contrast_scale[i];

        buf_print_hd_ = dev.createBuffer({setup.hd_table_256.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "StreamScanHD256"});
        dev.uploadBuffer(buf_print_hd_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(setup.hd_table_256.data()),
                                                                 setup.hd_table_256.size() * sizeof(Float4)));
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_print_display_mono_frag" : "fused_print_display_frag",
            is_mono_ ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag",
            target_format, false);
        pso_fused_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "stream_develop_print_mono_frag" : "stream_develop_print_frag",
            is_mono_ ? "streamDevelopPrintMonoFrag"     : "streamDevelopPrintFrag",
            target_format, false);
        pso_fused_deliver_fast_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_print_fast_frag", "streamDevelopPrintFastFrag",
                target_format, false);
        pso_fused_deliver_grain_ = is_mono_ ? GpuRenderPipelineHandle{}
            : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                "stream_develop_print_grain_frag", "streamDevelopPrintGrainFrag",
                target_format, false);
    } else if (cfg.medium == SessionMediumKind::ReflectionPaperVC) {
        // Variable-contrast paper prints a black-and-white negative with one filtered enlarger
        // exposure. The paper's soft and hard emulsions each take the film's light, their silver
        // adds, and the paper is viewed as the still views a developed VC print. The still's paper
        // MTF blur and split-grade passes have no place in a single-pass fragment.
        if (!is_mono_) return fail("variable-contrast paper prints black-and-white film only");
        auto paper = ctx_.pack().resolveReflectionPaper(cfg.paper_vc.paper_id);
        if (!paper || !paper->is_monochrome || paper->components.size() < 2 ||
            paper->components[0].spectral_sensitivities.empty() ||
            paper->components[1].spectral_sensitivities.empty() ||
            paper->components[0].curves.empty() || paper->components[1].curves.empty()) {
            return fail("variable-contrast paper '" + cfg.paper_vc.paper_id + "' not found or invalid");
        }
        const bool useSub = cfg.paper_vc.use_paper_substrate || (cfg.paper_vc.surface_reflectance > 0.0f);
        const float effSurfRefl = std::clamp(cfg.paper_vc.surface_reflectance, 0.0f, 0.25f);
        auto paperMat = buildReflectionPaperMaterial(*paper, useSub);
        print_mat_ = paperMat;
        prepared_paper_id_        = cfg.paper_vc.paper_id;
        prepared_paper_mtf_mm_    = (paper->paper_mtf_sigma_mm > 0.0f) ? paper->paper_mtf_sigma_mm : kDefaultReflectionPaperMtfMM;
        prepared_enlarger_kelvin_ = cfg.vc_pass.enlarger_kelvin;
        prepared_viewing_kelvin_  = cfg.paper_vc.viewing_kelvin;
        prepared_callier_blend_   = cfg.vc_pass.callier_blend;
        prepared_paper_substrate_ = useSub;
        prepared_surface_refl_    = effSurfRefl;

        // An all-zero filter is the default-constructed pass: unfiltered light.
        bool filtered = false;
        for (float t : cfg.vc_pass.filter_transmittance) filtered = filtered || (t > 0.0f);
        prepared_vc_filter_hash_ = filtered
            ? fnv1a(cfg.vc_pass.filter_transmittance.data(), sizeof(cfg.vc_pass.filter_transmittance)) : 0ull;
        Spectrum81 lamp = planckianIlluminantNorm(cfg.vc_pass.enlarger_kelvin);
        if (filtered) {
            for (size_t w = 0; w < kSpectralBands; ++w) lamp[w] *= cfg.vc_pass.filter_transmittance[w];
        }
        const Spectrum81 zeroSpec{};
        std::array<Spectrum81, 3> vcSens = {
            paper->components[0].spectral_sensitivities[0],
            paper->components[1].spectral_sensitivities[0],
            zeroSpec
        };
        lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*stock_.material, vcSens, lamp,
                                                                 {0.0f, 0.0f, 0.0f}, cfg.vc_pass.callier_blend);
        if (!lut_film_to_recv_.valid()) return fail("failed to build ReflectionPaperVC film-to-receiver LUT");
        pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);

        const Spectrum81 viewLamp = viewingLampForKelvin(cfg.paper_vc.viewing_kelvin);
        lut_print_to_xyz_ = lutCache.getOrBuildPrintToXYZLUT(*paperMat, viewLamp, false, true, 0.0f, nullptr, false,
                                                             false, false, effSurfRefl);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build ReflectionPaperVC XYZ LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);

        silver_attn_ = {0.0f, 0.0f, 0.0f};
        prepared_solver_profile_ = makeSolverMediumProfile(*paper, cfg.paper_vc);

        // Soft (x) and hard (y) emulsion density over one log-exposure range.
        const SampledCurve1D& soft = paper->components[0].curves[0];
        const SampledCurve1D& hard = paper->components[1].curves[0];
        print_lh_min_ = std::min(soft.log_h.front(), hard.log_h.front());
        print_lh_max_ = std::max(soft.log_h.back(),  hard.log_h.back());
        std::vector<Float4> vcCurve(256);
        for (int i = 0; i < 256; ++i) {
            const float lh = print_lh_min_ + (print_lh_max_ - print_lh_min_) * (static_cast<float>(i) / 255.0f);
            vcCurve[i] = {soft.evaluate(lh), hard.evaluate(lh), 0.0f, 0.0f};
        }
        prepared_paper_mid_logh_ = 0.0f; // VC preflash adds linear exposure; no mid-exposure reference
        buf_print_hd_ = dev.createBuffer({vcCurve.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "StreamVcHD256"});
        dev.uploadBuffer(buf_print_hd_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(vcCurve.data()),
                                                                 vcCurve.size() * sizeof(Float4)));

        // Print tone does not time VC paper; its viewing black point and white follow the still's rule.
        vc_tone_state_ = {};
        const bool wantPaperBpcOrWhite = (cfg.print_tone.bpc_mode == 1) ||
            (isSDRBoundedDeliveryActive(cfg.display) && cfg.print_tone.bpc_mode != 0);
        if (wantPaperBpcOrWhite) {
            vc_tone_state_.bpc = ctx_.printPipeline().resolveDirectViewPaperBpc(
                *paperMat, viewLamp, cfg.paper_vc.surface_reflectance, cfg.print_tone.bpc_mode,
                &vc_tone_state_.medium_white_oklab);
            vc_tone_state_.valid = true;
        }
        stream_paper_cal_ = {};
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS", "fused_print_display_mono_frag", "fusedPrintDisplayMonoFrag",
            target_format, false);
        pso_fused_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS", "stream_develop_print_mono_frag", "streamDevelopPrintMonoFrag",
            target_format, false);
        pso_fused_deliver_fast_ = {};
        pso_fused_deliver_grain_ = {};
    } else {
        return fail("unsupported stream medium");
    }

    if (!pso_deliver_.valid() || !pso_fused_deliver_.valid()) {
        return fail("failed to create delivery render pipeline for stock '" + cfg.simulate.stock_id + "'");
    }

    // Build hardware-filterable RGBA16Float 3D LUT copies ONCE at prepare() time (~0.8 MB total)
    // so steady-state 4K60 frames use single-instruction hardware trilinear/bilinear TMU sampling!
    auto allocLutF16 = [&](GpuTextureHandle src, const char* label) -> GpuTextureHandle {
        if (!src.valid()) return {};
        const TextureDesc d = dev.textureDesc(src);
        return frameTexture({d.width, d.height, d.depth, PixelFormat::RGBA16Float,
                                  TextureDim::Tex3D, TextureUsage::Sampled | TextureUsage::Storage, label});
    };
    lut_exposure_f16_       = allocLutF16(lut_exposure_,       "StreamExpLutF16");
    lut_halo_exposure_f16_  = allocLutF16(lut_halo_exposure_,  "StreamHaloExpLutF16");
    lut_donor_exposure_f16_ = allocLutF16(lut_donor_exposure_, "StreamDonorExpLutF16");
    lut_film_to_recv_f16_   = allocLutF16(lut_film_to_recv_,   "StreamRecvLutF16");
    lut_print_to_xyz_f16_   = allocLutF16(lut_print_to_xyz_,   "StreamXyzLutF16");
    if (!lut_exposure_f16_.valid() ||
        (lut_halo_exposure_.valid() && !lut_halo_exposure_f16_.valid()) ||
        (lut_donor_exposure_.valid() && !lut_donor_exposure_f16_.valid()) ||
        (lut_film_to_recv_.valid() && !lut_film_to_recv_f16_.valid()) ||
        (lut_print_to_xyz_.valid() && !lut_print_to_xyz_f16_.valid())) {
        return fail("failed to allocate FP16 stream LUT textures");
    }
    const bool okCopyLuts = dev.submitAndWait([&](IGpuCommandEncoder& enc) {
        auto copyOne = [&](GpuTextureHandle src, GpuTextureHandle dst) {
            if (!src.valid() || !dst.valid()) return;
            const TextureDesc d = dev.textureDesc(src);
            CopyLut3DParamsGPU cp{d.width, d.height, d.depth, 0u};
            BufferBinding b[1] = {BufferBinding::inlineBytes(&cp, sizeof(cp))};
            TextureBinding t[2] = {{src}, {dst}};
            enc.dispatchCompute(pso_copy_lut3d_f16_, {b, t, {}}, d.width, d.height, d.depth, 8, 8, 4);
        };
        copyOne(lut_exposure_,       lut_exposure_f16_);
        copyOne(lut_halo_exposure_,  lut_halo_exposure_f16_);
        copyOne(lut_donor_exposure_, lut_donor_exposure_f16_);
        copyOne(lut_film_to_recv_,   lut_film_to_recv_f16_);
        copyOne(lut_print_to_xyz_,   lut_print_to_xyz_f16_);
    });
    if (!okCopyLuts) {
        return fail("failed to convert stream LUTs to FP16");
    }

    linear_sampler_   = dev.createSampler({true, true});
    width_            = width;
    height_           = height;
    half_w_           = std::max(1u, (width + 1u) / 2u);
    half_h_           = std::max(1u, (height + 1u) / 2u);
    meter_w_          = std::max(1u, (width + 3u) / 4u);
    meter_h_          = std::max(1u, (height + 3u) / 4u);
    precise_fp32_     = (cfg.medium == SessionMediumKind::DigitalOutput &&
                         cfg.digital_output.style == DigitalReferenceStyle::CineonLog);
    prepared_stage_   = cfg.stage;
    still_quality_    = cfg.still_quality || cfg.stage != PipelineStage::Full;
    use_fused_stream_ = !precise_fp32_ && !still_quality_ && (cfg.realtime || width >= 1024u || height >= 1024u);
    {
        const float prepGateW = (cfg.simulate.gate_width_mm > 0.0f) ? cfg.simulate.gate_width_mm : stock_.default_gauge_mm_w;
        const float prepPxMM  = static_cast<float>(width) / std::max(prepGateW, 1.0f);
        float prepMtfMM = 0.0f;
        if (cfg.medium == SessionMediumKind::TransmissionPrint) {
            prepMtfMM = resolveMediumMtfMM(cfg.transmission_print.print_mtf_sigma_mm, kDefaultTransmissionPrintMtfMM);
        } else if (cfg.medium == SessionMediumKind::ReflectionPaperColor) {
            prepMtfMM = resolveMediumMtfMM(cfg.paper_color.paper_mtf_sigma_mm,
                                           prepared_paper_mtf_mm_ > 0.0f ? prepared_paper_mtf_mm_ : kDefaultReflectionPaperMtfMM);
        } else if (cfg.medium == SessionMediumKind::ReflectionPaperVC) {
            prepMtfMM = resolveMediumMtfMM(cfg.paper_vc.paper_mtf_sigma_mm,
                                           prepared_paper_mtf_mm_ > 0.0f ? prepared_paper_mtf_mm_ : kDefaultReflectionPaperMtfMM);
        } else if (cfg.medium == SessionMediumKind::LabScan || cfg.medium == SessionMediumKind::Telecine) {
            prepMtfMM = resolveMediumMtfMM(cfg.scan_print.scan_mtf_sigma_mm,
                                           (cfg.medium == SessionMediumKind::Telecine) ? kDefaultTelecineMtfMM : kDefaultLabScanMtfMM);
        } else if (precise_fp32_ && stock_.material && stock_.material->polarity == FilmPolarity::Negative) {
            prepMtfMM = resolveMediumMtfMM(cfg.digital_output.cineon_mtf_sigma_mm, kDefaultCineonMtfMM);
        }
        prepared_medium_mtf_capable_ = (mediumMtfRadiusPx(prepMtfMM, prepPxMM) > 0u);
    }
    target_format_    = target_format;

    // Match FilmEngineRuntime's 3-tier global optical scatter pyramid topology identically at ALL sizes!
    const ScatterPyramidTopology sTopo = computeScatterPyramidTopology(width, height);
    scatter_stride_a_ = sTopo.stride_a;
    scatter_a_w_      = sTopo.tier_a_w;
    scatter_a_h_      = sTopo.tier_a_h;
    scatter_has_b_ds_ = sTopo.has_b_ds;
    halo_stride_      = sTopo.stride_b;
    halo_base_w_      = sTopo.tier_b_w;
    halo_base_h_      = sTopo.tier_b_h;
    scatter_stride_c_ = sTopo.stride_c;
    halo_w_           = sTopo.tier_c_w;
    halo_h_           = sTopo.tier_c_h;
    halo_ds_levels_.clear();
    for (const auto& step : sTopo.b_to_c_steps) {
        halo_ds_levels_.push_back({step.src_w, step.src_h, step.dst_w, step.dst_h});
    }

    // 3. Shared 100% WebGPU-valid RGBA16Float scratch textures (2x bandwidth win, 0 steady-state allocs!),
    //    or RGBA32Float when CineonLog 10-bit DPX mastering demands exact StillSession FP32 parity.
    const PixelFormat scratchFmt = precise_fp32_ ? PixelFormat::RGBA32Float : PixelFormat::RGBA16Float;
    // Real-time tables, for the host that asks for them: a live camera, a playing movie. Renders, exports and plug-ins keep the
    // shaders a still is held to. FOTUFILM_VOGEL_STREAM_BAKED=0 puts the camera back on them as well.
    const char* bakedEnv = std::getenv("FOTUFILM_VOGEL_STREAM_BAKED");
    const bool is4K = (std::max(width, height) >= 2560u && std::min(width, height) >= 1440u);
    const bool packedStorage  = dev.backendKind() == GpuBackendKind::Metal;  // shared-exponent and 10-bit formats a shader can write
    const bool realtimeTables = cfg.realtime && dev.backendKind() != GpuBackendKind::WebGPU && use_fused_stream_ && !(bakedEnv && bakedEnv[0] == '0');
    const PixelFormat tierFmt = scratchFmt;
    // Direct light keeps its layers within reach of one another, so it fits 32 bits a pixel. The halo
    // tiers do not: far from a highlight red is all there is, and green and blue would lose their bits.
    const PixelFormat lightFmt = (realtimeTables && is4K && packedStorage) ? PixelFormat::RGB9E5Float : scratchFmt;
    tex_exp_    = frameTexture({width, height, 1, scratchFmt, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::Storage, "StreamExp"});
    tex_tmp_a_  = frameTexture({width, height, 1, scratchFmt, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::Storage, "StreamTmpA"});
    tex_tmp_b_  = frameTexture({width, height, 1, scratchFmt, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::Storage, "StreamTmpB"});
    tex_halo_a_ = frameTexture({halo_w_, halo_h_, 1, tierFmt, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::Storage, "StreamHaloA"});
    tex_halo_b_ = frameTexture({halo_w_, halo_h_, 1, tierFmt, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::Storage, "StreamHaloB"});
    if (scatter_stride_a_ > 1u) {
        tex_scatter_a_src_ = frameTexture({scatter_a_w_, scatter_a_h_, 1, lightFmt, TextureDim::Tex2D,
                                                TextureUsage::Sampled | TextureUsage::Storage, "StreamScatterASrc"});
        if (!tex_scatter_a_src_.valid()) return fail("failed to allocate stream scatter tier-A source texture");
    }
    tex_scatter_a_tmp_ = frameTexture({scatter_a_w_, scatter_a_h_, 1, tierFmt, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamScatterATmp"});
    tex_scatter_a_tn_  = frameTexture({scatter_a_w_, scatter_a_h_, 1, lightFmt, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamScatterTurbNear"});
    tex_scatter_b_tw_  = frameTexture({halo_base_w_, halo_base_h_, 1, tierFmt, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamScatterTurbWide"});
    tex_scatter_b_hn_  = frameTexture({halo_base_w_, halo_base_h_, 1, tierFmt, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamScatterHaloNear"});
    tex_halo_spec_b_   = frameTexture({halo_base_w_, halo_base_h_, 1, tierFmt, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamHaloSpecSrc"});
    tex_halo_ring_b_   = frameTexture({halo_base_w_, halo_base_h_, 1, tierFmt, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamHaloRing"});
    if (!tex_scatter_a_tmp_.valid() || !tex_scatter_a_tn_.valid() ||
        !tex_scatter_b_tw_.valid() || !tex_scatter_b_hn_.valid() ||
        !tex_halo_spec_b_.valid() || !tex_halo_ring_b_.valid()) {
        return fail("failed to allocate stream optical scatter scratch textures");
    }
    if (scatter_has_b_ds_) {
        tex_halo_base_ = frameTexture({halo_base_w_, halo_base_h_, 1, tierFmt, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamHaloBase"});
        tex_scatter_b_tmp_ = frameTexture({halo_base_w_, halo_base_h_, 1, tierFmt, TextureDim::Tex2D,
                                                TextureUsage::Sampled | TextureUsage::Storage, "StreamScatterBTmp"});
        PyramidDownsampleParamsGPU abDp{scatter_a_w_, scatter_a_h_, halo_base_w_, halo_base_h_};
        ubo_scatter_ab_ds_ = dev.createBuffer({sizeof(abDp), BufferUsage::Uniform | BufferUsage::CopyDst, "StreamScatterABDsUBO"});
        if (!tex_halo_base_.valid() || !tex_scatter_b_tmp_.valid() || !ubo_scatter_ab_ds_.valid()) {
            return fail("failed to allocate stream scatter tier-B resources");
        }
        uploadExistingPod(dev, ubo_scatter_ab_ds_, abDp);
    }
    for (size_t i = 0; i < halo_ds_levels_.size(); ++i) {
        const auto& lvl = halo_ds_levels_[i];
        PyramidDownsampleParamsGPU dp{lvl.src_w, lvl.src_h, lvl.dst_w, lvl.dst_h};
        auto ubo = dev.createBuffer({sizeof(dp), BufferUsage::Uniform | BufferUsage::CopyDst, "StreamHaloDsUBO"});
        if (!ubo.valid()) return fail("failed to allocate stream halation downsample UBO");
        uploadExistingPod(dev, ubo, dp);
        halo_ds_ubos_.push_back(ubo);
        if (i + 1 < halo_ds_levels_.size()) {
            auto t = frameTexture({lvl.dst_w, lvl.dst_h, 1, tierFmt, TextureDim::Tex2D,
                                        TextureUsage::Sampled | TextureUsage::Storage, "StreamHaloPyr"});
            if (!t.valid()) return fail("failed to allocate stream halation pyramid texture");
            tex_halo_pyr_.push_back(t);
        }
    }
    if (!tex_exp_.valid() || !tex_tmp_a_.valid() || !tex_tmp_b_.valid() ||
        !tex_halo_a_.valid() || !tex_halo_b_.valid()) {
        return fail("failed to allocate stream scratch textures");
    }
    if (!is_mono_ && width >= 1024u && height >= 1024u) {
        tex_mtf_half_   = frameTexture({half_w_, half_h_, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                             TextureUsage::Sampled | TextureUsage::Storage, "StreamMtfHalf"});
        tex_dir_half_a_ = frameTexture({half_w_, half_h_, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                             TextureUsage::Sampled | TextureUsage::Storage, "StreamDirHalfA"});
        tex_dir_half_b_ = frameTexture({half_w_, half_h_, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                             TextureUsage::Sampled | TextureUsage::Storage, "StreamDirHalfB"});
        if (!tex_mtf_half_.valid() || !tex_dir_half_a_.valid() || !tex_dir_half_b_.valid()) {
            return fail("failed to allocate half-res DIR scratch textures");
        }
    }
    qtr_w_ = 0u;
    qtr_h_ = 0u;
    if (!is_mono_ && is4K && halo_stride_ == 4u &&
        !halo_ds_levels_.empty() && ((width & 3u) == 0u) && ((height & 3u) == 0u)) {
        qtr_w_ = halo_base_w_;
        qtr_h_ = halo_base_h_;
        tex_dir_qtr_a_ = frameTexture({qtr_w_, qtr_h_, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamDirQtrA"});
        tex_dir_qtr_b_ = frameTexture({qtr_w_, qtr_h_, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamDirQtrB"});
        if (!tex_dir_qtr_a_.valid() || !tex_dir_qtr_b_.valid()) {
            return fail("failed to allocate quarter-res DIR scratch textures");
        }
    }
    if (lut_donor_exposure_.valid()) {
        tex_donor_exp_ = frameTexture({width, height, 1, scratchFmt, TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage, "StreamDonorExp"});
        if (!tex_donor_exp_.valid()) {
            return fail("failed to allocate stream donor exposure texture");
        }
        if (tex_mtf_half_.valid()) {
            tex_donor_half_ = frameTexture({half_w_, half_h_, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                                 TextureUsage::Sampled | TextureUsage::Storage, "StreamDonorHalf"});
            if (!tex_donor_half_.valid()) {
                return fail("failed to allocate half-res donor exposure texture");
            }
        }
        if (tex_dir_qtr_a_.valid()) {
            tex_donor_qtr_ = frameTexture({qtr_w_, qtr_h_, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                                TextureUsage::Sampled | TextureUsage::Storage, "StreamDonorQtr"});
            if (!tex_donor_qtr_.valid()) {
                return fail("failed to allocate quarter-res donor exposure texture");
            }
        }
    }
    if (use_fused_stream_) {
        if (realtimeTables && is4K) {
            // Every other sample of the quarter-size grid: the same reading from a fourth of the lookups,
            // and still some fifty samples in each of the print meter's cells.
            meter_w_ = std::max(1u, (width + 7u) / 8u);
            meter_h_ = std::max(1u, (height + 7u) / 8u);
        }
        tex_dev_meter_ = frameTexture({meter_w_, meter_h_, 1,
                                            is_mono_ ? PixelFormat::R32Float : PixelFormat::RGBA16Uint,
                                            TextureDim::Tex2D,
                                            TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
                                            "StreamDevMeter"});
        if (!tex_dev_meter_.valid()) {
            return fail("failed to allocate stream metering texture");
        }
    }
    if (prepared_medium_mtf_capable_ && (!use_fused_stream_ || !is4K)) {
        const PixelFormat devFmt = is_mono_ ? PixelFormat::R32Float : PixelFormat::RGBA16Uint;
        if (use_fused_stream_) {
            tex_dev_shared_ = frameTexture({width, height, 1, devFmt, TextureDim::Tex2D,
                                                 TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
                                                 "StreamDevelopedShared"});
            if (!tex_dev_shared_.valid()) {
                return fail("failed to allocate shared stream developed density texture");
            }
        }
        tex_dev_mtf_ = frameTexture({width, height, 1, devFmt, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage,
                                          "StreamDevelopedMediumMtf"});
        if (!tex_dev_mtf_.valid()) {
            return fail("failed to allocate stream medium MTF texture");
        }
    }

    if (prepared_stage_ == PipelineStage::Print) {
        pso_stage_in_ = dev.createComputePipeline(is_mono_ ? "stage_density_in_mono" : "stage_density_in",
                                                  "stageDensityIn", false);
        if (!pso_stage_in_.valid()) return fail("failed to create the print stage's density input");
    } else if (prepared_stage_ == PipelineStage::Negative) {
        pso_stage_out_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS", is_mono_ ? "stage_density_out_mono_frag" : "stage_density_out_frag",
            "stageDensityOutFrag", target_format, false);
        if (!pso_stage_out_.valid()) return fail("failed to create the negative stage's density output");
    } else if (prepared_stage_ == PipelineStage::Texture) {
        pso_stage_out_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS", is_mono_ ? "stage_texture_mono_frag" : "stage_texture_frag",
            "stageTextureFrag", target_format, false);
        tex_flat_dev_ = frameTexture({width, height, 1, is_mono_ ? PixelFormat::R32Float : PixelFormat::RGBA16Uint,
                                      TextureDim::Tex2D, TextureUsage::Sampled | TextureUsage::Storage, "StreamFlatDeveloped"});
        if (!is_mono_) {
            tex_flat_dir_ = frameTexture({width, height, 1, scratchFmt, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage, "StreamFlatDir"});
        }
        if (!pso_stage_out_.valid() || !tex_flat_dev_.valid() || (!is_mono_ && !tex_flat_dir_.valid())) {
            return fail("failed to set up the texture stage");
        }
    }

    // Tables of the real-time path. Any that cannot be made leaves the stream on the fused shaders.
    pso_bake_exposure_ = {};
    pso_expose_baked_  = {};
    pso_bake_curves_   = {};
    pso_bake_deliver_  = {};
    pso_bake_release_  = {};
    pso_pre_dir_baked_ = {};
    pso_grain_cells_   = {};
    pso_pack_grain_    = {};
    pso_scatter_taps_  = {};
    pso_blur_taps_     = {};
    pso_grain_axes_    = {};
    pso_bake_grain_levels_ = {};
    pso_baked_deliver_ = {};
    pso_baked_deliver_grain_ = {};
    pso_baked_density_ = {};
    pso_baked_density_grain_ = {};
    pso_deliver_medium_ = {};
    if (realtimeTables) {
        const TextureUsage rw = TextureUsage::Sampled | TextureUsage::Storage;
        const bool viaPrint = cfg.medium != SessionMediumKind::DirectView && cfg.medium != SessionMediumKind::DigitalOutput;
        pso_bake_curves_  = dev.createComputePipeline("stream_bake_curves", "streamBakeCurves", false);
        pso_grain_cells_  = dev.createComputePipeline("stream_grain_cells", "streamGrainCells", false);
        pso_pack_grain_   = dev.createComputePipeline("stream_pack_grain", "streamPackGrain", false);
        pso_grain_axes_   = dev.createComputePipeline("stream_grain_axes", "streamGrainAxes", false);
        buf_grain_axes_   = dev.createBuffer({std::max(width, height) * sizeof(Float4), BufferUsage::Storage, "StreamGrainAxes"});
        pso_blur_taps_    = dev.createComputePipeline("stream_blur_taps", "streamBlurTaps", false);
        if (is4K) {
            pso_scatter_taps_ = dev.createComputePipeline("stream_scatter_taps", "streamScatterTaps", false);
        }
        if (!is_mono_) {
            pso_bake_grain_levels_ = dev.createComputePipeline("stream_bake_grain_levels", "streamBakeGrainLevels", false);
            buf_grain_levels_  = dev.createBuffer({2u * kGrainLevelEntries * sizeof(Float4), BufferUsage::Storage, "StreamGrainLevels"});
            pso_bake_release_  = dev.createComputePipeline("stream_bake_release", "streamBakeRelease", false);
            pso_pre_dir_baked_ = dev.createComputePipeline("stream_pre_dir_baked", "streamPreDirBaked", false);
        }
        tex_baked_release_ = frameTexture({kBakedCurveWidth, 1u, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D, rw,
                                                "StreamBakedRelease"});
        if (is4K && tex_dir_qtr_a_.valid() && (qtr_w_ % 2u) == 0u && (qtr_h_ % 2u) == 0u) {
            for (GpuTextureHandle* t : {&tex_dir_eighth_a_, &tex_dir_eighth_b_}) {
                *t = frameTexture({qtr_w_ / 2u, qtr_h_ / 2u, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D, rw, "StreamDirEighth"});
            }
        }
        if (is4K && !halo_ds_levels_.empty()) {
            if ((halo_w_ % 2u) == 0u && (halo_h_ % 2u) == 0u) {
                for (GpuTextureHandle* t : {&tex_scatter_d_a_, &tex_scatter_d_b_}) {
                    *t = frameTexture({halo_w_ / 2u, halo_h_ / 2u, 1, tierFmt, TextureDim::Tex2D, rw, "StreamScatterHaloD"});
                }
            }
            tex_scatter_c_hn_ = frameTexture({halo_w_, halo_h_, 1, tierFmt, TextureDim::Tex2D, rw, "StreamScatterHaloNearC"});
        }
        pso_bake_deliver_ = dev.createComputePipeline(
            viaPrint ? "stream_bake_deliver_print"
                     : (cfg.medium == SessionMediumKind::DigitalOutput ? "stream_bake_deliver_digital" : "stream_bake_deliver_direct"),
            "streamBakeDeliver", false);
        pso_baked_deliver_grain_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "stream_deliver_baked_mono_frag" : "stream_deliver_baked_grain_frag", "streamDeliverBakedFrag",
            target_format, false);
        pso_baked_deliver_ = is_mono_ ? pso_baked_deliver_grain_ : dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS", "stream_deliver_baked_frag", "streamDeliverBakedFrag", target_format, false);
        if (tex_dev_mtf_.valid() && viaPrint) {
            const PixelFormat density = PixelFormat::RGBA16Float;
            pso_baked_density_grain_ = dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS",
                is_mono_ ? "stream_deliver_baked_mono_frag" : "stream_deliver_baked_grain_frag", "streamDeliverBakedFrag", density, false);
            pso_baked_density_ = is_mono_ ? pso_baked_density_grain_ : dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS", "stream_deliver_baked_frag", "streamDeliverBakedFrag", density, false);
            pso_deliver_medium_ = dev.createFullscreenRenderPipeline(
                "fullscreen_vs", "fullscreenVS", "stream_deliver_medium_frag", "streamDeliverMediumFrag", target_format, false);
            tex_baked_density_ = frameTexture({width, height, 1, density, TextureDim::Tex2D,
                                                    TextureUsage::Sampled | TextureUsage::RenderTarget, "StreamBakedDensity"});
        }
        tex_baked_curves_  = frameTexture({kBakedCurveWidth, is_mono_ ? 1u : 3u * kBakedDirRows, 1, PixelFormat::RGBA16Float,
                                                TextureDim::Tex2D, rw, "StreamBakedCurves"});
        tex_baked_deliver_ = frameTexture({is_mono_ ? kBakedDeliverMono : kBakedDeliverSide,
                                                is_mono_ ? 1u : kBakedDeliverSide, is_mono_ ? 1u : kBakedDeliverSide,
                                                PixelFormat::RGBA16Float, TextureDim::Tex3D, rw, "StreamBakedDeliver"});
        const uint32_t block = (halo_stride_ == 4u) ? 4u : 2u;
        if (packedStorage && scatter_stride_a_ > 1u && (width % block) == 0u && (height % block) == 0u) {
            pso_bake_exposure_  = dev.createComputePipeline("upstream_expose_bake",  "upstreamExposeBake",  false);
            pso_expose_baked_   = dev.createComputePipeline("upstream_expose_baked", "upstreamExposeBaked", false);
            tex_baked_exposure_ = frameTexture({kBakedLumaNodes, kBakedChromaNodes, kBakedChromaNodes, PixelFormat::RGBA16Float,
                                                     TextureDim::Tex3D, rw, "StreamBakedExposure"});
            tex_exp_packed_     = frameTexture({width, height, 1, PixelFormat::RGB9E5Float, TextureDim::Tex2D, rw, "StreamExpPacked"});
        }
    }

    uint32_t depth = std::clamp(cfg.ring_depth, 1u, 4u);
    slots_.resize(depth);
    constexpr uint64_t kHistBytes = (4 * 256 + 1) * sizeof(uint32_t);
    constexpr uint64_t kMeterGridBytes = (64u * 64u + 1u) * sizeof(Float4);
    constexpr size_t kMaxDeliverUbo = std::max({sizeof(DirectViewParamsGPU),
                                                sizeof(DigitalOutputParamsGPU),
                                                sizeof(FusedPrintParamsGPU)});
    constexpr size_t kMaxFinalizeUbo = std::max({sizeof(DevelopFinalizeEmulsionU16ParamsGPU),
                                                 sizeof(DevelopFinalizeEmulsionMonoParamsGPU),
                                                 sizeof(StreamDevelopParamsGPU)});
    constexpr size_t kMaxExposeUbo = std::max({sizeof(UpstreamExposeParamsGPU),
                                               sizeof(UpstreamExposeStreamParamsGPU),
                                               sizeof(UpstreamExposeStreamYCbCrParamsGPU)});
    constexpr size_t kMaxMtfHUbo = std::max(sizeof(BlurParamsGPU), sizeof(StreamMtf2DParamsGPU));
    constexpr size_t kMaxDirUbo  = std::max(sizeof(BlurParamsGPU), sizeof(StreamLinearBlurParamsGPU));
    constexpr size_t kMaxScatterCombUbo = std::max(sizeof(ScatterCombineParamsGPU), sizeof(StreamScatterCombineParamsGPU));

    for (uint32_t i = 0; i < depth; ++i) {
        auto& s = slots_[i];
        if (!use_fused_stream_) {
            s.tex_dev = frameTexture({width, height, 1,
                                           is_mono_ ? PixelFormat::R32Float : PixelFormat::RGBA16Uint,
                                           TextureDim::Tex2D,
                                           TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
                                           "StreamDeveloped"});
        }
        s.ubo_expose      = dev.createBuffer({kMaxExposeUbo,                   BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboExp"});
        if (lut_donor_exposure_.valid()) {
            s.ubo_donor_expose = dev.createBuffer({kMaxExposeUbo,              BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboDonorExp"});
        }
        s.ubo_halo_expose = dev.createBuffer({sizeof(UpstreamExposeParamsGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboHaloExp"});
        s.ubo_mtf_h       = dev.createBuffer({kMaxMtfHUbo,                     BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboMtfH"});
        s.ubo_mtf_v       = dev.createBuffer({sizeof(BlurParamsGPU),           BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboMtfV"});
        s.ubo_mtf_h2      = dev.createBuffer({sizeof(BlurParamsGPU),           BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboMtfH2"});
        s.ubo_mtf_mix     = dev.createBuffer({sizeof(BlurMixParamsGPU),        BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboMtfMix"});
        s.ubo_halo_h          = dev.createBuffer({kMaxMtfHUbo,                 BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboHaloH"});
        s.ubo_halo_v          = dev.createBuffer({sizeof(BlurParamsGPU),       BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboHaloV"});
        s.ubo_scatter_tn_h    = dev.createBuffer({sizeof(BlurParamsGPU),       BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboScatTnH"});
        s.ubo_scatter_tn_v    = dev.createBuffer({sizeof(BlurParamsGPU),       BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboScatTnV"});
        s.ubo_scatter_tw_h    = dev.createBuffer({kMaxMtfHUbo,                 BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboScatTwH"});
        s.ubo_scatter_tw_v    = dev.createBuffer({sizeof(BlurParamsGPU),       BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboScatTwV"});
        s.ubo_scatter_hn_h    = dev.createBuffer({kMaxMtfHUbo,                 BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboScatHnH"});
        s.ubo_scatter_hn_v    = dev.createBuffer({sizeof(BlurParamsGPU),       BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboScatHnV"});
        s.ubo_scatter_combine = dev.createBuffer({kMaxScatterCombUbo,          BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboScatComb"});
        s.ubo_pre_dir         = dev.createBuffer({sizeof(DevelopPreDirParamsGPU),  BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboPreDir"});
        s.ubo_dir_h       = dev.createBuffer({kMaxDirUbo,                      BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboDirH"});
        s.ubo_dir_v       = dev.createBuffer({kMaxDirUbo,                      BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboDirV"});
        s.ubo_finalize    = dev.createBuffer({kMaxFinalizeUbo,                 BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboFin"});
        s.ubo_medium_mtf  = dev.createBuffer({sizeof(MediumMtf2DParamsGPU),    BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboMedMtf"});
        s.ubo_deliver     = dev.createBuffer({kMaxDeliverUbo,                  BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboDeliv"});
        s.ubo_stats       = dev.createBuffer({sizeof(FilmStatsParamsGPU),      BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboStats"});
        s.buf_stats_hist  = dev.createBuffer({kHistBytes, BufferUsage::Storage | BufferUsage::CopyDst | BufferUsage::CopySrc, "StreamStatsHist"});
        s.ubo_meter_dev   = dev.createBuffer({sizeof(StreamDevelopParamsGPU),  BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboMeterDev"});
        s.ubo_meter_grid  = dev.createBuffer({sizeof(PrintMeterGridParamsGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "StreamUboMeterGrid"});
        s.buf_meter_grid  = dev.createBuffer({kMeterGridBytes, BufferUsage::Storage | BufferUsage::CopySrc, "StreamMeterGrid64"});

        if ((!use_fused_stream_ && !s.tex_dev.valid()) || !s.ubo_expose.valid() ||
            (lut_donor_exposure_.valid() && !s.ubo_donor_expose.valid()) || !s.ubo_halo_expose.valid() ||
            !s.ubo_mtf_h.valid() || !s.ubo_mtf_v.valid() || !s.ubo_mtf_h2.valid() || !s.ubo_mtf_mix.valid() ||
            !s.ubo_halo_h.valid() || !s.ubo_halo_v.valid() ||
            !s.ubo_scatter_tn_h.valid() || !s.ubo_scatter_tn_v.valid() ||
            !s.ubo_scatter_tw_h.valid() || !s.ubo_scatter_tw_v.valid() ||
            !s.ubo_scatter_hn_h.valid() || !s.ubo_scatter_hn_v.valid() ||
            !s.ubo_scatter_combine.valid() ||
            !s.ubo_pre_dir.valid() || !s.ubo_dir_h.valid() || !s.ubo_dir_v.valid() ||
            !s.ubo_finalize.valid() || !s.ubo_medium_mtf.valid() || !s.ubo_deliver.valid() || !s.ubo_stats.valid() || !s.buf_stats_hist.valid() ||
            !s.ubo_meter_dev.valid() || !s.ubo_meter_grid.valid() || !s.buf_meter_grid.valid()) {
            return fail("failed to allocate stream ring-slot GPU resources");
        }
    }

    // Prewarm gamut hull cache (1x1 dummy + active SDR hull if configured) for strictly 0-alloc steady-state frames
    (void)ctx_.runtime().lutCache().getOrBuildGamutHullTexture(0u, 0.0020f, 0.990f, false);
    if (isSDRBoundedDeliveryActive(cfg.display)) {
        (void)ctx_.runtime().lutCache().getOrBuildGamutHullTexture(
            static_cast<uint32_t>(resolveEffectiveLimitGamut(cfg.display)),
            cfg.display.code_lo, cfg.display.code_hi, true);
    }

    if (prepared_medium_ == SessionMediumKind::DigitalOutput &&
        stock_.material && stock_.material->polarity == FilmPolarity::Negative &&
        !prepared_digital_lab_tone_) {
        const uint32_t sc = static_cast<uint32_t>(cfg.digital_output.style);
        if (sc >= 1u && sc <= 3u) {
            const float effG = std::clamp(cfg.digital_output.paper_grade, 0.0f, 5.0f);
            const bool hdrOn = (cfg.display.delivery_intent == DisplayDeliveryIntent::HDR) &&
                               (cfg.display.hdr_headroom_stops > 1e-4f);
            float rMinP = 0.0f, rScaleP = 0.0f;
            (void)updateDigitalCurveLutIfNeeded(
                sc, effG, cfg.digital_output.base_read,
                (sc == 3u && prepared_shadow_toe_.valid), hdrOn,
                cfg.display.hdr_headroom_stops, cfg.display.hdr_specular_expand,
                rMinP, rScaleP);
        }
    }

    prepared_ = true;
    resetTemporalState();
    return true;
}

StreamFrameResult StreamSession::renderFrame(GpuTextureHandle scene_tex,
                                             const StreamConfig& cfg,
                                             GpuTextureHandle target_tex)
{
    return renderFrameImpl(scene_tex, cfg, target_tex, nullptr, nullptr, nullptr);
}

StreamFrameResult StreamSession::encodeMetalCommandBuffer(void* external_mtl_cmd_buf,
                                                          GpuTextureHandle scene_tex,
                                                          const StreamYCbCrInput* ycbcr,
                                                          const StreamConfig& cfg,
                                                          GpuTextureHandle target_tex)
{
    return renderFrameImpl(scene_tex, cfg, target_tex, nullptr, external_mtl_cmd_buf, ycbcr);
}

StreamFrameResult StreamSession::renderMetalBuffers(void* external_mtl_queue,
                                                    void* src_mtl_buffer,
                                                    uint32_t src_row_stride_bytes,
                                                    void* dst_mtl_buffer,
                                                    uint32_t dst_row_stride_bytes,
                                                    bool flip_y,
                                                    uint32_t input_transfer_mode,
                                                    const float* input_mat3x3,
                                                    uint32_t output_transfer_mode,
                                                    const float* output_mat3x3,
                                                    bool wait_for_completion,
                                                    const StreamConfig& cfg)
{
    StreamFrameResult res{};
    if (!prepared_ || !src_mtl_buffer || !dst_mtl_buffer) return res;
    auto& dev = ctx_.device();
    if (!tex_ofx_in_.valid()) {
        tex_ofx_in_ = frameTexture({width_, height_, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                         TextureUsage::Sampled | TextureUsage::Storage, "StreamOfxIn"});
    }
    if (!tex_ofx_out_.valid()) {
        tex_ofx_out_ = frameTexture({width_, height_, 1, target_format_, TextureDim::Tex2D,
                                          TextureUsage::RenderTarget | TextureUsage::Sampled, "StreamOfxOut"});
    }
    if (!tex_ofx_in_.valid() || !tex_ofx_out_.valid()) return res;

    OfxMetalIoParams io{};
    io.external_mtl_queue   = external_mtl_queue;
    io.src_mtl_buffer       = src_mtl_buffer;
    io.src_row_stride_bytes = src_row_stride_bytes;
    io.dst_mtl_buffer       = dst_mtl_buffer;
    io.dst_row_stride_bytes = dst_row_stride_bytes;
    io.flip_y               = flip_y;
    io.input_transfer_mode  = input_transfer_mode;
    io.input_mat3x3         = input_mat3x3;
    io.output_transfer_mode = output_transfer_mode;
    io.output_mat3x3        = output_mat3x3;
    io.wait_for_completion  = wait_for_completion;
    io.flags                = cfg.ofx_io_flags;
    return renderFrameImpl(tex_ofx_in_, cfg, tex_ofx_out_, &io);
}

std::vector<float> StreamSession::readMetalScene(void* external_mtl_queue,
                                                 void* src_mtl_buffer,
                                                 uint32_t src_row_stride_bytes,
                                                 bool flip_y,
                                                 uint32_t input_transfer_mode,
                                                 const float* input_mat3x3,
                                                 uint32_t ofx_io_flags,
                                                 uint32_t max_edge,
                                                 uint32_t& out_width,
                                                 uint32_t& out_height)
{
    out_width = out_height = 0;
    if (!prepared_ || !src_mtl_buffer || max_edge == 0u) return {};
    auto& dev = ctx_.device();
    if (!tex_ofx_in_.valid()) {
        tex_ofx_in_ = frameTexture({width_, height_, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                         TextureUsage::Sampled | TextureUsage::Storage, "StreamOfxIn"});
    }
    if (!pso_scene_downsample_.valid()) {
        pso_scene_downsample_ = dev.createComputePipeline("pyramid_downsample", "pyramidDownsample", false);
    }
    bool ok = tex_ofx_in_.valid() && pso_scene_downsample_.valid();

    struct Step { GpuBufferHandle ubo{}; GpuTextureHandle in{}, out{}; uint32_t w = 0, h = 0; };
    std::vector<Step> steps;
    std::vector<TransientTexturePool::Lease> leases;
    GpuTextureHandle cur = tex_ofx_in_;
    uint32_t w = width_, h = height_;
    while (ok && std::max(w, h) > max_edge) {
        const uint32_t nw = (w + 1u) / 2u, nh = (h + 1u) / 2u;
        auto lease = ctx_.runtime().transientPool().acquire({nw, nh, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                                   TextureUsage::Sampled | TextureUsage::Storage, "StreamSceneHalf"});
        Step step{dev.createBuffer({sizeof(PyramidDownsampleParamsGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "StreamSceneHalf"}),
                  cur, lease.handle(), nw, nh};
        ok = lease.valid() && step.ubo.valid();
        if (ok) uploadExistingPod(dev, step.ubo, PyramidDownsampleParamsGPU{w, h, nw, nh});
        steps.push_back(step);
        leases.push_back(std::move(lease));
        cur = step.out; w = nw; h = nh;
    }
    ok = ok && dev.submitOnQueue(external_mtl_queue, true, [&](IGpuCommandEncoder& enc) {
        enc.ofxMetalBufferToTexture(src_mtl_buffer, src_row_stride_bytes, flip_y, input_transfer_mode,
                                    input_mat3x3, tex_ofx_in_, ofx_io_flags);
        for (const auto& s : steps) {
            BufferBinding b[1] = {{s.ubo, 0}};
            TextureBinding t[2] = {{s.in}, {s.out}};
            enc.dispatchCompute(pso_scene_downsample_, {b, t, {}}, s.w, s.h, 1, 16, 16, 1);
        }
    }, nullptr);
    std::vector<float> out;
    if (ok) {
        out.resize(static_cast<size_t>(w) * h * 4u);
        if (dev.readbackTexture2D(cur, std::span<uint8_t>(reinterpret_cast<uint8_t*>(out.data()), out.size() * sizeof(float)))) {
            out_width = w;
            out_height = h;
        } else {
            out.clear();
        }
    }
    for (const auto& s : steps) if (s.ubo.valid()) dev.destroyBuffer(s.ubo);
    return out;
}

StreamFrameResult StreamSession::renderFrameImpl(GpuTextureHandle scene_tex,
                                                 const StreamConfig& asked,
                                                 GpuTextureHandle target_tex,
                                                 const OfxMetalIoParams* ofx_io,
                                                 void* external_mtl_cmd_buf,
                                                 const StreamYCbCrInput* ycbcr)
{
    StreamFrameResult res{};
    const bool useYCbCr = (ycbcr != nullptr && ycbcr->luma_tex.valid() && ycbcr->chroma_tex.valid());
    if (!prepared_ || (!useYCbCr && !scene_tex.valid()) || !target_tex.valid()) {
        res.error = !prepared_ ? "stream session not prepared" : "invalid scene or target texture";
        return res;
    }

    const PipelineStage stage = prepared_stage_;
    if (asked.stage != stage) {
        res.error = "stream config changed the pipeline stage without re-preparing";
        return res;
    }
    if (stage != PipelineStage::Full && (useYCbCr || external_mtl_cmd_buf != nullptr)) {
        res.error = "a split pipeline stage takes a whole RGB frame";
        return res;
    }
    const bool develops = (stage != PipelineStage::Print);
    const bool prints   = (stage == PipelineStage::Full || stage == PipelineStage::Print);
    const auto carriesTexture = [&](uint32_t bit) {
        return stage != PipelineStage::Texture || (asked.texture_stages & bit) != 0u;
    };
    StreamConfig textured;
    if (stage == PipelineStage::Texture) {
        textured = asked;
        textured.simulate.enable_mtf      = asked.simulate.enable_mtf && carriesTexture(texture_stage::kEmulsionMtf);
        textured.simulate.enable_halation = asked.simulate.enable_halation && carriesTexture(texture_stage::kHalation);
        textured.simulate.enable_grain    = asked.simulate.enable_grain && carriesTexture(texture_stage::kGrain);
        textured.simulate.bleach_bypass   = 0.0f;  // the silver a colour film keeps has no texture of its own here
    }
    const StreamConfig& cfg = (stage == PipelineStage::Texture) ? textured : asked;

    // The stock is resolved once, at prepare. If a run-time stock registered under the prepared id
    // has since been superseded or removed, the stream would be rendering a definition that no
    // longer exists; say so rather than carry on silently.
    if (const uint64_t gen = ctx_.pack().runtimeStockGeneration(); gen != prepared_stock_generation_) {
        if (ctx_.pack().filmStockRevision(prepared_stock_id_) != prepared_stock_revision_) {
            res.error = "film stock '" + prepared_stock_id_ + "' was replaced or removed after prepare; re-prepare the stream";
            return res;
        }
        prepared_stock_generation_ = gen;
    }

    // Reject mid-stream changes to prepare-time immutable fields (never silently ignore with ok=true!)
    auto hashCamObs = [](const CameraSensorObservation& c) noexcept -> uint64_t {
        if (!c.active) return 0ull;
        uint64_t h = 0xCA0E7A1Bull;
        h = hashPod(c.input_is_camera_linear, h);
        h = hashPod(c.camera_ssf, h);
        h = hashPod(c.capture_illum, h);
        h = hashPod(c.luma_weights, h);
        return h;
    };
    auto nearEq = [](float a, float b) { return std::abs(a - b) <= 1e-4f; };
    if (cfg.medium != prepared_medium_ ||
        cfg.simulate.stock_id != prepared_stock_id_ ||
        !nearEq(cfg.simulate.push_pull_stops, prepared_push_pull_) ||
        cfg.simulate.match_working_white_balance != prepared_match_wb_ ||
        hashCamObs(cfg.simulate.camera_sensor) != prepared_camera_sensor_hash_ ||
        cfg.simulate.lens_filter != prepared_lens_filter_ ||
        !nearEq(cfg.simulate.curve_logh_shift[0], prepared_curve_logh_shift_[0]) ||
        !nearEq(cfg.simulate.curve_logh_shift[1], prepared_curve_logh_shift_[1]) ||
        !nearEq(cfg.simulate.curve_logh_shift[2], prepared_curve_logh_shift_[2]) ||
        !nearEq(cfg.simulate.curve_fog_d[0], prepared_curve_fog_d_[0]) ||
        !nearEq(cfg.simulate.curve_fog_d[1], prepared_curve_fog_d_[1]) ||
        !nearEq(cfg.simulate.curve_fog_d[2], prepared_curve_fog_d_[2]) ||
        !nearEq(cfg.simulate.print_correction, prepared_print_correction_)) {
        res.error = "stream config changed prepare-time stock/medium/curve without re-preparing";
        return res;
    }
    if (prepared_medium_ == SessionMediumKind::DirectView) {
        if (!nearEq(cfg.direct_view.backlight_kelvin, prepared_backlight_kelvin_) ||
            cfg.direct_view.normalize_to_clear_base != prepared_norm_clear_base_ ||
            cfg.direct_view.adapt_to_d65 != prepared_adapt_d65_ ||
            cfg.direct_view.adapt_to_midgrey != prepared_adapt_midgrey_ ||
            cfg.direct_view.negative_viewing_mode != prepared_neg_view_mode_ ||
            !nearEq(cfg.direct_view.callier_blend, prepared_callier_blend_)) {
            res.error = "stream DirectView config changed prepare-time illuminant/base normalization without re-preparing";
            return res;
        }
    } else if (prepared_medium_ == SessionMediumKind::DigitalOutput) {
        const bool wantLab = (cfg.print_tone.mode != PrintToneMode::Off) &&
            (cfg.digital_output.style != DigitalReferenceStyle::CineonLog) &&
            (stock_.material->polarity == FilmPolarity::Negative);
        if (!nearEq(cfg.digital_output.callier_blend, prepared_callier_blend_) ||
            cfg.digital_output.style != prepared_digital_style_ ||
            wantLab != prepared_digital_lab_tone_ ||
            !nearEq(cfg.digital_output.receiver_bands_nm[0], prepared_receiver_bands_[0]) ||
            !nearEq(cfg.digital_output.receiver_bands_nm[1], prepared_receiver_bands_[1]) ||
            !nearEq(cfg.digital_output.receiver_bands_nm[2], prepared_receiver_bands_[2])) {
            res.error = "stream DigitalOutput callier_blend, digital style, print_tone_mode, or receiver bands changed without re-preparing";
            return res;
        }
    } else if (prepared_medium_ == SessionMediumKind::TransmissionPrint) {
        const uint64_t curCustomHash = cfg.transmission_print.use_custom_printer_lamp
            ? fnv1a(cfg.transmission_print.custom_printer_lamp.data(), sizeof(cfg.transmission_print.custom_printer_lamp))
            : 0ull;
        if (cfg.transmission_print.print_id != prepared_print_id_ ||
            cfg.transmission_print.use_custom_printer_lamp != prepared_use_custom_lamp_ ||
            (prepared_use_custom_lamp_ && curCustomHash != prepared_custom_lamp_hash_) ||
            (!prepared_use_custom_lamp_ && cfg.transmission_print.use_additive_printer != prepared_use_additive_) ||
            cfg.transmission_print.use_xenon_viewing_lamp != prepared_use_xenon_ ||
            (!prepared_use_xenon_ && !nearEq(cfg.transmission_print.viewing_kelvin, prepared_viewing_kelvin_)) ||
            cfg.transmission_print.adapt_to_lad_white != prepared_adapt_lad_ ||
            !nearEq(cfg.transmission_print.callier_blend, prepared_callier_blend_)) {
            res.error = "stream TransmissionPrint config changed prepare-time print stock/lamp without re-preparing";
            return res;
        }
    } else if (prepared_medium_ == SessionMediumKind::ReflectionPaperColor) {
        const bool curSub = cfg.paper_color.use_paper_substrate || (cfg.paper_color.surface_reflectance > 0.0f);
        if (cfg.paper_color.paper_id != prepared_paper_id_ ||
            !nearEq(cfg.paper_color.enlarger_kelvin, prepared_enlarger_kelvin_) ||
            !nearEq(cfg.paper_color.viewing_kelvin, prepared_viewing_kelvin_) ||
            !nearEq(cfg.paper_color.callier_blend, prepared_callier_blend_) ||
            curSub != prepared_paper_substrate_ ||
            !nearEq(std::clamp(cfg.paper_color.surface_reflectance, 0.0f, 0.25f), prepared_surface_refl_) ||
            cfg.paper_color.use_printer_profile != prepared_printer_profile_ ||
            (prepared_printer_profile_ && (!nearEq(cfg.paper_color.printer_magenta, prepared_printer_magenta_) ||
                                           !nearEq(cfg.paper_color.printer_yellow, prepared_printer_yellow_)))) {
            res.error = "stream ReflectionPaperColor config changed prepare-time paper/lamp without re-preparing";
            return res;
        }
    } else if (prepared_medium_ == SessionMediumKind::ReflectionPaperVC) {
        const bool curSub = cfg.paper_vc.use_paper_substrate || (cfg.paper_vc.surface_reflectance > 0.0f);
        bool filtered = false;
        for (float t : cfg.vc_pass.filter_transmittance) filtered = filtered || (t > 0.0f);
        const uint64_t curFilter = filtered
            ? fnv1a(cfg.vc_pass.filter_transmittance.data(), sizeof(cfg.vc_pass.filter_transmittance)) : 0ull;
        if (cfg.paper_vc.paper_id != prepared_paper_id_ ||
            !nearEq(cfg.vc_pass.enlarger_kelvin, prepared_enlarger_kelvin_) ||
            !nearEq(cfg.paper_vc.viewing_kelvin, prepared_viewing_kelvin_) ||
            !nearEq(cfg.vc_pass.callier_blend, prepared_callier_blend_) ||
            curSub != prepared_paper_substrate_ ||
            !nearEq(std::clamp(cfg.paper_vc.surface_reflectance, 0.0f, 0.25f), prepared_surface_refl_) ||
            curFilter != prepared_vc_filter_hash_) {
            res.error = "stream ReflectionPaperVC config changed prepare-time paper/lamp/filtration without re-preparing";
            return res;
        }
    } else if (prepared_medium_ == SessionMediumKind::LabScan || prepared_medium_ == SessionMediumKind::Telecine) {
        const float curLook = (prepared_medium_ == SessionMediumKind::Telecine)
            ? 0.0f : std::clamp(cfg.scan_print.lab_scan_look, 0.0f, 1.0f);
        if (!nearEq(cfg.scan_print.callier_blend, prepared_callier_blend_) ||
            !nearEq(curLook, prepared_lab_scan_look_) ||
            !nearEq(cfg.scan_print.timing_scale[0], prepared_lab_scan_scale_[0]) ||
            !nearEq(cfg.scan_print.timing_scale[1], prepared_lab_scan_scale_[1]) ||
            !nearEq(cfg.scan_print.timing_scale[2], prepared_lab_scan_scale_[2])) {
            res.error = "stream LabScan/Telecine config changed prepare-time calibration/timing scale without re-preparing";
            return res;
        }
    }

    auto& dev = ctx_.device();
    TextureDesc td = dev.textureDesc(target_tex);
    if (td.width != width_ || td.height != height_ || td.format != target_format_) {
        res.error = "stream target surface dimensions or format mismatch";
        return res;
    }
    TextureDesc lumaDesc{};
    if (useYCbCr) {
        lumaDesc = dev.textureDesc(ycbcr->luma_tex);
        TextureDesc chromaDesc = dev.textureDesc(ycbcr->chroma_tex);
        if (lumaDesc.width == 0 || lumaDesc.height == 0 || chromaDesc.width == 0 || chromaDesc.height == 0) {
            res.error = "stream YCbCr plane texture descriptor invalid";
            return res;
        }
    } else {
        TextureDesc sd = dev.textureDesc(scene_tex);
        if (sd.width != width_ || sd.height != height_) {
            res.error = "stream scene surface dimensions mismatch";
            return res;
        }
    }

    // A taking lens is laid in front of the film, as a still lays it: the film then reads `tex_lens_`.
    const GpuTextureHandle host_scene_tex = scene_tex;
    std::unique_ptr<FilmLensPipeline::Pass> lensPass;
    if (develops && cfg.lens.isActive()) {
        if (useYCbCr) { res.error = "a stream lens needs a scene texture, not YCbCr planes"; return res; }
        if (!tex_lens_.valid()) {
            tex_lens_ = frameTexture({width_, height_, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                           TextureUsage::Sampled | TextureUsage::Storage, "StreamLensOut"});
        }
        FilmLensConfig lens = cfg.lens;
        lens.gate_width_mm = (cfg.simulate.gate_width_mm > 0.5f) ? cfg.simulate.gate_width_mm
                                                                 : std::max(stock_.default_gauge_mm_w, 1.0f);
        lensPass = ctx_.lensPipeline().prepare(scene_tex, lens, tex_lens_);
        if (!lensPass) { res.error = "stream lens setup failed"; return res; }
        scene_tex = tex_lens_;
    }

    const uint32_t slotIdx = frame_index_ % static_cast<uint32_t>(slots_.size());
    const uint32_t effSeed = cfg.freeze_grain ? cfg.base_frame_seed : (cfg.base_frame_seed + frame_index_);
    auto& slot = slots_[slotIdx];

    // Optional light leak: the same stage as the still graph (light_leak.hpp).
    LightLeakStage::Pass leakPass;
    if (!ctx_.runtime().lightLeak().prepare(cfg.simulate.light_leak, leakPass)) {
        res.error = "light leak: pipeline unavailable";
        return res;
    }
    if (useYCbCr && leakPass.active()) {
        res.error = "light leak requires RGB scene input rather than direct YCbCr";
        return res;
    }

    // Upload updated per-frame UBO payloads into ALREADY-ALLOCATED slot buffers (ZERO allocations!)
    float expGain = std::pow(2.0f, cfg.simulate.exposure_ev);
    const TextureDesc expLutDesc = dev.textureDesc(lut_exposure_);
    const uint32_t expLutGridN = std::max(expLutDesc.width, 2u);
    const uint32_t expLutAlbedoSlices = (expLutDesc.depth >= 9u && (expLutDesc.depth % 3u) == 0u) ? (expLutDesc.depth / 3u) : 1u;
    const auto& reflPrior = ctx_.runtime().lutCache().reflectancePrior();
    const float expLutSoftBand = (reflPrior && reflPrior->isRPR3()) ? reflPrior->ceilSoftBand() : 0.16f;
    const bool hasRpr3Tier1B = (expLutAlbedoSlices >= 3u && cfg.simulate.camera_sensor.active
                                && reflPrior && reflPrior->isRPR3() && reflPrior->generativePrior().valid());
    const uint32_t expInputDomainMode = !hasRpr3Tier1B ? 0u : (cfg.simulate.camera_sensor.input_is_camera_linear ? 1u : 2u);
    const float expLumaW[4] = {
        (expInputDomainMode == 1u) ? cfg.simulate.camera_sensor.luma_weights[0] : 0.2627002120f,
        (expInputDomainMode == 1u) ? cfg.simulate.camera_sensor.luma_weights[1] : 0.6779980715f,
        (expInputDomainMode == 1u) ? cfg.simulate.camera_sensor.luma_weights[2] : 0.0593017165f,
        0.0f
    };
    std::array<float, 9> expR2C{1.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f};
    if (expInputDomainMode == 2u) {
        if (cfg.simulate.camera_sensor.has_rec2020_to_cam) {
            expR2C = cfg.simulate.camera_sensor.rec2020_to_cam;
        } else {
            double illSum = 0.0;
            for (float v : cfg.simulate.camera_sensor.capture_illum) illSum += std::max(static_cast<double>(v), 0.0);
            const auto capIll = (illSum > 1e-6) ? cfg.simulate.camera_sensor.capture_illum : assets::illuminantD65Norm();
            expR2C = graph::fitRec2020ToCameraMatrix(cfg.simulate.camera_sensor.camera_ssf, capIll, reflPrior.get());
        }
    }
    const float expCamLumaW[3] = {
        hasRpr3Tier1B ? cfg.simulate.camera_sensor.luma_weights[0] : 0.2627002120f,
        hasRpr3Tier1B ? cfg.simulate.camera_sensor.luma_weights[1] : 0.6779980715f,
        hasRpr3Tier1B ? cfg.simulate.camera_sensor.luma_weights[2] : 0.0593017165f
    };
    auto fillExposeDomain = [&](auto& dst) noexcept {
        dst.lut_albedo_slices  = expLutAlbedoSlices;
        dst.input_domain_mode  = expInputDomainMode;
        dst.lut_ceil_soft_band = expLutSoftBand;
        for (int i = 0; i < 4; ++i) dst.luma_weights[i] = expLumaW[i];
        dst.rec2020_to_cam_r0[0] = expR2C[0]; dst.rec2020_to_cam_r0[1] = expR2C[1]; dst.rec2020_to_cam_r0[2] = expR2C[2]; dst.rec2020_to_cam_r0[3] = expCamLumaW[0];
        dst.rec2020_to_cam_r1[0] = expR2C[3]; dst.rec2020_to_cam_r1[1] = expR2C[4]; dst.rec2020_to_cam_r1[2] = expR2C[5]; dst.rec2020_to_cam_r1[3] = expCamLumaW[1];
        dst.rec2020_to_cam_r2[0] = expR2C[6]; dst.rec2020_to_cam_r2[1] = expR2C[7]; dst.rec2020_to_cam_r2[2] = expR2C[8]; dst.rec2020_to_cam_r2[3] = expCamLumaW[2];
    };
    float gateW = (cfg.simulate.gate_width_mm  > 0.0f) ? cfg.simulate.gate_width_mm  : stock_.default_gauge_mm_w;
    float gateH = (cfg.simulate.gate_height_mm > 0.0f) ? cfg.simulate.gate_height_mm : stock_.default_gauge_mm_h;
    float pxPerMMX = static_cast<float>(width_)  / std::max(gateW, 1.0f);
    float pxPerMMY = static_cast<float>(height_) / std::max(gateH, 1.0f);
    float pxPerMM  = 0.5f * (pxPerMMX + pxPerMMY);

    const auto scatter  = resolveOpticalScatter(stock_, cfg.simulate);
    const auto dirEff   = resolveEffectiveDir(stock_, cfg.simulate);
    const auto grainEff = resolveEffectiveGrain(stock_, cfg.simulate);

    // Refresh spectral halation exposure LUT lazily only if physical return spectrum changed.
    // Steady-state playback executes 0 allocations and 0 LUT rebuilds!
    bool needCopyHaloLutF16 = false;
    if (scatter.halo.use_spectral_halo_lut &&
        (!lut_halo_exposure_.valid() || scatter.halo.halo_sens_hash != prepared_halo_sens_hash_)) {
        auto& lutCache = ctx_.runtime().lutCache();
        auto newHaloLut = lutCache.getOrBuildHalationExposureLUT(
            stock_, scatter.halo.halo_spectral_sensitivities,
            cfg.simulate.match_working_white_balance, nullptr,
            cfg.simulate.camera_sensor.active ? &cfg.simulate.camera_sensor : nullptr,
            &cfg.simulate.lens_filter);
        if (newHaloLut.valid()) {
            pin_halo_exposure_ = {};
            lut_halo_exposure_ = newHaloLut;
            pin_halo_exposure_ = SpectralLUTCache::ScopedPin(lutCache, lut_halo_exposure_);
            prepared_halo_sens_hash_ = scatter.halo.halo_sens_hash;
            const TextureDesc hd = dev.textureDesc(lut_halo_exposure_);
            const TextureDesc oldF16 = lut_halo_exposure_f16_.valid() ? dev.textureDesc(lut_halo_exposure_f16_) : TextureDesc{};
            if (!lut_halo_exposure_f16_.valid() ||
                oldF16.width != hd.width || oldF16.height != hd.height || oldF16.depth != hd.depth) {
                if (lut_halo_exposure_f16_.valid()) dev.destroyTexture(lut_halo_exposure_f16_);
                lut_halo_exposure_f16_ = dev.createTexture(
                    {hd.width, hd.height, hd.depth, PixelFormat::RGBA16Float,
                     TextureDim::Tex3D, TextureUsage::Sampled | TextureUsage::Storage, "StreamHaloExpLutF16"});
            }
            needCopyHaloLutF16 = lut_halo_exposure_f16_.valid();
        }
    }

    const bool dirEnabled = !is_mono_ && cfg.simulate.enable_dir && dirEff.active;
    const float dirSig = (dirEnabled && dirEff.radius_mm > 0.0f && carriesTexture(texture_stage::kAdjacency)) ? (dirEff.radius_mm * pxPerMM) : 0.0f;
    const int dirRad = (dirSig > 0.05f) ? clampCeilToInt(3.0f * dirSig, 1, 48) : 0;

    // Output-medium optical transmittance MTF (TransmissionPrint, ReflectionPaper, LabScan/Telecine, CineonLog)
    float activeMediumMtfMM = 0.0f;
    float activeMediumSharp = 0.0f;
    if (prepared_medium_ == SessionMediumKind::TransmissionPrint) {
        activeMediumMtfMM = resolveMediumMtfMM(cfg.transmission_print.print_mtf_sigma_mm, kDefaultTransmissionPrintMtfMM);
    } else if (prepared_medium_ == SessionMediumKind::ReflectionPaperColor) {
        activeMediumMtfMM = resolveMediumMtfMM(cfg.paper_color.paper_mtf_sigma_mm,
                                               prepared_paper_mtf_mm_ > 0.0f ? prepared_paper_mtf_mm_ : kDefaultReflectionPaperMtfMM);
    } else if (prepared_medium_ == SessionMediumKind::ReflectionPaperVC) {
        activeMediumMtfMM = resolveMediumMtfMM(cfg.paper_vc.paper_mtf_sigma_mm,
                                               prepared_paper_mtf_mm_ > 0.0f ? prepared_paper_mtf_mm_ : kDefaultReflectionPaperMtfMM);
    } else if (prepared_medium_ == SessionMediumKind::LabScan || prepared_medium_ == SessionMediumKind::Telecine) {
        const bool isTc = (prepared_medium_ == SessionMediumKind::Telecine);
        activeMediumMtfMM = resolveMediumMtfMM(cfg.scan_print.scan_mtf_sigma_mm,
                                               isTc ? kDefaultTelecineMtfMM : kDefaultLabScanMtfMM);
        activeMediumSharp = resolveMediumSharpen(cfg.scan_print.scan_sharpening,
                                                 isTc ? kDefaultTelecineSharpen : kDefaultLabScanSharpen);
    } else if (precise_fp32_ && stock_.material && stock_.material->polarity == FilmPolarity::Negative) {
        activeMediumMtfMM = resolveMediumMtfMM(cfg.digital_output.cineon_mtf_sigma_mm, kDefaultCineonMtfMM);
    }
    const MediumMtf2DParamsGPU mediumMtfP = buildMediumMtf2DParams(
        width_, height_, width_, height_, 0u, 0u, activeMediumMtfMM, pxPerMMX, activeMediumSharp);
    const bool hasMediumMtf = prepared_medium_mtf_capable_ && (mediumMtfP.radius > 0) &&
        stage != PipelineStage::Negative && carriesTexture(texture_stage::kEnlarger);
    const bool useStreamExpose = !precise_fp32_ && !leakPass.active();
    const bool useStreamScatter = !precise_fp32_ && pso_stream_scatter_combine_.valid();

    ScatterPyramidTopology curTopo{};
    curTopo.stride_a = scatter_stride_a_; curTopo.tier_a_w = scatter_a_w_; curTopo.tier_a_h = scatter_a_h_;
    curTopo.has_b_ds = scatter_has_b_ds_; curTopo.stride_b = halo_stride_; curTopo.tier_b_w = halo_base_w_; curTopo.tier_b_h = halo_base_h_;
    curTopo.stride_c = scatter_stride_c_; curTopo.tier_c_w = halo_w_; curTopo.tier_c_h = halo_h_;
    ScatterBlurSet sBlurs = computeScatterBlurParams(scatter, curTopo, std::max(gateW, 1.0f));
    // A near halo this wide holds nothing the smallest tier cannot: blur it there, at a fraction of the taps.
    // Keep near halo on Tier B whenever the physical TIR caustic ring pass is active.
    const bool nearHaloOnTierC = !scatter.halo.ring_active && tex_scatter_c_hn_.valid() && pso_blur_taps_.valid() && useStreamScatter && scatter.active_halo_near && sBlurs.bh_hn.radius > 12;
    if (nearHaloOnTierC) {
        const float pxPerMMC = static_cast<float>(halo_w_) / std::max(gateW, 1.0f);
        float widest = 0.0f;
        for (BlurParamsGPU* b : {&sBlurs.bh_hn, &sBlurs.bv_hn}) {
            b->width  = halo_w_;
            b->height = halo_h_;
            for (int c = 0; c < 3; ++c) {
                b->sigma_px[c] = compensateBoxDownsampleSigma(scatter.halo.sigma_ring_mm[c] * pxPerMMC, scatter_stride_c_);
                widest = std::max(widest, b->sigma_px[c]);
            }
            b->radius = clampCeilToInt(3.0f * widest, 1, 64);
        }
    }

    // Emulsion MTF: share * G(primary) + (1 - share) * G(secondary) per layer (see resolveEmulsionMtf).
    // At 4K (>= 2560x1440 in either landscape or portrait), fold output-medium MTF & wide emulsion MTF
    // lobes into the inline 5-tap + Tier-A scatter path so print/paper/scan mediums and wide-MTF slides
    // stay 100% fused at 4K60!
    const ResolvedEmulsionMtf mtf = resolveEmulsionMtf(stock_, cfg.simulate.enable_mtf, pxPerMM);
    const int mtfRad = mtf.primary_radius;
    bool useInlineMtf = false;
    WideMtfTierASplit wideMtfSplit{};
    const bool is4KStream = (std::max(width_, height_) >= 2560u && std::min(width_, height_) >= 1440u);
    // On a Vulkan device's tables a smaller frame takes the same five taps where they fit its MTF closely: a
    // phone's GPU there keeps threadgroup memory in main memory, and the pass they save costs more than all
    // of the tables.
    const bool slowGroupMemory = dev.backendKind() == GpuBackendKind::Vulkan && pso_baked_deliver_.valid();
    const bool allowFusedMtf = use_fused_stream_ &&
        (is4KStream ? (mtfRad > 0 || hasMediumMtf) : (mtfRad > 0 && !hasMediumMtf && slowGroupMemory));
    if (allowFusedMtf) {
        const bool canSplitTierA = is4KStream && useStreamExpose && useStreamScatter && (scatter_stride_a_ == 2u) &&
                                   !(scatter.active_turb_near && sBlurs.bh_tn.radius > 4);
        uint64_t mh = 0x4D544636ull;
        mh = hashPod(mtf.primary_radius, mh);
        mh = hashPod(mtf.secondary_radius, mh);
        mh = hashPod(mtf.two_scale, mh);
        mh = hashPod(mtf.primary_px, mh);
        mh = hashPod(mtf.secondary_px, mh);
        mh = hashPod(mtf.share, mh);
        mh = hashPod(hasMediumMtf, mh);
        mh = hashPod(canSplitTierA, mh);
        if (hasMediumMtf) {
            mh = hashPod(mediumMtfP.radius, mh);
            mh = hashPod(mediumMtfP.sharpen, mh);
            mh = hashPod(mediumMtfP.w0_3, mh);
            mh = hashPod(mediumMtfP.w4_pad[0], mh);
            mh = hashPod(activeMediumMtfMM * pxPerMMX, mh);
        }
        if (mh != prepared_inline_mtf_hash_) {
            float fitted[4] = {};
            const float medW5[5] = {
                mediumMtfP.w0_3[0], mediumMtfP.w0_3[1], mediumMtfP.w0_3[2],
                mediumMtfP.w0_3[3], mediumMtfP.w4_pad[0]
            };
            const float* medPtr = hasMediumMtf ? medW5 : nullptr;
            const int medRad = hasMediumMtf ? mediumMtfP.radius : 0;
            const bool medSharp = hasMediumMtf && (activeMediumSharp > 1e-5f);
            cached_wide_mtf_split_ = {};
            cached_inline_mtf_valid_ = fitInlineBilinearMtf(mtf, fitted, medPtr, medRad, medSharp,
                                                            is4KStream ? 0.10f : 0.02f);
            if (cached_inline_mtf_valid_) {
                cached_inline_mtf_ = {fitted[0], fitted[1], fitted[2], fitted[3]};
            } else if (canSplitTierA) {
                cached_wide_mtf_split_ = trySplitWideMtfToTierA(
                    mtf, hasMediumMtf ? (activeMediumMtfMM * pxPerMMX) : 0.0f,
                    medPtr, medRad, medSharp);
                if (cached_wide_mtf_split_.active) {
                    cached_inline_mtf_valid_ = true;
                    cached_inline_mtf_ = {
                        cached_wide_mtf_split_.inline_mtf[0], cached_wide_mtf_split_.inline_mtf[1],
                        cached_wide_mtf_split_.inline_mtf[2], cached_wide_mtf_split_.inline_mtf[3]
                    };
                } else {
                    cached_inline_mtf_ = {0.0f, 0.0f, 0.0f, 0.0f};
                }
            } else {
                cached_inline_mtf_ = {0.0f, 0.0f, 0.0f, 0.0f};
            }
            prepared_inline_mtf_hash_ = mh;
        }
        useInlineMtf = cached_inline_mtf_valid_;
        wideMtfSplit = cached_wide_mtf_split_;
    }
    const bool applyMediumMtf = hasMediumMtf && !(allowFusedMtf && useInlineMtf) && tex_dev_mtf_.valid();
    // The tables serve what a live camera asks for. A grade, an encoded output, or scene saturation and
    // vibrance fold colours at the gamut's edge too sharply for their steps, and stay with the exact shaders.
    const bool tablesHoldColour = !cfg.output_grade.enable && !cfg.output_grade.enable_print_finish &&
        cfg.display.transfer == DisplayTransfer::Linear &&
        std::abs(cfg.simulate.scene_saturation_offset) <= 1e-5f && std::abs(cfg.simulate.scene_vibrance) <= 1e-5f;
    const bool bakedDeliverReady = tablesHoldColour &&
        pso_bake_curves_.valid() && pso_bake_deliver_.valid() && pso_grain_cells_.valid() && pso_pack_grain_.valid() &&
        pso_baked_deliver_.valid() && pso_baked_deliver_grain_.valid() &&
        pso_grain_axes_.valid() && buf_grain_axes_.valid() && (is_mono_ || (pso_bake_grain_levels_.valid() && buf_grain_levels_.valid())) &&
        tex_baked_curves_.valid() && tex_baked_deliver_.valid();

    // The medium's own MTF on the table-driven path. Decided here because DIR runs downsampled only for
    // the fragment shaders, and there is no way back from that to the compute develop.
    StreamDeliverMediumParamsGPU deliverMedium{};
    const uint32_t mediumTaps = applyMediumMtf ? buildMediumMtfTaps(mediumMtfP, deliverMedium.taps) : 0u;
    const float grainScale = std::max(std::clamp(cfg.simulate.grain_size_scale, 0.25f, 8.0f), 0.25f);
    const bool bakedMediumMtf = mediumTaps > 0u && use_fused_stream_ && !precise_fp32_ && !ofx_io &&
        pso_baked_density_.valid() && pso_baked_density_grain_.valid() && pso_deliver_medium_.valid() && tex_baked_density_.valid() &&
        cfg.simulate.carrier_shadow_radius_px < 0.0f && cfg.display.dither_bits == 0u &&
        !(cfg.simulate.bleach_bypass > 0.0f && stock_.material && stock_.material->layout == DensityLayout::ColorCMY_Silver) &&
        bakedDeliverReady && packedGrainLayout(pxPerMMX * grainScale, pxPerMMY * grainScale, true, 256u).fits;
    if (applyMediumMtf) {
        uploadExistingPod(dev, slot.ubo_medium_mtf, mediumMtfP);
    }

    const bool fuseTierBInExpose    = useStreamExpose && scatter_has_b_ds_ && (halo_stride_ == 2u || halo_stride_ == 4u);
    const bool needABDownsample     = scatter_has_b_ds_ && !fuseTierBInExpose;
    const bool needTierA            = scatter.active_turb_near || wideMtfSplit.active || needABDownsample;
    const bool fuseTierAInHalf      = useStreamExpose && (scatter_stride_a_ == 2u) && needTierA;
    const bool fuseTierAInHaloBase  = useStreamExpose && !fuseTierBInExpose && (scatter_stride_a_ == 4u) && needTierA;
    const bool needSeparateTierAExp = (scatter_stride_a_ > 1u) && needTierA && !fuseTierAInHalf && !fuseTierAInHaloBase;

    UpstreamExposeParamsGPU up{};
    up.width         = width_;
    up.height        = height_;
    up.lut_grid_n    = expLutGridN;
    fillExposeDomain(up);
    up.scene_width   = width_;
    up.scene_height  = height_;
    up.exposure_gain = expGain;
    up.sample_stride = 1u;
    up.wb_r            = cfg.simulate.wb_gains[0];
    up.wb_g            = cfg.simulate.wb_gains[1];
    up.wb_b            = cfg.simulate.wb_gains[2];
    up.camera_preflash = std::clamp(cfg.simulate.camera_preflash, 0.0f, 0.25f);
    up.hdr_headroom    = std::max(cfg.simulate.hdr_headroom, 1.0f);
    up.hdr_range       = std::clamp(cfg.simulate.hdr_range, 0.0f, 1.0f);
    up.hdr_rolloff     = std::clamp(cfg.simulate.hdr_rolloff, 0.0f, 2.0f);
    for (int i = 0; i < 4; ++i) up.gate_rect[i] = cfg.simulate.gate_rect_px[i];
    up.gate_geom[0]    = cfg.simulate.gate_radius_px;
    up.gate_geom[1]    = std::max(cfg.simulate.gate_corner_px, 0.0f);
    up.gate_geom[2]    = cfg.simulate.scene_tone_key;
    up.gate_geom[3]    = std::max(cfg.simulate.gate_tooth_px, 0.0f);
    up.scene_creative[0] = std::clamp(cfg.simulate.scene_highlights, -1.0f, 1.0f);
    up.scene_creative[1] = std::clamp(cfg.simulate.scene_shadows, -1.0f, 1.0f);
    up.scene_creative[2] = std::clamp(cfg.simulate.scene_saturation_offset, -1.0f, 1.0f);
    up.scene_creative[3] = std::clamp(cfg.simulate.scene_vibrance, -1.0f, 1.0f);

    // Downsampled DIR (1/4-res or 1/2-res) is sampled via normalized UV in the fused fragment
    // shaders; the unfused DevelopFinalizeEmulsionU16 compute pass loads gDirBlurred at 1:1 pixel
    // coordinates, so downsampled DIR must only be enabled when the fused delivery path runs.
    const bool canUseDownsampledDir = !precise_fp32_ && (!applyMediumMtf || bakedMediumMtf) && use_fused_stream_;
    const bool useQuarterDir = canUseDownsampledDir && dirEnabled && (dirRad > 0) && is4KStream &&
                               (halo_stride_ == 4u) && !halo_ds_levels_.empty() && fuseTierBInExpose &&
                               (mtfRad <= 0 || useInlineMtf) && (dirSig >= 1.25f) &&
                               ((width_ & 3u) == 0u) && ((height_ & 3u) == 0u) &&
                               tex_halo_base_.valid() && tex_dir_qtr_a_.valid() && tex_dir_qtr_b_.valid();
    const bool useHalfDir = canUseDownsampledDir && !useQuarterDir && dirEnabled &&
                            (is4KStream || ((dirRad > 0) && (dirSig >= 1.5f))) &&
                            ((width_ & 1u) == 0u) && ((height_ & 1u) == 0u) &&
                            tex_mtf_half_.valid() && tex_dir_half_a_.valid() && tex_dir_half_b_.valid();
    const bool writeHalfInExpose = useHalfDir && !leakPass.active() && (mtfRad <= 0 || useInlineMtf);
    const bool writeHalfOutInExpose = writeHalfInExpose || fuseTierAInHalf;
    const GpuTextureHandle exposeHaloBaseTex = fuseTierBInExpose ? tex_halo_base_
        : (fuseTierAInHaloBase ? tex_scatter_a_src_ : tex_halo_a_);
    const GpuTextureHandle exposeHalfTex = writeHalfInExpose ? tex_mtf_half_
        : (fuseTierAInHalf ? tex_scatter_a_src_ : tex_halo_a_);

    // Camera planes through the exposure table. The packed target cannot stand in for tex_exp_ where
    // that is also a scratch surface, which is only when the emulsion MTF runs as passes of its own.
    const bool useBakedExpose = useYCbCr && useStreamExpose && tablesHoldColour && (mtfRad <= 0 || useInlineMtf) &&
        lumaDesc.width == width_ && lumaDesc.height == height_ &&
        pso_bake_exposure_.valid() && pso_expose_baked_.valid() &&
        tex_baked_exposure_.valid() && tex_exp_packed_.valid();
    const GpuTextureHandle expTex = useBakedExpose ? tex_exp_packed_ : tex_exp_;
    UpstreamExposeStreamYCbCrParamsGPU exposeBakeSrc{};
    ExposeBakeParamsGPU  exposeBake{};
    ExposeBakedParamsGPU exposeBaked{};
    uint64_t exposureKey = 0;

    if (useYCbCr) {
        UpstreamExposeStreamYCbCrParamsGPU eup{};
        eup.width           = width_;
        eup.height          = height_;
        eup.lut_grid_n      = expLutGridN;
        eup.scene_width     = width_;
        eup.scene_height    = height_;
        eup.exposure_gain   = expGain;
        eup.halo_stride     = fuseTierBInExpose ? halo_stride_ : (fuseTierAInHaloBase ? scatter_stride_a_ : 1u);
        eup.wb_r            = up.wb_r;
        eup.wb_g            = up.wb_g;
        eup.wb_b            = up.wb_b;
        eup.camera_preflash = up.camera_preflash;
        eup.hdr_headroom    = up.hdr_headroom;
        eup.hdr_range       = up.hdr_range;
        eup.hdr_rolloff     = up.hdr_rolloff;
        for (int i = 0; i < 4; ++i) {
            eup.gate_rect[i]      = up.gate_rect[i];
            eup.gate_geom[i]      = up.gate_geom[i];
            eup.scene_creative[i] = up.scene_creative[i];
        }
        eup.halo_base_w     = fuseTierBInExpose ? halo_base_w_ : scatter_a_w_;
        eup.halo_base_h     = fuseTierBInExpose ? halo_base_h_ : scatter_a_h_;
        eup.half_w          = writeHalfOutInExpose ? half_w_ : 0u;
        eup.half_h          = writeHalfOutInExpose ? half_h_ : 0u;
        fillExposeDomain(eup);
        eup.ycbcr_mode         = ycbcr->mode;
        eup.ycbcr_source_a  = ycbcr->source_a;
        eup.ycbcr_luma_w    = lumaDesc.width;
        eup.ycbcr_luma_h    = lumaDesc.height;
        eup.ycbcr_scale_chroma_gain[0] = ycbcr->scene_scale;
        eup.ycbcr_scale_chroma_gain[1] = ycbcr->chroma_offset_x;
        eup.ycbcr_scale_chroma_gain[2] = ycbcr->chroma_offset_y;
        eup.ycbcr_scale_chroma_gain[3] = ycbcr->input_gain;
        eup.ycbcr_mat_row0[0] = ycbcr->mat_to_rec2020[0]; eup.ycbcr_mat_row0[1] = ycbcr->mat_to_rec2020[1]; eup.ycbcr_mat_row0[2] = ycbcr->mat_to_rec2020[2];
        eup.ycbcr_mat_row1[0] = ycbcr->mat_to_rec2020[3]; eup.ycbcr_mat_row1[1] = ycbcr->mat_to_rec2020[4]; eup.ycbcr_mat_row1[2] = ycbcr->mat_to_rec2020[5];
        eup.ycbcr_mat_row2[0] = ycbcr->mat_to_rec2020[6]; eup.ycbcr_mat_row2[1] = ycbcr->mat_to_rec2020[7]; eup.ycbcr_mat_row2[2] = ycbcr->mat_to_rec2020[8];
        uploadExistingPod(dev, slot.ubo_expose, eup);
        if (useBakedExpose) {
            // First and last code values the planes can hold: x420 keeps ten bits at the top of sixteen.
            float lo[2] = {64.0f * 64.0f / 65535.0f, 64.0f * 64.0f / 65535.0f};
            float hi[2] = {960.0f * 64.0f / 65535.0f, 960.0f * 64.0f / 65535.0f};
            if (ycbcr->mode != 0u) {
                const bool fullRange = (ycbcr->source_a != 0u);
                lo[0] = (fullRange ? 0.0f : 16.0f) / 255.0f;
                hi[0] = (fullRange ? 255.0f : 240.0f) / 255.0f;
                lo[1] = (fullRange ? 0.5f : 16.0f) / 255.0f;
                hi[1] = (fullRange ? 255.5f : 240.0f) / 255.0f;
            }
            exposeBake.size[0] = kBakedLumaNodes;
            exposeBake.size[1] = exposeBake.size[2] = kBakedChromaNodes;
            exposeBake.range[0] = lo[0]; exposeBake.range[1] = hi[0];
            exposeBake.range[2] = lo[1]; exposeBake.range[3] = hi[1];

            exposeBaked.width       = width_;
            exposeBaked.height      = height_;
            exposeBaked.halo_stride = (eup.halo_stride > 1u) ? eup.halo_stride : 0u;
            exposeBaked.write_half  = writeHalfOutInExpose ? 1u : 0u;
            exposeBaked.inv_size[0] = 1.0f / static_cast<float>(width_);
            exposeBaked.inv_size[1] = 1.0f / static_cast<float>(height_);
            exposeBaked.inv_size[2] = ycbcr->chroma_offset_x;
            exposeBaked.inv_size[3] = ycbcr->chroma_offset_y;
            const uint32_t nodes[2] = {kBakedLumaNodes, kBakedChromaNodes};
            for (int i = 0; i < 2; ++i) {
                const float n = static_cast<float>(nodes[i]);
                const float scale = (n - 1.0f) / (n * (hi[i] - lo[i]));
                exposeBaked.code_to_table[2 * i]     = scale;
                exposeBaked.code_to_table[2 * i + 1] = 0.5f / n - lo[i] * scale;
            }
            for (int i = 0; i < 4; ++i) {
                exposeBaked.gate_rect[i] = eup.gate_rect[i];
                exposeBaked.gate_geom[i] = eup.gate_geom[i];
            }

            // Only what a pixel's own code value goes through belongs in the table's key.
            exposeBakeSrc = eup;
            exposeBakeSrc.halo_stride = 1u;
            exposeBakeSrc.half_w = exposeBakeSrc.half_h = 0u;
            exposeBakeSrc.halo_base_w = exposeBakeSrc.halo_base_h = 0u;
            for (int i = 0; i < 4; ++i) exposeBakeSrc.gate_rect[i] = 0.0f;
            exposeBakeSrc.gate_geom[0] = -1.0f;
            exposeBakeSrc.gate_geom[1] = 0.0f;
            exposeBakeSrc.gate_geom[3] = 0.0f;
            exposeBakeSrc.ycbcr_scale_chroma_gain[1] = 0.0f;
            exposeBakeSrc.ycbcr_scale_chroma_gain[2] = 0.0f;
            exposureKey = std::max<uint64_t>(fnv1a(&exposeBakeSrc, sizeof(exposeBakeSrc),
                                                   hashPod(lut_exposure_f16_.id, 0xBA4EDE0ull)), 1u);
        }
    } else if (useStreamExpose) {
        UpstreamExposeStreamParamsGPU eup{};
        eup.width           = width_;
        eup.height          = height_;
        eup.lut_grid_n      = expLutGridN;
        eup.scene_width     = width_;
        eup.scene_height    = height_;
        eup.exposure_gain   = expGain;
        eup.halo_stride     = fuseTierBInExpose ? halo_stride_ : (fuseTierAInHaloBase ? scatter_stride_a_ : 1u);
        eup.wb_r            = up.wb_r;
        eup.wb_g            = up.wb_g;
        eup.wb_b            = up.wb_b;
        eup.camera_preflash = up.camera_preflash;
        eup.hdr_headroom    = up.hdr_headroom;
        eup.hdr_range       = up.hdr_range;
        eup.hdr_rolloff     = up.hdr_rolloff;
        for (int i = 0; i < 4; ++i) {
            eup.gate_rect[i]      = up.gate_rect[i];
            eup.gate_geom[i]      = up.gate_geom[i];
            eup.scene_creative[i] = up.scene_creative[i];
        }
        eup.halo_base_w     = fuseTierBInExpose ? halo_base_w_ : scatter_a_w_;
        eup.halo_base_h     = fuseTierBInExpose ? halo_base_h_ : scatter_a_h_;
        eup.half_w          = writeHalfOutInExpose ? half_w_ : 0u;
        eup.half_h          = writeHalfOutInExpose ? half_h_ : 0u;
        fillExposeDomain(eup);
        uploadExistingPod(dev, slot.ubo_expose, eup);
    } else {
        uploadExistingPod(dev, slot.ubo_expose, up);
    }

    UpstreamExposeParamsGPU hup{};
    if (needSeparateTierAExp) {
        hup.width           = scatter_a_w_;
        hup.height          = scatter_a_h_;
        hup.lut_grid_n      = expLutGridN;
        fillExposeDomain(hup);
        hup.scene_width     = width_;
        hup.scene_height    = height_;
        hup.exposure_gain   = expGain;
        hup.sample_stride   = scatter_stride_a_;
        hup.wb_r            = cfg.simulate.wb_gains[0];
        hup.wb_g            = cfg.simulate.wb_gains[1];
        hup.wb_b            = cfg.simulate.wb_gains[2];
        hup.camera_preflash = up.camera_preflash;
        hup.hdr_headroom    = up.hdr_headroom;
        hup.hdr_range       = up.hdr_range;
        hup.hdr_rolloff     = up.hdr_rolloff;
        for (int i = 0; i < 4; ++i) hup.gate_rect[i] = up.gate_rect[i];
        hup.gate_geom[0]    = up.gate_geom[0];
        hup.gate_geom[1]    = up.gate_geom[1];
        hup.gate_geom[2]    = up.gate_geom[2];
        hup.gate_geom[3]    = up.gate_geom[3];
        for (int i = 0; i < 4; ++i) hup.scene_creative[i] = up.scene_creative[i];
        uploadExistingPod(dev, slot.ubo_halo_expose, hup);
    }

    const bool useFastMtf2D = !precise_fp32_ && !useInlineMtf && (mtfRad >= 1 && mtfRad <= 6 && (!mtf.two_scale || mtf.secondary_radius <= std::min(mtfRad, 2)));
    if (mtfRad > 0 && !useInlineMtf && useFastMtf2D) {
        StreamMtf2DParamsGPU mp2d = buildStreamMtf2DParams(width_, height_, half_w_, half_h_, mtf, useHalfDir);
        uploadExistingPod(dev, slot.ubo_mtf_h, mp2d);
    } else if (mtfRad > 0 && !useInlineMtf) {
        uploadExistingPod(dev, slot.ubo_mtf_h, BlurParamsGPU{width_, height_, 1, 0, {mtf.primary_px[0], mtf.primary_px[1], mtf.primary_px[2], 0.0f}, mtfRad, 0, 0, 0});
        uploadExistingPod(dev, slot.ubo_mtf_v, BlurParamsGPU{width_, height_, 0, 1, {mtf.primary_px[0], mtf.primary_px[1], mtf.primary_px[2], 0.0f}, mtfRad, 0, 0, 0});
        if (mtf.two_scale) {
            BlurMixParamsGPU mixP{};
            mixP.width = width_; mixP.height = height_;
            if (mtf.secondary_radius > 0) {
                uploadExistingPod(dev, slot.ubo_mtf_h2, BlurParamsGPU{width_, height_, 1, 0, {mtf.secondary_px[0], mtf.secondary_px[1], mtf.secondary_px[2], 0.0f}, mtf.secondary_radius, 0, 0, 0});
                mixP.radius = mtf.secondary_radius;
                for (int c = 0; c < 3; ++c) { mixP.sigma_px[c] = mtf.secondary_px[c]; mixP.mix[c] = 1.0f - mtf.share[c]; }
            } else {
                mixP.radius = mtfRad;
                for (int c = 0; c < 3; ++c) { mixP.sigma_px[c] = mtf.primary_px[c]; mixP.mix[c] = mtf.share[c]; }
            }
            uploadExistingPod(dev, slot.ubo_mtf_mix, mixP);
        }
    }

    const bool fuseTnInCombine = useStreamScatter && scatter.active_turb_near && (sBlurs.bh_tn.radius <= 4);
    // Tapped blurs: all of them at 4K. Below that only the wide ones, where two texels a tap is
    // as good as exact, or every one where threadgroup memory is slow.
    const bool frameIs4K   = (std::max(width_, height_) >= 2560u && std::min(width_, height_) >= 1440u);
    const bool tapsReady   = useStreamScatter && pso_blur_taps_.valid();
    const bool useTapBlurs = tapsReady && frameIs4K;
    const int  exactReach  = slowGroupMemory ? 0 : 12;
    const bool tapWideTurb = useTapBlurs || (tapsReady && sBlurs.bh_tw.radius > exactReach);
    const bool tapNearHalo = useTapBlurs || (tapsReady && sBlurs.bh_hn.radius > exactReach);
    const bool tapBaseHalo = useTapBlurs || (tapsReady && sBlurs.bh_hb.radius > exactReach);
    const bool useBlur2DTW = !tapWideTurb && useStreamScatter && scatter.active_turb_wide && (sBlurs.bh_tw.radius >= 1 && sBlurs.bh_tw.radius <= 6);
    const bool useBlur2DHN = !tapNearHalo && !nearHaloOnTierC && useStreamScatter && scatter.active_halo_near && (sBlurs.bh_hn.radius >= 1 && sBlurs.bh_hn.radius <= 6);
    const bool useBlur2DHB = !tapBaseHalo && useStreamScatter && scatter.active_halo_base && (sBlurs.bh_hb.radius >= 1 && sBlurs.bh_hb.radius <= 6);

    if (scatter.active_turb_near && sBlurs.bh_tn.radius > 0 && !fuseTnInCombine) {
        uploadExistingPod(dev, slot.ubo_scatter_tn_h, sBlurs.bh_tn);
        uploadExistingPod(dev, slot.ubo_scatter_tn_v, sBlurs.bv_tn);
    }
    if (scatter.active_turb_wide && sBlurs.bh_tw.radius > 0) {
        if (useBlur2DTW) {
            uploadExistingPod(dev, slot.ubo_scatter_tw_h,
                              buildStreamBlur2DParams(halo_base_w_, halo_base_h_, sBlurs.bh_tw.sigma_px, sBlurs.bh_tw.radius));
        } else {
            uploadExistingPod(dev, slot.ubo_scatter_tw_h, sBlurs.bh_tw);
            uploadExistingPod(dev, slot.ubo_scatter_tw_v, sBlurs.bv_tw);
        }
    }
    if (scatter.active_halo_near && sBlurs.bh_hn.radius > 0) {
        if (useBlur2DHN) {
            uploadExistingPod(dev, slot.ubo_scatter_hn_h,
                              buildStreamBlur2DParams(halo_base_w_, halo_base_h_, sBlurs.bh_hn.sigma_px, sBlurs.bh_hn.radius));
        } else {
            uploadExistingPod(dev, slot.ubo_scatter_hn_h, sBlurs.bh_hn);
            uploadExistingPod(dev, slot.ubo_scatter_hn_v, sBlurs.bv_hn);
        }
    }
    if (scatter.active_halo_base && sBlurs.bh_hb.radius > 0) {
        if (useBlur2DHB) {
            uploadExistingPod(dev, slot.ubo_halo_h,
                              buildStreamBlur2DParams(halo_w_, halo_h_, sBlurs.bh_hb.sigma_px, sBlurs.bh_hb.radius));
        } else {
            uploadExistingPod(dev, slot.ubo_halo_h, sBlurs.bh_hb);
            uploadExistingPod(dev, slot.ubo_halo_v, sBlurs.bv_hb);
        }
    }

    // A base halo this wide leaves nothing a 240-pixel frame cannot hold.
    const bool haloOnTierD = useTapBlurs && tex_scatter_d_b_.valid() && scatter.active_halo_base && sBlurs.bh_hb.radius > 20;
    const bool useSpecHalo = scatter.halo.use_spectral_halo_lut &&
        (scatter.active_halo_near || scatter.active_halo_base) &&
        lut_halo_exposure_.valid() && tex_halo_spec_b_.valid() &&
        (!useYCbCr || lut_halo_exposure_f16_.valid());
    const bool useHaloRing = scatter.active_halo_near && scatter.halo.ring_active &&
        !nearHaloOnTierC && pso_halation_ring_.valid() && tex_halo_ring_b_.valid();
    const GpuTextureHandle tierASrcHandle = (scatter_stride_a_ == 1u) ? tex_exp_
        : ((fuseTierAInHalf && writeHalfInExpose) ? tex_mtf_half_ : tex_scatter_a_src_);
    const GpuTextureHandle tierBSrcHandle     = scatter_has_b_ds_ ? tex_halo_base_ : tierASrcHandle;
    const GpuTextureHandle haloTierBSrcHandle = useSpecHalo ? tex_halo_spec_b_ : tierBSrcHandle;
    const GpuTextureHandle tierBTmpHandle     = scatter_has_b_ds_ ? tex_scatter_b_tmp_ : tex_scatter_a_tmp_;
    const GpuTextureHandle tierCSrcHandle     = halo_ds_levels_.empty() ? haloTierBSrcHandle : tex_halo_a_;
    const GpuTextureHandle hbFinalTex = (scatter.active_halo_base && sBlurs.bh_hb.radius > 0)
        ? (haloOnTierD ? tex_scatter_d_a_ : useBlur2DHB ? tex_halo_b_ : tex_halo_a_) : tierCSrcHandle;
    const GpuTextureHandle twFinalTex = (scatter.active_turb_wide && sBlurs.bh_tw.radius > 0) ? tex_scatter_b_tw_ : tierBSrcHandle;
    const GpuTextureHandle hnFinalTex = nearHaloOnTierC ? tex_scatter_c_hn_
        : (useHaloRing ? tex_halo_ring_b_
            : ((scatter.active_halo_near && sBlurs.bh_hn.radius > 0) ? tex_scatter_b_hn_ : haloTierBSrcHandle));
    const GpuTextureHandle tnFinalTex = (scatter.active_turb_near && sBlurs.bh_tn.radius > 0 && !fuseTnInCombine)
        ? tex_scatter_a_tn_ : tierASrcHandle;

    uint32_t scatterOutW = halo_w_;
    uint32_t scatterOutH = halo_h_;
    bool needScatterCombine = false;
    GpuTextureHandle haloFinalHandle = hbFinalTex;
    if (scatter.active_turb_near || wideMtfSplit.active) {
        scatterOutW = scatter_a_w_;
        scatterOutH = scatter_a_h_;
        needScatterCombine = true;
        haloFinalHandle = tex_scatter_a_tmp_;
    } else if (scatter.active_turb_wide || scatter.active_halo_near) {
        scatterOutW = halo_base_w_;
        scatterOutH = halo_base_h_;
        needScatterCombine = true;
        haloFinalHandle = tierBTmpHandle;
    } else if (scatter.active_halo_base && scatter.halo.has_return_matrix) {
        scatterOutW = halo_w_;
        scatterOutH = halo_h_;
        needScatterCombine = true;
        haloFinalHandle = (hbFinalTex == tex_halo_b_) ? tex_halo_a_ : tex_halo_b_;
    }

    // The columns of the near blur and the sum, with DIR's quarter-size pre-pass in the same dispatch where that applies.
    const bool useScatterTaps = needScatterCombine && fuseTnInCombine && !wideMtfSplit.active &&
        pso_scatter_taps_.valid() && tapsReady && tex_baked_release_.valid();
    StreamScatterTapsParamsGPU scatterTaps{};
    StreamTapBlurParamsGPU nearBlur{};

    float directW[4] = {scatter.direct_weights_rgb[0], scatter.direct_weights_rgb[1], scatter.direct_weights_rgb[2], 0.0f};
    float haloW[4]   = {scatter.scatter_weights_rgb[0], scatter.scatter_weights_rgb[1], scatter.scatter_weights_rgb[2], 0.0f};
    if (needScatterCombine) {
        if (useStreamScatter) {
            const StreamScatterCombineParamsGPU scP = buildStreamScatterCombineParams(
                scatter, scatterOutW, scatterOutH,
                fuseTnInCombine, sBlurs.bh_tn.sigma_px, sBlurs.bh_tn.radius,
                wideMtfSplit.active ? &wideMtfSplit : nullptr,
                directW, haloW);
            uploadExistingPod(dev, slot.ubo_scatter_combine, scP);
            if (useScatterTaps) {
                nearBlur = buildStreamTapBlurParams(scatter_a_w_, scatter_a_h_, false, sBlurs.bh_tn.sigma_px, sBlurs.bh_tn.radius, 2);
                scatterTaps.out_width  = scatterOutW;
                scatterTaps.out_height = scatterOutH;
                scatterTaps.flags      = scP.flags & 31u;
                std::copy_n(nearBlur.centre, 4, scatterTaps.tn_centre);
                std::copy_n(nearBlur.taps[0], 4, scatterTaps.tn_inner);
                std::copy_n(nearBlur.taps[1], 4, scatterTaps.tn_outer);
                for (int c = 0; c < 3; ++c) {
                    scatterTaps.w_turb_near[c] = scP.w_turb_near[c];
                    scatterTaps.w_turb_wide[c] = scP.w_turb_wide[c];
                    scatterTaps.w_halo_near[c] = scP.w_halo_near[c];
                    scatterTaps.w_halo_base[c] = scP.w_halo_base[c];
                    scatterTaps.ret_row0[c]    = scP.ret_row0[c];
                    scatterTaps.ret_row1[c]    = scP.ret_row1[c];
                    scatterTaps.ret_row2[c]    = scP.ret_row2[c];
                }
            }
        } else {
            const ScatterCombineParamsGPU scP = buildScatterCombineParams(
                scatter, scatterOutW, scatterOutH,
                scatter_a_w_, scatter_a_h_,
                halo_base_w_, halo_base_h_,
                halo_base_w_, halo_base_h_,
                halo_w_, halo_h_);
            uploadExistingPod(dev, slot.ubo_scatter_combine, scP);
        }
    }

    // Refresh physical micro-emulsion pitch atlas lazily only when size/softness/gate/mottle/bleach changes.
    // Steady-state playback executes 0 allocations and 0 atlas rebuilds!
    const bool grainActive = develops && cfg.simulate.enable_grain && grainEff.rms_base > 0.0f;
    if (grainActive) {
        uint64_t gKey = 14695981039346656037ull;
        const bool bleachSilver = (stock_.material && stock_.material->layout == DensityLayout::ColorCMY_Silver
                                   && cfg.simulate.bleach_bypass > 1e-4f);
        gKey = hashPod(width_, gKey);
        gKey = hashPod(height_, gKey);
        gKey = hashPod(gateW, gKey);
        gKey = hashPod(gateH, gKey);
        gKey = hashPod(std::clamp(cfg.simulate.grain_size_scale, 0.25f, 8.0f), gKey);
        gKey = hashPod(std::clamp(cfg.simulate.grain_softness, 0.0f, 3.0f), gKey);
        gKey = hashPod(cfg.simulate.grain_mottle_share_override, gKey);
        gKey = hashPod(cfg.simulate.grain_mottle_ratio_override, gKey);
        gKey = hashPod(bleachSilver, gKey);
        const bool atlasAlive = prepared_grain_atlas_ && prepared_grain_atlas_->valid()
            && ctx_.runtime().grainEngine().isPitchAlive(prepared_grain_atlas_->atlas_tex);
        if (gKey != prepared_grain_key_ || !atlasAlive) {
            pin_grain_atlas_ = {};
            prepared_grain_atlas_ = ctx_.runtime().prepareEmulsionPitchAtlas(stock_, cfg.simulate, width_, height_);
            if (prepared_grain_atlas_ && prepared_grain_atlas_->valid()) {
                pin_grain_atlas_    = grain::EmulsionGrainEngine::ScopedPitchPin(
                    ctx_.runtime().grainEngine(), prepared_grain_atlas_->atlas_tex);
                prepared_grain_key_ = gKey;
            } else {
                prepared_grain_key_ = 0ull;
            }
        }
    }
    const bool preparedAlive = prepared_grain_atlas_.has_value() && prepared_grain_atlas_->valid()
        && ctx_.runtime().grainEngine().isPitchAlive(prepared_grain_atlas_->atlas_tex);
    const bool applyGrain = grainActive && preparedAlive;
    std::optional<grain::PitchGrainAtlas> dummyAtlas;
    const grain::PitchGrainAtlas* boundAtlas = preparedAlive
        ? &(*prepared_grain_atlas_)
        : nullptr;
    if (!boundAtlas) {
        dummyAtlas = ctx_.runtime().dummyEmulsionPitchAtlas();
        if (!dummyAtlas || !dummyAtlas->valid()) {
            res.error = "failed to allocate dummy emulsion grain bindings";
            return res;
        }
        boundAtlas = &(*dummyAtlas);
    }

    const bool isPrintToneMedium =
        (prepared_medium_ == SessionMediumKind::TransmissionPrint ||
         prepared_medium_ == SessionMediumKind::ReflectionPaperColor ||
         (prepared_medium_ == SessionMediumKind::DigitalOutput && prepared_digital_lab_tone_));
    const bool wantsPrintTone = prints && isPrintToneMedium &&
        (cfg.print_tone.mode != PrintToneMode::Off) && stream_paper_cal_.valid;
    const bool isFixedPrintTone = wantsPrintTone && (cfg.print_tone.mode == PrintToneMode::Fixed);
    const bool wantsLivePrintMeter = wantsPrintTone && !isFixedPrintTone &&
        !(cfg.print_tone.use_supplied_state && cfg.print_tone.supplied_state.valid);
    const bool effectiveApplyEmaAuto = prints && cfg.apply_ema_auto_exposure && !wantsPrintTone;

    const bool wantsDigitalAutoLevels =
        prints && !wantsPrintTone &&
        (prepared_medium_ == SessionMediumKind::DigitalOutput &&
         cfg.digital_output.style == DigitalReferenceStyle::AutoLevels &&
         !cfg.digital_output.has_external_auto_shift);
    const bool wantsAutoMeter = effectiveApplyEmaAuto || wantsDigitalAutoLevels;
    const bool singleFrameMeter = wantsAutoMeter && !cfg.enable_temporal_stats;
    const bool asyncExternal = (external_mtl_cmd_buf != nullptr);
    void* extQueue = ofx_io ? ofx_io->external_mtl_queue : nullptr;
    const bool waitGpu = asyncExternal ? false : (ofx_io ? ofx_io->wait_for_completion : true);
    const bool useStats = wantsAutoMeter || (prints && cfg.enable_temporal_stats && waitGpu);
    const bool needStatsUbo = cfg.enable_temporal_stats || wantsAutoMeter;
    const bool useFusedDeliver = !precise_fp32_ && !still_quality_ && (!applyMediumMtf || bakedMediumMtf) && (use_fused_stream_ || (!useStats && !wantsLivePrintMeter));

    const uint32_t dirW = useQuarterDir ? qtr_w_ : (useHalfDir ? half_w_ : width_);
    const uint32_t dirH = useQuarterDir ? qtr_h_ : (useHalfDir ? half_h_ : height_);
    const float effDirSig = useQuarterDir
        ? (std::sqrt(std::max(dirSig * dirSig - 1.25f, 0.04f)) * 0.25f)
        : (useHalfDir ? (std::sqrt(std::max(dirSig * dirSig - 0.25f, 0.01f)) * 0.5f) : dirSig);
    const int effDirRad = (dirRad > 0) ? clampCeilToInt(3.0f * effDirSig, 1, 48) : 0;
    // A diffusion this wide holds nothing an eighth-size frame cannot.
    const bool dirOnEighth = useQuarterDir && useTapBlurs && tex_dir_eighth_b_.valid() && effDirSig >= 4.0f;
    const bool useLinearDirBlur = !precise_fp32_ && (effDirRad > 0 && effDirRad <= 32);

    const bool hasDonors = dirEnabled && dirEff.donor_count > 0u && lut_donor_exposure_.valid() && tex_donor_exp_.valid();
    UpstreamExposeParamsGPU dup{};
    if (hasDonors) {
        const uint32_t donorLutGridN = std::max(dev.textureDesc(lut_donor_exposure_).width, 2u);
        if (useYCbCr) {
            UpstreamExposeStreamYCbCrParamsGPU deup{};
            deup.width           = dirW;
            deup.height          = dirH;
            deup.lut_grid_n      = donorLutGridN;
            deup.scene_width     = dirW;
            deup.scene_height    = dirH;
            deup.exposure_gain   = expGain;
            deup.halo_stride     = 1u;
            deup.wb_r            = up.wb_r;
            deup.wb_g            = up.wb_g;
            deup.wb_b            = up.wb_b;
            deup.camera_preflash = up.camera_preflash;
            deup.hdr_headroom    = up.hdr_headroom;
            deup.hdr_range       = up.hdr_range;
            deup.hdr_rolloff     = up.hdr_rolloff;
            const float sx = static_cast<float>(dirW) / static_cast<float>(std::max(width_, 1u));
            const float sy = static_cast<float>(dirH) / static_cast<float>(std::max(height_, 1u));
            deup.gate_rect[0]    = up.gate_rect[0] * sx;
            deup.gate_rect[1]    = up.gate_rect[1] * sy;
            deup.gate_rect[2]    = up.gate_rect[2] * sx;
            deup.gate_rect[3]    = up.gate_rect[3] * sy;
            deup.gate_geom[0]    = (up.gate_geom[0] >= 0.0f) ? (up.gate_geom[0] * sx) : up.gate_geom[0];
            deup.gate_geom[1]    = up.gate_geom[1] * sx;
            deup.gate_geom[2]    = up.gate_geom[2];
            deup.gate_geom[3]    = up.gate_geom[3] * sx;
            for (int i = 0; i < 4; ++i) {
                deup.scene_creative[i] = up.scene_creative[i];
            }
            deup.halo_base_w     = halo_base_w_;
            deup.halo_base_h     = halo_base_h_;
            deup.half_w          = 0u;
            deup.half_h          = 0u;
            deup.ycbcr_mode      = ycbcr->mode;
            deup.ycbcr_source_a  = ycbcr->source_a;
            deup.ycbcr_luma_w    = lumaDesc.width;
            deup.ycbcr_luma_h    = lumaDesc.height;
            deup.ycbcr_scale_chroma_gain[0] = ycbcr->scene_scale;
            deup.ycbcr_scale_chroma_gain[1] = ycbcr->chroma_offset_x;
            deup.ycbcr_scale_chroma_gain[2] = ycbcr->chroma_offset_y;
            deup.ycbcr_scale_chroma_gain[3] = ycbcr->input_gain;
            deup.ycbcr_mat_row0[0] = ycbcr->mat_to_rec2020[0]; deup.ycbcr_mat_row0[1] = ycbcr->mat_to_rec2020[1]; deup.ycbcr_mat_row0[2] = ycbcr->mat_to_rec2020[2];
            deup.ycbcr_mat_row1[0] = ycbcr->mat_to_rec2020[3]; deup.ycbcr_mat_row1[1] = ycbcr->mat_to_rec2020[4]; deup.ycbcr_mat_row1[2] = ycbcr->mat_to_rec2020[5];
            deup.ycbcr_mat_row2[0] = ycbcr->mat_to_rec2020[6]; deup.ycbcr_mat_row2[1] = ycbcr->mat_to_rec2020[7]; deup.ycbcr_mat_row2[2] = ycbcr->mat_to_rec2020[8];
            fillExposeDomain(deup);
            uploadExistingPod(dev, slot.ubo_donor_expose, deup);
        } else {
            dup = up;
            dup.width         = dirW;
            dup.height        = dirH;
            dup.lut_grid_n    = donorLutGridN;
            dup.sample_stride = useQuarterDir ? halo_stride_ : (useHalfDir ? 2u : 1u);
            uploadExistingPod(dev, slot.ubo_donor_expose, dup);
        }
    }

    bool useBakedPreDir = false;
    bool fusePreDir = false;
    DevelopPreDirParamsGPU flatPreDir{};
    DevelopFinalizeEmulsionU16ParamsGPU  flatColor{};
    DevelopFinalizeEmulsionMonoParamsGPU flatMono{};
    BakeReleaseParamsGPU bakeRelease{};
    PreDirBakedParamsGPU preDirBaked{};
    if (dirEnabled) {
        updateNeutralInhibIfNeeded(dirEff, true);
        float dmaxInv[4] = {
            1.0f / std::max(stock_.hd_curves[0].dMax(), 1e-6f),
            1.0f / std::max(stock_.hd_curves[1].dMax(), 1e-6f),
            1.0f / std::max(stock_.hd_curves[2].dMax(), 1e-6f),
            0.0f
        };
        float dirKappa[4] = {stock_.dir_release_kappa[0], stock_.dir_release_kappa[1], stock_.dir_release_kappa[2], 0.0f};
        float dirGamma[4] = {stock_.dir_release_gamma[0], stock_.dir_release_gamma[1], stock_.dir_release_gamma[2], 0.0f};

        DevelopPreDirParamsGPU pdp{};
        pdp.width        = dirW;
        pdp.height       = dirH;
        pdp.full_width   = dirW;
        pdp.full_height  = dirH;
        pdp.halo_width   = scatterOutW;
        pdp.halo_height  = scatterOutH;
        pdp.curve_n      = 256u;
        pdp.polarity     = (stock_.material->polarity == FilmPolarity::Positive) ? 1u : 0u;
        pdp.logh_min     = film_lh_min_;
        pdp.logh_max     = film_lh_max_;
        std::memcpy(pdp.halo_weights,   haloW,           sizeof(haloW));
        std::memcpy(pdp.direct_weights, directW,         sizeof(directW));
        std::memcpy(pdp.dmax_inv,       dmaxInv,         sizeof(dmaxInv));
        std::memcpy(pdp.dir_kappa,    dirKappa,        sizeof(dirKappa));
        std::memcpy(pdp.dir_gamma,    dirGamma,        sizeof(dirGamma));
        std::memcpy(pdp.dir_row0,     dirEff.row0,     sizeof(pdp.dir_row0));
        std::memcpy(pdp.dir_row1,     dirEff.row1,     sizeof(pdp.dir_row1));
        std::memcpy(pdp.dir_row2,     dirEff.row2,     sizeof(pdp.dir_row2));
        std::memcpy(pdp.donor_w0,     dirEff.donor_w0, sizeof(pdp.donor_w0));
        std::memcpy(pdp.donor_w1,     dirEff.donor_w1, sizeof(pdp.donor_w1));
        std::memcpy(pdp.donor_w2,     dirEff.donor_w2, sizeof(pdp.donor_w2));
        pdp.donor_count  = hasDonors ? dirEff.donor_count : 0u;
        uploadExistingPod(dev, slot.ubo_pre_dir, pdp);
        flatPreDir = pdp;
        flatPreDir.halo_width  = dirW;
        flatPreDir.halo_height = dirH;
        std::fill(std::begin(flatPreDir.halo_weights), std::end(flatPreDir.halo_weights), 0.0f);
        std::fill(std::begin(flatPreDir.direct_weights), std::end(flatPreDir.direct_weights), 1.0f);

        useBakedPreDir = !hasDonors && pso_bake_release_.valid() && pso_pre_dir_baked_.valid() && tex_baked_release_.valid();
        bakeRelease.width    = kBakedCurveWidth;
        bakeRelease.polarity = pdp.polarity;
        bakeRelease.logh_min = film_lh_min_;
        for (int c = 0; c < 3; ++c) {
            bakeRelease.dmax_inv[c]  = dmaxInv[c];
            bakeRelease.dir_kappa[c] = dirKappa[c];
            bakeRelease.dir_gamma[c] = dirGamma[c];
            preDirBaked.halo_weights[c]   = std::max(haloW[c], 0.0f);
            preDirBaked.direct_weights[c] = std::max(directW[c], 0.0f);
            preDirBaked.dir_row0[c] = pdp.dir_row0[c];
            preDirBaked.dir_row1[c] = pdp.dir_row1[c];
            preDirBaked.dir_row2[c] = pdp.dir_row2[c];
        }
        bakeRelease.dmax_inv[3] = film_lh_max_;
        preDirBaked.width  = dirW;
        preDirBaked.height = dirH;
        const float cw = static_cast<float>(kBakedCurveWidth);
        const float perLog10 = (cw - 1.0f) / (cw * std::max(film_lh_max_ - film_lh_min_, 1e-6f));
        preDirBaked.curve_scale = 0.3010299957f * perLog10;
        preDirBaked.curve_bias  = 0.5f / cw - film_lh_min_ * perLog10;

        fusePreDir = useBakedPreDir && useScatterTaps && useQuarterDir && scatterOutW == dirW * 2u && scatterOutH == dirH * 2u;
        if (fusePreDir) {
            scatterTaps.flags |= 32u;
            for (int c = 0; c < 3; ++c) {
                scatterTaps.halo_weights[c]   = preDirBaked.halo_weights[c];
                scatterTaps.direct_weights[c] = preDirBaked.direct_weights[c];
                scatterTaps.dir_row0[c]       = preDirBaked.dir_row0[c];
                scatterTaps.dir_row1[c]       = preDirBaked.dir_row1[c];
                scatterTaps.dir_row2[c]       = preDirBaked.dir_row2[c];
            }
            scatterTaps.halo_weights[3] = preDirBaked.curve_scale;
            scatterTaps.dir_row0[3]     = preDirBaked.curve_bias;
        }

        if (effDirRad > 0) {
            if (useLinearDirBlur) {
                uploadExistingPod(dev, slot.ubo_dir_h, buildStreamLinearBlurParams(dirW, dirH, 1, 0, effDirSig, effDirRad));
                uploadExistingPod(dev, slot.ubo_dir_v, buildStreamLinearBlurParams(dirW, dirH, 0, 1, effDirSig, effDirRad));
            } else {
                uploadExistingPod(dev, slot.ubo_dir_h, BlurParamsGPU{dirW, dirH, 1, 0, {effDirSig, effDirSig, effDirSig, 0.0f}, effDirRad, 0, 0, 0});
                uploadExistingPod(dev, slot.ubo_dir_v, BlurParamsGPU{dirW, dirH, 0, 1, {effDirSig, effDirSig, effDirSig, 0.0f}, effDirRad, 0, 0, 0});
            }
        }
    }

    // The quarter-size metering develop reads these parameters whenever the stream meters on it,
    // and that includes frames whose full-size develop is unfused (output-medium MTF on).
    // Binding the 4K exposure to one more compute pass costs an A-series GPU about a millisecond, whatever
    // the pass reads of it. The half-size exposure holds the same 2x2 means.
    const bool meterOnTierA = use_fused_stream_ && useTapBlurs && scatter_stride_a_ == 2u && needTierA && meter_w_ * 4u == scatter_a_w_ && meter_h_ * 4u == scatter_a_h_;
    const bool needMeterDev = use_fused_stream_ && (useStats || wantsLivePrintMeter);
    StreamDevelopParamsGPU sdp{};
    if (useFusedDeliver || needMeterDev) {
        sdp.out_width    = width_;
        sdp.out_height   = height_;
        sdp.curve_n      = 256u;
        sdp.has_dir      = dirEnabled ? 1u : 0u;
        sdp.logh_min     = film_lh_min_;
        sdp.logh_max     = film_lh_max_;
        sdp.bleach_bypass = (!is_mono_ && stock_.material->layout == DensityLayout::ColorCMY_Silver)
            ? std::clamp(cfg.simulate.bleach_bypass, 0.0f, 1.0f) : 0.0f;
        sdp.frame_seed   = effSeed;
        if (is_mono_) {
            sdp.halo_weights[0]   = haloW[0];
            sdp.direct_weights[0] = directW[0];
        } else {
            std::memcpy(sdp.halo_weights,   haloW,   sizeof(haloW));
            std::memcpy(sdp.direct_weights, directW, sizeof(directW));
        }
        for (int i = 0; i < 4; ++i) sdp.carrier_rect[i] = cfg.simulate.carrier_rect_px[i];
        sdp.carrier_geom[0] = std::max(cfg.simulate.carrier_corner_px, 0.0f);
        sdp.carrier_geom[1] = cfg.simulate.carrier_shadow_radius_px;
        sdp.carrier_geom[2] = std::max(cfg.simulate.carrier_filing_depth_px, 0.0f);
        sdp.carrier_geom[3] = std::max(cfg.simulate.carrier_filing_cell_px, 1.0f);
        if (is_mono_) {
            sdp.grain.d_max_and_scale[0]        = boundAtlas->d_max[0];
            sdp.grain.d_max_and_scale[1]        = boundAtlas->d_max[0];
            sdp.grain.d_max_and_scale[2]        = boundAtlas->d_max[0];
            sdp.grain.d_max_and_scale[3]        = applyGrain ? std::clamp(cfg.simulate.grain_scale, 0.0f, 3.0f) : 0.0f;
            sdp.grain.geom[0]                   = pxPerMMX;
            sdp.grain.geom[1]                   = pxPerMMY;
            sdp.grain.geom[2]                   = std::clamp(cfg.simulate.grain_size_scale, 0.25f, 8.0f);
            sdp.grain.geom[3]                   = 0.0f;
            sdp.grain.layer_scale_and_coarse[0] = 1.0f;
            sdp.grain.layer_scale_and_coarse[1] = 1.0f;
            sdp.grain.layer_scale_and_coarse[2] = 1.0f;
            sdp.grain.layer_scale_and_coarse[3] = boundAtlas->coarse_footprint_scale;
            sdp.grain.flags[0]                  = applyGrain ? 1u : 0u;
            sdp.grain.flags[1]                  = boundAtlas->isotropic_rot ? 1u : 0u;
            sdp.grain.flags[2]                  = effSeed;
            sdp.grain.flags[3]                  = 0u;
        } else {
            sdp.grain.d_max_and_scale[0]        = boundAtlas->d_max[0];
            sdp.grain.d_max_and_scale[1]        = boundAtlas->d_max[1];
            sdp.grain.d_max_and_scale[2]        = boundAtlas->d_max[2];
            sdp.grain.d_max_and_scale[3]        = applyGrain ? std::clamp(cfg.simulate.grain_scale, 0.0f, 3.0f) : 0.0f;
            sdp.grain.geom[0]                   = pxPerMMX;
            sdp.grain.geom[1]                   = pxPerMMY;
            sdp.grain.geom[2]                   = std::clamp(cfg.simulate.grain_size_scale, 0.25f, 8.0f);
            sdp.grain.geom[3]                   = grainEff.luma_corr_share;
            sdp.grain.layer_scale_and_coarse[0] = std::clamp(cfg.simulate.grain_layer_weights_scale[0], 0.0f, 3.0f);
            sdp.grain.layer_scale_and_coarse[1] = std::clamp(cfg.simulate.grain_layer_weights_scale[1], 0.0f, 3.0f);
            sdp.grain.layer_scale_and_coarse[2] = std::clamp(cfg.simulate.grain_layer_weights_scale[2], 0.0f, 3.0f);
            sdp.grain.layer_scale_and_coarse[3] = boundAtlas->coarse_footprint_scale;
            sdp.grain.flags[0]                  = applyGrain ? 1u : 0u;
            sdp.grain.flags[1]                  = boundAtlas->isotropic_rot ? 1u : 0u;
            sdp.grain.flags[2]                  = effSeed;
            sdp.grain.flags[3]                  = (applyGrain && boundAtlas->has_bleach_silver) ? 1u : 0u;
        }
        if (useInlineMtf) {
            sdp.inline_mtf[0] = cached_inline_mtf_[0];
            sdp.inline_mtf[1] = cached_inline_mtf_[1];
            sdp.inline_mtf[2] = cached_inline_mtf_[2];
            sdp.inline_mtf[3] = cached_inline_mtf_[3];
        }
        if (useFusedDeliver) uploadExistingPod(dev, slot.ubo_finalize, sdp);
        if (needMeterDev) {
            StreamDevelopParamsGPU mdp = sdp;
            mdp.out_width  = meter_w_;
            mdp.out_height = meter_h_;
            std::fill(std::begin(mdp.carrier_rect), std::end(mdp.carrier_rect), 0.0f);
            if (meterOnTierA) {
                mdp.carrier_rect[0] = -0.5f / static_cast<float>(scatter_a_w_);
                mdp.carrier_rect[1] = -0.5f / static_cast<float>(scatter_a_h_);
            }
            mdp.grain.flags[0] = 0u;
            mdp.grain.d_max_and_scale[3] = 0.0f;
            uploadExistingPod(dev, slot.ubo_meter_dev, mdp);
        }
    }
    if (useFusedDeliver) {
        // Parameters uploaded above.
    } else if (is_mono_) {
        DevelopFinalizeEmulsionMonoParamsGPU mp{};
        mp.out_width    = width_;
        mp.out_height   = height_;
        mp.full_width   = width_;
        mp.full_height  = height_;
        mp.halo_width   = scatterOutW;
        mp.halo_height  = scatterOutH;
        mp.curve_n      = 256u;
        mp.frame_seed   = effSeed;
        mp.logh_min      = film_lh_min_;
        mp.logh_max      = film_lh_max_;
        mp.halo_weight   = haloW[0];
        mp.direct_weight = directW[0];
        for (int i = 0; i < 4; ++i) mp.carrier_rect[i] = cfg.simulate.carrier_rect_px[i];
        mp.carrier_geom[0] = std::max(cfg.simulate.carrier_corner_px, 0.0f);
        mp.carrier_geom[1] = cfg.simulate.carrier_shadow_radius_px;
        mp.carrier_geom[2] = std::max(cfg.simulate.carrier_filing_depth_px, 0.0f);
        mp.carrier_geom[3] = std::max(cfg.simulate.carrier_filing_cell_px, 1.0f);
        mp.grain.d_max_and_scale[0]        = boundAtlas->d_max[0];
        mp.grain.d_max_and_scale[1]        = boundAtlas->d_max[0];
        mp.grain.d_max_and_scale[2]        = boundAtlas->d_max[0];
        mp.grain.d_max_and_scale[3]        = applyGrain ? std::clamp(cfg.simulate.grain_scale, 0.0f, 3.0f) : 0.0f;
        mp.grain.geom[0]                   = pxPerMMX;
        mp.grain.geom[1]                   = pxPerMMY;
        mp.grain.geom[2]                   = std::clamp(cfg.simulate.grain_size_scale, 0.25f, 8.0f);
        mp.grain.geom[3]                   = 0.0f;
        mp.grain.layer_scale_and_coarse[0] = 1.0f;
        mp.grain.layer_scale_and_coarse[1] = 1.0f;
        mp.grain.layer_scale_and_coarse[2] = 1.0f;
        mp.grain.layer_scale_and_coarse[3] = boundAtlas->coarse_footprint_scale;
        mp.grain.flags[0]                  = applyGrain ? 1u : 0u;
        mp.grain.flags[1]                  = boundAtlas->isotropic_rot ? 1u : 0u;
        mp.grain.flags[2]                  = effSeed;
        mp.grain.flags[3]                  = 0u;
        uploadExistingPod(dev, slot.ubo_finalize, mp);
        flatMono = mp;
        flatMono.halo_width     = width_;
        flatMono.halo_height    = height_;
        flatMono.halo_weight    = 0.0f;
        flatMono.direct_weight  = 1.0f;
        flatMono.grain.flags[0] = 0u;
    } else {
        DevelopFinalizeEmulsionU16ParamsGPU fp{};
        fp.out_width     = width_;
        fp.out_height    = height_;
        fp.full_width    = width_;
        fp.full_height   = height_;
        fp.halo_width    = scatterOutW;
        fp.halo_height   = scatterOutH;
        fp.curve_n       = 256u;
        fp.has_dir       = dirEnabled ? 1u : 0u;
        fp.logh_min      = film_lh_min_;
        fp.logh_max      = film_lh_max_;
        fp.bleach_bypass = (stock_.material->layout == DensityLayout::ColorCMY_Silver) ? std::clamp(cfg.simulate.bleach_bypass, 0.0f, 1.0f) : 0.0f;
        fp.frame_seed    = effSeed;
        std::memcpy(fp.halo_weights,   haloW,   sizeof(haloW));
        std::memcpy(fp.direct_weights, directW, sizeof(directW));
        for (int i = 0; i < 4; ++i) fp.carrier_rect[i] = cfg.simulate.carrier_rect_px[i];
        fp.carrier_geom[0]  = std::max(cfg.simulate.carrier_corner_px, 0.0f);
        fp.carrier_geom[1]  = cfg.simulate.carrier_shadow_radius_px;
        fp.carrier_geom[2]  = std::max(cfg.simulate.carrier_filing_depth_px, 0.0f);
        fp.carrier_geom[3]  = std::max(cfg.simulate.carrier_filing_cell_px, 1.0f);
        fp.grain.d_max_and_scale[0]        = boundAtlas->d_max[0];
        fp.grain.d_max_and_scale[1]        = boundAtlas->d_max[1];
        fp.grain.d_max_and_scale[2]        = boundAtlas->d_max[2];
        fp.grain.d_max_and_scale[3]        = applyGrain ? std::clamp(cfg.simulate.grain_scale, 0.0f, 3.0f) : 0.0f;
        fp.grain.geom[0]                   = pxPerMMX;
        fp.grain.geom[1]                   = pxPerMMY;
        fp.grain.geom[2]                   = std::clamp(cfg.simulate.grain_size_scale, 0.25f, 8.0f);
        fp.grain.geom[3]                   = grainEff.luma_corr_share;
        fp.grain.layer_scale_and_coarse[0] = std::clamp(cfg.simulate.grain_layer_weights_scale[0], 0.0f, 3.0f);
        fp.grain.layer_scale_and_coarse[1] = std::clamp(cfg.simulate.grain_layer_weights_scale[1], 0.0f, 3.0f);
        fp.grain.layer_scale_and_coarse[2] = std::clamp(cfg.simulate.grain_layer_weights_scale[2], 0.0f, 3.0f);
        fp.grain.layer_scale_and_coarse[3] = boundAtlas->coarse_footprint_scale;
        fp.grain.flags[0]                  = applyGrain ? 1u : 0u;
        fp.grain.flags[1]                  = boundAtlas->isotropic_rot ? 1u : 0u;
        fp.grain.flags[2]                  = effSeed;
        fp.grain.flags[3]                  = (applyGrain && boundAtlas->has_bleach_silver) ? 1u : 0u;
        uploadExistingPod(dev, slot.ubo_finalize, fp);
        flatColor = fp;
        flatColor.halo_width     = width_;
        flatColor.halo_height    = height_;
        std::fill(std::begin(flatColor.halo_weights), std::end(flatColor.halo_weights), 0.0f);
        std::fill(std::begin(flatColor.direct_weights), std::end(flatColor.direct_weights), 1.0f);
        flatColor.grain.flags[0] = 0u;
    }

    const MissingGrainVarianceTable missGrainVar = cfg.enable_cholesky_gh
        ? ctx_.runtime().computeMissingGrainVarianceForRuntime(stock_, cfg.simulate, width_, height_)
        : MissingGrainVarianceTable{};

    bool fastDeliverEligible = false;
    uint64_t deliverKey = 0;
    auto putDeliver = [&](const auto& pod) {
        deliverKey = fnv1a(&pod, sizeof(pod), 0xDE11BE4ull);
        uploadExistingPod(dev, slot.ubo_deliver, pod);
    };
    auto uploadDeliverUbo = [&](float activeEvOffset,
                                const std::array<float, 3>& activeDigitalShift,
                                const PrintToneState& activeToneState) {
        fastDeliverEligible = false;
        if (prepared_medium_ == SessionMediumKind::DirectView) {
            fastDeliverEligible = !is_mono_;
            DirectViewParamsGPU dv{};
            dv.width                 = width_;
            dv.height                = height_;
            dv.lut_dim               = 33u;
            dv.invert_for_inspection = cfg.direct_view.invert_for_inspection ? 1u : 0u;
            for (int c = 0; c < 3; ++c) {
                dv.d_max[c]           = stock_.material->nominal_dmax[c];
                dv.silver_xyz_attn[c] = silver_attn_[c];
            }
            dv.d_max[3]              = std::clamp(cfg.direct_view.shadow_detail, 0.0f, 1.0f);
            dv.exposure_and_flare[0] = std::pow(2.0f, cfg.direct_view.exposure_gain_ev + activeEvOffset);
            dv.exposure_and_flare[1] = cfg.direct_view.viewing_flare;
            dv.exposure_and_flare[2] = is_mono_ ? 1.0f : 0.0f;
            dv.exposure_and_flare[3] = std::clamp(cfg.direct_view.highlight_detail, 0.0f, 1.0f);
            dv.grade                 = makeOutputGradeGPU(cfg.output_grade);
            dv.display               = makeDisplayParamsGPU(cfg.display);
            putDeliver(dv);
        } else if (prepared_medium_ == SessionMediumKind::DigitalOutput) {
            DigitalOutputParamsGPU dg{};
            dg.width    = width_;
            dg.height   = height_;
            dg.lut_dim  = 33u;
            dg.polarity = (stock_.material->polarity == FilmPolarity::Positive) ? 1u : 0u;
            const uint32_t rawStyleCode = static_cast<uint32_t>(cfg.digital_output.style);
            const bool activeDigitalRefStyle = (rawStyleCode != 0u) && (stock_.material->polarity == FilmPolarity::Negative);
            const uint32_t effStyleCode = activeDigitalRefStyle ? rawStyleCode : 0u;
            const bool useGh = cfg.enable_cholesky_gh && cfg.digital_output.enable_cholesky_gh && missGrainVar.active;
            const float midSilverAdj = (effStyleCode == 4u && cfg.simulate.bleach_bypass > 0.0f &&
                                        stock_.material->layout == DensityLayout::ColorCMY_Silver)
                ? (std::clamp(cfg.simulate.bleach_bypass, 0.0f, 1.0f) *
                   (0.2126f * stock_.material->nominal_midgrey_d[0] +
                    0.7152f * stock_.material->nominal_midgrey_d[1] +
                    0.0722f * stock_.material->nominal_midgrey_d[2]))
                : 0.0f;
            const bool labToneOn = activeToneState.valid && activeToneState.is_digital_ref_lab &&
                ((activeToneState.tone.flags_and_pad[0] & 1u) != 0u) &&
                (effStyleCode != 4u) && (stock_.material->polarity == FilmPolarity::Negative);
            for (int c = 0; c < 3; ++c) {
                dg.d_max[c]            = stock_.material->nominal_dmax[c];
                dg.anchor_log_h[c]     = digital_anchor_lh_[c] - midSilverAdj * silver_attn_[c];
                dg.silver_recv_attn[c] = silver_attn_[c];
                if (labToneOn) {
                    dg.balance_and_grade[c] = cfg.digital_output.cmy_balance_stops[c] * 0.30f;
                } else if (!activeDigitalRefStyle) {
                    dg.balance_and_grade[c] = cfg.digital_output.cmy_balance_stops[c];
                } else {
                    const float extAuto = cfg.digital_output.has_external_auto_shift
                        ? cfg.digital_output.auto_shift_logh[c]
                        : (cfg.digital_output.auto_shift_logh[c] + activeDigitalShift[c]);
                    dg.balance_and_grade[c] = cfg.digital_output.cmy_balance_stops[c] * 0.30f + extAuto;
                }
            }
            dg.d_max[3]             = is_mono_ ? 1.0f : 0.0f;
            dg.anchor_log_h[3]      = digital_gamma_;
            dg.balance_and_grade[3] = (!activeDigitalRefStyle && !labToneOn)
                ? (cfg.digital_output.exposure_ev + activeEvOffset)
                : cfg.digital_output.exposure_ev;
            float effGrade = cfg.digital_output.paper_grade;
            if (!activeDigitalRefStyle && rawStyleCode != 0u) {
                effGrade = (rawStyleCode == 1u)
                    ? 1.0f
                    : std::exp(0.225f * (std::clamp(cfg.digital_output.paper_grade, 0.0f, 5.0f) - 2.0f));
            }
            dg.tone_controls[0]     = effGrade;
            dg.tone_controls[1]     = cfg.digital_output.highlight_rolloff;
            dg.tone_controls[2]     = cfg.digital_output.shadow_toe;
            dg.tone_controls[3]     = cfg.digital_output.black_anchor;
            dg.hdr_and_gh[0]        = cfg.digital_output.target_headroom_stops;
            dg.hdr_and_gh[1]        = useGh ? 1.0f : 0.0f;
            dg.hdr_and_gh[2]        = missGrainVar.luma_corr_share;
            dg.hdr_and_gh[3]        = static_cast<float>(effStyleCode);
            if (!is_mono_) {
                if (labToneOn) {
                    dg.color_mat_row0[0] =  0.8040695f; dg.color_mat_row0[1] =  0.1680516f; dg.color_mat_row0[2] =  0.0278789f;
                    dg.color_mat_row1[0] =  0.0764922f; dg.color_mat_row1[1] =  0.9487413f; dg.color_mat_row1[2] = -0.0252335f;
                    dg.color_mat_row2[0] = -0.0204270f; dg.color_mat_row2[1] = -0.0313543f; dg.color_mat_row2[2] =  1.0517813f;
                } else {
                    dg.color_mat_row0[0] =  0.7538330f; dg.color_mat_row0[1] = 0.1985974f; dg.color_mat_row0[2] = 0.0475696f;
                    dg.color_mat_row1[0] =  0.0457438f; dg.color_mat_row1[1] = 0.9417772f; dg.color_mat_row1[2] = 0.0124789f;
                    dg.color_mat_row2[0] = -0.0012103f; dg.color_mat_row2[1] = 0.0176017f; dg.color_mat_row2[2] = 0.9836086f;
                }
            }
            if (labToneOn) {
                dg.tone = activeToneState.tone;
                const float grade05 = (rawStyleCode == 0u)
                    ? std::clamp(cfg.digital_output.paper_grade * 2.0f, 0.0f, 5.0f)
                    : std::clamp(cfg.digital_output.paper_grade, 0.0f, 5.0f);
                dg.digital_ref_params[0] = is_mono_ ? 0.0f : 1.0f;
                dg.digital_ref_params[1] = std::clamp(activeToneState.digital_k_per_stop, 0.08f, 0.45f);
                dg.digital_ref_params[2] = 1.18f * std::exp(0.18f * (grade05 - 2.0f));
                dg.digital_ref_params[3] = 0.0f;
            }
            dg.color_mat_row0[3] = std::clamp(cfg.digital_output.shadow_detail, 0.0f, 1.0f);
            dg.color_mat_row1[3] = std::clamp(cfg.digital_output.highlight_detail, 0.0f, 1.0f);
            if (useGh) {
                for (int i = 0; i < 16; ++i) {
                    dg.missing_var[i][0] = missGrainVar.var_by_density[0][i];
                    dg.missing_var[i][1] = missGrainVar.var_by_density[1][i];
                    dg.missing_var[i][2] = missGrainVar.var_by_density[2][i];
                }
            }
            if (activeDigitalRefStyle && effStyleCode != 4u) {
                const float effBaseRead = (cfg.digital_output.base_read > 0.01f)
                    ? cfg.digital_output.base_read
                    : std::max(is_mono_ ? stock_.material->nominal_midgrey_d[0] : stock_.material->nominal_midgrey_d[1], 0.05f);
                const float expShiftLogH = computeDigitalReferenceExposureShift(
                    std::clamp(cfg.digital_output.exposure_ev, -6.0f, 6.0f),
                    effBaseRead, cfg.digital_output.style, effGrade,
                    prepared_shadow_toe_.valid ? &prepared_shadow_toe_ : nullptr);
                dg.shadow_toe_params[0] = (cfg.digital_output.base_read > 0.01f) ? cfg.digital_output.base_read : 0.0f;
                dg.shadow_toe_params[1] = expShiftLogH;
                dg.shadow_toe_params[2] = prepared_shadow_toe_.valid ? prepared_shadow_toe_.black_read : 0.73f;
                dg.shadow_toe_params[3] = prepared_shadow_toe_.valid ? 1.0f : 0.0f;
                if (prepared_shadow_toe_.valid) {
                    for (int i = 0; i < 16; ++i) {
                        for (int c = 0; c < 4; ++c) {
                            dg.shadow_toe_table[i][c] = prepared_shadow_toe_.table[static_cast<size_t>(i * 4 + c)];
                        }
                    }
                }
                if (useFusedDeliver && !labToneOn && !useGh && effStyleCode >= 1u && effStyleCode <= 3u) {
                    const bool hdrOn = (cfg.display.delivery_intent == DisplayDeliveryIntent::HDR) &&
                                       (cfg.display.hdr_headroom_stops > 1e-4f);
                    float rMinLut = 0.0f, rScaleLut = 0.0f;
                    if (updateDigitalCurveLutIfNeeded(
                            effStyleCode, effGrade, cfg.digital_output.base_read,
                            (effStyleCode == 3u && prepared_shadow_toe_.valid), hdrOn,
                            cfg.display.hdr_headroom_stops, cfg.display.hdr_specular_expand,
                            rMinLut, rScaleLut)) {
                        dg.digital_ref_params[0] = rMinLut;
                        dg.digital_ref_params[1] = rScaleLut;
                        dg.digital_ref_params[2] = 1.0f;
                        dg.digital_ref_params[3] = 0.0f;
                        fastDeliverEligible = !is_mono_;
                    }
                }
            }
            dg.grade                = makeOutputGradeGPU(cfg.output_grade);
            dg.display              = makeDisplayParamsGPU(cfg.display);
            putDeliver(dg);
        } else if (prepared_medium_ == SessionMediumKind::ReflectionPaperVC && print_mat_) {
            const bool useGh = cfg.enable_cholesky_gh && missGrainVar.active;
            FusedPrintParamsGPU fp{};
            fp.width              = width_;
            fp.height             = height_;
            fp.lut_dim            = 33u;
            fp.curve_n            = 256u;
            fp.logh_min           = print_lh_min_;
            fp.logh_max           = print_lh_max_;
            fp.enable_cholesky_gh = useGh ? 1u : 0u;
            fp.luma_corr_share    = missGrainVar.luma_corr_share;
            for (int c = 0; c < 3; ++c) {
                fp.src_d_max[c]   = stock_.material->nominal_dmax[c];
                fp.print_d_max[c] = print_mat_->nominal_dmax[c];
            }
            fp.print_d_max[3]      = 1.0f; // Variable-contrast paper: soft + hard silver (print_media.slang)
            if (useGh) {
                const float ghVarScale = mediumMtfGrainVarScale(activeMediumMtfMM, activeMediumSharp);
                for (int i = 0; i < 16; ++i) {
                    fp.missing_var[i][0] = missGrainVar.var_by_density[0][i] * ghVarScale;
                    fp.missing_var[i][1] = missGrainVar.var_by_density[1][i] * ghVarScale;
                    fp.missing_var[i][2] = missGrainVar.var_by_density[2][i] * ghVarScale;
                }
            }
            const float evLogH = (cfg.vc_pass.exposure_stops + activeEvOffset) * kLog10Of2;
            fp.logh_shift[0]    = evLogH;
            fp.logh_shift[1]    = evLogH;
            fp.logh_shift[2]    = evLogH;
            fp.logh_shift[3]    = std::max(cfg.vc_pass.preflash_linear_h, 0.0f);
            fp.viewing_flare[0] = (prepared_surface_refl_ > 0.0f) ? 0.0f : cfg.paper_vc.viewing_flare;
            fp.viewing_flare[1] = std::clamp(cfg.paper_vc.shadow_detail, 0.0f, 1.0f);
            fp.viewing_flare[2] = std::clamp(cfg.paper_vc.highlight_detail, 0.0f, 1.0f);
            fp.viewing_flare[3] = 1.0f;
            fp.full_and_roi[0]  = width_;
            fp.full_and_roi[1]  = height_;
            fp.full_and_roi[2]  = 0u;
            fp.full_and_roi[3]  = 0u;
            DisplayControls effDisp = cfg.display;
            if (vc_tone_state_.valid) {
                fp.bpc = vc_tone_state_.bpc;
                if (effDisp.medium_white_a == 0.0f && effDisp.medium_white_b == 0.0f) {
                    effDisp.medium_white_a = vc_tone_state_.medium_white_oklab[0];
                    effDisp.medium_white_b = vc_tone_state_.medium_white_oklab[1];
                }
            }
            fp.grade   = makeOutputGradeGPU(cfg.output_grade);
            fp.display = makeDisplayParamsGPU(effDisp);
            putDeliver(fp);
        } else if ((prepared_medium_ == SessionMediumKind::TransmissionPrint ||
                    prepared_medium_ == SessionMediumKind::ReflectionPaperColor) && print_mat_) {
            const bool cfgGh = (prepared_medium_ == SessionMediumKind::TransmissionPrint)
                ? cfg.transmission_print.enable_cholesky_gh
                : cfg.paper_color.enable_cholesky_gh;
            const bool useGh = cfg.enable_cholesky_gh && cfgGh && missGrainVar.active;
            fastDeliverEligible = (!is_mono_ && !useGh);
            FusedPrintParamsGPU fp{};
            fp.width              = width_;
            fp.height             = height_;
            fp.lut_dim            = 33u;
            fp.curve_n            = 256u;
            fp.logh_min           = print_lh_min_;
            fp.logh_max           = print_lh_max_;
            fp.enable_cholesky_gh = useGh ? 1u : 0u;
            fp.luma_corr_share    = missGrainVar.luma_corr_share;
            for (int c = 0; c < 3; ++c) {
                fp.src_d_max[c]        = stock_.material->nominal_dmax[c];
                fp.print_d_max[c]      = print_mat_->nominal_dmax[c];
                fp.silver_recv_attn[c] = silver_attn_[c];
            }
            fp.silver_recv_attn[3] = prepared_paper_mid_logh_;
            if (useGh) {
                const float ghVarScale = mediumMtfGrainVarScale(activeMediumMtfMM, activeMediumSharp);
                for (int i = 0; i < 16; ++i) {
                    fp.missing_var[i][0] = missGrainVar.var_by_density[0][i] * ghVarScale;
                    fp.missing_var[i][1] = missGrainVar.var_by_density[1][i] * ghVarScale;
                    fp.missing_var[i][2] = missGrainVar.var_by_density[2][i] * ghVarScale;
                }
            }
            const bool toneActive = activeToneState.valid && ((activeToneState.tone.flags_and_pad[0] & 1u) != 0u);
            if (prepared_medium_ == SessionMediumKind::TransmissionPrint) {
                float evLogH = toneActive ? 0.0f : ((cfg.transmission_print.print_exposure_ev + activeEvOffset) * kLog10Of2);
                // Delta from prepare-time additive beam lights (keeps real-time streaming printer-light adjustments zero-rebuild!)
                const bool beamsCarriedLights = prepared_use_additive_ && !prepared_use_custom_lamp_;
                const float refR = beamsCarriedLights ? prepared_printer_lights_[0] : 25.0f;
                const float refG = beamsCarriedLights ? prepared_printer_lights_[1] : 25.0f;
                const float refB = beamsCarriedLights ? prepared_printer_lights_[2] : 25.0f;
                fp.logh_shift[0] = (cfg.transmission_print.printer_lights_rgb[0] - refR) * 0.025f + evLogH;
                fp.logh_shift[1] = (cfg.transmission_print.printer_lights_rgb[1] - refG) * 0.025f + evLogH;
                fp.logh_shift[2] = (cfg.transmission_print.printer_lights_rgb[2] - refB) * 0.025f + evLogH;
                fp.logh_shift[3] = std::max(cfg.transmission_print.preflash_linear_h, 0.0f);
                fp.viewing_flare[0] = cfg.transmission_print.viewing_flare;
                fp.viewing_flare[1] = std::clamp(cfg.transmission_print.shadow_detail, 0.0f, 1.0f);
                fp.viewing_flare[2] = std::clamp(cfg.transmission_print.highlight_detail, 0.0f, 1.0f);
                fp.viewing_flare[3] = prepared_print_pos_working_ ? -1.0f : 1.0f;
            } else {
                float evLogH = toneActive ? 0.0f : ((cfg.paper_color.exposure_ev + activeEvOffset) * kLog10Of2);
                fp.logh_shift[0] = evLogH - (prepared_printer_profile_ ? 0.0f : cfg.paper_color.dichroic_cmy[0] * 0.003f);
                fp.logh_shift[1] = evLogH - (prepared_printer_profile_ ? 0.0f : cfg.paper_color.dichroic_cmy[1] * 0.003f);
                fp.logh_shift[2] = evLogH - (prepared_printer_profile_ ? 0.0f : cfg.paper_color.dichroic_cmy[2] * 0.003f);
                fp.logh_shift[3] = std::max(cfg.paper_color.preflash_linear_h, 0.0f);
                fp.viewing_flare[0] = (prepared_surface_refl_ > 0.0f) ? 0.0f : cfg.paper_color.viewing_flare;
                fp.viewing_flare[1] = std::clamp(cfg.paper_color.shadow_detail, 0.0f, 1.0f);
                fp.viewing_flare[2] = std::clamp(cfg.paper_color.highlight_detail, 0.0f, 1.0f);
                fp.viewing_flare[3] = prepared_print_pos_working_ ? -1.0f : 1.0f;
            }
            fp.full_and_roi[0] = width_;
            fp.full_and_roi[1] = height_;
            fp.full_and_roi[2] = 0u;
            fp.full_and_roi[3] = 0u;
            DisplayControls effDisp = cfg.display;
            if (activeToneState.valid) {
                fp.tone = activeToneState.tone;
                fp.bpc  = activeToneState.bpc;
                if (effDisp.medium_white_a == 0.0f && effDisp.medium_white_b == 0.0f) {
                    effDisp.medium_white_a = activeToneState.medium_white_oklab[0];
                    effDisp.medium_white_b = activeToneState.medium_white_oklab[1];
                }
            }
            fp.grade   = makeOutputGradeGPU(cfg.output_grade);
            fp.display = makeDisplayParamsGPU(effDisp);
            putDeliver(fp);
        } else if (prepared_medium_ == SessionMediumKind::LabScan ||
                   prepared_medium_ == SessionMediumKind::Telecine) {
            const bool useGh = cfg.enable_cholesky_gh && cfg.scan_print.enable_cholesky_gh && missGrainVar.active;
            fastDeliverEligible = (!is_mono_ && !useGh);
            FusedPrintParamsGPU fp{};
            fp.width              = width_;
            fp.height             = height_;
            fp.lut_dim            = 33u;
            fp.curve_n            = 256u;
            fp.logh_min           = print_lh_min_;
            fp.logh_max           = print_lh_max_;
            fp.enable_cholesky_gh = useGh ? 1u : 0u;
            fp.luma_corr_share    = missGrainVar.luma_corr_share;
            for (int c = 0; c < 3; ++c) {
                fp.src_d_max[c]        = stock_.material->nominal_dmax[c];
                fp.print_d_max[c]      = prepared_scan_curve_range_;
                fp.silver_recv_attn[c] = silver_attn_[c];
            }
            fp.src_d_max[3]        = 1.0f; // Direct linear Rec.2020 ScanOutputCalibration LUT
            fp.silver_recv_attn[3] = 0.0f;
            if (useGh) {
                const float ghVarScale = mediumMtfGrainVarScale(activeMediumMtfMM, activeMediumSharp);
                for (int i = 0; i < 16; ++i) {
                    fp.missing_var[i][0] = missGrainVar.var_by_density[0][i] * ghVarScale;
                    fp.missing_var[i][1] = missGrainVar.var_by_density[1][i] * ghVarScale;
                    fp.missing_var[i][2] = missGrainVar.var_by_density[2][i] * ghVarScale;
                }
            }
            const float evLogH = (cfg.scan_print.exposure_ev + activeEvOffset) * kLog10Of2;
            for (int c = 0; c < 3; ++c) {
                fp.logh_shift[c] = cfg.scan_print.timing_shift[c] + evLogH;
            }
            fp.logh_shift[3]    = 0.0f;
            fp.viewing_flare[0] = 0.0f;
            fp.viewing_flare[1] = std::clamp(cfg.scan_print.shadow_detail, 0.0f, 1.0f);
            fp.viewing_flare[2] = std::clamp(cfg.scan_print.highlight_detail, 0.0f, 1.0f);
            fp.viewing_flare[3] = 1.0f;
            fp.grade   = makeOutputGradeGPU(cfg.output_grade);
            fp.display = makeDisplayParamsGPU(cfg.display);
            putDeliver(fp);
        }
    };

    const uint32_t meterSurfW = use_fused_stream_ ? meter_w_ : width_;
    const uint32_t meterSurfH = use_fused_stream_ ? meter_h_ : height_;
    const float meterScaleX = static_cast<float>(meterSurfW) / static_cast<float>(std::max(width_, 1u));
    const float meterScaleY = static_cast<float>(meterSurfH) / static_cast<float>(std::max(height_, 1u));

    // Resolve Stage 1 grid geometry & pre-upload meter UBO (0 GPU allocs!)
    uint32_t meterGridW = 64u, meterGridH = 64u;
    if (wantsLivePrintMeter) {
        uint32_t rx0 = 0u, ry0 = 0u, rx1 = width_, ry1 = height_;
        const auto& mr = cfg.print_tone.meter_rect_px;
        if (mr[2] > 1.0f && mr[3] > 1.0f &&
            std::isfinite(mr[0]) && std::isfinite(mr[1]) && std::isfinite(mr[2]) && std::isfinite(mr[3])) {
            rx0 = static_cast<uint32_t>(std::clamp(std::floor(mr[0]), 0.0f, static_cast<float>(width_ > 2u ? width_ - 2u : 0u)));
            ry0 = static_cast<uint32_t>(std::clamp(std::floor(mr[1]), 0.0f, static_cast<float>(height_ > 2u ? height_ - 2u : 0u)));
            rx1 = static_cast<uint32_t>(std::clamp(std::ceil(mr[0] + mr[2]), static_cast<float>(rx0 + 2u), static_cast<float>(width_)));
            ry1 = static_cast<uint32_t>(std::clamp(std::ceil(mr[1] + mr[3]), static_cast<float>(ry0 + 2u), static_cast<float>(height_)));
        } else if (cfg.simulate.gate_radius_px >= 0.0f) {
            uint32_t gx0 = static_cast<uint32_t>(std::clamp(std::lround(cfg.simulate.gate_rect_px[0]), 0L, static_cast<long>(width_)));
            uint32_t gy0 = static_cast<uint32_t>(std::clamp(std::lround(cfg.simulate.gate_rect_px[1]), 0L, static_cast<long>(height_)));
            uint32_t gx1 = static_cast<uint32_t>(std::clamp(std::lround(cfg.simulate.gate_rect_px[2]), 0L, static_cast<long>(width_)));
            uint32_t gy1 = static_cast<uint32_t>(std::clamp(std::lround(cfg.simulate.gate_rect_px[3]), 0L, static_cast<long>(height_)));
            if (gx1 > gx0 + 2u && gy1 > gy0 + 2u) { rx0 = gx0; ry0 = gy0; rx1 = gx1; ry1 = gy1; }
        }
        const uint32_t mrx0 = static_cast<uint32_t>(std::clamp(std::floor(static_cast<float>(rx0) * meterScaleX), 0.0f, static_cast<float>(meterSurfW > 2u ? meterSurfW - 2u : 0u)));
        const uint32_t mry0 = static_cast<uint32_t>(std::clamp(std::floor(static_cast<float>(ry0) * meterScaleY), 0.0f, static_cast<float>(meterSurfH > 2u ? meterSurfH - 2u : 0u)));
        const uint32_t mrx1 = static_cast<uint32_t>(std::clamp(std::ceil(static_cast<float>(rx1) * meterScaleX), static_cast<float>(mrx0 + 2u), static_cast<float>(meterSurfW)));
        const uint32_t mry1 = static_cast<uint32_t>(std::clamp(std::ceil(static_cast<float>(ry1) * meterScaleY), static_cast<float>(mry0 + 2u), static_cast<float>(meterSurfH)));
        const uint32_t rw = std::max(mrx1 - mrx0, 2u);
        const uint32_t rh = std::max(mry1 - mry0, 2u);
        if (rw >= rh) {
            meterGridW = std::clamp(rw, 2u, 64u);
            meterGridH = std::clamp(static_cast<uint32_t>(std::lround(
                static_cast<double>(meterGridW) * static_cast<double>(rh) / std::max<double>(rw, 1.0))), 2u, 64u);
        } else {
            meterGridH = std::clamp(rh, 2u, 64u);
            meterGridW = std::clamp(static_cast<uint32_t>(std::lround(
                static_cast<double>(meterGridH) * static_cast<double>(rw) / std::max<double>(rh, 1.0))), 2u, 64u);
        }

        std::array<float, 3> baseShift{0.0f, 0.0f, 0.0f};
        if (prepared_medium_ == SessionMediumKind::TransmissionPrint) {
            const bool beamsCarriedLights = prepared_use_additive_ && !prepared_use_custom_lamp_;
            const float refR = beamsCarriedLights ? prepared_printer_lights_[0] : 25.0f;
            const float refG = beamsCarriedLights ? prepared_printer_lights_[1] : 25.0f;
            const float refB = beamsCarriedLights ? prepared_printer_lights_[2] : 25.0f;
            const float dR = (cfg.transmission_print.printer_lights_rgb[0] - 25.0f) * 0.025f;
            const float dG = (cfg.transmission_print.printer_lights_rgb[1] - 25.0f) * 0.025f;
            const float dB = (cfg.transmission_print.printer_lights_rgb[2] - 25.0f) * 0.025f;
            const float lumaLight = 0.25f * dR + 0.65f * dG + 0.10f * dB;
            baseShift = {
                (cfg.transmission_print.printer_lights_rgb[0] - refR) * 0.025f - lumaLight,
                (cfg.transmission_print.printer_lights_rgb[1] - refG) * 0.025f - lumaLight,
                (cfg.transmission_print.printer_lights_rgb[2] - refB) * 0.025f - lumaLight
            };
        } else if (prepared_medium_ == SessionMediumKind::ReflectionPaperColor && !prepared_printer_profile_) {
            const float c0 = -cfg.paper_color.dichroic_cmy[0] * 0.003f;
            const float c1 = -cfg.paper_color.dichroic_cmy[1] * 0.003f;
            const float c2 = -cfg.paper_color.dichroic_cmy[2] * 0.003f;
            const float lumaCmy = 0.25f * c0 + 0.65f * c1 + 0.10f * c2;
            baseShift = {c0 - lumaCmy, c1 - lumaCmy, c2 - lumaCmy};
        }

        PrintMeterGridParamsGPU mp{};
        mp.width    = meterSurfW;
        mp.height   = meterSurfH;
        mp.grid_w   = meterGridW;
        mp.grid_h   = meterGridH;
        mp.rect_x0  = mrx0;
        mp.rect_y0  = mry0;
        mp.rect_x1  = mrx1;
        mp.rect_y1  = mry1;
        mp.lut_dim  = 33u;
        mp.is_scan  = 0u;
        mp.opaque_d = 4.0f;
        for (int i = 0; i < 3; ++i) {
            mp.src_d_max[i]        = stock_.material->nominal_dmax[i];
            mp.silver_recv_attn[i] = silver_attn_[i];
            mp.base_logh_shift[i]  = baseShift[i];
        }
        uploadExistingPod(dev, slot.ubo_meter_grid, mp);
    }

    if (needStatsUbo) {
        uint32_t vx0 = 0u, vy0 = 0u, vx1 = meterSurfW, vy1 = meterSurfH;
        if (cfg.simulate.gate_radius_px >= 0.0f) {
            uint32_t gx0 = static_cast<uint32_t>(std::clamp(std::lround(cfg.simulate.gate_rect_px[0] * meterScaleX), 0L, static_cast<long>(meterSurfW)));
            uint32_t gy0 = static_cast<uint32_t>(std::clamp(std::lround(cfg.simulate.gate_rect_px[1] * meterScaleY), 0L, static_cast<long>(meterSurfH)));
            uint32_t gx1 = static_cast<uint32_t>(std::clamp(std::lround(cfg.simulate.gate_rect_px[2] * meterScaleX), 0L, static_cast<long>(meterSurfW)));
            uint32_t gy1 = static_cast<uint32_t>(std::clamp(std::lround(cfg.simulate.gate_rect_px[3] * meterScaleY), 0L, static_cast<long>(meterSurfH)));
            if (gx1 > gx0 && gy1 > gy0) {
                vx0 = gx0; vy0 = gy0; vx1 = gx1; vy1 = gy1;
            }
        }
        FilmStatsParamsGPU sp{meterSurfW, meterSurfH, vx0, vy0, vx1, vy1, -0.34f, 4.76f};
        uploadExistingPod(dev, slot.ubo_stats, sp);
    }

    // Pre-computed stage output handles (deterministic given frame params!)
    const GpuTextureHandle mtfSrcHandle = (mtfRad <= 0 || useInlineMtf) ? expTex
        : (useFastMtf2D ? tex_tmp_b_ : ((mtf.two_scale && mtf.secondary_radius > 0) ? tex_exp_ : tex_tmp_b_));
    const GpuTextureHandle dirSrcHandle = !dirEnabled ? tex_halo_a_
        : (dirOnEighth ? tex_dir_eighth_a_ : useQuarterDir ? tex_dir_qtr_a_ : (useHalfDir ? tex_dir_half_a_ : tex_tmp_a_));

    auto encodeReleaseTable = [&](IGpuCommandEncoder& enc) {
        const uint64_t key = std::max<uint64_t>(hashPod(bakeRelease, 0x4E1EA5Eull), 1u);
        if (key == baked_release_hash_) return;
        BufferBinding b[2] = {BufferBinding::inlineBytes(&bakeRelease, sizeof(bakeRelease)), {buf_film_hd_, 0}};
        TextureBinding t[1] = {{tex_baked_release_}};
        enc.dispatchCompute(pso_bake_release_, {b, t, {}}, kBakedCurveWidth, 1, 1, 64, 1, 1);
        baked_release_hash_ = key;
    };

    auto encodeTapBlur = [&](IGpuCommandEncoder& enc, uint32_t w, uint32_t h, const float sigma[3], int radius,
                             GpuTextureHandle src, GpuTextureHandle tmp, GpuTextureHandle dst) {
        for (const bool vertical : {false, true}) {
            const StreamTapBlurParamsGPU p = buildStreamTapBlurParams(w, h, vertical, sigma, radius, 32, frameIs4K ? 1 : 6);
            BufferBinding b[1] = {BufferBinding::inlineBytes(&p, sizeof(p))};
            TextureBinding t[2] = {{vertical ? tmp : src}, {vertical ? dst : tmp}};
            SamplerBinding s[1] = {{linear_sampler_}};
            enc.dispatchCompute(pso_blur_taps_, {b, t, s}, w, h, 1, 8, 8, 1);
        }
    };

    auto encodeDirBlur = [&](IGpuCommandEncoder& enc) {
        GpuTextureHandle preDst = useQuarterDir ? tex_dir_qtr_a_ : (useHalfDir ? tex_dir_half_a_ : tex_tmp_a_);
        GpuTextureHandle dirScratch = useQuarterDir ? tex_dir_qtr_b_
            : (useHalfDir ? tex_dir_half_b_
                : ((mtfSrcHandle == tex_tmp_b_) ? tex_exp_ : tex_tmp_b_));
        if (dirOnEighth) {
            PyramidDownsampleParamsGPU dp{dirW, dirH, dirW / 2u, dirH / 2u};
            BufferBinding b[1] = {BufferBinding::inlineBytes(&dp, sizeof(dp))};
            TextureBinding t[2] = {{preDst}, {tex_dir_eighth_a_}};
            enc.dispatchCompute(pso_downsample_, {b, t, {}}, dirW / 2u, dirH / 2u, 1, 16, 16, 1);
            const float s = compensateBoxDownsampleSigma(effDirSig * 0.5f, 2u);
            const float sigma[3] = {s, s, s};
            encodeTapBlur(enc, dirW / 2u, dirH / 2u, sigma, clampCeilToInt(3.0f * s, 1, 64),
                          tex_dir_eighth_a_, tex_dir_eighth_b_, tex_dir_eighth_a_);
        } else if (useTapBlurs && useQuarterDir) {
            const float sigma[3] = {effDirSig, effDirSig, effDirSig};
            encodeTapBlur(enc, dirW, dirH, sigma, effDirRad, preDst, dirScratch, preDst);
        } else if (useLinearDirBlur) {
            BufferBinding bDH[1] = {{slot.ubo_dir_h, 0}};
            TextureBinding tDH[2] = {{preDst}, {dirScratch}};
            SamplerBinding sD[1] = {{linear_sampler_}};
            enc.dispatchCompute(pso_blur_linear_1d_, {bDH, tDH, sD}, dirW, dirH, 1, 16, 16, 1);

            BufferBinding bDV[1] = {{slot.ubo_dir_v, 0}};
            TextureBinding tDV[2] = {{dirScratch}, {preDst}};
            enc.dispatchCompute(pso_blur_linear_1d_, {bDV, tDV, sD}, dirW, dirH, 1, 16, 16, 1);
        } else {
            BufferBinding bDH[1] = {{slot.ubo_dir_h, 0}};
            TextureBinding tDH[2] = {{preDst}, {dirScratch}};
            enc.dispatchCompute(pso_blur_h16_, {bDH, tDH, {}}, dirW, dirH, 1, 128, 1, 1);

            BufferBinding bDV[1] = {{slot.ubo_dir_v, 0}};
            TextureBinding tDV[2] = {{dirScratch}, {preDst}};
            enc.dispatchCompute(pso_blur_v16_, {bDV, tDV, {}}, dirW, dirH, 1, 4, 64, 1);
        }
    };

    auto encodeGlobalScatterPyramid = [&](IGpuCommandEncoder& enc) {
        if (needCopyHaloLutF16 && lut_halo_exposure_.valid() && lut_halo_exposure_f16_.valid()) {
            const TextureDesc hd = dev.textureDesc(lut_halo_exposure_);
            CopyLut3DParamsGPU cp{hd.width, hd.height, hd.depth, 0u};
            BufferBinding bC[1] = {BufferBinding::inlineBytes(&cp, sizeof(cp))};
            TextureBinding tC[2] = {{lut_halo_exposure_}, {lut_halo_exposure_f16_}};
            enc.dispatchCompute(pso_copy_lut3d_f16_, {bC, tC, {}}, hd.width, hd.height, hd.depth, 8, 8, 4);
        }
        if (needSeparateTierAExp) {
            if (leakPass.active()) {
                leakPass.dispatch(enc, hup, scene_tex, lut_exposure_, tex_scatter_a_src_);
            } else {
                BufferBinding bHExp[1] = {{slot.ubo_halo_expose, 0}};
                TextureBinding tHExp[3] = {{scene_tex}, {lut_exposure_}, {tex_scatter_a_src_}};
                enc.dispatchCompute(pso_expose_, {bHExp, tHExp, {}}, scatter_a_w_, scatter_a_h_, 1, 16, 16, 1);
            }
        }
        if (needABDownsample) {
            BufferBinding bAB[1] = {{ubo_scatter_ab_ds_, 0}};
            TextureBinding tAB[2] = {{tierASrcHandle}, {tex_halo_base_}};
            enc.dispatchCompute(pso_downsample_, {bAB, tAB, {}}, halo_base_w_, halo_base_h_, 1, 16, 16, 1);
        }
        if (useSpecHalo) {
            const TextureDesc hLutDesc = dev.textureDesc(lut_halo_exposure_);
            const uint32_t hLutGridN = std::max(hLutDesc.width, 2u);
            if (useYCbCr) {
                UpstreamExposeStreamYCbCrParamsGPU heup{};
                heup.width           = halo_base_w_;
                heup.height          = halo_base_h_;
                heup.lut_grid_n      = hLutGridN;
                heup.scene_width     = halo_base_w_;
                heup.scene_height    = halo_base_h_;
                heup.exposure_gain   = expGain;
                heup.halo_stride     = 1u;
                heup.wb_r            = up.wb_r;
                heup.wb_g            = up.wb_g;
                heup.wb_b            = up.wb_b;
                heup.camera_preflash = up.camera_preflash;
                heup.hdr_headroom    = up.hdr_headroom;
                heup.hdr_range       = up.hdr_range;
                heup.hdr_rolloff     = up.hdr_rolloff;
                const float sx = static_cast<float>(halo_base_w_) / static_cast<float>(std::max(width_, 1u));
                const float sy = static_cast<float>(halo_base_h_) / static_cast<float>(std::max(height_, 1u));
                heup.gate_rect[0]    = up.gate_rect[0] * sx;
                heup.gate_rect[1]    = up.gate_rect[1] * sy;
                heup.gate_rect[2]    = up.gate_rect[2] * sx;
                heup.gate_rect[3]    = up.gate_rect[3] * sy;
                heup.gate_geom[0]    = (up.gate_geom[0] >= 0.0f) ? (up.gate_geom[0] * sx) : up.gate_geom[0];
                heup.gate_geom[1]    = up.gate_geom[1] * sx;
                heup.gate_geom[2]    = up.gate_geom[2];
                heup.gate_geom[3]    = up.gate_geom[3] * sx;
                for (int i = 0; i < 4; ++i) heup.scene_creative[i] = up.scene_creative[i];
                heup.halo_base_w     = halo_base_w_;
                heup.halo_base_h     = halo_base_h_;
                heup.half_w          = 0u;
                heup.half_h          = 0u;
                heup.ycbcr_mode      = ycbcr->mode;
                heup.ycbcr_source_a  = ycbcr->source_a;
                heup.ycbcr_luma_w    = lumaDesc.width;
                heup.ycbcr_luma_h    = lumaDesc.height;
                heup.ycbcr_scale_chroma_gain[0] = ycbcr->scene_scale;
                heup.ycbcr_scale_chroma_gain[1] = ycbcr->chroma_offset_x;
                heup.ycbcr_scale_chroma_gain[2] = ycbcr->chroma_offset_y;
                heup.ycbcr_scale_chroma_gain[3] = ycbcr->input_gain;
                heup.ycbcr_mat_row0[0] = ycbcr->mat_to_rec2020[0]; heup.ycbcr_mat_row0[1] = ycbcr->mat_to_rec2020[1]; heup.ycbcr_mat_row0[2] = ycbcr->mat_to_rec2020[2];
                heup.ycbcr_mat_row1[0] = ycbcr->mat_to_rec2020[3]; heup.ycbcr_mat_row1[1] = ycbcr->mat_to_rec2020[4]; heup.ycbcr_mat_row1[2] = ycbcr->mat_to_rec2020[5];
                heup.ycbcr_mat_row2[0] = ycbcr->mat_to_rec2020[6]; heup.ycbcr_mat_row2[1] = ycbcr->mat_to_rec2020[7]; heup.ycbcr_mat_row2[2] = ycbcr->mat_to_rec2020[8];
                fillExposeDomain(heup);
                BufferBinding bH[1]  = {BufferBinding::inlineBytes(&heup, sizeof(heup))};
                TextureBinding tH[6] = {{ycbcr->luma_tex}, {ycbcr->chroma_tex}, {lut_halo_exposure_f16_},
                                        {tex_halo_spec_b_}, {tex_halo_a_}, {tex_halo_b_}};
                SamplerBinding sH[1] = {{linear_sampler_}};
                enc.dispatchCompute(pso_expose_stream_ycbcr_, {bH, tH, sH}, halo_base_w_, halo_base_h_, 1, 16, 16, 1);
            } else {
                UpstreamExposeParamsGPU shup = up;
                shup.width         = halo_base_w_;
                shup.height        = halo_base_h_;
                shup.lut_grid_n    = hLutGridN;
                shup.sample_stride = halo_stride_;
                fillExposeDomain(shup);
                if (leakPass.active()) {
                    leakPass.dispatch(enc, shup, scene_tex, lut_halo_exposure_, tex_halo_spec_b_);
                } else {
                    BufferBinding bH[1]  = {BufferBinding::inlineBytes(&shup, sizeof(shup))};
                    TextureBinding tH[3] = {{scene_tex}, {lut_halo_exposure_}, {tex_halo_spec_b_}};
                    enc.dispatchCompute(pso_expose_, {bH, tH, {}}, halo_base_w_, halo_base_h_, 1, 16, 16, 1);
                }
            }
        }
        const bool needTierC = scatter.active_halo_base || nearHaloOnTierC || !needScatterCombine;
        if (needTierC && !halo_ds_levels_.empty()) {
            GpuTextureHandle cur = haloTierBSrcHandle;
            for (size_t i = 0; i < halo_ds_levels_.size(); ++i) {
                GpuTextureHandle dst = (i + 1 == halo_ds_levels_.size()) ? tex_halo_a_ : tex_halo_pyr_[i];
                BufferBinding bDs[1] = {{halo_ds_ubos_[i], 0}};
                TextureBinding tDs[2] = {{cur}, {dst}};
                enc.dispatchCompute(pso_downsample_, {bDs, tDs, {}},
                                    halo_ds_levels_[i].dst_w, halo_ds_levels_[i].dst_h, 1, 16, 16, 1);
                cur = dst;
            }
        }
        if (nearHaloOnTierC) {
            // Before the base halo, whose blur ends in the tier's own source texture.
            encodeTapBlur(enc, halo_w_, halo_h_, sBlurs.bh_hn.sigma_px, sBlurs.bh_hn.radius,
                          tierCSrcHandle, tex_halo_b_, tex_scatter_c_hn_);
        }
        if (scatter.active_halo_base && sBlurs.bh_hb.radius > 0) {
            if (haloOnTierD) {
                const uint32_t w = halo_w_ / 2u, h = halo_h_ / 2u;
                PyramidDownsampleParamsGPU dp{halo_w_, halo_h_, w, h};
                BufferBinding b[1] = {BufferBinding::inlineBytes(&dp, sizeof(dp))};
                TextureBinding t[2] = {{tierCSrcHandle}, {tex_scatter_d_a_}};
                enc.dispatchCompute(pso_downsample_, {b, t, {}}, w, h, 1, 16, 16, 1);
                float sigma[3];
                for (int c = 0; c < 3; ++c) sigma[c] = compensateBoxDownsampleSigma(0.5f * sBlurs.bh_hb.sigma_px[c], 2u);
                const float maxSigD = std::max({sigma[0], sigma[1], sigma[2]});
                encodeTapBlur(enc, w, h, sigma, clampCeilToInt(3.0f * maxSigD, 1, 63),
                              tex_scatter_d_a_, tex_scatter_d_b_, tex_scatter_d_a_);
            } else if (tapBaseHalo) {
                encodeTapBlur(enc, halo_w_, halo_h_, sBlurs.bh_hb.sigma_px, sBlurs.bh_hb.radius,
                              tierCSrcHandle, tex_halo_b_, tex_halo_a_);
            } else if (useBlur2DHB) {
                BufferBinding bH2[1] = {{slot.ubo_halo_h, 0}};
                TextureBinding tH2[3] = {{tierCSrcHandle}, {tex_halo_b_}, {tex_tmp_b_}};
                enc.dispatchCompute(pso_mtf_2d_fast_, {bH2, tH2, {}}, halo_w_, halo_h_, 1, 16, 16, 1);
            } else {
                BufferBinding bHH[1] = {{slot.ubo_halo_h, 0}};
                TextureBinding tHH[2] = {{tierCSrcHandle}, {tex_halo_b_}};
                enc.dispatchCompute(pso_blur_h16_, {bHH, tHH, {}}, halo_w_, halo_h_, 1, 128, 1, 1);
                BufferBinding bHV[1] = {{slot.ubo_halo_v, 0}};
                TextureBinding tHV[2] = {{tex_halo_b_}, {tex_halo_a_}};
                enc.dispatchCompute(pso_blur_v16_, {bHV, tHV, {}}, halo_w_, halo_h_, 1, 4, 64, 1);
            }
        }
        if (scatter.active_turb_wide && sBlurs.bh_tw.radius > 0) {
            if (tapWideTurb) {
                encodeTapBlur(enc, halo_base_w_, halo_base_h_, sBlurs.bh_tw.sigma_px, sBlurs.bh_tw.radius,
                              tierBSrcHandle, tierBTmpHandle, tex_scatter_b_tw_);
            } else if (useBlur2DTW) {
                BufferBinding bTw2[1] = {{slot.ubo_scatter_tw_h, 0}};
                TextureBinding tTw2[3] = {{tierBSrcHandle}, {tex_scatter_b_tw_}, {tierBTmpHandle}};
                enc.dispatchCompute(pso_mtf_2d_fast_, {bTw2, tTw2, {}}, halo_base_w_, halo_base_h_, 1, 16, 16, 1);
            } else {
                BufferBinding bH[1] = {{slot.ubo_scatter_tw_h, 0}};
                TextureBinding tH[2] = {{tierBSrcHandle}, {tierBTmpHandle}};
                enc.dispatchCompute(pso_blur_h16_, {bH, tH, {}}, halo_base_w_, halo_base_h_, 1, 128, 1, 1);
                BufferBinding bV[1] = {{slot.ubo_scatter_tw_v, 0}};
                TextureBinding tV[2] = {{tierBTmpHandle}, {tex_scatter_b_tw_}};
                enc.dispatchCompute(pso_blur_v16_, {bV, tV, {}}, halo_base_w_, halo_base_h_, 1, 4, 64, 1);
            }
        }
        if (scatter.active_halo_near && sBlurs.bh_hn.radius > 0 && !nearHaloOnTierC) {
            if (tapNearHalo) {
                encodeTapBlur(enc, halo_base_w_, halo_base_h_, sBlurs.bh_hn.sigma_px, sBlurs.bh_hn.radius,
                              haloTierBSrcHandle, tierBTmpHandle, tex_scatter_b_hn_);
            } else if (useBlur2DHN) {
                BufferBinding bHn2[1] = {{slot.ubo_scatter_hn_h, 0}};
                TextureBinding tHn2[3] = {{haloTierBSrcHandle}, {tex_scatter_b_hn_}, {tierBTmpHandle}};
                enc.dispatchCompute(pso_mtf_2d_fast_, {bHn2, tHn2, {}}, halo_base_w_, halo_base_h_, 1, 16, 16, 1);
            } else {
                BufferBinding bH[1] = {{slot.ubo_scatter_hn_h, 0}};
                TextureBinding tH[2] = {{haloTierBSrcHandle}, {tierBTmpHandle}};
                enc.dispatchCompute(pso_blur_h16_, {bH, tH, {}}, halo_base_w_, halo_base_h_, 1, 128, 1, 1);
                BufferBinding bV[1] = {{slot.ubo_scatter_hn_v, 0}};
                TextureBinding tV[2] = {{tierBTmpHandle}, {tex_scatter_b_hn_}};
                enc.dispatchCompute(pso_blur_v16_, {bV, tV, {}}, halo_base_w_, halo_base_h_, 1, 4, 64, 1);
            }
        }
        if (useHaloRing) {
            const GpuTextureHandle ringSrc = (sBlurs.bh_hn.radius > 0) ? tex_scatter_b_hn_ : haloTierBSrcHandle;
            const HalationRingParamsGPU ringP = buildHalationRingParams(
                scatter.halo, halo_base_w_, halo_base_h_, std::max(gateW, 1.0f));
            BufferBinding bR[1]  = {BufferBinding::inlineBytes(&ringP, sizeof(ringP))};
            TextureBinding tR[2] = {{ringSrc}, {tex_halo_ring_b_}};
            SamplerBinding sR[1] = {{linear_sampler_}};
            enc.dispatchCompute(pso_halation_ring_, {bR, tR, sR}, halo_base_w_, halo_base_h_, 1, 16, 16, 1);
        }
        if (scatter.active_turb_near && sBlurs.bh_tn.radius > 0 && !fuseTnInCombine) {
            BufferBinding bH[1] = {{slot.ubo_scatter_tn_h, 0}};
            TextureBinding tH[2] = {{tierASrcHandle}, {tex_scatter_a_tmp_}};
            enc.dispatchCompute(pso_blur_h16_, {bH, tH, {}}, scatter_a_w_, scatter_a_h_, 1, 128, 1, 1);
            BufferBinding bV[1] = {{slot.ubo_scatter_tn_v, 0}};
            TextureBinding tV[2] = {{tex_scatter_a_tmp_}, {tex_scatter_a_tn_}};
            enc.dispatchCompute(pso_blur_v16_, {bV, tV, {}}, scatter_a_w_, scatter_a_h_, 1, 4, 64, 1);
        }
        if (useScatterTaps) {
            if (fusePreDir) encodeReleaseTable(enc);
            SamplerBinding s[1] = {{linear_sampler_}};
            BufferBinding bn[1] = {BufferBinding::inlineBytes(&nearBlur, sizeof(nearBlur))};
            TextureBinding tn[2] = {{tierASrcHandle}, {tex_scatter_a_tn_}};
            enc.dispatchCompute(pso_blur_taps_, {bn, tn, s}, scatter_a_w_, scatter_a_h_, 1, 8, 8, 1);
            BufferBinding b[1] = {BufferBinding::inlineBytes(&scatterTaps, sizeof(scatterTaps))};
            TextureBinding t[8] = {{tex_scatter_a_tn_}, {twFinalTex}, {hnFinalTex}, {hbFinalTex}, {tierBSrcHandle}, {tex_baked_release_},
                                   {haloFinalHandle}, {fusePreDir ? tex_dir_qtr_a_ : tex_tmp_a_}};
            enc.dispatchCompute(pso_scatter_taps_, {b, t, s}, scatterOutW, scatterOutH, 1, 8, 8, 1);
        } else if (needScatterCombine) {
            BufferBinding bC[1] = {{slot.ubo_scatter_combine, 0}};
            TextureBinding tC[5] = {{tnFinalTex}, {twFinalTex}, {hnFinalTex}, {hbFinalTex}, {haloFinalHandle}};
            if (useStreamScatter) {
                SamplerBinding sC[1] = {{linear_sampler_}};
                enc.dispatchCompute(pso_stream_scatter_combine_, {bC, tC, sC}, scatterOutW, scatterOutH, 1, 16, 16, 1);
            } else {
                enc.dispatchCompute(pso_scatter_combine_, {bC, tC, {}}, scatterOutW, scatterOutH, 1, 16, 16, 1);
            }
        }
    };

    auto encodeBakedExpose = [&](IGpuCommandEncoder& enc) {
        SamplerBinding s[1] = {{linear_sampler_}};
        if (exposureKey != baked_exposure_hash_) {
            BufferBinding b[2] = {BufferBinding::inlineBytes(&exposeBakeSrc, sizeof(exposeBakeSrc)),
                                  BufferBinding::inlineBytes(&exposeBake, sizeof(exposeBake))};
            TextureBinding t[2] = {{lut_exposure_f16_}, {tex_baked_exposure_}};
            enc.dispatchCompute(pso_bake_exposure_, {b, t, s}, kBakedLumaNodes, kBakedChromaNodes, kBakedChromaNodes, 4, 4, 4);
            baked_exposure_hash_ = exposureKey;
        }
        BufferBinding b[1] = {BufferBinding::inlineBytes(&exposeBaked, sizeof(exposeBaked))};
        TextureBinding t[6] = {{ycbcr->luma_tex}, {ycbcr->chroma_tex}, {tex_baked_exposure_},
                               {tex_exp_packed_}, {exposeHaloBaseTex}, {exposeHalfTex}};
        enc.dispatchCompute(pso_expose_baked_, {b, t, s}, width_ / 2u, height_ / 2u, 1, 8, 8, 1);
    };

    auto encodeBakedPreDir = [&](IGpuCommandEncoder& enc, GpuTextureHandle src, GpuTextureHandle dst) {
        encodeReleaseTable(enc);
        BufferBinding b[1] = {BufferBinding::inlineBytes(&preDirBaked, sizeof(preDirBaked))};
        TextureBinding t[4] = {{src}, {haloFinalHandle}, {tex_baked_release_}, {dst}};
        SamplerBinding s[1] = {{linear_sampler_}};
        enc.dispatchCompute(pso_pre_dir_baked_, {b, t, s}, dirW, dirH, 1, 8, 8, 1);
    };

    const GpuTextureHandle donorExpTex = useQuarterDir ? tex_donor_qtr_ : (useHalfDir ? tex_donor_half_ : tex_donor_exp_);
    auto encodeDonorExpose = [&](IGpuCommandEncoder& enc) {
        if (useYCbCr) {
            BufferBinding bDExp[1] = {{slot.ubo_donor_expose, 0}};
            TextureBinding tDExp[6] = {{ycbcr->luma_tex}, {ycbcr->chroma_tex}, {lut_donor_exposure_f16_},
                                       {donorExpTex}, {tex_halo_a_}, {tex_halo_b_}};
            SamplerBinding sDExp[1] = {{linear_sampler_}};
            enc.dispatchCompute(pso_expose_stream_ycbcr_, {bDExp, tDExp, sDExp}, dirW, dirH, 1, 16, 16, 1);
        } else if (leakPass.active()) {
            leakPass.dispatch(enc, dup, scene_tex, lut_donor_exposure_, donorExpTex);
        } else {
            BufferBinding bDExp[1] = {{slot.ubo_donor_expose, 0}};
            TextureBinding tDExp[3] = {{scene_tex}, {lut_donor_exposure_}, {donorExpTex}};
            enc.dispatchCompute(pso_expose_, {bDExp, tDExp, {}}, dirW, dirH, 1, 16, 16, 1);
        }
    };

    // Texture's second develop: the same light with no spatial stage, each layer's couplers acting where
    // they were released. It reads the exposure before the MTF passes, which write over it.
    auto encodeFlatDevelop = [&](IGpuCommandEncoder& enc) {
        SamplerBinding grainSampler[1] = {{boundAtlas->sampler}};
        if (is_mono_) {
            BufferBinding b[3]  = {BufferBinding::inlineBytes(&flatMono, sizeof(flatMono)), {buf_film_hd_, 0}, {boundAtlas->table_buf, 0}};
            TextureBinding t[4] = {{tex_exp_}, {tex_exp_}, {boundAtlas->atlas_tex}, {tex_flat_dev_}};
            enc.dispatchCompute(pso_dev_emulsion_mono_, {b, t, grainSampler}, width_, height_, 1, 8, 8, 1);
            return;
        }
        if (dirEnabled) {
            if (hasDonors) encodeDonorExpose(enc);
            BufferBinding b[2]  = {BufferBinding::inlineBytes(&flatPreDir, sizeof(flatPreDir)), {buf_film_hd_, 0}};
            TextureBinding t[4] = {{tex_exp_}, {tex_exp_}, {hasDonors ? donorExpTex : tex_exp_}, {tex_flat_dir_}};
            enc.dispatchCompute(pso_pre_dir_, {b, t, {}}, width_, height_, 1, 16, 16, 1);
        }
        BufferBinding b[3]  = {BufferBinding::inlineBytes(&flatColor, sizeof(flatColor)), {buf_film_hd_, 0}, {boundAtlas->table_buf, 0}};
        TextureBinding t[5] = {{tex_exp_}, {tex_exp_}, {dirEnabled ? tex_flat_dir_ : tex_exp_}, {boundAtlas->atlas_tex}, {tex_flat_dev_}};
        enc.dispatchCompute(pso_dev_emulsion_u16_, {b, t, grainSampler}, width_, height_, 1, 8, 8, 1);
    };

    auto encodeUpstreamAndSpatial = [&](IGpuCommandEncoder& enc) {
        if (!develops) return;
        if (lensPass) lensPass->encode(enc);
        // 1. Upstream Expose (fast FP16 LUT + fused 2x2/4x4 scatter tiers + optional fused half-res + direct YCbCr!)
        if (useBakedExpose) {
            encodeBakedExpose(enc);
        } else if (useYCbCr) {
            BufferBinding bExp[1] = {{slot.ubo_expose, 0}};
            TextureBinding tExp[6] = {{ycbcr->luma_tex}, {ycbcr->chroma_tex}, {lut_exposure_f16_},
                                      {tex_exp_}, {exposeHaloBaseTex}, {exposeHalfTex}};
            SamplerBinding sExp[1] = {{linear_sampler_}};
            enc.dispatchCompute(pso_expose_stream_ycbcr_, {bExp, tExp, sExp}, width_, height_, 1, 16, 16, 1);
        } else if (leakPass.active()) {
            leakPass.dispatch(enc, up, scene_tex, lut_exposure_, tex_exp_);
        } else if (!useStreamExpose) {
            BufferBinding bExp[1] = {{slot.ubo_expose, 0}};
            TextureBinding tExp[3] = {{scene_tex}, {lut_exposure_}, {tex_exp_}};
            enc.dispatchCompute(pso_expose_, {bExp, tExp, {}}, width_, height_, 1, 16, 16, 1);
        } else {
            BufferBinding bExp[1] = {{slot.ubo_expose, 0}};
            TextureBinding tExp[5] = {{scene_tex}, {lut_exposure_f16_},
                                      {tex_exp_}, {exposeHaloBaseTex}, {exposeHalfTex}};
            SamplerBinding sExp[1] = {{linear_sampler_}};
            enc.dispatchCompute(pso_expose_stream_, {bExp, tExp, sExp}, width_, height_, 1, 16, 16, 1);
        }

        if (stage == PipelineStage::Texture) encodeFlatDevelop(enc);

        // 2. Global 3-tier optical scatter pyramid + combine
        encodeGlobalScatterPyramid(enc);

        // 3. MTF blur (skipped completely when 5-tap inline bilinear MTF is fused into StreamDevelop!)
        if (mtfRad > 0 && !useInlineMtf) {
            if (useFastMtf2D) {
                BufferBinding bM2[1] = {{slot.ubo_mtf_h, 0}};
                TextureBinding tM2[3] = {{tex_exp_}, {tex_tmp_b_}, {useHalfDir ? tex_mtf_half_ : tex_tmp_a_}};
                enc.dispatchCompute(pso_mtf_2d_fast_, {bM2, tM2, {}}, width_, height_, 1, 16, 16, 1);
            } else {
                BufferBinding bMH[1] = {{slot.ubo_mtf_h, 0}};
                TextureBinding tMH[2] = {{tex_exp_}, {tex_tmp_a_}};
                enc.dispatchCompute(pso_blur_h16_, {bMH, tMH, {}}, width_, height_, 1, 128, 1, 1);

                if (!mtf.two_scale) {
                    BufferBinding bMV[1] = {{slot.ubo_mtf_v, 0}};
                    TextureBinding tMV[2] = {{tex_tmp_a_}, {tex_tmp_b_}};
                    enc.dispatchCompute(pso_blur_v16_, {bMV, tMV, {}}, width_, height_, 1, 4, 64, 1);
                } else if (mtf.secondary_radius <= 0) {
                    BufferBinding bMX[1] = {{slot.ubo_mtf_mix, 0}};
                    TextureBinding tMX[3] = {{tex_tmp_a_}, {tex_exp_}, {tex_tmp_b_}};
                    enc.dispatchCompute(pso_blur_v16_mix_, {bMX, tMX, {}}, width_, height_, 1, 4, 64, 1);
                } else {
                    BufferBinding bMV[1] = {{slot.ubo_mtf_v, 0}};
                    TextureBinding tMV[2] = {{tex_tmp_a_}, {tex_tmp_b_}};
                    enc.dispatchCompute(pso_blur_v16_, {bMV, tMV, {}}, width_, height_, 1, 4, 64, 1);
                    BufferBinding bH2[1] = {{slot.ubo_mtf_h2, 0}};
                    TextureBinding tH2[2] = {{tex_exp_}, {tex_tmp_a_}};
                    enc.dispatchCompute(pso_blur_h16_, {bH2, tH2, {}}, width_, height_, 1, 128, 1, 1);
                    BufferBinding bMX[1] = {{slot.ubo_mtf_mix, 0}};
                    TextureBinding tMX[3] = {{tex_tmp_a_}, {tex_tmp_b_}, {tex_exp_}};
                    enc.dispatchCompute(pso_blur_v16_mix_, {bMX, tMX, {}}, width_, height_, 1, 4, 64, 1);
                }
            }
        }
        if (useHalfDir && !writeHalfInExpose && !(mtfRad > 0 && useFastMtf2D)) {
            PyramidDownsampleParamsGPU dp{width_, height_, half_w_, half_h_};
            BufferBinding bDs[1] = {BufferBinding::inlineBytes(&dp, sizeof(dp))};
            TextureBinding tDs[2] = {{mtfSrcHandle}, {tex_mtf_half_}};
            enc.dispatchCompute(pso_downsample_, {bDs, tDs, {}}, half_w_, half_h_, 1, 16, 16, 1);
        }

        // 4. DIR adjacency pre-pass + separable diffusion blur (1/4-res at 4K or 1/2-res at >=1024px!)
        if (dirEnabled) {
            GpuTextureHandle preSrc = useQuarterDir ? tex_halo_base_ : (useHalfDir ? tex_mtf_half_ : mtfSrcHandle);
            GpuTextureHandle preDst = useQuarterDir ? tex_dir_qtr_a_ : (useHalfDir ? tex_dir_half_a_ : tex_tmp_a_);
            const GpuTextureHandle donorSrc = hasDonors ? donorExpTex : preSrc;
            if (hasDonors && stage != PipelineStage::Texture) encodeDonorExpose(enc);  // the flat develop has them already
            if (fusePreDir) {
                // Written by the scatter combine.
            } else if (useBakedPreDir) {
                encodeBakedPreDir(enc, preSrc, preDst);
            } else {
                BufferBinding bPD[2] = {{slot.ubo_pre_dir, 0}, {buf_film_hd_, 0}};
                TextureBinding tPD[4] = {{preSrc}, {haloFinalHandle}, {donorSrc}, {preDst}};
                enc.dispatchCompute(pso_pre_dir_, {bPD, tPD, {}}, dirW, dirH, 1, 16, 16, 1);
            }

            if (effDirRad > 0) encodeDirBlur(enc);
        }
    };

    const GpuTextureHandle devWriteTex = slot.tex_dev.valid() ? slot.tex_dev : tex_dev_shared_;
    auto stageParams = [&] {
        PipelineStageParamsGPU p{};
        p.width         = width_;
        p.height        = height_;
        p.carry_sign    = (stock_.material->polarity == FilmPolarity::Positive) ? -1.0f : 1.0f;
        p.bleach_bypass = (stock_.material->layout == DensityLayout::ColorCMY_Silver)
            ? std::clamp(cfg.simulate.bleach_bypass, 0.0f, 1.0f) : 0.0f;
        std::copy(cfg.interchange_base_d.begin(), cfg.interchange_base_d.end(), p.base_density);
        return p;
    };
    auto encodeStatsAndMeter = [&](IGpuCommandEncoder& enc, bool include_stats, bool include_meter) {
        if (!useFusedDeliver) {
            // Unfused develop into full-res density texture (small frames, CineonLog, or active medium MTF)
            if (!develops) {
                // The negative arrived developed: the host's frame is its density.
                const PipelineStageParamsGPU p = stageParams();
                BufferBinding b[1]  = {BufferBinding::inlineBytes(&p, sizeof(p))};
                TextureBinding t[2] = {{host_scene_tex}, {devWriteTex}};
                enc.dispatchCompute(pso_stage_in_, {b, t, {}}, width_, height_, 1, 16, 16, 1);
            } else if (is_mono_) {
                BufferBinding bM[3]  = {{slot.ubo_finalize, 0}, {buf_film_hd_, 0}, {boundAtlas->table_buf, 0}};
                TextureBinding tM[4] = {{mtfSrcHandle}, {haloFinalHandle}, {boundAtlas->atlas_tex}, {devWriteTex}};
                SamplerBinding sM[1] = {{boundAtlas->sampler}};
                enc.dispatchCompute(pso_dev_emulsion_mono_, {bM, tM, sM}, width_, height_, 1, 8, 8, 1);
            } else {
                BufferBinding bFin[3]  = {{slot.ubo_finalize, 0}, {buf_film_hd_, 0}, {boundAtlas->table_buf, 0}};
                TextureBinding tFin[5] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {boundAtlas->atlas_tex}, {devWriteTex}};
                SamplerBinding sFin[1] = {{boundAtlas->sampler}};
                enc.dispatchCompute(pso_dev_emulsion_u16_, {bFin, tFin, sFin}, width_, height_, 1, 8, 8, 1);
            }
            if (applyMediumMtf) {
                BufferBinding bMM[1] = {{slot.ubo_medium_mtf, 0}};
                TextureBinding tMM[2] = {{devWriteTex}, {tex_dev_mtf_}};
                enc.dispatchCompute(is_mono_ ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                    {bMM, tMM, {}}, width_, height_, 1, 16, 16, 1);
            }
        }
        if (use_fused_stream_ && (include_stats || include_meter)) {
            // Fast 1/4-res grain-free develop for 4K60 metering & stats (~0.18 ms!)
            if (is_mono_) {
                BufferBinding bMd[2] = {{slot.ubo_meter_dev, 0}, {buf_film_hd_, 0}};
                TextureBinding tMd[3] = {{meterOnTierA ? tierASrcHandle : mtfSrcHandle}, {haloFinalHandle}, {tex_dev_meter_}};
                SamplerBinding sMd[1] = {{linear_sampler_}};
                enc.dispatchCompute(pso_meter_dev_mono_, {bMd, tMd, sMd}, meter_w_, meter_h_, 1, 16, 16, 1);
            } else {
                BufferBinding bMd[2] = {{slot.ubo_meter_dev, 0}, {buf_film_hd_, 0}};
                TextureBinding tMd[4] = {{meterOnTierA ? tierASrcHandle : mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {tex_dev_meter_}};
                SamplerBinding sMd[1] = {{linear_sampler_}};
                enc.dispatchCompute(pso_meter_dev_color_, {bMd, tMd, sMd}, meter_w_, meter_h_, 1, 16, 16, 1);
            }
        }

        const GpuTextureHandle devForMeter = use_fused_stream_ ? tex_dev_meter_ : devWriteTex;
        if (include_stats) {
            constexpr uint64_t kHistBytes = (4 * 256 + 1) * sizeof(uint32_t);
            enc.clearBuffer(slot.buf_stats_hist, 0, kHistBytes);
            BufferBinding bSt[2] = {{slot.ubo_stats, 0}, {slot.buf_stats_hist, 0}};
            TextureBinding tSt[1] = {{devForMeter}};
            enc.dispatchCompute(is_mono_ ? pso_stats_mono_ : pso_stats_u16_,
                                {bSt, tSt, {}}, meterSurfW, meterSurfH, 1, 16, 16, 1);
        }
        if (include_meter) {
            BufferBinding bMg[2] = {{slot.ubo_meter_grid, 0}, {slot.buf_meter_grid, 0}};
            TextureBinding tMg[2] = {{devForMeter}, {lut_film_to_recv_}};
            enc.dispatchCompute(is_mono_ ? pso_meter_grid_mono_ : pso_meter_grid_,
                                {bMg, tMg, {}}, meterGridW * 8u, meterGridH * 8u, 1u, 8u, 8u, 1u);
        }
    };

    const bool streamHullActive = isSDRBoundedDeliveryActive(cfg.display);
    auto streamGamutHull = ctx_.runtime().lutCache().getOrBuildGamutHullTexture(
        static_cast<uint32_t>(resolveEffectiveLimitGamut(cfg.display)),
        cfg.display.code_lo, cfg.display.code_hi, streamHullActive);
    if (!streamGamutHull.valid()) {
        res.error = "failed to build stream gamut hull texture";
        return res;
    }
    SpectralLUTCache::ScopedPin pinStreamHull(ctx_.runtime().lutCache(), streamGamutHull);

    // Table-driven delivery. Left to the fused shaders: what depends on the pixel beyond exposure,
    // DIR and grain (carrier shadow, display dither, bleach-bypass silver grain).
    const bool bleachSilverGrain = applyGrain && boundAtlas->has_bleach_silver && sdp.bleach_bypass > 0.0f;
    uint64_t repackGrain = 0;
    bool useBakedDeliver = useFusedDeliver && use_fused_stream_ && !ofx_io &&
        (cfg.simulate.carrier_shadow_radius_px < 0.0f) && !bleachSilverGrain && cfg.display.dither_bits == 0u &&
        bakedDeliverReady;

    // The grain lattice's cells inside the frame, and a buffer that holds them. It grows only when
    // the frame gauge or the grain size makes for more cells than any frame before.
    GrainCellsParamsGPU grainCells{};
    if (useBakedDeliver) {
        const float sizeScale = std::max(sdp.grain.geom[2], 0.25f);
        const float px = static_cast<float>(width_)  / (std::max(sdp.grain.geom[0], 1.0f) * sizeScale * kGrainHexSpacingMM);
        const float py = static_cast<float>(height_) / (std::max(sdp.grain.geom[1], 1.0f) * sizeScale * kGrainHexSpacingMM);
        const float warp = 0.12f;  // evalEmulsionVoronoiSimplexStream bends the lattice by up to 0.11
        grainCells.origin_x  = static_cast<int32_t>(std::floor(-warp - 0.57735027f * (py + warp)));
        grainCells.origin_y  = static_cast<int32_t>(std::floor(-1.15470054f * warp));
        grainCells.width     = static_cast<uint32_t>(static_cast<int32_t>(std::floor(px + warp + 0.57735027f * warp)) + 2 - grainCells.origin_x);
        grainCells.height    = static_cast<uint32_t>(static_cast<int32_t>(std::floor(1.15470054f * (py + warp))) + 2 - grainCells.origin_y);
        grainCells.seed      = effSeed;
        grainCells.isotropic = sdp.grain.flags[1];

        const PackedGrainLayout layout = packedGrainLayout(std::max(sdp.grain.geom[0], 1.0f) * sizeScale, std::max(sdp.grain.geom[1], 1.0f) * sizeScale,
                                                           sdp.grain.flags[1] != 0u, boundAtlas->grid_side);
        PackGrainParamsGPU pack = layout.pack;
        grainCells.cell_px[0] = static_cast<float>(width_)  / px;
        grainCells.cell_px[1] = static_cast<float>(height_) / py;
        grainCells.mono    = is_mono_ ? 1u : 0u;
        grainCells.phases  = pack.phases;
        grainCells.tile[0] = static_cast<float>(pack.tile_w);
        grainCells.tile[1] = static_cast<float>(pack.tile_h);
        grainCells.border  = static_cast<float>(pack.border);
        useBakedDeliver = layout.fits;
        if (!is_mono_) { pack.scale = 1.0f / 12.8f; pack.bias = 0.5f; }  // ten bits over +-6.4 sigma
        const uint64_t packKey = std::max<uint64_t>(hashPod(pack, hashPod(boundAtlas->atlas_tex.id, 0x9AC4ull)), 1u);
        if (useBakedDeliver && applyGrain && packKey != packed_grain_hash_) {
            if (tex_grain_packed_.valid() && (pack.tile_w != packed_grain_.tile_w || pack.tile_h != packed_grain_.tile_h ||
                                              pack.phases != packed_grain_.phases || pack.border != packed_grain_.border)) {
                dev.destroyTexture(tex_grain_packed_);
                tex_grain_packed_ = {};
            }
            if (!tex_grain_packed_.valid()) {
                tex_grain_packed_ = frameTexture({4u * pack.phases * (pack.tile_w + 2u * pack.border), 4u * pack.phases * (pack.tile_h + 2u * pack.border), 1,
                                                       (is_mono_ || dev.backendKind() != GpuBackendKind::Metal) ? PixelFormat::RGBA16Float : PixelFormat::RGB10A2Unorm,
                                                       TextureDim::Tex2D, TextureUsage::Sampled | TextureUsage::Storage, "StreamGrainPacked"});
            }
            packed_grain_ = pack;
            packed_grain_hash_ = 0;
            repackGrain = packKey;
            useBakedDeliver = tex_grain_packed_.valid();
        }
    }
    if (bakedMediumMtf && !useBakedDeliver) {
        res.error = "failed to set up the grain tables";
        return res;
    }
    if (useBakedDeliver) {
        const uint64_t bytes = static_cast<uint64_t>(grainCells.width) * grainCells.height * sizeof(Float4);
        if (bytes > slot.grain_cells_bytes) {
            for (auto& s : slots_) {
                if (s.buf_grain_cells.valid()) dev.destroyBuffer(s.buf_grain_cells);
                s.buf_grain_cells   = dev.createBuffer({bytes, BufferUsage::Storage, "StreamGrainCells"});
                s.grain_cells_bytes = s.buf_grain_cells.valid() ? bytes : 0u;
                s.grain_cells_hash  = 0;
            }
            if (!slot.buf_grain_cells.valid()) {
                res.error = "failed to allocate the grain cell table";
                return res;
            }
        }
    }

    auto encodeBakedDeliver = [&](IGpuCommandEncoder& enc) {
        const auto& g = sdp.grain;
        const float* tableDMax = stock_.material->nominal_dmax.data();
        const bool grainOn = applyGrain && g.d_max_and_scale[3] > 0.0f;
        const float rho = std::clamp(g.geom[3], 0.0f, 0.999f);
        const bool mixLayers = rho > 1e-4f;

        BakeCurvesParamsGPU bc{};
        bc.width       = kBakedCurveWidth;
        bc.is_mono     = is_mono_ ? 1u : 0u;
        bc.has_grain   = grainOn ? 1u : 0u;
        bc.logh_min    = film_lh_min_;
        bc.logh_max    = film_lh_max_;
        bc.grain_scale = g.d_max_and_scale[3] * g.layer_scale_and_coarse[3];
        bc.rho         = (fastDeliverEligible && !bakedMediumMtf) ? 0.0f : rho;  // as the fused shader this stands in for
        for (int c = 0; c < 3; ++c) {
            bc.table_d_max[c] = std::max(tableDMax[is_mono_ ? 0 : c], 1e-4f);
            bc.grain_d_max[c] = g.d_max_and_scale[c];
            bc.layer_scale[c] = g.layer_scale_and_coarse[c];
        }
        if (!is_mono_) {
            // What the inhibition can reach: every coupler that adds to it spent, or every one that takes from it.
            const float* rows[3] = {dirEff.row0, dirEff.row1, dirEff.row2};
            const float* donors[3] = {dirEff.donor_w0, dirEff.donor_w1, dirEff.donor_w2};
            for (int c = 0; dirEnabled && c < 3; ++c) {
                float lo = 0.0f, hi = 1e-3f;
                for (int k = 0; k < 3; ++k) {
                    lo += std::min(rows[c][k], 0.0f);
                    hi += std::max(rows[c][k], 0.0f);
                    if (k < static_cast<int>(dirEff.donor_count)) {
                        lo += std::min(donors[k][c], 0.0f);
                        hi += std::max(donors[k][c], 0.0f);
                    }
                }
                bc.dir_lo[c] = lo;
                bc.dir_range[c] = hi - lo;
            }
            bc.dir_lo[3] = static_cast<float>(kBakedDirRows);
            bc.dir_range[3] = dirEnabled ? 1.0f : 0.0f;
        }
        const uint64_t curvesKey = std::max<uint64_t>(
            hashPod(prepared_neutral_dir_hash_, hashPod(boundAtlas->table_buf.id, hashPod(bc, 0xC0C0ull))), 1u);
        if (curvesKey != baked_curves_hash_) {
            BufferBinding b[3] = {BufferBinding::inlineBytes(&bc, sizeof(bc)), {buf_film_hd_, 0}, {boundAtlas->table_buf, 0}};
            TextureBinding t[1] = {{tex_baked_curves_}};
            enc.dispatchCompute(pso_bake_curves_, {b, t, {}}, kBakedCurveWidth, is_mono_ ? 1u : 3u * kBakedDirRows, 1, 64, 1, 1);
            if (!is_mono_ && grainOn) {
                BakeCurvesParamsGPU bl = bc;
                bl.width = kGrainLevelEntries;
                BufferBinding l[3] = {BufferBinding::inlineBytes(&bl, sizeof(bl)), {boundAtlas->table_buf, 0}, {buf_grain_levels_, 0}};
                enc.dispatchCompute(pso_bake_grain_levels_, {l, {}, {}}, kGrainLevelEntries, 1, 1, 64, 1, 1);
            }
            baked_curves_hash_ = curvesKey;
        }

        BakeDeliverParamsGPU bd{};
        bd.size[0] = is_mono_ ? kBakedDeliverMono : kBakedDeliverSide;
        bd.size[1] = bd.size[2] = is_mono_ ? 1u : kBakedDeliverSide;
        bd.size[3] = (cfg.display.transfer == DisplayTransfer::Linear) ? 1u : 0u;
        bd.film[0] = sdp.bleach_bypass;
        bd.film[1] = is_mono_ ? 1.0f : 0.0f;
        const uint64_t key = std::max<uint64_t>(
            hashPod(prepared_digital_lut_hash_, hashPod(streamGamutHull.id, hashPod(bd, deliverKey))), 1u);
        SamplerBinding linear[1] = {{linear_sampler_}};
        if (key != baked_deliver_hash_ && !bakedMediumMtf) {
            const BufferBinding params = BufferBinding::inlineBytes(&bd, sizeof(bd));
            if (prepared_medium_ == SessionMediumKind::DirectView) {
                BufferBinding b[2] = {params, {slot.ubo_deliver, 0}};
                TextureBinding t[3] = {{lut_print_to_xyz_f16_}, {streamGamutHull}, {tex_baked_deliver_}};
                enc.dispatchCompute(pso_bake_deliver_, {b, t, linear}, bd.size[0], bd.size[1], bd.size[2], 4, 4, 4);
            } else if (prepared_medium_ == SessionMediumKind::DigitalOutput) {
                BufferBinding b[3] = {params, {slot.ubo_deliver, 0}, {buf_film_hd_, 0}};
                TextureBinding t[3] = {{lut_film_to_recv_f16_}, {streamGamutHull}, {tex_baked_deliver_}};
                enc.dispatchCompute(pso_bake_deliver_, {b, t, linear}, bd.size[0], bd.size[1], bd.size[2], 4, 4, 4);
            } else {
                BufferBinding b[3] = {params, {slot.ubo_deliver, 0}, {buf_print_hd_, 0}};
                TextureBinding t[4] = {{lut_film_to_recv_f16_}, {lut_print_to_xyz_f16_}, {streamGamutHull}, {tex_baked_deliver_}};
                enc.dispatchCompute(pso_bake_deliver_, {b, t, linear}, bd.size[0], bd.size[1], bd.size[2], 4, 4, 4);
            }
            baked_deliver_hash_ = key;
        }

        if (repackGrain != 0u && packed_grain_hash_ != repackGrain) {
            BufferBinding b[1] = {BufferBinding::inlineBytes(&packed_grain_, sizeof(packed_grain_))};
            TextureBinding t[2] = {{boundAtlas->atlas_tex}, {tex_grain_packed_}};
            SamplerBinding s[1] = {{boundAtlas->sampler}};
            enc.dispatchCompute(pso_pack_grain_, {b, t, s}, 4u * packed_grain_.phases * (packed_grain_.tile_w + 2u * packed_grain_.border),
                                4u * packed_grain_.phases * (packed_grain_.tile_h + 2u * packed_grain_.border), 1, 8, 8, 1);
            packed_grain_hash_ = repackGrain;
        }
        if (grainOn) {
            const uint64_t cellsKey = std::max<uint64_t>(hashPod(grainCells, 0xCE115ull), 1u);
            if (cellsKey != slot.grain_cells_hash) {
                BufferBinding b[2] = {BufferBinding::inlineBytes(&grainCells, sizeof(grainCells)), {slot.buf_grain_cells, 0}};
                enc.dispatchCompute(pso_grain_cells_, {b, {}, {}}, grainCells.width, grainCells.height, 1, 8, 8, 1);
                slot.grain_cells_hash = cellsKey;
            }
            GrainAxesParamsGPU ax{};
            ax.count    = std::max(width_, height_);
            ax.origin_x = grainCells.origin_x;
            ax.origin_y = grainCells.origin_y;
            const float cell = std::max(g.geom[2], 0.25f) * kGrainHexSpacingMM;
            ax.cells_per_px[0] = 1.0f / (std::max(g.geom[0], 1.0f) * cell);
            ax.cells_per_px[1] = 1.0f / (std::max(g.geom[1], 1.0f) * cell);
            const uint64_t axesKey = std::max<uint64_t>(hashPod(ax, 0xA8E5ull), 1u);
            if (axesKey != grain_axes_hash_) {
                BufferBinding b[2] = {BufferBinding::inlineBytes(&ax, sizeof(ax)), {buf_grain_axes_, 0}};
                enc.dispatchCompute(pso_grain_axes_, {b, {}, {}}, ax.count, 1, 1, 64, 1, 1);
                grain_axes_hash_ = axesKey;
            }
        }

        StreamBakedParamsGPU p{};
        p.inv_size[0] = 1.0f / static_cast<float>(width_);
        p.inv_size[1] = 1.0f / static_cast<float>(height_);
        p.inv_size[2] = sdp.inline_mtf[3] * p.inv_size[0];
        p.inv_size[3] = sdp.inline_mtf[3] * p.inv_size[1];
        for (int c = 0; c < 3; ++c) {
            p.inline_mtf[c]     = sdp.inline_mtf[c];
            p.halo_weights[c]   = std::max(sdp.halo_weights[c], 0.0f);
            p.direct_weights[c] = std::max(sdp.direct_weights[c], 0.0f);
            const float n = static_cast<float>(bd.size[c]);
            p.table_scale[c] = (n - 1.0f) / n;
            p.table_bias[c]  = 0.5f / n;
        }
        p.inline_mtf[3]  = sdp.inline_mtf[3];
        p.table_scale[3] = static_cast<float>(bd.size[3]);
        const float w = static_cast<float>(kBakedCurveWidth);
        const float perLog10 = (w - 1.0f) / (w * std::max(film_lh_max_ - film_lh_min_, 1e-6f));
        p.curve_map[0] = 0.3010299957f * perLog10;
        p.curve_map[1] = 0.5f / w - film_lh_min_ * perLog10;
        for (int c = 0; c < 3; ++c) {
            // Down the middle of the layer's block of rows, half a texel in at either end.
            const float rows = static_cast<float>(kBakedDirRows);
            p.dir_map_scale[c] = dirEnabled ? (rows - 1.0f) / (3.0f * rows * bc.dir_range[c]) : 0.0f;
            p.dir_map_bias[c]  = (static_cast<float>(c) * rows + 0.5f) / (3.0f * rows) - bc.dir_lo[c] * p.dir_map_scale[c];
        }
        p.curve_map[3] = dirEnabled ? 1.0f : 0.0f;
        p.grain_geom[0] = static_cast<float>(kGrainLevelSteps);
        p.grain_geom[2] = static_cast<float>((effSeed & 63u) * 13u);
        p.grain_geom[3] = static_cast<float>(((effSeed >> 6u) & 63u) * 29u);
        if (mixLayers && !is_mono_) {
            p.grain_mix[0] = std::sqrt(1.0f - rho);
            p.grain_mix[1] = (std::sqrt(1.0f + 2.0f * rho) - p.grain_mix[0]) / 3.0f;
        }
        p.grain_flags[0] = grainOn ? 1u : 0u;
        p.grain_flags[1] = bakedMediumMtf ? 1u : 0u;
        const GpuTextureHandle drawTo = bakedMediumMtf ? tex_baked_density_ : target_tex;
        const GpuRenderPipelineHandle psoPlain = bakedMediumMtf ? pso_baked_density_ : pso_baked_deliver_;
        const GpuRenderPipelineHandle psoGrain = bakedMediumMtf ? pso_baked_density_grain_ : pso_baked_deliver_grain_;
        p.grain_cells[2] = static_cast<int32_t>(grainCells.width);
        p.grain_tile[0]  = static_cast<float>(packed_grain_.phases * (packed_grain_.tile_w + 2u * packed_grain_.border));
        p.grain_tile[1]  = static_cast<float>(packed_grain_.phases * (packed_grain_.tile_h + 2u * packed_grain_.border));
        p.grain_mix[2]   = 1.0f / packed_grain_.scale;
        p.grain_mix[3]   = -packed_grain_.bias / packed_grain_.scale;

        const BufferBinding b[4] = {BufferBinding::inlineBytes(&p, sizeof(p)), {slot.buf_grain_cells, 0}, {buf_grain_axes_, 0}, {buf_grain_levels_, 0}};
        if (is_mono_) {
            const GpuTextureHandle grainTex = tex_grain_packed_.valid() ? tex_grain_packed_ : tex_baked_curves_;
            TextureBinding t[5] = {{mtfSrcHandle}, {haloFinalHandle}, {tex_baked_curves_}, {tex_baked_deliver_}, {grainTex}};
            enc.drawFullscreenFragment(psoGrain, drawTo, {std::span<const BufferBinding>(b, 3), t, linear});
        } else if (grainOn) {
            TextureBinding t[6] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {tex_baked_curves_}, {tex_baked_deliver_}, {tex_grain_packed_}};
            enc.drawFullscreenFragment(psoGrain, drawTo, {b, t, linear});
        } else {
            TextureBinding t[5] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {tex_baked_curves_}, {tex_baked_deliver_}};
            enc.drawFullscreenFragment(psoPlain, drawTo, {std::span<const BufferBinding>(b, 1), t, linear});
        }
        if (bakedMediumMtf) {
            StreamDeliverMediumParamsGPU m = deliverMedium;
            m.inv_size[0] = p.inv_size[0];
            m.inv_size[1] = p.inv_size[1];
            m.inv_size[2] = static_cast<float>(mediumTaps);
            m.inv_size[3] = is_mono_ ? 1.0f : 0.0f;
            BufferBinding mb[3] = {BufferBinding::inlineBytes(&m, sizeof(m)), {slot.ubo_deliver, 0}, {buf_print_hd_, 0}};
            TextureBinding mt[4] = {{tex_baked_density_}, {lut_film_to_recv_f16_}, {lut_print_to_xyz_f16_}, {streamGamutHull}};
            enc.drawFullscreenFragment(pso_deliver_medium_, target_tex, {mb, mt, linear});
        }
    };

    auto encodeDeliver = [&](IGpuCommandEncoder& enc) {
        if (!prints) {
            const PipelineStageParamsGPU p = stageParams();
            BufferBinding b[1]  = {BufferBinding::inlineBytes(&p, sizeof(p))};
            TextureBinding t[3] = {{applyMediumMtf ? tex_dev_mtf_ : devWriteTex}, {tex_flat_dev_}, {host_scene_tex}};
            const size_t reads = (stage == PipelineStage::Texture) ? 3u : 1u;
            enc.drawFullscreenFragment(pso_stage_out_, target_tex, {b, std::span<const TextureBinding>(t, reads), {}});
            return;
        }
        if (useBakedDeliver) {
            encodeBakedDeliver(enc);
            return;
        }
        if (useFusedDeliver) {
            const bool useFastPso = fastDeliverEligible && !applyGrain &&
                                    (cfg.simulate.carrier_shadow_radius_px < 0.0f) &&
                                    pso_fused_deliver_fast_.valid();
            if (useFastPso) {
                SamplerBinding sFast[1] = {{linear_sampler_}};
                if (prepared_medium_ == SessionMediumKind::DirectView) {
                    BufferBinding bD[3] = {{slot.ubo_finalize, 0}, {slot.ubo_deliver, 0}, {buf_film_hd_, 0}};
                    TextureBinding tD[5] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {lut_print_to_xyz_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(pso_fused_deliver_fast_, target_tex, {bD, tD, sFast});
                    return;
                } else if (prepared_medium_ == SessionMediumKind::DigitalOutput) {
                    BufferBinding bD[3] = {{slot.ubo_finalize, 0}, {slot.ubo_deliver, 0}, {buf_film_hd_, 0}};
                    TextureBinding tD[5] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {lut_film_to_recv_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(pso_fused_deliver_fast_, target_tex, {bD, tD, sFast});
                    return;
                } else if (prepared_medium_ == SessionMediumKind::TransmissionPrint ||
                           prepared_medium_ == SessionMediumKind::ReflectionPaperColor ||
                           prepared_medium_ == SessionMediumKind::LabScan ||
                           prepared_medium_ == SessionMediumKind::Telecine) {
                    BufferBinding bD[4] = {{slot.ubo_finalize, 0}, {slot.ubo_deliver, 0}, {buf_film_hd_, 0}, {buf_print_hd_, 0}};
                    TextureBinding tD[6] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {lut_film_to_recv_f16_}, {lut_print_to_xyz_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(pso_fused_deliver_fast_, target_tex, {bD, tD, sFast});
                    return;
                }
            }
            const bool useFastGrainPso = !is_mono_ && fastDeliverEligible && applyGrain &&
                                         (cfg.simulate.carrier_shadow_radius_px < 0.0f) &&
                                         !(cfg.simulate.bleach_bypass > 1e-4f && boundAtlas->has_bleach_silver) &&
                                         pso_fused_deliver_grain_.valid();
            const GpuRenderPipelineHandle deliverPso = useFastGrainPso ? pso_fused_deliver_grain_ : pso_fused_deliver_;
            SamplerBinding sD[2] = {{linear_sampler_}, {boundAtlas->sampler}};
            if (prepared_medium_ == SessionMediumKind::DirectView) {
                BufferBinding bD[4] = {{slot.ubo_finalize, 0}, {slot.ubo_deliver, 0}, {buf_film_hd_, 0}, {boundAtlas->table_buf, 0}};
                if (is_mono_) {
                    TextureBinding tD[5] = {{mtfSrcHandle}, {haloFinalHandle}, {boundAtlas->atlas_tex}, {lut_print_to_xyz_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(deliverPso, target_tex, {bD, tD, sD});
                } else {
                    TextureBinding tD[6] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {boundAtlas->atlas_tex}, {lut_print_to_xyz_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(deliverPso, target_tex, {bD, tD, sD});
                }
            } else if (prepared_medium_ == SessionMediumKind::DigitalOutput) {
                BufferBinding bD[4] = {{slot.ubo_finalize, 0}, {slot.ubo_deliver, 0}, {buf_film_hd_, 0}, {boundAtlas->table_buf, 0}};
                if (is_mono_) {
                    TextureBinding tD[5] = {{mtfSrcHandle}, {haloFinalHandle}, {boundAtlas->atlas_tex}, {lut_film_to_recv_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(deliverPso, target_tex, {bD, tD, sD});
                } else {
                    TextureBinding tD[6] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {boundAtlas->atlas_tex}, {lut_film_to_recv_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(deliverPso, target_tex, {bD, tD, sD});
                }
            } else if (prepared_medium_ == SessionMediumKind::TransmissionPrint ||
                       prepared_medium_ == SessionMediumKind::ReflectionPaperColor ||
                       prepared_medium_ == SessionMediumKind::ReflectionPaperVC ||
                       prepared_medium_ == SessionMediumKind::LabScan ||
                       prepared_medium_ == SessionMediumKind::Telecine) {
                BufferBinding bD[5] = {{slot.ubo_finalize, 0}, {slot.ubo_deliver, 0}, {buf_film_hd_, 0}, {boundAtlas->table_buf, 0}, {buf_print_hd_, 0}};
                if (is_mono_) {
                    TextureBinding tD[6] = {{mtfSrcHandle}, {haloFinalHandle}, {boundAtlas->atlas_tex}, {lut_film_to_recv_f16_}, {lut_print_to_xyz_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(deliverPso, target_tex, {bD, tD, sD});
                } else {
                    TextureBinding tD[7] = {{mtfSrcHandle}, {haloFinalHandle}, {dirSrcHandle}, {boundAtlas->atlas_tex}, {lut_film_to_recv_f16_}, {lut_print_to_xyz_f16_}, {streamGamutHull}};
                    enc.drawFullscreenFragment(deliverPso, target_tex, {bD, tD, sD});
                }
            }
            return;
        }
        const GpuTextureHandle deliverSrcTex = applyMediumMtf ? tex_dev_mtf_ : devWriteTex;
        if (prepared_medium_ == SessionMediumKind::DirectView) {
            BufferBinding bD[1] = {{slot.ubo_deliver, 0}};
            TextureBinding tD[3] = {{deliverSrcTex}, {lut_print_to_xyz_}, {streamGamutHull}};
            enc.drawFullscreenFragment(pso_deliver_, target_tex, {bD, tD, {}});
        } else if (prepared_medium_ == SessionMediumKind::DigitalOutput) {
            BufferBinding bD[1] = {{slot.ubo_deliver, 0}};
            TextureBinding tD[3] = {{deliverSrcTex}, {lut_film_to_recv_}, {streamGamutHull}};
            enc.drawFullscreenFragment(pso_deliver_, target_tex, {bD, tD, {}});
        } else if (prepared_medium_ == SessionMediumKind::TransmissionPrint ||
                   prepared_medium_ == SessionMediumKind::ReflectionPaperColor ||
                   prepared_medium_ == SessionMediumKind::ReflectionPaperVC ||
                   prepared_medium_ == SessionMediumKind::LabScan ||
                   prepared_medium_ == SessionMediumKind::Telecine) {
            BufferBinding bD[2] = {{slot.ubo_deliver, 0}, {buf_print_hd_, 0}};
            TextureBinding tD[4] = {{deliverSrcTex}, {lut_film_to_recv_}, {lut_print_to_xyz_}, {streamGamutHull}};
            enc.drawFullscreenFragment(pso_deliver_, target_tex, {bD, tD, {}});
        }
    };

    auto updateEmaFromHist = [&]() {
        constexpr uint64_t kHistBytes = (4 * 256 + 1) * sizeof(uint32_t);
        uint32_t raw[4 * 256 + 1] = {};
        if (!dev.readbackBuffer(slot.buf_stats_hist, std::span<uint8_t>(reinterpret_cast<uint8_t*>(raw), kHistBytes))) {
            return;
        }
        std::array<std::array<uint32_t, 256>, 4> hist{};
        for (int c = 0; c < 4; ++c) std::memcpy(hist[c].data(), raw + c * 256, 256 * sizeof(uint32_t));
        res.current_stats = finalizeFilmStatsFromHistogram(hist, raw[1024], meterSurfW * meterSurfH, -0.34f, 4.76f);
        float alpha = singleFrameMeter ? 1.0f : std::clamp(cfg.ema_alpha, 0.01f, 1.0f);
        if (!has_ema_ || singleFrameMeter) {
            ema_stats_ = res.current_stats;
            has_ema_   = true;
        } else {
            auto blend = [&](std::array<float, 4>& dst, const std::array<float, 4>& src) {
                for (int c = 0; c < 4; ++c) dst[c] = (1.0f - alpha) * dst[c] + alpha * src[c];
            };
            blend(ema_stats_.p01_d,      res.current_stats.p01_d);
            blend(ema_stats_.p05_d,      res.current_stats.p05_d);
            blend(ema_stats_.p25_d,      res.current_stats.p25_d);
            blend(ema_stats_.p50_d,      res.current_stats.p50_d);
            blend(ema_stats_.p75_d,      res.current_stats.p75_d);
            blend(ema_stats_.p95_d,      res.current_stats.p95_d);
            blend(ema_stats_.p99_d,      res.current_stats.p99_d);
            blend(ema_stats_.mean_d,     res.current_stats.mean_d);
            blend(ema_stats_.log_mean_d, res.current_stats.log_mean_d);
            ema_stats_.valid_pixel_count = res.current_stats.valid_pixel_count;
            ema_stats_.total_pixel_count = res.current_stats.total_pixel_count;
        }
        const bool isNegDigitalRef = (prepared_medium_ == SessionMediumKind::DigitalOutput)
            && (cfg.digital_output.style != DigitalReferenceStyle::Legacy)
            && (stock_.material->polarity == FilmPolarity::Negative);
        if (prepared_medium_ == SessionMediumKind::DigitalOutput &&
            cfg.digital_output.style == DigitalReferenceStyle::AutoLevels) {
            if (stock_.material->polarity == FilmPolarity::Positive) {
                ema_ev_offset_ = solvePositiveAutoLevelsEV(ema_stats_, *stock_.material);
                ema_digital_shift_ = {0.0f, 0.0f, 0.0f};
            } else {
                const ResolvedFilmStock* unpushedPtr = unpushed_stock_ ? &(*unpushed_stock_) : &stock_;
                ema_digital_shift_ = solveDigitalAutoLevels(
                    ema_stats_, *stock_.material, unpushedPtr, ctx_.pack(), cfg.digital_output.callier_blend);
                ema_ev_offset_ = 0.0f;
            }
        } else if (isNegDigitalRef) {
            // Digital Reference ReferenceExposure / GradedPrint do not apply EMA EV offset
            ema_ev_offset_ = 0.0f;
            ema_digital_shift_ = {0.0f, 0.0f, 0.0f};
        } else if (prepared_medium_ == SessionMediumKind::DirectView &&
                   cfg.apply_ema_auto_exposure &&
                   stock_.material->polarity == FilmPolarity::Positive) {
            ema_ev_offset_ = solvePositiveAutoLevelsEV(ema_stats_, *stock_.material);
            ema_digital_shift_ = {0.0f, 0.0f, 0.0f};
        } else {
            ema_ev_offset_ = solveSessionAutoExposure(ema_stats_, *stock_.material,
                                                      ExposureReference::UnknownUncalibrated, prepared_medium_,
                                                      prepared_solver_profile_.has_receiver ? &prepared_solver_profile_ : nullptr);
            ema_digital_shift_ = {0.0f, 0.0f, 0.0f};
        }
    };

    double totalGpuMs = 0.0;
    bool ok = false;

    auto encodeIn = [&](IGpuCommandEncoder& enc) {
        if (ofx_io && develops) {
            enc.ofxMetalBufferToTexture(ofx_io->src_mtl_buffer, ofx_io->src_row_stride_bytes,
                                        ofx_io->flip_y, ofx_io->input_transfer_mode,
                                        ofx_io->input_mat3x3, host_scene_tex, ofx_io->flags);
        } else if (ofx_io) {
            enc.ofxMetalBufferToTexture(ofx_io->src_mtl_buffer, ofx_io->src_row_stride_bytes,
                                        ofx_io->flip_y, 0u, nullptr, host_scene_tex, 0u);  // density, as it is
        }
    };
    auto encodeOut = [&](IGpuCommandEncoder& enc) {
        if (ofx_io && stage != PipelineStage::Negative) {
            enc.ofxTextureToMetalBuffer(target_tex, ofx_io->dst_mtl_buffer, ofx_io->dst_row_stride_bytes,
                                        ofx_io->flip_y, ofx_io->output_transfer_mode,
                                        ofx_io->output_mat3x3, host_scene_tex, ofx_io->flags);
        } else if (ofx_io) {
            enc.ofxTextureToMetalBuffer(target_tex, ofx_io->dst_mtl_buffer, ofx_io->dst_row_stride_bytes,
                                        ofx_io->flip_y, 0u, nullptr, host_scene_tex, 0u);  // density, as it is
        }
    };

    auto solveLivePrintToneFromGrid = [&](uint32_t gW, uint32_t gH) -> PrintToneState {
        const size_t nCellsPlus1 = static_cast<size_t>(gW) * static_cast<size_t>(gH) + 1u;
        if (!dev.readbackBuffer(slot.buf_meter_grid,
                                std::span<uint8_t>(reinterpret_cast<uint8_t*>(meter_grid_scratch_.data()),
                                                   nCellsPlus1 * sizeof(Float4)))) {
            return {};
        }
        const float smoothAlpha = cfg.enable_temporal_stats ? std::clamp(cfg.ema_alpha, 0.02f, 1.0f) : 1.0f;
        if (prepared_medium_ == SessionMediumKind::DigitalOutput && prepared_digital_lab_tone_) {
            auto rawMetrics = PrintToneSolver::extractDigitalRefMetricsFromGrid(
                std::span<const Float4>(meter_grid_scratch_.data(), nCellsPlus1),
                gW, gH, digital_anchor_lh_, prepared_digital_k_per_stop_,
                false, is_mono_, cfg.print_tone.explicit_meter_rect);
            auto smoothMetrics = tone_smoother_.update(rawMetrics, smoothAlpha);
            return PrintToneSolver::solveDigitalReferenceTone(
                smoothMetrics, prepared_digital_k_per_stop_, cfg.print_tone,
                cfg.digital_output.shadow_detail, cfg.digital_output.highlight_detail,
                false, is_mono_);
        }
        auto rawMetrics = PrintToneSolver::extractMetricsFromGrid(
            std::span<const Float4>(meter_grid_scratch_.data(), nCellsPlus1),
            gW, gH, stream_paper_cal_, false, cfg.print_tone.explicit_meter_rect);
        auto smoothMetrics = tone_smoother_.update(rawMetrics, smoothAlpha);

        // Timing Authority (Blocker 3): solver owns base exposure; user trim arrives via cfg.print_tone.user_trim_ev.
        const bool isRa4 = (prepared_medium_ == SessionMediumKind::ReflectionPaperColor);
        const float shDet = isRa4 ? cfg.paper_color.shadow_detail : cfg.transmission_print.shadow_detail;
        const float hiDet = isRa4 ? cfg.paper_color.highlight_detail : cfg.transmission_print.highlight_detail;
        return PrintToneSolver::solveFromMetrics(smoothMetrics, stream_paper_cal_, cfg.print_tone,
                                                 shDet, hiDet, isRa4 ? prepared_surface_refl_ : 0.0f,
                                                 isRa4, false);
    };

    PrintToneState activeStreamTone{};
    if (cfg.print_tone.use_supplied_state && cfg.print_tone.supplied_state.valid) {
        activeStreamTone = cfg.print_tone.supplied_state;
    } else if (isFixedPrintTone) {
        if (prepared_medium_ == SessionMediumKind::DigitalOutput && prepared_digital_lab_tone_) {
            activeStreamTone = PrintToneSolver::solveDigitalReferenceTone(
                {}, prepared_digital_k_per_stop_, cfg.print_tone,
                cfg.digital_output.shadow_detail, cfg.digital_output.highlight_detail,
                false, is_mono_);
        } else {
            const bool isRa4 = (prepared_medium_ == SessionMediumKind::ReflectionPaperColor);
            const float shDet = isRa4 ? cfg.paper_color.shadow_detail : cfg.transmission_print.shadow_detail;
            const float hiDet = isRa4 ? cfg.paper_color.highlight_detail : cfg.transmission_print.highlight_detail;
            activeStreamTone = PrintToneSolver::solveFromMetrics(
                {}, stream_paper_cal_, cfg.print_tone,
                shDet, hiDet, isRa4 ? prepared_surface_refl_ : 0.0f, isRa4, false);
        }
    } else if (!wantsPrintTone && isPrintToneMedium && stream_paper_cal_.valid) {
        const bool wantBpcOrWhite =
            (cfg.print_tone.bpc_mode == 1) ||
            (isSDRBoundedDeliveryActive(cfg.display) && cfg.print_tone.bpc_mode != 0);
        if (wantBpcOrWhite) {
            const bool isRa4 = (prepared_medium_ == SessionMediumKind::ReflectionPaperColor);
            activeStreamTone.bpc = stream_paper_cal_.buildViewingBpc(
                cfg.print_tone.bpc_mode, isRa4 ? prepared_surface_refl_ : 0.0f, isRa4);
            activeStreamTone.medium_white_oklab = stream_paper_cal_.white_oklab_ab;
            activeStreamTone.valid = true;
        }
    }

    const bool applyPosAutoLevels = wantsDigitalAutoLevels && (stock_.material->polarity == FilmPolarity::Positive);

    // Optional per-pass GPU profiler (env-gated FOTUFILM_VOGEL_STREAM_PROFILE=1). Each pass runs in a
    // command buffer of its own, so the sum is above what the frame takes.
    static const bool kProfileStream = (std::getenv("FOTUFILM_VOGEL_STREAM_PROFILE") != nullptr &&
                                        std::getenv("FOTUFILM_VOGEL_STREAM_PROFILE")[0] == '1');
    if (kProfileStream && (asyncExternal ? (frame_index_ == 60u) : (frame_index_ == 0u || frame_index_ == 5u))) {
        auto timePass = [&](const std::function<void(IGpuCommandEncoder&)>& fn) -> double {
            DispatchStats st{};
            dev.submitOnQueue(extQueue, true, fn, &st);
            return st.gpu_ms;
        };
        double tExp = timePass([&](IGpuCommandEncoder& enc) {
            if (lensPass) lensPass->encode(enc);
            if (useBakedExpose) {
                encodeBakedExpose(enc);
            } else if (useYCbCr) {
                BufferBinding bExp[1] = {{slot.ubo_expose, 0}};
                TextureBinding tExp[6] = {{ycbcr->luma_tex}, {ycbcr->chroma_tex}, {lut_exposure_f16_},
                                          {tex_exp_}, {exposeHaloBaseTex}, {exposeHalfTex}};
                SamplerBinding sExp[1] = {{linear_sampler_}};
                enc.dispatchCompute(pso_expose_stream_ycbcr_, {bExp, tExp, sExp}, width_, height_, 1, 16, 16, 1);
            } else if (leakPass.active()) {
                leakPass.dispatch(enc, up, scene_tex, lut_exposure_, tex_exp_);
            } else {
                BufferBinding bExp[1] = {{slot.ubo_expose, 0}};
                TextureBinding tExp[5] = {{scene_tex}, {lut_exposure_f16_},
                                          {tex_exp_}, {exposeHaloBaseTex}, {exposeHalfTex}};
                SamplerBinding sExp[1] = {{linear_sampler_}};
                enc.dispatchCompute(pso_expose_stream_, {bExp, tExp, sExp}, width_, height_, 1, 16, 16, 1);
            }
        });
        double tHalo = timePass([&](IGpuCommandEncoder& enc) {
            encodeGlobalScatterPyramid(enc);
        });
        double tMtf = 0.0;
        if (mtfRad > 0 && !useInlineMtf) {
            tMtf = timePass([&](IGpuCommandEncoder& enc) {
                if (useFastMtf2D) {
                    BufferBinding bM2[1] = {{slot.ubo_mtf_h, 0}};
                    TextureBinding tM2[3] = {{tex_exp_}, {tex_tmp_b_}, {useHalfDir ? tex_mtf_half_ : tex_tmp_a_}};
                    enc.dispatchCompute(pso_mtf_2d_fast_, {bM2, tM2, {}}, width_, height_, 1, 16, 16, 1);
                } else {
                    BufferBinding bMH[1] = {{slot.ubo_mtf_h, 0}};
                    TextureBinding tMH[2] = {{tex_exp_}, {tex_tmp_a_}};
                    enc.dispatchCompute(pso_blur_h16_, {bMH, tMH, {}}, width_, height_, 1, 128, 1, 1);
                    BufferBinding bMV[1] = {{slot.ubo_mtf_v, 0}};
                    TextureBinding tMV[2] = {{tex_tmp_a_}, {tex_tmp_b_}};
                    enc.dispatchCompute(pso_blur_v16_, {bMV, tMV, {}}, width_, height_, 1, 4, 64, 1);
                }
            });
        }
        double tPreDir = 0.0, tDirBlur = 0.0;
        if (dirEnabled) {
            tPreDir = timePass([&](IGpuCommandEncoder& enc) {
                GpuTextureHandle preSrc = useQuarterDir ? tex_halo_base_ : (useHalfDir ? tex_mtf_half_ : mtfSrcHandle);
                GpuTextureHandle preDst = useQuarterDir ? tex_dir_qtr_a_ : (useHalfDir ? tex_dir_half_a_ : tex_tmp_a_);
                const GpuTextureHandle donorSrc = hasDonors ? donorExpTex : preSrc;
                if (hasDonors) encodeDonorExpose(enc);
                if (fusePreDir) return;
                if (useBakedPreDir) {
                    encodeBakedPreDir(enc, preSrc, preDst);
                    return;
                }
                BufferBinding bPD[2] = {{slot.ubo_pre_dir, 0}, {buf_film_hd_, 0}};
                TextureBinding tPD[4] = {{preSrc}, {haloFinalHandle}, {donorSrc}, {preDst}};
                enc.dispatchCompute(pso_pre_dir_, {bPD, tPD, {}}, dirW, dirH, 1, 16, 16, 1);
            });
            if (effDirRad > 0) {
                tDirBlur = timePass([&](IGpuCommandEncoder& enc) { encodeDirBlur(enc); });
            }
        }
        double tStatsMeter = 0.0;
        if (useStats || wantsLivePrintMeter) {
            tStatsMeter = timePass([&](IGpuCommandEncoder& enc) {
                encodeStatsAndMeter(enc, useStats, wantsLivePrintMeter);
            });
            if (useStats) updateEmaFromHist();
            if (wantsLivePrintMeter) activeStreamTone = solveLivePrintToneFromGrid(meterGridW, meterGridH);
        }
        float activeEvOffsetP = (effectiveApplyEmaAuto || applyPosAutoLevels)
            ? (ema_ev_offset_ * (applyPosAutoLevels ? 1.0f : cfg.ema_target_ev_strength)) : 0.0f;
        std::array<float, 3> activeShiftP = (wantsDigitalAutoLevels && !applyPosAutoLevels)
            ? ema_digital_shift_ : std::array<float, 3>{0.0f, 0.0f, 0.0f};
        uploadDeliverUbo(activeEvOffsetP, activeShiftP, activeStreamTone);
        double tDeliver = timePass([&](IGpuCommandEncoder& enc) { encodeDeliver(enc); });
        const bool fastFragUsed = useFusedDeliver && fastDeliverEligible &&
                                  (cfg.simulate.carrier_shadow_radius_px < 0.0f) &&
                                  ((!applyGrain && pso_fused_deliver_fast_.valid()) ||
                                   (!is_mono_ && applyGrain && !(cfg.simulate.bleach_bypass > 1e-4f && boundAtlas->has_bleach_silver) && pso_fused_deliver_grain_.valid()));
        std::printf("[VogelProfile] %ux%u stock=%s med=%d grain=%d ycbcr=%d fused=%d baked=%d/%d fastFrag=%d dirMode=%d inlineMtf=%d(wide=%d) mtf2d=%d(r=%d,2s=%d,r2=%d) dir(r=%d) stats=%d meter=%d | "
                    "exp=%.2f halo=%.2f mtf=%.2f preDir=%.2f dirB=%.2f statsM=%.2f deliv=%.2f SUM=%.2f ms\n",
                    width_, height_, prepared_stock_id_.c_str(), static_cast<int>(prepared_medium_), applyGrain ? 1 : 0,
                    useYCbCr ? 1 : 0, useFusedDeliver ? 1 : 0, useBakedExpose ? 1 : 0, useBakedDeliver ? 1 : 0, fastFragUsed ? 1 : 0,
                    useQuarterDir ? 4 : (useHalfDir ? 2 : 1), useInlineMtf ? 1 : 0, wideMtfSplit.active ? 1 : 0, useFastMtf2D ? 1 : 0,
                    mtfRad, mtf.two_scale ? 1 : 0, mtf.secondary_radius, effDirRad,
                    useStats ? 1 : 0, wantsLivePrintMeter ? 1 : 0,
                    tExp, tHalo, tMtf, tPreDir, tDirBlur, tStatsMeter, tDeliver,
                    tExp + tHalo + tMtf + tPreDir + tDirBlur + tStatsMeter + tDeliver);
        std::printf("[VogelProfile]   scatter tiers A %ux%u B %ux%u C %ux%u | near turbidity r=%d inline=%d, wide turbidity r=%d, near halo r=%d, base halo r=%d, wide mtf=%d\n",
                    scatter_a_w_, scatter_a_h_, halo_base_w_, halo_base_h_, halo_w_, halo_h_,
                    scatter.active_turb_near ? sBlurs.bh_tn.radius : -1, fuseTnInCombine ? 1 : 0,
                    scatter.active_turb_wide ? sBlurs.bh_tw.radius : -1, scatter.active_halo_near ? sBlurs.bh_hn.radius : -1,
                    scatter.active_halo_base ? sBlurs.bh_hb.radius : -1, wideMtfSplit.active ? 1 : 0);
        std::fflush(stdout);
    }

    if (asyncExternal) {
        // Async single-command-buffer camera path: harvest previous completed ring slot's stats/meter
        // BEFORE overwriting this slot's buffers, then encode all passes with ZERO waitUntilCompleted!
        if (slot.has_pending_stats) {
            updateEmaFromHist();
            slot.has_pending_stats = false;
        }
        if (slot.has_pending_meter) {
            last_stream_tone_state_ = solveLivePrintToneFromGrid(slot.pending_meter_w, slot.pending_meter_h);
            slot.has_pending_meter = false;
        }
        if (wantsLivePrintMeter && last_stream_tone_state_.valid) {
            activeStreamTone = last_stream_tone_state_;
        }
        float activeEvOffset = (effectiveApplyEmaAuto || applyPosAutoLevels)
            ? (ema_ev_offset_ * (applyPosAutoLevels ? 1.0f : cfg.ema_target_ev_strength))
            : 0.0f;
        std::array<float, 3> activeShift = (wantsDigitalAutoLevels && !applyPosAutoLevels)
            ? ema_digital_shift_ : std::array<float, 3>{0.0f, 0.0f, 0.0f};
        uploadDeliverUbo(activeEvOffset, activeShift, activeStreamTone);

        // Meter every 2nd frame on 60 fps async live camera (30 Hz metering for smooth EMA tone state),
        // or as often as the host asks, except on the first ring cycle so initial metering settles immediately.
        const uint32_t meterInterval = (cfg.meter_interval_frames > 0u) ? cfg.meter_interval_frames : 2u;
        const bool runAsyncMeter = wantsLivePrintMeter &&
            ((frame_index_ < slots_.size()) || ((frame_index_ % meterInterval) == 0u));
        ok = dev.encodeIntoExternalCommandBuffer(external_mtl_cmd_buf, [&](IGpuCommandEncoder& enc) {
            encodeUpstreamAndSpatial(enc);
            encodeStatsAndMeter(enc, useStats, runAsyncMeter);
            encodeDeliver(enc);
        });
        if (!ok) { res.error = "GPU encode failed on external Metal command buffer"; return res; }
        slot.has_pending_stats = useStats;
        slot.has_pending_meter = runAsyncMeter;
        slot.pending_meter_w   = meterGridW;
        slot.pending_meter_h   = meterGridH;
    } else {
        // Sync / OFX path:
        // Use 1-frame-lagged PrintTone on steady-state frames when temporal smoothing is enabled (ema_alpha < 0.999)
        // so only frame 0 splits into 2 submits!
        const bool lagPrintTone = wantsLivePrintMeter && use_fused_stream_ &&
            cfg.enable_temporal_stats && (cfg.ema_alpha < 0.999f) && last_stream_tone_state_.valid;
        const bool needTwoPassMeter = (wantsLivePrintMeter && !lagPrintTone) ||
            (wantsAutoMeter && useStats && (!has_ema_ || singleFrameMeter));

        if (needTwoPassMeter) {
            DispatchStats st1{}, st2{};
            const bool incStats = useStats;
            ok = dev.submitOnQueue(extQueue, true, [&](IGpuCommandEncoder& enc) {
                encodeIn(enc);
                encodeUpstreamAndSpatial(enc);
                encodeStatsAndMeter(enc, incStats, wantsLivePrintMeter);
            }, &st1);
            totalGpuMs += st1.gpu_ms;
            if (!ok) { res.error = "GPU submit failed during initial stream develop/stats"; return res; }

            if (incStats) updateEmaFromHist();
            if (wantsLivePrintMeter) {
                activeStreamTone = solveLivePrintToneFromGrid(meterGridW, meterGridH);
            }
            float activeEvOffset = (effectiveApplyEmaAuto || applyPosAutoLevels)
                ? (ema_ev_offset_ * (applyPosAutoLevels ? 1.0f : cfg.ema_target_ev_strength))
                : 0.0f;
            std::array<float, 3> activeShift = (wantsDigitalAutoLevels && !applyPosAutoLevels)
                ? ema_digital_shift_ : std::array<float, 3>{0.0f, 0.0f, 0.0f};
            uploadDeliverUbo(activeEvOffset, activeShift, activeStreamTone);

            ok = dev.submitOnQueue(extQueue, waitGpu, [&](IGpuCommandEncoder& enc) {
                encodeDeliver(enc);
                encodeOut(enc);
            }, &st2);
            totalGpuMs += st2.gpu_ms;
            if (!ok) { res.error = "GPU submit failed during initial stream delivery"; return res; }
        } else {
            if (lagPrintTone) {
                activeStreamTone = last_stream_tone_state_;
            }
            float activeEvOffset = (effectiveApplyEmaAuto || applyPosAutoLevels)
                ? (ema_ev_offset_ * (applyPosAutoLevels ? 1.0f : cfg.ema_target_ev_strength))
                : 0.0f;
            std::array<float, 3> activeShift = (wantsDigitalAutoLevels && !applyPosAutoLevels)
                ? ema_digital_shift_ : std::array<float, 3>{0.0f, 0.0f, 0.0f};
            uploadDeliverUbo(activeEvOffset, activeShift, activeStreamTone);

            const bool syncForStats = useStats && (waitGpu || wantsAutoMeter);
            const bool syncForMeter = wantsLivePrintMeter && waitGpu;
            DispatchStats st{};
            ok = dev.submitOnQueue(extQueue, (syncForStats || syncForMeter) ? true : waitGpu, [&](IGpuCommandEncoder& enc) {
                encodeIn(enc);
                encodeUpstreamAndSpatial(enc);
                encodeStatsAndMeter(enc, syncForStats, syncForMeter);
                encodeDeliver(enc);
                encodeOut(enc);
            }, &st);
            totalGpuMs = st.gpu_ms;
            if (!ok) { res.error = "GPU submit failed during stream frame"; return res; }

            if (syncForStats) updateEmaFromHist();
            if (syncForMeter) activeStreamTone = solveLivePrintToneFromGrid(meterGridW, meterGridH);
        }
    }

    last_stream_tone_state_ = activeStreamTone;
    res.ok                 = true;
    res.frame_index        = frame_index_;
    res.ring_slot          = slotIdx;
    res.effective_seed     = effSeed;
    res.gpu_ms             = totalGpuMs;
    res.smoothed_ev_offset = wantsPrintTone ? activeStreamTone.solved_shift_ev : ema_ev_offset_;
    res.ema_stats          = ema_stats_;
    res.print_tone_state   = activeStreamTone;

    ++frame_index_;
    dropSpareTextures();
    return res;
}

// ============================================================================
// LiveScanSession (Zero-Alloc Real-Time Negative/Scan Live Preview)
// ============================================================================
namespace {

uint64_t computeLivePrepKey(uint32_t width,
                            uint32_t height,
                            PixelFormat input_format,
                            PixelFormat output_format,
                            const UnifiedGraphConfig& g) noexcept
{
    uint64_t h = 0x11FE5CA01ull;
    auto mix = [&](const auto& v) { h = hashPod(v, h); };
    mix(width);
    mix(height);
    mix(input_format);
    mix(output_format);
    mix(g.scanner.tier);
    h = fnv1a(g.scanner.target_stock_id.data(), g.scanner.target_stock_id.size(), h);
    mix(g.scanner.generic_family);
    mix(g.scanner.backlight_kind);
    mix(g.scanner.sensor_kind);
    if (g.scanner.backlight_kind == ScannerBacklightKind::CustomSpectrum) {
        mix(g.scanner.custom_lamp);
    }
    if (g.scanner.sensor_kind == ScannerSensorKind::CustomSensitivities) {
        mix(g.scanner.custom_sensor);
    }
    mix(g.scanner.use_custom_effective_response);
    if (g.scanner.use_custom_effective_response) {
        mix(g.scanner.custom_effective_response);
    }
    mix(g.scanner.force_linear_unmix);
    mix(g.scanner.use_custom_unmix_matrix);

    mix(g.medium);
    const bool toneEnabled = (g.print_tone.mode != PrintToneMode::Off);
    const bool forceBpc = (g.print_tone.bpc_mode == 1);
    const bool sdrHull = isSDRBoundedDeliveryActive(g.display);
    const uint32_t limGamut = static_cast<uint32_t>(resolveEffectiveLimitGamut(g.display));
    mix(toneEnabled);
    mix(forceBpc);
    mix(sdrHull);
    mix(limGamut);
    mix(g.display.code_lo);
    mix(g.display.code_hi);

    if (g.medium == SessionMediumKind::DirectView) {
        mix(g.direct_view.backlight_kelvin);
        mix(g.direct_view.normalize_to_clear_base);
        mix(g.direct_view.adapt_to_d65);
        mix(g.direct_view.adapt_to_midgrey);
        mix(g.direct_view.negative_viewing_mode);
        mix(g.direct_view.callier_blend);
    } else if (g.medium == SessionMediumKind::DigitalOutput) {
        mix(g.digital_output.style);
        mix(g.digital_output.callier_blend);
        mix(g.digital_output.receiver_bands_nm);
    } else if (g.medium == SessionMediumKind::TransmissionPrint) {
        h = fnv1a(g.transmission_print.print_id.data(), g.transmission_print.print_id.size(), h);
        mix(g.transmission_print.callier_blend);
        mix(g.transmission_print.print_correction);
        mix(g.transmission_print.use_additive_printer);
        mix(g.transmission_print.use_custom_printer_lamp);
        if (g.transmission_print.use_custom_printer_lamp) {
            mix(g.transmission_print.custom_printer_lamp);
        }
        mix(g.transmission_print.use_xenon_viewing_lamp);
        mix(g.transmission_print.viewing_kelvin);
        mix(g.transmission_print.adapt_to_lad_white);
        mix(g.transmission_print.viewing_flare);
        if (g.transmission_print.use_additive_printer && !g.transmission_print.use_custom_printer_lamp) {
            mix(g.transmission_print.printer_lights_rgb);
        }
    } else if (g.medium == SessionMediumKind::ReflectionPaperColor) {
        h = fnv1a(g.paper_color.paper_id.data(), g.paper_color.paper_id.size(), h);
        mix(g.paper_color.enlarger_kelvin);
        mix(g.paper_color.viewing_kelvin);
        mix(g.paper_color.callier_blend);
        mix(g.paper_color.print_correction);
        const bool useSub = g.paper_color.use_paper_substrate || (g.paper_color.surface_reflectance > 0.0f);
        const float effRefl = std::clamp(g.paper_color.surface_reflectance, 0.0f, 0.25f);
        mix(useSub);
        mix(effRefl);
        mix(g.paper_color.viewing_flare);
        mix(g.paper_color.use_printer_profile);
        if (g.paper_color.use_printer_profile) {
            mix(g.paper_color.printer_magenta);
            mix(g.paper_color.printer_yellow);
        }
    } else if (g.medium == SessionMediumKind::LabScan || g.medium == SessionMediumKind::Telecine) {
        const float curLook = (g.medium == SessionMediumKind::Telecine)
            ? 0.0f : std::clamp(g.scan_print.lab_scan_look, 0.0f, 1.0f);
        mix(g.scan_print.callier_blend);
        mix(curLook);
        mix(g.scan_print.print_correction);
        mix(g.scan_print.timing_scale);
        mix(g.simulate.match_working_white_balance);
    }
    return h;
}

uint64_t computeLiveScannerKey(uint32_t width,
                               uint32_t height,
                               bool srgb_input,
                               const ScannerConfig& s) noexcept
{
    uint64_t h = 0x5CA011FEull;
    auto mix = [&](const auto& v) { h = hashPod(v, h); };
    mix(width);
    mix(height);
    mix(srgb_input);
    mix(s.tier);
    h = fnv1a(s.target_stock_id.data(), s.target_stock_id.size(), h);
    mix(s.generic_family);
    mix(s.backlight_kind);
    mix(s.sensor_kind);
    if (s.backlight_kind == ScannerBacklightKind::CustomSpectrum) mix(s.custom_lamp);
    if (s.sensor_kind == ScannerSensorKind::CustomSensitivities) mix(s.custom_sensor);
    mix(s.anchor_mode);
    mix(s.flat_field_gain);
    mix(s.stray_light_rgb);
    mix(s.clear_base_rgb);
    mix(s.scanner_callier_alpha);
    mix(s.color_separation);
    mix(s.use_custom_effective_response);
    if (s.use_custom_effective_response) mix(s.custom_effective_response);
    mix(s.use_custom_unmix_matrix);
    if (s.use_custom_unmix_matrix) mix(s.custom_unmix_matrix);
    mix(s.force_linear_unmix);
    mix(s.uniform_separation_blend);
    mix(s.unmix_density_scale);
    mix(s.record_gains);
    mix(s.dye_peaks_scale);
    mix(s.has_balance_lut);
    if (s.has_balance_lut) {
        mix(s.balance_max_d);
        mix(s.balance_lut);
    }
    mix(s.use_sample_bounds);
    if (s.use_sample_bounds) {
        mix(s.min_sample_rgb);
        mix(s.max_sample_rgb);
        mix(s.opaque_density);
    }
    mix(s.chroma_denoise);
    mix(s.luma_denoise);
    mix(s.denoise_detail);
    mix(s.denoise_size);
    return h;
}

} // namespace

LiveScanSession::LiveScanSession(RenderContext& ctx)
    : ctx_(ctx)
{}

LiveScanSession::~LiveScanSession() {
    releaseResources();
}

void LiveScanSession::resetToneState() noexcept {
    has_tone_state_      = false;
    tone_smoother_.reset();
    last_smooth_metrics_ = {};
    last_tone_state_     = {};
}

void LiveScanSession::releaseResources() {
    auto& dev = ctx_.device();
    pin_film_to_recv_ = {};
    pin_print_to_xyz_ = {};
    pin_gamut_hull_   = {};
    lut_film_to_recv_ = {};
    lut_print_to_xyz_ = {};
    lut_gamut_hull_   = {};

    if (tex_in_.valid())         { dev.destroyTexture(tex_in_);         tex_in_ = {}; }
    if (tex_dev_a_.valid())      { dev.destroyTexture(tex_dev_a_);      tex_dev_a_ = {}; }
    if (tex_dev_b_.valid())      { dev.destroyTexture(tex_dev_b_);      tex_dev_b_ = {}; }
    if (tex_out_.valid())        { dev.destroyTexture(tex_out_);        tex_out_ = {}; }
    if (ubo_unmix_.valid())      { dev.destroyBuffer(ubo_unmix_);       ubo_unmix_ = {}; }
    if (buf_mono_lut_.valid())   { dev.destroyBuffer(buf_mono_lut_);    buf_mono_lut_ = {}; }
    for (auto& b : ubo_denoise_) {
        if (b.valid()) { dev.destroyBuffer(b); b = {}; }
    }
    if (ubo_meter_grid_.valid()) { dev.destroyBuffer(ubo_meter_grid_);  ubo_meter_grid_ = {}; }
    if (buf_meter_grid_.valid()) { dev.destroyBuffer(buf_meter_grid_);  buf_meter_grid_ = {}; }
    if (ubo_medium_mtf_.valid()) { dev.destroyBuffer(ubo_medium_mtf_);  ubo_medium_mtf_ = {}; }
    if (ubo_deliver_.valid())    { dev.destroyBuffer(ubo_deliver_);     ubo_deliver_ = {}; }
    if (buf_print_hd_.valid())   { dev.destroyBuffer(buf_print_hd_);    buf_print_hd_ = {}; }

    material_.reset();
    resolved_stock_.reset();
    print_mat_.reset();
    cached_scan_ = {};
    cached_scan_key_ = 0;
    paper_cal_ = {};
    prepared_ = false;
    prep_key_ = 0;
    frame_index_ = 0;
    resetToneState();
}

bool LiveScanSession::prepare(uint32_t width,
                              uint32_t height,
                              PixelFormat input_format,
                              PixelFormat output_format,
                              const UnifiedGraphConfig& graph)
{
    last_error_.clear();
    if (width == 0 || height == 0 || width > 16384u || height > 16384u) {
        last_error_ = "invalid dimensions " + std::to_string(width) + "x" + std::to_string(height);
        return false;
    }
    if (graph.medium == SessionMediumKind::ReflectionPaperVC) {
        last_error_ = "ReflectionPaperVC is not supported in LiveScanSession";
        return false;
    }
    if (input_format != PixelFormat::RGBA8Unorm &&
        input_format != PixelFormat::BGRA8Unorm &&
        input_format != PixelFormat::RGBA16Float &&
        input_format != PixelFormat::RGBA32Float) {
        last_error_ = "unsupported live scan input pixel format";
        return false;
    }
    if (output_format != PixelFormat::RGBA8Unorm &&
        output_format != PixelFormat::BGRA8Unorm &&
        output_format != PixelFormat::RGB10A2Unorm &&
        output_format != PixelFormat::RGBA16Float &&
        output_format != PixelFormat::RGBA32Float) {
        last_error_ = "unsupported live scan output pixel format";
        return false;
    }

    const uint64_t newKey = computeLivePrepKey(width, height, input_format, output_format, graph);
    const uint64_t stockGeneration = ctx_.pack().runtimeStockGeneration();
    if (prepared_ && prep_key_ == newKey) {
        if (stockGeneration == prep_stock_generation_) return true;
        // The registry changed: still prepared only if the target stock's definition did not.
        if (ctx_.pack().filmStockRevision(graph.scanner.target_stock_id) == prep_stock_revision_) {
            prep_stock_generation_ = stockGeneration;
            return true;
        }
    }

    releaseResources();
    auto fail = [&](std::string msg) {
        releaseResources();
        last_error_ = std::move(msg);
        return false;
    };

    const bool srgbInput = (input_format == PixelFormat::RGBA8Unorm || input_format == PixelFormat::BGRA8Unorm);
    auto prepScan = ctx_.scannerPipeline().prepareScanUnmix(width, height, graph.scanner, {}, srgbInput);
    if (!prepScan.ok || !prepScan.material) {
        return fail("failed to prepare scanner unmix for stock '" + graph.scanner.target_stock_id + "'");
    }

    material_       = prepScan.material;
    is_mono_        = prepScan.is_mono;
    resolved_stock_ = ctx_.pack().resolveFilmStock(material_->id, 0.0f);
    prep_stock_revision_   = ctx_.pack().filmStockRevision(graph.scanner.target_stock_id);
    prep_stock_generation_ = stockGeneration;
    prepared_medium_ = graph.medium;

    auto& dev = ctx_.device();
    auto& lutCache = ctx_.runtime().lutCache();

    pso_medium_mtf_u16_  = dev.createComputePipeline("medium_mtf_density_2d",      "mediumMtfDensity2D",     false);
    pso_medium_mtf_mono_ = dev.createComputePipeline("medium_mtf_density_mono_2d", "mediumMtfDensityMono2D", false);
    pso_meter_grid_      = dev.createComputePipeline("print_meter_grid",      "printMeterGrid",     false);
    pso_meter_grid_mono_ = dev.createComputePipeline("print_meter_grid_mono", "printMeterGridMono", false);
    if (!pso_medium_mtf_u16_.valid() || !pso_medium_mtf_mono_.valid() ||
        !pso_meter_grid_.valid() || !pso_meter_grid_mono_.valid()) {
        return fail("failed to load live scan compute pipelines");
    }
    prepared_paper_mtf_mm_ = 0.0f;

    const ResolvedFilmStock* optStock = resolved_stock_ ? &(*resolved_stock_) : nullptr;

    if (graph.medium == SessionMediumKind::DirectView) {
        Spectrum81 lamp = directViewLampForKelvin(graph.direct_view.backlight_kelvin, material_->polarity);
        const bool useSlideMidgrey = graph.direct_view.adapt_to_midgrey
            && (material_->polarity == FilmPolarity::Positive) && !is_mono_;
        const bool adaptLad = useSlideMidgrey && graph.direct_view.normalize_to_clear_base;
        const bool adapt18  = useSlideMidgrey && !graph.direct_view.normalize_to_clear_base;
        lut_print_to_xyz_ = lutCache.getOrBuildPrintToXYZLUT(*material_, lamp,
                                                             graph.direct_view.normalize_to_clear_base,
                                                             graph.direct_view.adapt_to_d65,
                                                             graph.direct_view.callier_blend,
                                                             nullptr,
                                                             adaptLad,
                                                             material_->curves_are_status_a,
                                                             adapt18,
                                                             0.0f,
                                                             graph.direct_view.negative_viewing_mode);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build DirectView XYZ LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);
        silver_attn_ = SpectralLUTCache::computeSilverXYZAttenuation(*material_, lamp, graph.direct_view.callier_blend);
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_direct_view_mono_frag" : "fused_direct_view_frag",
            is_mono_ ? "fusedDirectViewMonoFrag"     : "fusedDirectViewFrag",
            output_format, false);
    } else if (graph.medium == SessionMediumKind::DigitalOutput) {
        const bool isCineonLog = (graph.digital_output.style == DigitalReferenceStyle::CineonLog)
            && (material_->polarity == FilmPolarity::Negative);
        const bool useLabRefV2 = (graph.print_tone.mode != PrintToneMode::Off)
            && !isCineonLog && (material_->polarity == FilmPolarity::Negative);
        const bool useDigitalRef = (useLabRefV2 || graph.digital_output.style != DigitalReferenceStyle::Legacy)
            && !isCineonLog && (material_->polarity == FilmPolarity::Negative) && !is_mono_;
        prepared_digital_lab_tone_   = useLabRefV2;
        prepared_digital_k_per_stop_ = 0.18f;

        if (isCineonLog) {
            const auto& recvSens = smpteRp180TelecineWeights();
            Spectrum81 eqEnergy{};
            eqEnergy.fill(1.0f);
            lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*material_, recvSens, eqEnergy,
                                                                     {0.0f, 0.0f, 0.0f}, graph.digital_output.callier_blend);
            if (!lut_film_to_recv_.valid()) return fail("failed to build CineonLog receiver LUT");
            pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);
            silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*material_, recvSens, eqEnergy,
                                                                              graph.digital_output.callier_blend);
            computeDigitalAnchorAndGamma(*material_, optStock, eqEnergy, recvSens,
                                         graph.digital_output.callier_blend, digital_anchor_lh_, digital_gamma_);
        } else if (useDigitalRef) {
            std::array<Spectrum81, 3> paperSens = isoStatusMWeights();
            if (auto edge = ctx_.pack().resolveReflectionPaper("ektacolor-edge");
                edge && !edge->components.empty() && edge->components[0].spectral_sensitivities.size() == 3) {
                paperSens = {
                    edge->components[0].spectral_sensitivities[0],
                    edge->components[0].spectral_sensitivities[1],
                    edge->components[0].spectral_sensitivities[2]
                };
            }
            Spectrum81 eqEnergy{};
            eqEnergy.fill(1.0f);
            const bool applyToe = !useLabRefV2 && (graph.digital_output.style == DigitalReferenceStyle::AutoLevels);
            lut_film_to_recv_ = lutCache.getOrBuildDigitalReferenceLUT(*material_, optStock,
                                                                       paperSens, graph.digital_output.callier_blend,
                                                                       applyToe, nullptr,
                                                                       graph.digital_output.receiver_bands_nm);
            if (!lut_film_to_recv_.valid()) return fail("failed to build DigitalReference receiver LUT");
            pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);
            silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*material_, paperSens, eqEnergy,
                                                                              graph.digital_output.callier_blend);
            digital_anchor_lh_ = {0.0f, 0.0f, 0.0f};
            std::array<float, 3> unusedAnchor{};
            computeDigitalAnchorAndGamma(*material_, optStock, eqEnergy, paperSens,
                                         graph.digital_output.callier_blend, unusedAnchor, digital_gamma_);
            prepared_digital_k_per_stop_ = std::clamp(digital_gamma_ * 0.30103f, 0.12f, 0.32f);
            if (useLabRefV2 && optStock && !optStock->hd_curves[1].log_h.empty()) {
                const bool hasCustomBands = (graph.digital_output.receiver_bands_nm[0] > 0.0f ||
                                             graph.digital_output.receiver_bands_nm[1] > 0.0f ||
                                             graph.digital_output.receiver_bands_nm[2] > 0.0f);
                const auto activeSens = hasCustomBands
                    ? shiftReceiverBands(paperSens, graph.digital_output.receiver_bands_nm)
                    : paperSens;
                const auto& m = *material_;
                const double q0 = 1.0 + std::clamp(static_cast<double>(graph.digital_output.callier_blend), 0.0, 1.0) * (m.callier_q[0] - 1.0);
                const double q1 = 1.0 + std::clamp(static_cast<double>(graph.digital_output.callier_blend), 0.0, 1.0) * (m.callier_q[1] - 1.0);
                const double q2 = 1.0 + std::clamp(static_cast<double>(graph.digital_output.callier_blend), 0.0, 1.0) * (m.callier_q[2] - 1.0);
                auto evalE = [&](double d0, double d1, double d2) -> std::array<double, 3> {
                    std::array<double, 3> e{0.0, 0.0, 0.0};
                    for (size_t w = 0; w < kSpectralBands; ++w) {
                        const double D = static_cast<double>(m.base_mask_spectrum[w])
                                       + q0 * d0 * static_cast<double>(m.unit_dyes[0][w])
                                       + q1 * d1 * static_cast<double>(m.unit_dyes[1][w])
                                       + q2 * d2 * static_cast<double>(m.unit_dyes[2][w]);
                        const double t = std::exp(-D * 2.30258509299404568402);
                        e[0] += t * static_cast<double>(activeSens[0][w]);
                        e[1] += t * static_cast<double>(activeSens[1][w]);
                        e[2] += t * static_cast<double>(activeSens[2][w]);
                    }
                    return e;
                };
                const auto midE = evalE(m.nominal_midgrey_d[0], m.nominal_midgrey_d[1], m.nominal_midgrey_d[2]);
                DigitalReferenceUnmixer unmix(activeSens);
                auto readRec = [&](float lh) -> std::array<float, 3> {
                    const auto e = evalE(optStock->hd_curves[0].evaluate(lh),
                                         optStock->hd_curves[1].evaluate(lh),
                                         optStock->hd_curves[2].evaluate(lh));
                    return unmix.read({
                        static_cast<float>(std::log10(std::max(e[0], 1e-12) / std::max(midE[0], 1e-12))),
                        static_cast<float>(std::log10(std::max(e[1], 1e-12) / std::max(midE[1], 1e-12))),
                        static_cast<float>(std::log10(std::max(e[2], 1e-12) / std::max(midE[2], 1e-12)))
                    });
                };
                const auto rPlus  = readRec( 0.30103f);
                const auto rMinus = readRec(-0.30103f);
                prepared_digital_k_per_stop_ = std::clamp(0.5f * std::abs(rPlus[1] - rMinus[1]), 0.12f, 0.32f);
            }
        } else {
            const auto& d65 = illuminantD65Norm();
            auto recvSens = canonicalDigitalReceiverSens(material_->polarity);
            lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*material_, recvSens, d65,
                                                                     {0.0f, 0.0f, 0.0f}, graph.digital_output.callier_blend);
            if (!lut_film_to_recv_.valid()) return fail("failed to build DigitalOutput receiver LUT");
            pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);
            silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*material_, recvSens, d65,
                                                                              graph.digital_output.callier_blend);
            computeDigitalAnchorAndGamma(*material_, optStock, d65, recvSens,
                                         graph.digital_output.callier_blend, digital_anchor_lh_, digital_gamma_);
            prepared_digital_k_per_stop_ = std::clamp(digital_gamma_ * 0.30103f, 0.12f, 0.32f);
        }
        if (useLabRefV2) {
            paper_cal_            = {};
            paper_cal_.valid      = true;
            paper_cal_.sign_dir   = 1.0f;
            paper_cal_.k_per_stop = prepared_digital_k_per_stop_;
        }
        prepared_shadow_toe_ = (!useLabRefV2 && graph.digital_output.style == DigitalReferenceStyle::AutoLevels &&
                                material_->polarity == FilmPolarity::Negative)
            ? computeScreenShadowToe(optStock)
            : ScreenShadowToeTable{};
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_digital_mono_frag" : "fused_digital_frag",
            is_mono_ ? "fusedDigitalMonoFrag"    : "fusedDigitalFrag",
            output_format, false);
    } else if (graph.medium == SessionMediumKind::TransmissionPrint) {
        auto printStock = ctx_.pack().resolveTransmissionPrint(graph.transmission_print.print_id);
        if (!printStock || !printStock->material) {
            return fail("transmission print '" + graph.transmission_print.print_id + "' not found in pack");
        }
        print_mat_               = printStock->material;
        prepared_use_additive_   = graph.transmission_print.use_additive_printer;
        prepared_use_custom_lamp_ = graph.transmission_print.use_custom_printer_lamp;
        prepared_printer_lights_ = graph.transmission_print.printer_lights_rgb;

        std::array<float, 3> baseTiming{};
        Spectrum81 printerLamp = resolveTransmissionPrinterLamp(*material_, *printStock, graph.transmission_print, &baseTiming);
        Spectrum81 viewLamp = graph.transmission_print.use_xenon_viewing_lamp
            ? illuminantXenonProjectionNorm()
            : viewingLampForKelvin(graph.transmission_print.viewing_kelvin);
        bool useLadW = graph.transmission_print.adapt_to_lad_white && printStock->has_lad_aim && !printStock->is_intermediate;
        std::array<float, 3> cScale = {1.0f, 1.0f, 1.0f};
        if (graph.transmission_print.print_correction > 1e-5f) {
            cScale = computeNeutralPrintingBalance(
                *material_, optStock,
                *printStock->material, printStock->hd_curves, printStock->spectral_sensitivities,
                printerLamp, illuminantXenonProjectionNorm(), {0.0f, 0.0f, 0.0f},
                graph.transmission_print.callier_blend, printStock->curves_are_status_a, printStock->curves_are_status_a || printStock->curves_exclude_base, useLadW,
                graph.transmission_print.print_correction);
        }
        std::array<float, 3> effTiming = {cScale[0] * baseTiming[0], cScale[1] * baseTiming[1], cScale[2] * baseTiming[2]};
        lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*material_, printStock->spectral_sensitivities,
                                                                 printerLamp, effTiming,
                                                                 graph.transmission_print.callier_blend,
                                                                 nullptr, cScale);
        if (!lut_film_to_recv_.valid()) return fail("failed to build TransmissionPrint film-to-receiver LUT");
        pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);

        lut_print_to_xyz_ = lutCache.getOrBuildPrintToXYZLUT(*printStock->material, viewLamp, false, true, 0.0f,
                                                             nullptr, useLadW, printStock->curves_are_status_a);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build TransmissionPrint XYZ LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);

        silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*material_, printStock->spectral_sensitivities,
                                                                          printerLamp, graph.transmission_print.callier_blend);
        for (int i = 0; i < 3; ++i) silver_attn_[i] *= cScale[i];

        auto pCurve = buildPrintCurve256(printStock->hd_curves, print_lh_min_, print_lh_max_);
        prepared_print_pos_working_ = (printStock->hd_curves[0].density.size() >= 2 &&
                                       printStock->hd_curves[0].density.back() < printStock->hd_curves[0].density.front());
        prepared_paper_mid_logh_ = 0.0f;
        buf_print_hd_ = dev.createBuffer({pCurve.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "LiveScanPrintHD256"});
        dev.uploadBuffer(buf_print_hd_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(pCurve.data()),
                                                                 pCurve.size() * sizeof(Float4)));
        const bool needCal = (graph.print_tone.mode != PrintToneMode::Off) ||
                             isSDRBoundedDeliveryActive(graph.display) ||
                             (graph.print_tone.bpc_mode == 1);
        if (needCal) {
            std::array<float, 3> pDMax = {printStock->material->nominal_dmax[0], printStock->material->nominal_dmax[1], printStock->material->nominal_dmax[2]};
            paper_cal_ = ctx_.printPipeline().probePaperCalibration(
                lut_print_to_xyz_, pCurve, pDMax, 0.0f, prepared_print_pos_working_ ? -1.0f : 1.0f,
                print_lh_min_, print_lh_max_, graph.transmission_print.viewing_flare, false);
        }
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_print_display_mono_frag" : "fused_print_display_frag",
            is_mono_ ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag",
            output_format, false);
    } else if (graph.medium == SessionMediumKind::ReflectionPaperColor) {
        auto paper = ctx_.pack().resolveReflectionPaper(graph.paper_color.paper_id);
        if (!paper || paper->is_monochrome || paper->components.empty() ||
            paper->components[0].spectral_sensitivities.size() < 3 ||
            paper->components[0].curves.size() < 3) {
            return fail("color reflection paper '" + graph.paper_color.paper_id + "' not found or invalid");
        }
        const bool useSub = graph.paper_color.use_paper_substrate || (graph.paper_color.surface_reflectance > 0.0f);
        const float effSurfRefl = std::clamp(graph.paper_color.surface_reflectance, 0.0f, 0.25f);
        const bool usePr = graph.paper_color.use_printer_profile;
        auto paperMat = buildReflectionPaperMaterial(*paper, useSub);
        print_mat_                = paperMat;
        prepared_paper_mtf_mm_    = (paper->paper_mtf_sigma_mm > 0.0f) ? paper->paper_mtf_sigma_mm : kDefaultReflectionPaperMtfMM;
        prepared_surface_refl_    = effSurfRefl;
        prepared_printer_profile_ = usePr;

        std::array<Spectrum81, 3> paperSens = {
            paper->components[0].spectral_sensitivities[0],
            paper->components[0].spectral_sensitivities[1],
            paper->components[0].spectral_sensitivities[2]
        };
        std::array<SampledCurve1D, 3> paperCurves = {
            paper->components[0].curves[0],
            paper->components[0].curves[1],
            paper->components[0].curves[2]
        };
        Spectrum81 enlargerLamp = usePr
            ? evaluatePrinterProfileSpectrum(graph.paper_color.enlarger_kelvin, graph.paper_color.printer_magenta, graph.paper_color.printer_yellow)
            : planckianIlluminantNorm(graph.paper_color.enlarger_kelvin);
        Spectrum81 timingLamp = usePr
            ? evaluatePrinterProfileSpectrum(3200.0f, 0.4f, 0.5f)
            : enlargerLamp;
        Spectrum81 viewLamp = viewingLampForKelvin(graph.paper_color.viewing_kelvin);
        std::array<float, 3> srcMidLogE{0.0f, 0.0f, 0.0f};
        std::array<float, 3> targetLogH{0.0f, 0.0f, 0.0f};
        auto ra4Timing = computeSourceToRa4TimingOffset(*material_, *paperMat, paperCurves, paperSens,
                                                        timingLamp, viewLamp, graph.paper_color.callier_blend,
                                                        paper->curves_exclude_base, &prepared_paper_mid_logh_,
                                                        &srcMidLogE, &targetLogH);
        std::array<float, 3> cScale = {1.0f, 1.0f, 1.0f};
        if (!usePr && graph.paper_color.print_correction > 1e-5f) {
            const Spectrum81 refView = paper->curves_exclude_base ? illuminantDaylightNorm(5003.0f) : viewLamp;
            cScale = computeNeutralPrintingBalance(
                *material_, optStock,
                *paperMat, paperCurves, paperSens,
                timingLamp, refView, targetLogH, graph.paper_color.callier_blend,
                false, paper->curves_exclude_base, false, graph.paper_color.print_correction);
            for (int c = 0; c < 3; ++c) {
                ra4Timing[c] = targetLogH[c] - cScale[c] * srcMidLogE[c];
            }
        }
        lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*material_, paperSens, enlargerLamp,
                                                                 ra4Timing, graph.paper_color.callier_blend,
                                                                 nullptr, cScale);
        if (!lut_film_to_recv_.valid()) return fail("failed to build ReflectionPaperColor film-to-receiver LUT");
        pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);

        lut_print_to_xyz_ = lutCache.getOrBuildPrintToXYZLUT(*paperMat, viewLamp, false, true, 0.0f, nullptr, false,
                                                             false, false, effSurfRefl);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build ReflectionPaperColor XYZ LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);

        silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*material_, paperSens,
                                                                          enlargerLamp, graph.paper_color.callier_blend);
        for (int i = 0; i < 3; ++i) silver_attn_[i] *= cScale[i];

        auto pCurve = buildPrintCurve256(paperCurves, print_lh_min_, print_lh_max_);
        prepared_print_pos_working_ = (paperCurves[0].density.size() >= 2 &&
                                       paperCurves[0].density.back() < paperCurves[0].density.front());
        buf_print_hd_ = dev.createBuffer({pCurve.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "LiveScanRa4HD256"});
        dev.uploadBuffer(buf_print_hd_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(pCurve.data()),
                                                                 pCurve.size() * sizeof(Float4)));
        const bool needCal = (graph.print_tone.mode != PrintToneMode::Off) ||
                             isSDRBoundedDeliveryActive(graph.display) ||
                             (graph.print_tone.bpc_mode == 1);
        if (needCal) {
            std::array<float, 3> pDMax = {paperMat->nominal_dmax[0], paperMat->nominal_dmax[1], paperMat->nominal_dmax[2]};
            const float effRa4Flare = (effSurfRefl > 0.0f) ? 0.0f : graph.paper_color.viewing_flare;
            paper_cal_ = ctx_.printPipeline().probePaperCalibration(
                lut_print_to_xyz_, pCurve, pDMax, prepared_paper_mid_logh_, prepared_print_pos_working_ ? -1.0f : 1.0f,
                print_lh_min_, print_lh_max_, effRa4Flare, false);
        }
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_print_display_mono_frag" : "fused_print_display_frag",
            is_mono_ ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag",
            output_format, false);
    } else if (graph.medium == SessionMediumKind::LabScan || graph.medium == SessionMediumKind::Telecine) {
        ScanPrintConfig sc = graph.scan_print;
        sc.is_telecine = (graph.medium == SessionMediumKind::Telecine);
        sc.match_working_white_balance = graph.simulate.match_working_white_balance;

        ResolvedFilmStock calibStock{};
        if (optStock) {
            calibStock = *optStock;
            calibStock.material = material_;
        } else if (auto refPortra = ctx_.pack().resolveFilmStock("portra400", 0.0f); refPortra && refPortra->material) {
            calibStock = *refPortra;
        } else {
            return fail("no calibration stock available for LabScan/Telecine");
        }
        auto setup = resolveScanPrintSetup(*material_, is_mono_ ? nullptr : &calibStock, ctx_.pack(), sc);
        prepared_scan_curve_range_ = setup.curve_range;
        print_lh_min_ = setup.curve_lh_min;
        print_lh_max_ = setup.curve_lh_max;

        lut_film_to_recv_ = lutCache.getOrBuildFilmToReceiverLUT(*material_, setup.recv_sens, setup.lamp,
                                                                 setup.timing_offset, sc.callier_blend, nullptr,
                                                                 setup.contrast_scale);
        if (!lut_film_to_recv_.valid()) return fail("failed to build ScanPrint film-to-receiver LUT");
        pin_film_to_recv_ = SpectralLUTCache::ScopedPin(lutCache, lut_film_to_recv_);

        lut_print_to_xyz_ = lutCache.getOrBuildScanCalibrationLUT(calibStock, sc.is_telecine, sc.lab_scan_look,
                                                                  sc.callier_blend, sc.match_working_white_balance);
        if (!lut_print_to_xyz_.valid()) return fail("failed to build ScanOutputCalibration LUT");
        pin_print_to_xyz_ = SpectralLUTCache::ScopedPin(lutCache, lut_print_to_xyz_);

        silver_attn_ = SpectralLUTCache::computeSilverReceiverAttenuation(*material_, setup.recv_sens,
                                                                          setup.lamp, sc.callier_blend);
        for (int i = 0; i < 3; ++i) silver_attn_[i] *= setup.contrast_scale[i];

        buf_print_hd_ = dev.createBuffer({setup.hd_table_256.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "LiveScanHD256"});
        dev.uploadBuffer(buf_print_hd_, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(setup.hd_table_256.data()),
                                                                 setup.hd_table_256.size() * sizeof(Float4)));
        pso_deliver_ = dev.createFullscreenRenderPipeline(
            "fullscreen_vs", "fullscreenVS",
            is_mono_ ? "fused_print_display_mono_frag" : "fused_print_display_frag",
            is_mono_ ? "fusedPrintDisplayMonoFrag"     : "fusedPrintDisplayFrag",
            output_format, false);
    } else {
        return fail("unsupported live scan medium");
    }

    if (!pso_deliver_.valid()) {
        return fail("failed to create live scan delivery pipeline");
    }

    // Pin GamutHull2D texture (1x1 dummy or active SDR hull) so renderHostFrame does 0 LUT lookups/allocs
    const bool hullActive = isSDRBoundedDeliveryActive(graph.display);
    lut_gamut_hull_ = lutCache.getOrBuildGamutHullTexture(
        static_cast<uint32_t>(resolveEffectiveLimitGamut(graph.display)),
        graph.display.code_lo, graph.display.code_hi, hullActive);
    if (!lut_gamut_hull_.valid()) {
        return fail("failed to build live scan gamut hull texture");
    }
    pin_gamut_hull_ = SpectralLUTCache::ScopedPin(lutCache, lut_gamut_hull_);

    // Pre-allocate UMA HostVisible input/output textures + developed ping-pong textures + all UBOs
    tex_in_ = dev.createTexture({
        width, height, 1, input_format, TextureDim::Tex2D,
        TextureUsage::Sampled | TextureUsage::CopyDst | TextureUsage::HostVisible,
        "LiveScanIn"
    });
    const PixelFormat devFmt = is_mono_ ? PixelFormat::R32Float : PixelFormat::RGBA16Uint;
    tex_dev_a_ = dev.createTexture({
        width, height, 1, devFmt, TextureDim::Tex2D,
        TextureUsage::Sampled | TextureUsage::Storage,
        "LiveScanDevA"
    });
    tex_dev_b_ = dev.createTexture({
        width, height, 1, devFmt, TextureDim::Tex2D,
        TextureUsage::Sampled | TextureUsage::Storage,
        "LiveScanDevB"
    });
    tex_out_ = dev.createTexture({
        width, height, 1, output_format, TextureDim::Tex2D,
        TextureUsage::RenderTarget | TextureUsage::CopySrc | TextureUsage::Sampled | TextureUsage::HostVisible,
        "LiveScanOut"
    });

    constexpr size_t kMaxUnmixUbo = std::max(sizeof(ScanUnmixColorParamsGPU), sizeof(ScanUnmixMonoParamsGPU));
    constexpr size_t kMaxDeliverUbo = std::max({sizeof(DirectViewParamsGPU),
                                                sizeof(DigitalOutputParamsGPU),
                                                sizeof(FusedPrintParamsGPU)});
    constexpr uint64_t kMeterGridBytes = (64u * 64u + 1u) * sizeof(Float4);

    ubo_unmix_ = dev.createBuffer({kMaxUnmixUbo, BufferUsage::Uniform | BufferUsage::CopyDst, "LiveScanUboUnmix"});
    if (is_mono_) {
        buf_mono_lut_ = dev.createBuffer({256u * sizeof(float), BufferUsage::Storage | BufferUsage::CopyDst, "LiveScanMonoLut"});
    }
    for (auto& b : ubo_denoise_) {
        b = dev.createBuffer({sizeof(ScanDenoiseParamsGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "LiveScanUboDenoise"});
    }
    ubo_meter_grid_ = dev.createBuffer({sizeof(PrintMeterGridParamsGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "LiveScanUboMeter"});
    buf_meter_grid_ = dev.createBuffer({kMeterGridBytes, BufferUsage::Storage | BufferUsage::CopySrc, "LiveScanMeterGrid64"});
    ubo_medium_mtf_ = dev.createBuffer({sizeof(MediumMtf2DParamsGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "LiveScanUboMedMtf"});
    ubo_deliver_    = dev.createBuffer({kMaxDeliverUbo, BufferUsage::Uniform | BufferUsage::CopyDst, "LiveScanUboDeliver"});

    bool allocsOk = tex_in_.valid() && tex_dev_a_.valid() && tex_dev_b_.valid() && tex_out_.valid() &&
                    ubo_unmix_.valid() && ubo_meter_grid_.valid() && buf_meter_grid_.valid() &&
                    ubo_medium_mtf_.valid() && ubo_deliver_.valid() &&
                    (!is_mono_ || buf_mono_lut_.valid());
    for (const auto& b : ubo_denoise_) allocsOk &= b.valid();
    if (!allocsOk) {
        return fail("failed to allocate live scan GPU resources");
    }

    width_         = width;
    height_        = height;
    input_format_  = input_format;
    output_format_ = output_format;
    prep_key_      = newKey;
    prepared_      = true;

    // Seed cached scan unmix UBO immediately during prepare()
    cached_scan_     = std::move(prepScan);
    cached_scan_key_ = computeLiveScannerKey(width, height, srgbInput, graph.scanner);
    if (is_mono_) {
        uploadExistingPod(dev, ubo_unmix_, cached_scan_.mono_params);
        if (!cached_scan_.mono_lut_1d.empty()) {
            const size_t n = std::min<size_t>(cached_scan_.mono_lut_1d.size(), 256u);
            dev.uploadBuffer(buf_mono_lut_, std::span<const uint8_t>(
                reinterpret_cast<const uint8_t*>(cached_scan_.mono_lut_1d.data()), n * sizeof(float)));
        }
    } else {
        uploadExistingPod(dev, ubo_unmix_, cached_scan_.color_params);
    }
    for (size_t i = 0; i < std::min<size_t>(cached_scan_.denoise_params.size(), ubo_denoise_.size()); ++i) {
        uploadExistingPod(dev, ubo_denoise_[i], cached_scan_.denoise_params[i]);
    }

    resetToneState();
    return true;
}

LiveScanResult LiveScanSession::renderHostFrame(std::span<const uint8_t> input_bytes,
                                                uint32_t input_row_stride,
                                                const UnifiedGraphConfig& graph,
                                                float ema_alpha,
                                                std::span<uint8_t> output_bytes,
                                                uint32_t output_row_stride)
{
    LiveScanResult res{};
    if (!prepared_ || !material_) {
        res.error = "live scan session not prepared";
        return res;
    }

    const uint64_t expectedKey = computeLivePrepKey(width_, height_, input_format_, output_format_, graph);
    if (expectedKey != prep_key_) {
        res.error = "live scan config changed prepare-time stock/medium/format without re-preparing";
        return res;
    }
    if (const uint64_t gen = ctx_.pack().runtimeStockGeneration(); gen != prep_stock_generation_) {
        if (ctx_.pack().filmStockRevision(graph.scanner.target_stock_id) != prep_stock_revision_) {
            res.error = "film stock '" + graph.scanner.target_stock_id +
                        "' was replaced or removed after prepare; re-prepare the live scan session";
            return res;
        }
        prep_stock_generation_ = gen;
    }

    const uint64_t inBpp    = bytesPerPixel(input_format_);
    const uint64_t inMinRow = static_cast<uint64_t>(width_) * inBpp;
    const uint64_t inBpr    = input_row_stride ? static_cast<uint64_t>(input_row_stride) : inMinRow;
    if (inBpr < inMinRow || inBpr > 16384ull * inBpp || (inBpr % inBpp) != 0 ||
        input_bytes.size() < static_cast<size_t>(inBpr * height_)) {
        res.error = "live scan input host buffer size or stride invalid";
        return res;
    }

    const uint64_t outBpp    = bytesPerPixel(output_format_);
    const uint64_t outMinRow = static_cast<uint64_t>(width_) * outBpp;
    const uint64_t outBpr    = output_row_stride ? static_cast<uint64_t>(output_row_stride) : outMinRow;
    if (outBpr < outMinRow || outBpr > 16384ull * outBpp || (outBpr % outBpp) != 0 ||
        output_bytes.size() < static_cast<size_t>(outBpr * height_)) {
        res.error = "live scan output host buffer size or stride invalid";
        return res;
    }

    auto& dev = ctx_.device();
    const bool srgbInput = (input_format_ == PixelFormat::RGBA8Unorm || input_format_ == PixelFormat::BGRA8Unorm);

    // 1. Refresh scanner unmix UBO only when scanner parameters changed (0 GPU allocs)
    const uint64_t scanKey = computeLiveScannerKey(width_, height_, srgbInput, graph.scanner);
    if (scanKey != cached_scan_key_ || !cached_scan_.ok) {
        auto prep = ctx_.scannerPipeline().prepareScanUnmix(width_, height_, graph.scanner, {}, srgbInput);
        if (!prep.ok || !prep.material) {
            res.error = "live scan prepareScanUnmix failed";
            return res;
        }
        cached_scan_     = std::move(prep);
        cached_scan_key_ = scanKey;
        if (is_mono_) {
            uploadExistingPod(dev, ubo_unmix_, cached_scan_.mono_params);
            if (!cached_scan_.mono_lut_1d.empty()) {
                const size_t n = std::min<size_t>(cached_scan_.mono_lut_1d.size(), 256u);
                dev.uploadBuffer(buf_mono_lut_, std::span<const uint8_t>(
                    reinterpret_cast<const uint8_t*>(cached_scan_.mono_lut_1d.data()), n * sizeof(float)));
            }
        } else {
            uploadExistingPod(dev, ubo_unmix_, cached_scan_.color_params);
        }
        for (size_t i = 0; i < std::min<size_t>(cached_scan_.denoise_params.size(), ubo_denoise_.size()); ++i) {
            uploadExistingPod(dev, ubo_denoise_[i], cached_scan_.denoise_params[i]);
        }
    }

    // 2. Upload host frame directly into UMA HostVisible input texture (zero-blit replaceRegion on Apple Silicon!)
    if (!dev.uploadTexture2D(tex_in_,
                             input_bytes.subspan(0, static_cast<size_t>(inBpr * height_)),
                             static_cast<uint32_t>(inBpr))) {
        res.error = "live scan input texture upload failed";
        return res;
    }

    const size_t denoiseCount = std::min<size_t>(cached_scan_.denoise_params.size(), ubo_denoise_.size());
    const bool willDenoise = (denoiseCount > 0u) && cached_scan_.pso_denoise.valid();
    const GpuTextureHandle postDenoiseTex = (willDenoise && (denoiseCount & 1u) != 0u) ? tex_dev_b_ : tex_dev_a_;
    const GpuTextureHandle altDevTex      = (postDenoiseTex == tex_dev_a_) ? tex_dev_b_ : tex_dev_a_;

    float liveMedMtfMM = 0.0f;
    float liveMedSharp = 0.0f;
    if (prepared_medium_ == SessionMediumKind::TransmissionPrint) {
        liveMedMtfMM = resolveMediumMtfMM(graph.transmission_print.print_mtf_sigma_mm, kDefaultTransmissionPrintMtfMM);
    } else if (prepared_medium_ == SessionMediumKind::ReflectionPaperColor) {
        liveMedMtfMM = resolveMediumMtfMM(graph.paper_color.paper_mtf_sigma_mm,
                                          prepared_paper_mtf_mm_ > 0.0f ? prepared_paper_mtf_mm_ : kDefaultReflectionPaperMtfMM);
    } else if (prepared_medium_ == SessionMediumKind::LabScan || prepared_medium_ == SessionMediumKind::Telecine) {
        const bool isTc = (prepared_medium_ == SessionMediumKind::Telecine);
        liveMedMtfMM = resolveMediumMtfMM(graph.scan_print.scan_mtf_sigma_mm,
                                          isTc ? kDefaultTelecineMtfMM : kDefaultLabScanMtfMM);
        liveMedSharp = resolveMediumSharpen(graph.scan_print.scan_sharpening,
                                            isTc ? kDefaultTelecineSharpen : kDefaultLabScanSharpen);
    } else if (prepared_medium_ == SessionMediumKind::DigitalOutput &&
               graph.digital_output.style == DigitalReferenceStyle::CineonLog &&
               material_ && material_->polarity == FilmPolarity::Negative) {
        liveMedMtfMM = resolveMediumMtfMM(graph.digital_output.cineon_mtf_sigma_mm, kDefaultCineonMtfMM);
    }
    const float livePxMM = static_cast<float>(width_) / std::max(graph.scanner.gate_width_mm, 1.0f);
    const MediumMtf2DParamsGPU liveMedMtfP = buildMediumMtf2DParams(
        width_, height_, width_, height_, 0u, 0u, liveMedMtfMM, livePxMM, liveMedSharp);
    const bool applyLiveMedMtf = (liveMedMtfP.radius > 0);
    if (applyLiveMedMtf) {
        uploadExistingPod(dev, ubo_medium_mtf_, liveMedMtfP);
    }
    const GpuTextureHandle deliveredDevTex = applyLiveMedMtf ? altDevTex : postDenoiseTex;

    const bool isPrintToneMedium =
        (prepared_medium_ == SessionMediumKind::TransmissionPrint ||
         prepared_medium_ == SessionMediumKind::ReflectionPaperColor ||
         (prepared_medium_ == SessionMediumKind::DigitalOutput && prepared_digital_lab_tone_));
    const bool wantsPrintTone = isPrintToneMedium &&
        (graph.print_tone.mode != PrintToneMode::Off) && paper_cal_.valid;
    const bool usingSuppliedTone =
        graph.print_tone.use_supplied_state && graph.print_tone.supplied_state.valid;
    const float clampedAlpha = std::clamp(ema_alpha, 0.0f, 1.0f);
    const bool wantsLiveMeter = wantsPrintTone && !usingSuppliedTone &&
        (!has_tone_state_ || clampedAlpha > 0.0f);
    const bool meterBeforeDeliver = wantsLiveMeter && (!has_tone_state_ || clampedAlpha >= 0.999f);

    // 3. Prepare PrintMeterGrid UBO if metering will run on this frame
    uint32_t meterGridW = 64u, meterGridH = 64u;
    if (wantsLiveMeter) {
        uint32_t rx0 = 0u, ry0 = 0u, rx1 = width_, ry1 = height_;
        const auto& mr = graph.print_tone.meter_rect_px;
        if (mr[2] > 1.0f && mr[3] > 1.0f &&
            std::isfinite(mr[0]) && std::isfinite(mr[1]) && std::isfinite(mr[2]) && std::isfinite(mr[3])) {
            rx0 = static_cast<uint32_t>(std::clamp(std::floor(mr[0]), 0.0f, static_cast<float>(width_ > 2u ? width_ - 2u : 0u)));
            ry0 = static_cast<uint32_t>(std::clamp(std::floor(mr[1]), 0.0f, static_cast<float>(height_ > 2u ? height_ - 2u : 0u)));
            rx1 = static_cast<uint32_t>(std::clamp(std::ceil(mr[0] + mr[2]), static_cast<float>(rx0 + 2u), static_cast<float>(width_)));
            ry1 = static_cast<uint32_t>(std::clamp(std::ceil(mr[1] + mr[3]), static_cast<float>(ry0 + 2u), static_cast<float>(height_)));
        }
        const uint32_t rw = std::max(rx1 - rx0, 2u);
        const uint32_t rh = std::max(ry1 - ry0, 2u);
        if (rw >= rh) {
            meterGridW = std::clamp(rw, 2u, 64u);
            meterGridH = std::clamp(static_cast<uint32_t>(std::lround(
                static_cast<double>(meterGridW) * static_cast<double>(rh) / std::max<double>(rw, 1.0))), 2u, 64u);
        } else {
            meterGridH = std::clamp(rh, 2u, 64u);
            meterGridW = std::clamp(static_cast<uint32_t>(std::lround(
                static_cast<double>(meterGridH) * static_cast<double>(rw) / std::max<double>(rh, 1.0))), 2u, 64u);
        }

        std::array<float, 3> baseShift{0.0f, 0.0f, 0.0f};
        if (prepared_medium_ == SessionMediumKind::TransmissionPrint) {
            const bool beamsCarriedLights = prepared_use_additive_ && !prepared_use_custom_lamp_;
            const float refR = beamsCarriedLights ? prepared_printer_lights_[0] : 25.0f;
            const float refG = beamsCarriedLights ? prepared_printer_lights_[1] : 25.0f;
            const float refB = beamsCarriedLights ? prepared_printer_lights_[2] : 25.0f;
            const float dR = (graph.transmission_print.printer_lights_rgb[0] - 25.0f) * 0.025f;
            const float dG = (graph.transmission_print.printer_lights_rgb[1] - 25.0f) * 0.025f;
            const float dB = (graph.transmission_print.printer_lights_rgb[2] - 25.0f) * 0.025f;
            const float lumaLight = 0.25f * dR + 0.65f * dG + 0.10f * dB;
            baseShift = {
                (graph.transmission_print.printer_lights_rgb[0] - refR) * 0.025f - lumaLight,
                (graph.transmission_print.printer_lights_rgb[1] - refG) * 0.025f - lumaLight,
                (graph.transmission_print.printer_lights_rgb[2] - refB) * 0.025f - lumaLight
            };
        } else if (prepared_medium_ == SessionMediumKind::ReflectionPaperColor && !prepared_printer_profile_) {
            const float c0 = -graph.paper_color.dichroic_cmy[0] * 0.003f;
            const float c1 = -graph.paper_color.dichroic_cmy[1] * 0.003f;
            const float c2 = -graph.paper_color.dichroic_cmy[2] * 0.003f;
            const float lumaCmy = 0.25f * c0 + 0.65f * c1 + 0.10f * c2;
            baseShift = {c0 - lumaCmy, c1 - lumaCmy, c2 - lumaCmy};
        }

        PrintMeterGridParamsGPU mp{};
        mp.width    = width_;
        mp.height   = height_;
        mp.grid_w   = meterGridW;
        mp.grid_h   = meterGridH;
        mp.rect_x0  = rx0;
        mp.rect_y0  = ry0;
        mp.rect_x1  = rx1;
        mp.rect_y1  = ry1;
        mp.lut_dim  = 33u;
        mp.is_scan  = 1u;
        mp.opaque_d = (graph.scanner.opaque_density > 1.0f) ? graph.scanner.opaque_density : 4.0f;
        for (int i = 0; i < 3; ++i) {
            mp.src_d_max[i]        = material_->nominal_dmax[i];
            mp.silver_recv_attn[i] = silver_attn_[i];
            mp.base_logh_shift[i]  = baseShift[i];
        }
        uploadExistingPod(dev, ubo_meter_grid_, mp);
    }

    auto solveToneFromMetrics = [&](const PrintToneSceneMetrics& m) -> PrintToneState {
        if (prepared_medium_ == SessionMediumKind::DigitalOutput && prepared_digital_lab_tone_) {
            return PrintToneSolver::solveDigitalReferenceTone(
                m, prepared_digital_k_per_stop_, graph.print_tone,
                graph.digital_output.shadow_detail, graph.digital_output.highlight_detail,
                true, is_mono_);
        }
        const bool isRa4 = (prepared_medium_ == SessionMediumKind::ReflectionPaperColor);
        const float shDet = isRa4 ? graph.paper_color.shadow_detail : graph.transmission_print.shadow_detail;
        const float hiDet = isRa4 ? graph.paper_color.highlight_detail : graph.transmission_print.highlight_detail;
        return PrintToneSolver::solveFromMetrics(
            m, paper_cal_, graph.print_tone, shDet, hiDet,
            isRa4 ? prepared_surface_refl_ : 0.0f, isRa4, true);
    };

    auto updateMetricsFromMeterGrid = [&](float updateAlpha) {
        const size_t nCells = static_cast<size_t>(meterGridW) * static_cast<size_t>(meterGridH);
        const size_t nCellsPlus1 = nCells + 1u;
        if (!dev.readbackBuffer(buf_meter_grid_,
                                std::span<uint8_t>(reinterpret_cast<uint8_t*>(meter_grid_scratch_.data()),
                                                   nCellsPlus1 * sizeof(Float4)))) {
            return;
        }
        // Check valid pixel coverage so empty backlight / opaque carrier gaps hold the previous tone state!
        uint32_t validCells = 0u;
        for (size_t i = 0; i < nCells; ++i) {
            if (meter_grid_scratch_[i].w >= 0.25f) ++validCells;
        }
        const float validFrac = static_cast<float>(validCells) / static_cast<float>(std::max<size_t>(nCells, 1u));
        if (has_tone_state_ && (validCells < 4u || validFrac < 0.05f)) {
            return;
        }

        PrintToneSceneMetrics rawMetrics{};
        if (prepared_medium_ == SessionMediumKind::DigitalOutput && prepared_digital_lab_tone_) {
            rawMetrics = PrintToneSolver::extractDigitalRefMetricsFromGrid(
                std::span<const Float4>(meter_grid_scratch_.data(), nCellsPlus1),
                meterGridW, meterGridH, digital_anchor_lh_, prepared_digital_k_per_stop_,
                true, is_mono_, graph.print_tone.explicit_meter_rect);
        } else {
            rawMetrics = PrintToneSolver::extractMetricsFromGrid(
                std::span<const Float4>(meter_grid_scratch_.data(), nCellsPlus1),
                meterGridW, meterGridH, paper_cal_, true, graph.print_tone.explicit_meter_rect);
        }
        if (!rawMetrics.valid) return;

        // Guard against zero-DR gap frames (bare backlight near film base OR opaque holder at Dmax).
        if (has_tone_state_ && updateAlpha < 0.999f) {
            const float drSpan = rawMetrics.s98 - rawMetrics.s01;
            const bool atBase   = (drSpan < 0.20f && std::abs(rawMetrics.s50 - rawMetrics.s_base) < 0.35f);
            const bool atOpaque = (drSpan < 0.05f && (rawMetrics.s50 - last_smooth_metrics_.s_base) > 6.0f);
            if (atBase || atOpaque) {
                return;
            }
        }

        const float effAlpha = (!has_tone_state_ || updateAlpha >= 0.999f)
            ? 1.0f
            : std::clamp(updateAlpha, 0.02f, 1.0f);
        last_smooth_metrics_ = tone_smoother_.update(rawMetrics, effAlpha);
        has_tone_state_      = last_smooth_metrics_.valid;
    };

    auto uploadDeliverUbo = [&](const PrintToneState& activeToneState) {
        if (prepared_medium_ == SessionMediumKind::DirectView) {
            DirectViewParamsGPU dv{};
            dv.width                 = width_;
            dv.height                = height_;
            dv.lut_dim               = 33u;
            dv.invert_for_inspection = graph.direct_view.invert_for_inspection ? 1u : 0u;
            for (int c = 0; c < 3; ++c) {
                dv.d_max[c]           = material_->nominal_dmax[c];
                dv.silver_xyz_attn[c] = silver_attn_[c];
            }
            dv.d_max[3]              = std::clamp(graph.direct_view.shadow_detail, 0.0f, 1.0f);
            dv.exposure_and_flare[0] = std::pow(2.0f, graph.direct_view.exposure_gain_ev);
            dv.exposure_and_flare[1] = graph.direct_view.viewing_flare;
            dv.exposure_and_flare[2] = is_mono_ ? 1.0f : 0.0f;
            dv.exposure_and_flare[3] = std::clamp(graph.direct_view.highlight_detail, 0.0f, 1.0f);
            dv.grade                 = makeOutputGradeGPU(graph.output_grade);
            dv.display               = makeDisplayParamsGPU(graph.display);
            uploadExistingPod(dev, ubo_deliver_, dv);
        } else if (prepared_medium_ == SessionMediumKind::DigitalOutput) {
            DigitalOutputParamsGPU dg{};
            dg.width    = width_;
            dg.height   = height_;
            dg.lut_dim  = 33u;
            dg.polarity = (material_->polarity == FilmPolarity::Positive) ? 1u : 0u;
            const uint32_t rawStyleCode = static_cast<uint32_t>(graph.digital_output.style);
            const bool activeDigitalRefStyle = (rawStyleCode != 0u) && (material_->polarity == FilmPolarity::Negative);
            const uint32_t effStyleCode = activeDigitalRefStyle ? rawStyleCode : 0u;
            const bool labToneOn = activeToneState.valid && activeToneState.is_digital_ref_lab &&
                ((activeToneState.tone.flags_and_pad[0] & 1u) != 0u) &&
                (effStyleCode != 4u) && (material_->polarity == FilmPolarity::Negative);
            for (int c = 0; c < 3; ++c) {
                dg.d_max[c]            = material_->nominal_dmax[c];
                dg.anchor_log_h[c]     = digital_anchor_lh_[c];
                dg.silver_recv_attn[c] = silver_attn_[c];
                if (labToneOn) {
                    dg.balance_and_grade[c] = graph.digital_output.cmy_balance_stops[c] * 0.30f;
                } else if (!activeDigitalRefStyle) {
                    dg.balance_and_grade[c] = graph.digital_output.cmy_balance_stops[c];
                } else {
                    dg.balance_and_grade[c] = graph.digital_output.cmy_balance_stops[c] * 0.30f
                                            + graph.digital_output.auto_shift_logh[c];
                }
            }
            dg.d_max[3]             = is_mono_ ? 1.0f : 0.0f;
            dg.anchor_log_h[3]      = digital_gamma_;
            dg.balance_and_grade[3] = graph.digital_output.exposure_ev;
            float effGrade = graph.digital_output.paper_grade;
            if (!activeDigitalRefStyle && rawStyleCode != 0u) {
                effGrade = (rawStyleCode == 1u)
                    ? 1.0f
                    : std::exp(0.225f * (std::clamp(graph.digital_output.paper_grade, 0.0f, 5.0f) - 2.0f));
            }
            dg.tone_controls[0]     = effGrade;
            dg.tone_controls[1]     = graph.digital_output.highlight_rolloff;
            dg.tone_controls[2]     = graph.digital_output.shadow_toe;
            dg.tone_controls[3]     = graph.digital_output.black_anchor;
            dg.hdr_and_gh[0]        = graph.digital_output.target_headroom_stops;
            dg.hdr_and_gh[1]        = 0.0f;
            dg.hdr_and_gh[2]        = 0.0f;
            dg.hdr_and_gh[3]        = static_cast<float>(effStyleCode);
            if (!is_mono_) {
                if (labToneOn) {
                    dg.color_mat_row0[0] =  0.8040695f; dg.color_mat_row0[1] =  0.1680516f; dg.color_mat_row0[2] =  0.0278789f;
                    dg.color_mat_row1[0] =  0.0764922f; dg.color_mat_row1[1] =  0.9487413f; dg.color_mat_row1[2] = -0.0252335f;
                    dg.color_mat_row2[0] = -0.0204270f; dg.color_mat_row2[1] = -0.0313543f; dg.color_mat_row2[2] =  1.0517813f;
                } else {
                    dg.color_mat_row0[0] =  0.7538330f; dg.color_mat_row0[1] = 0.1985974f; dg.color_mat_row0[2] = 0.0475696f;
                    dg.color_mat_row1[0] =  0.0457438f; dg.color_mat_row1[1] = 0.9417772f; dg.color_mat_row1[2] = 0.0124789f;
                    dg.color_mat_row2[0] = -0.0012103f; dg.color_mat_row2[1] = 0.0176017f; dg.color_mat_row2[2] = 0.9836086f;
                }
            }
            if (labToneOn) {
                dg.tone = activeToneState.tone;
                const float grade05 = (rawStyleCode == 0u)
                    ? std::clamp(graph.digital_output.paper_grade * 2.0f, 0.0f, 5.0f)
                    : std::clamp(graph.digital_output.paper_grade, 0.0f, 5.0f);
                dg.digital_ref_params[0] = is_mono_ ? 0.0f : 1.0f;
                dg.digital_ref_params[1] = std::clamp(activeToneState.digital_k_per_stop, 0.08f, 0.45f);
                dg.digital_ref_params[2] = 1.18f * std::exp(0.18f * (grade05 - 2.0f));
                dg.digital_ref_params[3] = 0.0f;
            }
            dg.color_mat_row0[3] = std::clamp(graph.digital_output.shadow_detail, 0.0f, 1.0f);
            dg.color_mat_row1[3] = std::clamp(graph.digital_output.highlight_detail, 0.0f, 1.0f);
            if (activeDigitalRefStyle && effStyleCode != 4u) {
                const float effBaseRead = (graph.digital_output.base_read > 0.01f)
                    ? graph.digital_output.base_read
                    : std::max(is_mono_ ? material_->nominal_midgrey_d[0] : material_->nominal_midgrey_d[1], 0.05f);
                const float expShiftLogH = computeDigitalReferenceExposureShift(
                    std::clamp(graph.digital_output.exposure_ev, -6.0f, 6.0f),
                    effBaseRead, graph.digital_output.style, effGrade,
                    prepared_shadow_toe_.valid ? &prepared_shadow_toe_ : nullptr);
                dg.shadow_toe_params[0] = (graph.digital_output.base_read > 0.01f) ? graph.digital_output.base_read : 0.0f;
                dg.shadow_toe_params[1] = expShiftLogH;
                dg.shadow_toe_params[2] = prepared_shadow_toe_.valid ? prepared_shadow_toe_.black_read : 0.73f;
                dg.shadow_toe_params[3] = prepared_shadow_toe_.valid ? 1.0f : 0.0f;
                if (prepared_shadow_toe_.valid) {
                    for (int i = 0; i < 16; ++i) {
                        for (int c = 0; c < 4; ++c) {
                            dg.shadow_toe_table[i][c] = prepared_shadow_toe_.table[static_cast<size_t>(i * 4 + c)];
                        }
                    }
                }
            }
            dg.grade   = makeOutputGradeGPU(graph.output_grade);
            dg.display = makeDisplayParamsGPU(graph.display);
            uploadExistingPod(dev, ubo_deliver_, dg);
        } else if ((prepared_medium_ == SessionMediumKind::TransmissionPrint ||
                    prepared_medium_ == SessionMediumKind::ReflectionPaperColor) && print_mat_) {
            FusedPrintParamsGPU fp{};
            fp.width              = width_;
            fp.height             = height_;
            fp.lut_dim            = 33u;
            fp.curve_n            = 256u;
            fp.logh_min           = print_lh_min_;
            fp.logh_max           = print_lh_max_;
            fp.enable_cholesky_gh = 0u;
            fp.luma_corr_share    = 0.0f;
            for (int c = 0; c < 3; ++c) {
                fp.src_d_max[c]        = material_->nominal_dmax[c];
                fp.print_d_max[c]      = print_mat_->nominal_dmax[c];
                fp.silver_recv_attn[c] = silver_attn_[c];
            }
            fp.silver_recv_attn[3] = prepared_paper_mid_logh_;
            const bool toneActive = activeToneState.valid && ((activeToneState.tone.flags_and_pad[0] & 1u) != 0u);
            if (prepared_medium_ == SessionMediumKind::TransmissionPrint) {
                const float evLogH = toneActive ? 0.0f : (graph.transmission_print.print_exposure_ev * kLog10Of2);
                const bool beamsCarriedLights = prepared_use_additive_ && !prepared_use_custom_lamp_;
                const float refR = beamsCarriedLights ? prepared_printer_lights_[0] : 25.0f;
                const float refG = beamsCarriedLights ? prepared_printer_lights_[1] : 25.0f;
                const float refB = beamsCarriedLights ? prepared_printer_lights_[2] : 25.0f;
                fp.logh_shift[0]    = (graph.transmission_print.printer_lights_rgb[0] - refR) * 0.025f + evLogH;
                fp.logh_shift[1]    = (graph.transmission_print.printer_lights_rgb[1] - refG) * 0.025f + evLogH;
                fp.logh_shift[2]    = (graph.transmission_print.printer_lights_rgb[2] - refB) * 0.025f + evLogH;
                fp.logh_shift[3]    = std::max(graph.transmission_print.preflash_linear_h, 0.0f);
                fp.viewing_flare[0] = graph.transmission_print.viewing_flare;
                fp.viewing_flare[1] = std::clamp(graph.transmission_print.shadow_detail, 0.0f, 1.0f);
                fp.viewing_flare[2] = std::clamp(graph.transmission_print.highlight_detail, 0.0f, 1.0f);
                fp.viewing_flare[3] = prepared_print_pos_working_ ? -1.0f : 1.0f;
            } else {
                const float evLogH = toneActive ? 0.0f : (graph.paper_color.exposure_ev * kLog10Of2);
                fp.logh_shift[0]    = evLogH - (prepared_printer_profile_ ? 0.0f : graph.paper_color.dichroic_cmy[0] * 0.003f);
                fp.logh_shift[1]    = evLogH - (prepared_printer_profile_ ? 0.0f : graph.paper_color.dichroic_cmy[1] * 0.003f);
                fp.logh_shift[2]    = evLogH - (prepared_printer_profile_ ? 0.0f : graph.paper_color.dichroic_cmy[2] * 0.003f);
                fp.logh_shift[3]    = std::max(graph.paper_color.preflash_linear_h, 0.0f);
                fp.viewing_flare[0] = (prepared_surface_refl_ > 0.0f) ? 0.0f : graph.paper_color.viewing_flare;
                fp.viewing_flare[1] = std::clamp(graph.paper_color.shadow_detail, 0.0f, 1.0f);
                fp.viewing_flare[2] = std::clamp(graph.paper_color.highlight_detail, 0.0f, 1.0f);
                fp.viewing_flare[3] = prepared_print_pos_working_ ? -1.0f : 1.0f;
            }
            fp.full_and_roi[0] = width_;
            fp.full_and_roi[1] = height_;
            fp.full_and_roi[2] = 0u;
            fp.full_and_roi[3] = 0u;
            DisplayControls effDisp = graph.display;
            if (activeToneState.valid) {
                fp.tone = activeToneState.tone;
                fp.bpc  = activeToneState.bpc;
                if (effDisp.medium_white_a == 0.0f && effDisp.medium_white_b == 0.0f) {
                    effDisp.medium_white_a = activeToneState.medium_white_oklab[0];
                    effDisp.medium_white_b = activeToneState.medium_white_oklab[1];
                }
            }
            fp.grade   = makeOutputGradeGPU(graph.output_grade);
            fp.display = makeDisplayParamsGPU(effDisp);
            uploadExistingPod(dev, ubo_deliver_, fp);
        } else if (prepared_medium_ == SessionMediumKind::LabScan ||
                   prepared_medium_ == SessionMediumKind::Telecine) {
            FusedPrintParamsGPU fp{};
            fp.width              = width_;
            fp.height             = height_;
            fp.lut_dim            = 33u;
            fp.curve_n            = 256u;
            fp.logh_min           = print_lh_min_;
            fp.logh_max           = print_lh_max_;
            fp.enable_cholesky_gh = 0u;
            fp.luma_corr_share    = 0.0f;
            for (int c = 0; c < 3; ++c) {
                fp.src_d_max[c]        = material_->nominal_dmax[c];
                fp.print_d_max[c]      = prepared_scan_curve_range_;
                fp.silver_recv_attn[c] = silver_attn_[c];
            }
            fp.src_d_max[3]        = 1.0f;
            fp.silver_recv_attn[3] = 0.0f;
            const float evLogH = graph.scan_print.exposure_ev * kLog10Of2;
            for (int c = 0; c < 3; ++c) {
                fp.logh_shift[c] = graph.scan_print.timing_shift[c] + evLogH;
            }
            fp.logh_shift[3]    = 0.0f;
            fp.viewing_flare[0] = 0.0f;
            fp.viewing_flare[1] = std::clamp(graph.scan_print.shadow_detail, 0.0f, 1.0f);
            fp.viewing_flare[2] = std::clamp(graph.scan_print.highlight_detail, 0.0f, 1.0f);
            fp.viewing_flare[3] = 1.0f;
            fp.grade   = makeOutputGradeGPU(graph.output_grade);
            fp.display = makeDisplayParamsGPU(graph.display);
            uploadExistingPod(dev, ubo_deliver_, fp);
        }
    };

    auto encodeUnmix = [&](IGpuCommandEncoder& enc) {
        if (is_mono_) {
            BufferBinding bufs[2] = {{ubo_unmix_, 0}, {buf_mono_lut_, 0}};
            TextureBinding texs[2] = {{tex_in_}, {tex_dev_a_}};
            enc.dispatchCompute(cached_scan_.pso_unmix, {bufs, texs, {}}, width_, height_, 1, 16, 16, 1);
        } else {
            BufferBinding bufs[1] = {{ubo_unmix_, 0}};
            TextureBinding texs[3] = {{tex_in_}, {cached_scan_.lut_3d_tex}, {tex_dev_a_}};
            enc.dispatchCompute(cached_scan_.pso_unmix, {bufs, texs, {}}, width_, height_, 1, 16, 16, 1);
        }
    };

    auto encodeMeter = [&](IGpuCommandEncoder& enc) {
        BufferBinding bMg[2] = {{ubo_meter_grid_, 0}, {buf_meter_grid_, 0}};
        TextureBinding tMg[2] = {{tex_dev_a_}, {lut_film_to_recv_}};
        enc.dispatchCompute(is_mono_ ? pso_meter_grid_mono_ : pso_meter_grid_,
                            {bMg, tMg, {}}, meterGridW * 8u, meterGridH * 8u, 1u, 8u, 8u, 1u);
    };

    auto encodeDenoise = [&](IGpuCommandEncoder& enc) {
        if (!willDenoise) return;
        GpuTextureHandle curIn = tex_dev_a_;
        GpuTextureHandle curOut = tex_dev_b_;
        for (size_t i = 0; i < denoiseCount; ++i) {
            BufferBinding bufs[1] = {{ubo_denoise_[i], 0}};
            TextureBinding texs[2] = {{curIn}, {curOut}};
            enc.dispatchCompute(cached_scan_.pso_denoise, {bufs, texs, {}}, width_, height_, 1, 16, 16, 1);
            std::swap(curIn, curOut);
        }
    };

    auto encodeDeliver = [&](IGpuCommandEncoder& enc) {
        if (applyLiveMedMtf) {
            BufferBinding bMM[1] = {{ubo_medium_mtf_, 0}};
            TextureBinding tMM[2] = {{postDenoiseTex}, {altDevTex}};
            enc.dispatchCompute(is_mono_ ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                {bMM, tMM, {}}, width_, height_, 1, 16, 16, 1);
        }
        if (prepared_medium_ == SessionMediumKind::DirectView) {
            BufferBinding bD[1] = {{ubo_deliver_, 0}};
            TextureBinding tD[3] = {{deliveredDevTex}, {lut_print_to_xyz_}, {lut_gamut_hull_}};
            enc.drawFullscreenFragment(pso_deliver_, tex_out_, {bD, tD, {}});
        } else if (prepared_medium_ == SessionMediumKind::DigitalOutput) {
            BufferBinding bD[1] = {{ubo_deliver_, 0}};
            TextureBinding tD[3] = {{deliveredDevTex}, {lut_film_to_recv_}, {lut_gamut_hull_}};
            enc.drawFullscreenFragment(pso_deliver_, tex_out_, {bD, tD, {}});
        } else {
            BufferBinding bD[2] = {{ubo_deliver_, 0}, {buf_print_hd_, 0}};
            TextureBinding tD[4] = {{deliveredDevTex}, {lut_film_to_recv_}, {lut_print_to_xyz_}, {lut_gamut_hull_}};
            enc.drawFullscreenFragment(pso_deliver_, tex_out_, {bD, tD, {}});
        }
    };

    PrintToneState activeToneState{};
    if (usingSuppliedTone) {
        activeToneState = graph.print_tone.supplied_state;
    } else if (!wantsPrintTone && isPrintToneMedium && paper_cal_.valid) {
        const bool wantBpcOrWhite =
            (graph.print_tone.bpc_mode == 1) ||
            (isSDRBoundedDeliveryActive(graph.display) && graph.print_tone.bpc_mode != 0);
        if (wantBpcOrWhite) {
            const bool isRa4 = (prepared_medium_ == SessionMediumKind::ReflectionPaperColor);
            activeToneState.bpc = paper_cal_.buildViewingBpc(
                graph.print_tone.bpc_mode, isRa4 ? prepared_surface_refl_ : 0.0f, isRa4);
            activeToneState.medium_white_oklab = paper_cal_.white_oklab_ab;
            activeToneState.valid = true;
        }
    }

    double totalGpuMs = 0.0;
    if (meterBeforeDeliver) {
        // Frame 0 (or exact single-frame mode): meter before delivering so Frame 0 is immediately well-exposed!
        DispatchStats st1{}, st2{};
        bool ok = dev.submitAndWait([&](IGpuCommandEncoder& enc) {
            encodeUnmix(enc);
            encodeMeter(enc);
        }, &st1);
        totalGpuMs += st1.gpu_ms;
        if (!ok) {
            res.error = "live scan GPU submit failed during initial unmix/meter";
            return res;
        }
        updateMetricsFromMeterGrid(clampedAlpha);
        if (has_tone_state_) {
            activeToneState = solveToneFromMetrics(last_smooth_metrics_);
        }
        uploadDeliverUbo(activeToneState);

        ok = dev.submitAndWait([&](IGpuCommandEncoder& enc) {
            encodeDenoise(enc);
            encodeDeliver(enc);
        }, &st2);
        totalGpuMs += st2.gpu_ms;
        if (!ok) {
            res.error = "live scan GPU submit failed during initial delivery";
            return res;
        }
    } else {
        // Steady state (frames N >= 1): ONE SINGLE command buffer for unmix + optional meter + optional denoise + deliver!
        if (wantsPrintTone && !usingSuppliedTone && has_tone_state_) {
            activeToneState = solveToneFromMetrics(last_smooth_metrics_);
        }
        uploadDeliverUbo(activeToneState);

        DispatchStats st{};
        bool ok = dev.submitAndWait([&](IGpuCommandEncoder& enc) {
            encodeUnmix(enc);
            if (wantsLiveMeter) {
                encodeMeter(enc);
            }
            encodeDenoise(enc);
            encodeDeliver(enc);
        }, &st);
        totalGpuMs = st.gpu_ms;
        if (!ok) {
            res.error = "live scan GPU submit failed";
            return res;
        }
        if (wantsLiveMeter) {
            updateMetricsFromMeterGrid(clampedAlpha);
        }
    }

    // 4. Read back result directly from UMA HostVisible output texture (zero-blit getBytes on Apple Silicon!)
    if (!dev.readbackTexture2D(tex_out_,
                               output_bytes.subspan(0, static_cast<size_t>(outBpr * height_)),
                               static_cast<uint32_t>(outBpr))) {
        res.error = "live scan output texture readback failed";
        return res;
    }

    last_tone_state_       = activeToneState;
    res.ok                 = true;
    res.frame_index        = frame_index_;
    res.gpu_ms             = totalGpuMs;
    res.solved_exposure_ev = activeToneState.valid ? activeToneState.solved_shift_ev : 0.0f;
    res.print_tone_state   = activeToneState;
    ++frame_index_;
    return res;
}

} // namespace film::session
