#include "film/capi/film_capi.h"

#include "film/assets/pack_loader.hpp"
#include "film/assets/reflectance_prior.hpp"
#include "film/compute/backend.hpp"
#include "film/graph/movie_input.hpp"
#include "film/session/sessions.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <exception>
#include <initializer_list>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace {

thread_local std::string g_last_error;

ff_status_t setError(ff_status_t code, const std::string& msg) noexcept {
    g_last_error = msg;
    return code;
}

// Safely extract underlying integer value of an ABI enum without triggering UBSan on out-of-range callers
template <typename EnumT>
uint32_t rawEnumValue(const EnumT& e) noexcept {
    uint32_t v = 0;
    static_assert(sizeof(EnumT) <= sizeof(uint32_t), "Unexpected enum width");
    std::memcpy(&v, &e, sizeof(EnumT));
    return v;
}

bool toPixelFormat(const ff_pixel_format_t& fmt, film::compute::PixelFormat& out) noexcept {
    using film::compute::PixelFormat;
    switch (rawEnumValue(fmt)) {
        case FF_FMT_RGBA16_UINT:   out = PixelFormat::RGBA16Uint;   return true;
        case FF_FMT_R32_FLOAT:     out = PixelFormat::R32Float;     return true;
        case FF_FMT_RGBA16_FLOAT:  out = PixelFormat::RGBA16Float;  return true;
        case FF_FMT_RGBA32_FLOAT:  out = PixelFormat::RGBA32Float;  return true;
        case FF_FMT_RGBA8_UNORM:   out = PixelFormat::RGBA8Unorm;   return true;
        case FF_FMT_BGRA8_UNORM:   out = PixelFormat::BGRA8Unorm;   return true;
        case FF_FMT_RGB10A2_UNORM: out = PixelFormat::RGB10A2Unorm; return true;
        case FF_FMT_RGBA16_UNORM:  out = PixelFormat::RGBA16Unorm;  return true;
        case FF_FMT_R8_UNORM:      out = PixelFormat::R8Unorm;      return true;
        case FF_FMT_RG8_UNORM:     out = PixelFormat::RG8Unorm;     return true;
        case FF_FMT_R16_UNORM:     out = PixelFormat::R16Unorm;     return true;
        case FF_FMT_RG16_UNORM:    out = PixelFormat::RG16Unorm;    return true;
        case FF_FMT_RGBA8_SRGB:    out = PixelFormat::RGBA8Srgb;    return true;
        default:                   return false;
    }
}

film::compute::TextureUsage toTextureUsage(uint32_t flags) noexcept {
    using film::compute::TextureUsage;
    TextureUsage u = TextureUsage::None;
    if (flags & FF_USAGE_SAMPLED)       u = u | TextureUsage::Sampled;
    if (flags & FF_USAGE_STORAGE)       u = u | TextureUsage::Storage;
    if (flags & FF_USAGE_RENDER_TARGET) u = u | TextureUsage::RenderTarget;
    if (flags & FF_USAGE_COPY_SRC)      u = u | TextureUsage::CopySrc;
    if (flags & FF_USAGE_COPY_DST)      u = u | TextureUsage::CopyDst;
    return u;
}

bool toMediumKind(const ff_medium_kind_t& m, film::session::SessionMediumKind& out) noexcept {
    using film::session::SessionMediumKind;
    switch (rawEnumValue(m)) {
        case FF_MEDIUM_DIRECT_VIEW:            out = SessionMediumKind::DirectView;           return true;
        case FF_MEDIUM_DIGITAL_OUTPUT:         out = SessionMediumKind::DigitalOutput;        return true;
        case FF_MEDIUM_TRANSMISSION_PRINT:     out = SessionMediumKind::TransmissionPrint;    return true;
        case FF_MEDIUM_REFLECTION_PAPER_COLOR: out = SessionMediumKind::ReflectionPaperColor; return true;
        case FF_MEDIUM_REFLECTION_PAPER_VC:    out = SessionMediumKind::ReflectionPaperVC;    return true;
        case FF_MEDIUM_LAB_SCAN:               out = SessionMediumKind::LabScan;              return true;
        case FF_MEDIUM_TELECINE:               out = SessionMediumKind::Telecine;             return true;
        default:                               return false;
    }
}

bool toGamut(const ff_display_gamut_t& g, film::graph::DisplayGamut& out) noexcept {
    using film::graph::DisplayGamut;
    switch (rawEnumValue(g)) {
        case FF_GAMUT_SRGB:       out = DisplayGamut::SRGB;      return true;
        case FF_GAMUT_DISPLAY_P3: out = DisplayGamut::DisplayP3; return true;
        case FF_GAMUT_REC2020:    out = DisplayGamut::Rec2020;   return true;
        default:                  return false;
    }
}

bool toTransfer(const ff_display_transfer_t& t, film::graph::DisplayTransfer& out) noexcept {
    using film::graph::DisplayTransfer;
    switch (rawEnumValue(t)) {
        case FF_TRANSFER_SRGB:    out = DisplayTransfer::SRGB;    return true;
        case FF_TRANSFER_LINEAR:  out = DisplayTransfer::Linear;  return true;
        case FF_TRANSFER_GAMMA22: out = DisplayTransfer::Gamma22; return true;
        case FF_TRANSFER_PQ:      out = DisplayTransfer::PQ;      return true;
        case FF_TRANSFER_HLG:     out = DisplayTransfer::HLG;     return true;
        default:                  return false;
    }
}

bool toLensFilter(const ff_wratten_filter_t& f, film::lens::WrattenFilterPreset& out) noexcept {
    using film::lens::WrattenFilterPreset;
    switch (rawEnumValue(f)) {
        case FF_FILTER_NONE:           out = WrattenFilterPreset::None;           return true;
        case FF_FILTER_WRATTEN_85B:    out = WrattenFilterPreset::Wratten85B;     return true;
        case FF_FILTER_WRATTEN_80A:    out = WrattenFilterPreset::Wratten80A;     return true;
        case FF_FILTER_WRATTEN_25_RED: out = WrattenFilterPreset::Wratten25Red;   return true;
        case FF_FILTER_WRATTEN_8_YEL:  out = WrattenFilterPreset::Wratten8Yellow; return true;
        case FF_FILTER_WRATTEN_11_GRN: out = WrattenFilterPreset::Wratten11Green; return true;
        default:                       return false;
    }
}

bool toFilterMetering(uint32_t metering, film::graph::LensFilterMetering& out) noexcept {
    if (metering > FF_FILTER_METERING_FILM_SPEED) return false;
    out = static_cast<film::graph::LensFilterMetering>(metering);
    return true;
}

bool toSurfaceFinish(const ff_surface_finish_t& s, film::finishing::PaperSurfaceFinish& out) noexcept {
    using film::finishing::PaperSurfaceFinish;
    switch (rawEnumValue(s)) {
        case FF_FINISH_GLOSSY:    out = PaperSurfaceFinish::Glossy;   return true;
        case FF_FINISH_LUSTRE:    out = PaperSurfaceFinish::Lustre;   return true;
        case FF_FINISH_MATTE_RAG: out = PaperSurfaceFinish::MatteRag; return true;
        default:                  return false;
    }
}

bool isValidSceneInputFormat(film::compute::PixelFormat pf) noexcept {
    using film::compute::PixelFormat;
    return pf == PixelFormat::RGBA32Float || pf == PixelFormat::RGBA16Float ||
           pf == PixelFormat::RGBA8Unorm  || pf == PixelFormat::BGRA8Unorm  ||
           pf == PixelFormat::RGB10A2Unorm || pf == PixelFormat::RGBA16Unorm;
}

bool isValidRenderTargetFormat(film::compute::PixelFormat pf) noexcept {
    using film::compute::PixelFormat;
    return pf == PixelFormat::RGBA8Unorm  || pf == PixelFormat::BGRA8Unorm  ||
           pf == PixelFormat::RGBA16Float || pf == PixelFormat::RGBA32Float ||
           pf == PixelFormat::RGB10A2Unorm || pf == PixelFormat::RGBA16Unorm || pf == PixelFormat::RGBA8Srgb;
}

bool allFinite(std::initializer_list<float> vals) noexcept {
    for (float v : vals) {
        if (!std::isfinite(v)) return false;
    }
    return true;
}

constexpr size_t kGraphDescV1Size  = offsetof(ff_graph_desc_t, print_tone_mode);
constexpr size_t kStreamDescV1Size = offsetof(ff_stream_desc_t, print_tone_mode);

void applyV2DisplayAndFinish(const uint32_t delivery_intent,
                             const uint32_t delivery_limit_gamut,
                             const uint32_t delivery_flags,
                             const float delivery_code_lo,
                             const float delivery_code_hi,
                             const float delivery_ceiling_knee_l,
                             const float delivery_ceiling_max_l,
                             const float delivery_black_floor_l,
                             const float delivery_gamut_knee,
                             const int32_t print_finish_enable,
                             const float print_finish_gains[3],
                             const float print_finish_highlights,
                             const float print_finish_shadows,
                             const float print_finish_saturation,
                             const float print_finish_vibrance,
                             const bool is_lab_digital_ref,
                             film::graph::DisplayControls& disp,
                             film::graph::OutputGradeControls& grade) noexcept
{
    disp.delivery_intent = (delivery_intent == FF_DELIVERY_SDR_BOUNDED)
        ? film::graph::DisplayDeliveryIntent::SDRBounded
        : (delivery_intent == FF_DELIVERY_HDR)
            ? film::graph::DisplayDeliveryIntent::HDR
            : film::graph::DisplayDeliveryIntent::Legacy;
    switch (delivery_limit_gamut) {
        case FF_LIMIT_GAMUT_SRGB:       disp.limit_gamut = film::graph::DisplayLimitGamut::SRGB; break;
        case FF_LIMIT_GAMUT_DISPLAY_P3: disp.limit_gamut = film::graph::DisplayLimitGamut::DisplayP3; break;
        case FF_LIMIT_GAMUT_REC2020:    disp.limit_gamut = film::graph::DisplayLimitGamut::Rec2020; break;
        default:                        disp.limit_gamut = film::graph::DisplayLimitGamut::MatchContainer; break;
    }
    const float defCodeLo   = is_lab_digital_ref ? 0.0005f : 0.0020f;
    const float defCodeHi   = is_lab_digital_ref ? 0.9890f : 0.9900f;
    const float defCeilKnee = is_lab_digital_ref ? 0.9680f : 0.9650f;
    const float defCeilMax  = is_lab_digital_ref ? 0.9945f : 0.9950f;
    const float defFloorL   = is_lab_digital_ref ? 0.0880f : 0.1260f;
    disp.delivery_flags  = (delivery_flags != 0u) ? delivery_flags : 7u;
    disp.code_lo         = (delivery_code_lo >= 0.0f) ? delivery_code_lo : defCodeLo;
    disp.code_hi         = (delivery_code_hi > 0.0f) ? delivery_code_hi : defCodeHi;
    disp.ceiling_knee_l  = (delivery_ceiling_knee_l > 0.0f) ? delivery_ceiling_knee_l : defCeilKnee;
    disp.ceiling_max_l   = (delivery_ceiling_max_l > 0.0f) ? delivery_ceiling_max_l : defCeilMax;
    disp.black_floor_l   = (delivery_black_floor_l >= 0.0f) ? delivery_black_floor_l : defFloorL;
    disp.gamut_knee_frac = (delivery_gamut_knee > 0.0f) ? delivery_gamut_knee : 0.80f;

    grade.enable_print_finish     = (print_finish_enable != 0);
    grade.print_finish_gains      = {print_finish_gains[0], print_finish_gains[1], print_finish_gains[2]};
    grade.print_finish_highlights = print_finish_highlights;
    grade.print_finish_shadows    = print_finish_shadows;
    grade.print_finish_saturation = print_finish_saturation;
    grade.print_finish_vibrance   = print_finish_vibrance;
}

bool suppliedToneStateFinite(const ff_print_tone_state_t& s) noexcept {
    return allFinite({
        s.shift_k, s.sign_dir, s.k_mid, s.k_origin,
        s.hi_knee_k, s.hi_room_k, s.hi_power, s.k_per_stop,
        s.sh_open_amt, s.sh_span_k, s.sh_slope_g, s.sh_black_k, s.sh_floor_k,
        s.bpc_white_xyz[0], s.bpc_white_xyz[1], s.bpc_white_xyz[2],
        s.bpc_scale_xyz[0], s.bpc_scale_xyz[1], s.bpc_scale_xyz[2],
        s.bpc_glare_xyz[0], s.bpc_glare_xyz[1], s.bpc_glare_xyz[2],
        s.bpc_strength,
        s.medium_white_oklab[0], s.medium_white_oklab[1],
        s.solved_shift_ev, s.sky_bias, s.scene_key_stops, s.scene_p01_stops, s.scene_p995_stops,
        s.digital_k_per_stop
    });
}

film::print::PrintToneState toCppPrintToneState(const ff_print_tone_state_t& in,
                                                float highlight_detail) noexcept
{
    film::print::PrintToneState out{};
    out.valid = (in.valid != 0u);
    out.tone.flags_and_pad[0]  = in.flags;
    out.tone.anchors[0]        = in.shift_k;
    out.tone.anchors[1]        = (in.sign_dir < 0.0f) ? -1.0f : 1.0f;
    out.tone.anchors[2]        = in.k_mid;
    out.tone.anchors[3]        = in.k_origin;
    out.tone.hi_curve[0]       = in.hi_knee_k;
    out.tone.hi_curve[1]       = in.hi_room_k;
    out.tone.hi_curve[2]       = in.hi_power;
    out.tone.hi_curve[3]       = in.k_per_stop;
    out.tone.sh_curve[0]       = in.sh_open_amt;
    out.tone.sh_curve[1]       = in.sh_span_k;
    out.tone.sh_curve[2]       = in.sh_slope_g;
    out.tone.sh_curve[3]       = in.sh_black_k;
    out.tone.sh_guard_dodge[0] = in.sh_floor_k;
    out.tone.sh_guard_dodge[1] = std::clamp(highlight_detail, 0.0f, 1.0f);
    for (int c = 0; c < 3; ++c) {
        out.bpc.white_xyz_and_strength[c] = in.bpc_white_xyz[c];
        out.bpc.scale_xyz_and_pad[c]      = in.bpc_scale_xyz[c];
        out.bpc.glare_xyz_and_pad[c]      = in.bpc_glare_xyz[c];
    }
    out.bpc.white_xyz_and_strength[3] = in.bpc_strength;
    out.medium_white_oklab = {in.medium_white_oklab[0], in.medium_white_oklab[1]};
    out.solved_shift_ev    = in.solved_shift_ev;
    out.sky_bias           = in.sky_bias;
    out.scene_key_stops    = in.scene_key_stops;
    out.scene_p01_stops    = in.scene_p01_stops;
    out.scene_p995_stops   = in.scene_p995_stops;
    out.digital_k_per_stop = (in.digital_k_per_stop > 0.05f) ? in.digital_k_per_stop : 0.18f;
    out.is_digital_ref_lab = (in.is_digital_ref_lab != 0u);
    return out;
}

ff_print_tone_state_t toCPrintToneState(const film::print::PrintToneState& in) noexcept {
    ff_print_tone_state_t out{};
    out.valid       = in.valid ? 1u : 0u;
    out.flags       = in.tone.flags_and_pad[0];
    out.shift_k     = in.tone.anchors[0];
    out.sign_dir    = in.tone.anchors[1];
    out.k_mid       = in.tone.anchors[2];
    out.k_origin    = in.tone.anchors[3];
    out.hi_knee_k   = in.tone.hi_curve[0];
    out.hi_room_k   = in.tone.hi_curve[1];
    out.hi_power    = in.tone.hi_curve[2];
    out.k_per_stop  = in.tone.hi_curve[3];
    out.sh_open_amt = in.tone.sh_curve[0];
    out.sh_span_k   = in.tone.sh_curve[1];
    out.sh_slope_g  = in.tone.sh_curve[2];
    out.sh_black_k  = in.tone.sh_curve[3];
    out.sh_floor_k  = in.tone.sh_guard_dodge[0];
    for (int c = 0; c < 3; ++c) {
        out.bpc_white_xyz[c] = in.bpc.white_xyz_and_strength[c];
        out.bpc_scale_xyz[c] = in.bpc.scale_xyz_and_pad[c];
        out.bpc_glare_xyz[c] = in.bpc.glare_xyz_and_pad[c];
    }
    out.bpc_strength          = in.bpc.white_xyz_and_strength[3];
    out.medium_white_oklab[0] = in.medium_white_oklab[0];
    out.medium_white_oklab[1] = in.medium_white_oklab[1];
    out.solved_shift_ev       = in.solved_shift_ev;
    out.sky_bias              = in.sky_bias;
    out.scene_key_stops       = in.scene_key_stops;
    out.scene_p01_stops       = in.scene_p01_stops;
    out.scene_p995_stops      = in.scene_p995_stops;
    out.digital_k_per_stop    = in.digital_k_per_stop;
    out.is_digital_ref_lab    = in.is_digital_ref_lab ? 1u : 0u;
    return out;
}

bool applyV2PrintTone(const uint32_t print_tone_mode,
                      const float midtone_bias_ev,
                      const float shoulder_protect,
                      const float shadow_open,
                      const int32_t bpc_mode,
                      const float user_trim_ev,
                      const float meter_rect_px[4],
                      const int32_t meter_rect_explicit,
                      const int32_t use_supplied_tone_state,
                      const ff_print_tone_state_t& supplied_tone_state,
                      const float highlight_detail,
                      const film::session::SessionMediumKind medium,
                      film::print::PrintToneControls& out,
                      std::string& err) noexcept
{
    if (use_supplied_tone_state != 0 && !suppliedToneStateFinite(supplied_tone_state)) {
        err = "supplied_tone_state contains non-finite float";
        return false;
    }
    const bool isScanMedium = (medium == film::session::SessionMediumKind::LabScan ||
                               medium == film::session::SessionMediumKind::Telecine);
    if (isScanMedium || print_tone_mode == FF_PRINT_TONE_OFF) {
        out.mode = film::print::PrintToneMode::Off;
    } else if (print_tone_mode == FF_PRINT_TONE_REGIONAL) {
        out.mode = film::print::PrintToneMode::Regional;
    } else if (print_tone_mode == FF_PRINT_TONE_FIXED) {
        out.mode = film::print::PrintToneMode::Fixed;
    } else {
        out.mode = film::print::PrintToneMode::Global;
    }
    out.midtone_bias_ev               = std::clamp(midtone_bias_ev, -2.0f, 2.0f);
    out.shoulder_protect              = std::clamp(shoulder_protect, 0.0f, 1.0f);
    out.shadow_open                   = std::clamp(shadow_open, 0.0f, 1.0f);
    out.bpc_mode                      = (bpc_mode < 0) ? -1 : ((bpc_mode == 0) ? 0 : 1);
    out.user_trim_ev                  = std::clamp(user_trim_ev, -6.0f, 6.0f);
    out.meter_rect_px                 = {meter_rect_px[0], meter_rect_px[1], meter_rect_px[2], meter_rect_px[3]};
    out.explicit_meter_rect           = (meter_rect_explicit != 0) && (meter_rect_px[2] > 1.0f && meter_rect_px[3] > 1.0f);
    out.use_supplied_state            = (use_supplied_tone_state != 0) && !isScanMedium;
    if (out.use_supplied_state) {
        out.supplied_state = toCppPrintToneState(supplied_tone_state, highlight_detail);
    }
    return true;
}

// Light leak: validates and copies the caller's resolved block (film_capi.h, "Light leak").
static_assert(sizeof(ff_light_leak_t) == sizeof(film::graph::LightLeakParamsGPU), "ff_light_leak_t layout mismatch");
bool applyLightLeak(const ff_light_leak_t* leak, film::graph::FilmSimulateParams& sim, std::string& err) {
    sim.light_leak.reset();
    if (!leak) return true;
    film::graph::LightLeakParamsGPU block{};
    std::memcpy(&block, leak, sizeof(block));
    bool active = false;
    if (!film::graph::validateLightLeak(block, active, err)) return false;
    if (active) sim.light_leak = block;
    return true;
}

bool applyCameraSensor(const float* ssf_3x81,
                       const float* capture_illum_81,
                       float capture_kelvin,
                       int32_t input_is_camera_linear,
                       const float* camera_to_rec2020_3x3,
                       film::graph::FilmSimulateParams& sim,
                       std::string& err)
{
    sim.camera_sensor = {};
    if (!ssf_3x81) return true;
    if (!std::isfinite(capture_kelvin) || capture_kelvin < 0.0f) {
        err = "camera_sensor: capture_illuminant_kelvin must be finite and >= 0";
        return false;
    }
    double chSum[3] = {0.0, 0.0, 0.0};
    for (int c = 0; c < 3; ++c) {
        for (size_t i = 0; i < film::core::kSpectralBands; ++i) {
            const float v = ssf_3x81[static_cast<size_t>(c) * film::core::kSpectralBands + i];
            if (!std::isfinite(v) || v < 0.0f) {
                err = "camera_sensor: camera_ssf_3x81 contains non-finite or negative sample";
                return false;
            }
            sim.camera_sensor.camera_ssf[c][i] = v;
            chSum[c] += static_cast<double>(v);
        }
        if (chSum[c] <= 1e-12) {
            err = "camera_sensor: camera_ssf_3x81 channel has zero energy";
            return false;
        }
    }
    if (capture_illum_81) {
        double illSum = 0.0;
        for (size_t i = 0; i < film::core::kSpectralBands; ++i) {
            const float v = capture_illum_81[i];
            if (!std::isfinite(v) || v < 0.0f) {
                err = "camera_sensor: capture_illuminant_81 contains non-finite or negative sample";
                return false;
            }
            sim.camera_sensor.capture_illum[i] = v;
            illSum += static_cast<double>(v);
        }
        if (illSum <= 1e-12) {
            err = "camera_sensor: capture_illuminant_81 has zero energy";
            return false;
        }
    } else if (capture_kelvin > 0.0f) {
        sim.camera_sensor.capture_illum = film::assets::illuminantAtLocusNorm(capture_kelvin);
    }
    const film::core::Spectrum81 lumIll = (capture_illum_81 || capture_kelvin > 0.0f)
        ? sim.camera_sensor.capture_illum
        : film::assets::illuminantD65Norm();
    sim.camera_sensor.luma_weights = film::graph::fitCameraLumaWeights(sim.camera_sensor.camera_ssf, lumIll);
    sim.camera_sensor.active = true;
    sim.camera_sensor.input_is_camera_linear = (input_is_camera_linear != 0);
    if (camera_to_rec2020_3x3) {
        if (!film::graph::invertWhitePreserving3x3(camera_to_rec2020_3x3, sim.camera_sensor.rec2020_to_cam)) {
            err = "camera_sensor: camera_to_rec2020_3x3 is non-finite or singular";
            return false;
        }
        sim.camera_sensor.has_rec2020_to_cam = true;
    }
    return true;
}

// The variable-contrast enlarger's filtration: magenta (hardens) and yellow (softens) densities as
// spectral transmittance, shared by still and stream descriptors.
film::core::Spectrum81 vcFilterTransmittance(float magenta, float yellow) {
    const float vcM = std::clamp(magenta, 0.0f, 1.5f);
    const float vcY = std::clamp(yellow,  0.0f, 1.5f);
    film::core::Spectrum81 t{};
    for (size_t i = 0; i < film::core::kSpectralBands; ++i) {
        const float wl = 380.0f + 5.0f * static_cast<float>(i);
        const float m  = std::exp(-0.5f * std::pow((wl - 550.0f) / 45.0f, 2.0f));
        const float y  = 1.0f / (1.0f + std::exp((wl - 500.0f) / 12.0f));
        t[i] = std::pow(10.0f, -vcM * m - vcY * y);
    }
    return t;
}

// The taking lens both descriptions carry, laid in front of the film.
template <typename Desc>
bool applyLens(const Desc& d, film::lens::FilmLensConfig& lens, std::string& err) {
    if (d.lens_use_custom_filter != 0) {
        lens.filter_preset = film::lens::WrattenFilterPreset::CustomSpectrum;
        for (size_t i = 0; i < 81; ++i) {
            if (!std::isfinite(d.lens_custom_filter_trans[i])) {
                err = "lens_custom_filter_trans contains non-finite float";
                return false;
            }
            lens.custom_filter_trans[i] = std::clamp(d.lens_custom_filter_trans[i], 0.0f, 1.0f);
        }
    }
    if (!toFilterMetering(d.lens_filter_metering, lens.filter_metering)) {
        err = "Invalid ff_lens_filter_metering_t";
        return false;
    }
    lens.bloom_strength = d.lens_bloom_strength;
    lens.bloom_sigma_px = (d.lens_bloom_sigma_px > 0.0f) ? d.lens_bloom_sigma_px : 8.0f;
    lens.veiling_glare  = d.lens_veiling_glare;
    if (d.lens_optics_preset > FF_LENS_OPTICS_VINTAGE_SOFT) {
        err = "Invalid lens_optics_preset (must be 0..3)";
        return false;
    }
    film::lens::applyLensOpticsPreset(lens, static_cast<film::lens::LensOpticsPreset>(d.lens_optics_preset));
    return true;
}

bool translateGraph(const ff_graph_desc_t& in_d, film::session::UnifiedGraphConfig& g, std::string& err) {
    if (in_d.struct_size < kGraphDescV1Size || in_d.struct_size > sizeof(ff_graph_desc_t)) {
        err = "ff_graph_desc_t::struct_size mismatch (call ff_graph_desc_init_default)";
        return false;
    }
    ff_graph_desc_t d{};
    ff_graph_desc_init_default(&d);
    std::memcpy(&d, &in_d, in_d.struct_size);
    if (!allFinite({d.lens_bloom_strength, d.lens_bloom_sigma_px, d.lens_veiling_glare, d.lens_vignette_cos4,
                    d.exposure_ev, d.push_pull_stops, d.bleach_bypass,
                    d.scanner_clear_base_rgb[0], d.scanner_clear_base_rgb[1], d.scanner_clear_base_rgb[2],
                    d.scanner_stray_light_rgb[0], d.scanner_stray_light_rgb[1], d.scanner_stray_light_rgb[2],
                    d.scanner_color_separation, d.print_exposure_ev,
                    d.printer_lights_rgb[0], d.printer_lights_rgb[1], d.printer_lights_rgb[2],
                    d.dichroic_cmy[0], d.dichroic_cmy[1], d.dichroic_cmy[2],
                    d.digital_paper_grade, d.digital_hdr_headroom_stops,
                    d.grade_exposure_ev, d.grade_contrast, d.grade_saturation,
                    d.finishing_border_fraction,
                    d.finishing_border_rgb[0], d.finishing_border_rgb[1], d.finishing_border_rgb[2],
                    d.gate_width_mm, d.gate_height_mm,
                    d.wb_gains[0], d.wb_gains[1], d.wb_gains[2],
                    d.grain_scale, d.halation_scale, d.dir_scale,
                    d.grade_highlights, d.grade_shadows, d.grade_vibrance,
                    d.effects_sharpen, d.effects_clarity, d.effects_vignette,
                    d.camera_preflash, d.hdr_headroom, d.hdr_range, d.hdr_rolloff,
                    d.grain_mottle_share_override, d.grain_mottle_ratio_override,
                    d.grain_size_scale, d.grain_luma_corr_override,
                    d.grain_layer_weights_scale[0], d.grain_layer_weights_scale[1], d.grain_layer_weights_scale[2],
                    d.halation_return_ratio, d.halation_source_colour, d.halation_haze_mm,
                    d.halation_rgb_gain[0], d.halation_rgb_gain[1], d.halation_rgb_gain[2],
                    d.anti_halation_scale, d.base_thickness_scale, d.pressure_plate_reflectance,
                    d.coupler_self_scale, d.coupler_reach_scale, d.coupler_rg_scale, d.coupler_gb_scale,
                    d.chromatic_fringe_amount, d.chromatic_fringe_radius_mm,
                    d.curve_logh_shift[0], d.curve_logh_shift[1], d.curve_logh_shift[2],
                    d.curve_fog_d[0], d.curve_fog_d[1], d.curve_fog_d[2], d.print_correction,
                    d.callier_blend, d.enlarger_kelvin, d.print_viewing_kelvin, d.print_preflash,
                    d.viewing_flare, d.shadow_detail, d.highlight_detail,
                    d.vc_magenta, d.vc_yellow,
                    d.grade_lift_rgb[0], d.grade_lift_rgb[1], d.grade_lift_rgb[2],
                    d.grade_gamma_rgb[0], d.grade_gamma_rgb[1], d.grade_gamma_rgb[2],
                    d.grade_gain_rgb[0], d.grade_gain_rgb[1], d.grade_gain_rgb[2],
                    d.grade_whites, d.grade_blacks, d.grade_temperature, d.grade_tint,
                    d.gate_rect_px[0], d.gate_rect_px[1], d.gate_rect_px[2], d.gate_rect_px[3],
                    d.gate_radius_px, d.gate_corner_px,
                    d.carrier_rect_px[0], d.carrier_rect_px[1], d.carrier_rect_px[2], d.carrier_rect_px[3],
                    d.carrier_corner_px, d.carrier_shadow_radius_px,
                    d.carrier_filing_depth_px, d.carrier_filing_cell_px,
                    d.scene_highlights, d.scene_shadows,
                    d.scene_saturation_offset, d.scene_vibrance,
                    d.grain_softness, d.grain_colour_scale,
                    d.printer_magenta, d.printer_yellow,
                    d.lab_scan_look,
                    d.lab_scan_scale[0], d.lab_scan_scale[1], d.lab_scan_scale[2],
                    d.lab_scan_shift[0], d.lab_scan_shift[1], d.lab_scan_shift[2],
                    d.scene_tone_key, d.digital_base_read,
                    d.digital_auto_shift[0], d.digital_auto_shift[1], d.digital_auto_shift[2],
                    d.receiver_bands_nm[0], d.receiver_bands_nm[1], d.receiver_bands_nm[2],
                    d.display_shoulder_knee,
                    d.scanner_unmix_density_scale,
                    d.scanner_record_gains[0], d.scanner_record_gains[1], d.scanner_record_gains[2],
                    d.scanner_dye_peaks[0], d.scanner_dye_peaks[1], d.scanner_dye_peaks[2],
                    d.scanner_balance_max_d,
                    d.scanner_min_sample_rgb[0], d.scanner_min_sample_rgb[1], d.scanner_min_sample_rgb[2],
                    d.scanner_max_sample_rgb[0], d.scanner_max_sample_rgb[1], d.scanner_max_sample_rgb[2],
                    d.scanner_opaque_density, d.scanner_chroma_denoise, d.scanner_luma_denoise,
                    d.scanner_denoise_detail, d.scanner_denoise_size,
                    d.print_tone_midtone_bias_ev, d.print_tone_shoulder_protect, d.print_tone_shadow_open,
                    d.print_user_trim_ev, d.meter_rect_px[0], d.meter_rect_px[1], d.meter_rect_px[2], d.meter_rect_px[3],
                    d.delivery_code_lo, d.delivery_code_hi, d.delivery_ceiling_knee_l, d.delivery_ceiling_max_l,
                    d.delivery_black_floor_l, d.delivery_gamut_knee,
                    d.print_finish_gains[0], d.print_finish_gains[1], d.print_finish_gains[2],
                    d.print_finish_highlights, d.print_finish_shadows, d.print_finish_saturation, d.print_finish_vibrance,
                    d.print_hdr_headroom_stops, d.print_hdr_shoulder,
                    d.print_hdr_specular_expand, d.print_hdr_highlight_chroma,
                    d.lens_mtf_sigma_mm, d.lens_glare_strength, d.lens_glare_sigma_mm,
                    d.emulsion_glow_scale, d.output_softness_scale,
                    d.base_thickness_um_override, d.base_refractive_index_override})) {
        err = "ff_graph_desc_t contains non-finite float (NaN/Inf)";
        return false;
    }

    uint32_t prodRaw = rawEnumValue(d.producer);
    if (prodRaw != FF_PRODUCER_SIMULATE && prodRaw != FF_PRODUCER_SCAN) {
        err = "Invalid ff_producer_kind_t";
        return false;
    }
    g = {};
    g.producer = (prodRaw == FF_PRODUCER_SCAN)
        ? film::session::ProducerKind::Scan
        : film::session::ProducerKind::Simulate;

    if (!toLensFilter(d.lens_filter, g.lens.filter_preset)) {
        err = "Invalid ff_wratten_filter_t";
        return false;
    }
    if (!toMediumKind(d.medium, g.medium)) {
        err = "Invalid ff_medium_kind_t";
        return false;
    }
    if (!toGamut(d.display_gamut, g.display.gamut)) {
        err = "Invalid ff_display_gamut_t";
        return false;
    }
    if (!toTransfer(d.display_transfer, g.display.transfer)) {
        err = "Invalid ff_display_transfer_t";
        return false;
    }
    if (!toSurfaceFinish(d.finishing_surface, g.finishing.surface)) {
        err = "Invalid ff_surface_finish_t";
        return false;
    }
    if (d.display_dither_bits != 0u && d.display_dither_bits != 8u && d.display_dither_bits != 10u) {
        err = "display_dither_bits must be 0, 8, or 10";
        return false;
    }

    if (!applyLens(d, g.lens, err)) return false;
    g.lens.vignette_cos4_power      = d.lens_vignette_cos4;
    if (d.lens_mtf_sigma_mm > 0.0f)   g.lens.lens_mtf_sigma_mm   = d.lens_mtf_sigma_mm;
    if (d.lens_glare_strength > 0.0f) g.lens.lens_glare_strength = d.lens_glare_strength;
    if (d.lens_glare_sigma_mm > 0.0f) g.lens.lens_glare_sigma_mm = d.lens_glare_sigma_mm;
    if (d.gate_width_mm > 0.5f)       g.lens.gate_width_mm       = d.gate_width_mm;

    g.simulate.stock_id        = d.stock_id ? d.stock_id : "vision500t";
    g.simulate.exposure_ev     = d.exposure_ev;
    g.simulate.push_pull_stops = d.push_pull_stops;
    g.simulate.enable_mtf      = (d.enable_mtf != 0);
    g.simulate.enable_halation = (d.enable_halation != 0);
    g.simulate.enable_dir      = (d.enable_dir != 0);
    g.simulate.enable_grain    = (d.enable_grain != 0);
    g.simulate.bleach_bypass   = d.bleach_bypass;
    g.simulate.frame_seed      = d.frame_seed;
    g.simulate.gate_width_mm   = d.gate_width_mm;
    g.simulate.gate_height_mm  = d.gate_height_mm;
    g.simulate.wb_gains        = {d.wb_gains[0], d.wb_gains[1], d.wb_gains[2]};
    g.simulate.grain_scale     = d.grain_scale;
    g.simulate.halation_scale  = d.halation_scale;
    g.simulate.emulsion_glow_scale = std::clamp(d.emulsion_glow_scale, 0.0f, 2.0f);
    {
        const float soft = film::graph::mediumMtfSettingForScale(d.output_softness_scale);
        g.transmission_print.print_mtf_sigma_mm = soft;
        g.paper_color.paper_mtf_sigma_mm        = soft;
        g.paper_vc.paper_mtf_sigma_mm           = soft;
        g.scan_print.scan_mtf_sigma_mm          = soft;
        g.digital_output.cineon_mtf_sigma_mm    = soft;
    }
    g.simulate.dir_scale       = d.dir_scale;
    g.simulate.camera_preflash = d.camera_preflash;
    g.simulate.hdr_headroom    = (d.hdr_headroom > 0.0f) ? d.hdr_headroom : 1.0f;
    g.simulate.hdr_range       = d.hdr_range;
    g.simulate.hdr_rolloff     = d.hdr_rolloff;
    g.simulate.grain_mottle_share_override = d.grain_mottle_share_override;
    g.simulate.grain_mottle_ratio_override = d.grain_mottle_ratio_override;
    g.simulate.grain_size_scale            = (d.grain_size_scale > 0.0f) ? d.grain_size_scale : 1.0f;
    g.simulate.grain_luma_corr_override    = d.grain_luma_corr_override;
    g.simulate.grain_layer_weights_scale   = {d.grain_layer_weights_scale[0], d.grain_layer_weights_scale[1], d.grain_layer_weights_scale[2]};
    g.simulate.halation_return_ratio       = d.halation_return_ratio;
    g.simulate.halation_source_colour      = d.halation_source_colour;
    g.simulate.halation_haze_mm            = d.halation_haze_mm;
    g.simulate.halation_rgb_gain           = {d.halation_rgb_gain[0], d.halation_rgb_gain[1], d.halation_rgb_gain[2]};
    if (d.base_support_mode > FF_BASE_SUPPORT_GREY_BULK) {
        err = "Invalid base_support_mode (must be 0..2)";
        return false;
    }
    g.simulate.anti_halation_scale         = d.anti_halation_scale;
    g.simulate.base_thickness_scale        = (d.base_thickness_scale > 0.0f) ? d.base_thickness_scale : 1.0f;
    g.simulate.base_thickness_um_override  = (d.base_thickness_um_override > 0.0f) ? d.base_thickness_um_override : 0.0f;
    g.simulate.base_refractive_index_override = (d.base_refractive_index_override > 1.0f) ? d.base_refractive_index_override : 0.0f;
    g.simulate.base_support_mode           = d.base_support_mode;
    g.simulate.pressure_plate_reflectance  = d.pressure_plate_reflectance;
    g.simulate.coupler_self_scale          = d.coupler_self_scale;
    g.simulate.coupler_reach_scale         = d.coupler_reach_scale;
    g.simulate.coupler_rg_scale            = d.coupler_rg_scale;
    g.simulate.coupler_gb_scale            = d.coupler_gb_scale;
    g.simulate.chromatic_fringe_amount     = d.chromatic_fringe_amount;
    g.simulate.chromatic_fringe_radius_mm  = d.chromatic_fringe_radius_mm;
    g.simulate.curve_logh_shift            = {d.curve_logh_shift[0], d.curve_logh_shift[1], d.curve_logh_shift[2]};
    g.simulate.curve_fog_d                 = {d.curve_fog_d[0], d.curve_fog_d[1], d.curve_fog_d[2]};
    g.simulate.print_correction            = d.print_correction;
    g.simulate.gate_rect_px                = {d.gate_rect_px[0], d.gate_rect_px[1], d.gate_rect_px[2], d.gate_rect_px[3]};
    g.simulate.gate_radius_px              = d.gate_radius_px;
    g.simulate.gate_corner_px              = d.gate_corner_px;
    g.simulate.carrier_rect_px             = {d.carrier_rect_px[0], d.carrier_rect_px[1], d.carrier_rect_px[2], d.carrier_rect_px[3]};
    g.simulate.carrier_corner_px           = d.carrier_corner_px;
    g.simulate.carrier_shadow_radius_px    = d.carrier_shadow_radius_px;
    g.simulate.carrier_filing_depth_px     = d.carrier_filing_depth_px;
    g.simulate.carrier_filing_cell_px      = (d.carrier_filing_cell_px > 0.0f) ? d.carrier_filing_cell_px : 1.0f;
    if (d.grain_softness < 0.0f || d.grain_softness > 3.0f) {
        err = "Invalid grain_softness (must be in [0..3])";
        return false;
    }
    if (d.grain_colour_scale < 0.0f || d.grain_colour_scale > 1.0f) {
        err = "Invalid grain_colour_scale (must be in [0..1])";
        return false;
    }
    g.simulate.grain_softness     = d.grain_softness;
    g.simulate.grain_colour_scale = d.grain_colour_scale;
    g.simulate.scene_highlights            = d.scene_highlights;
    g.simulate.scene_shadows               = d.scene_shadows;
    g.simulate.scene_saturation_offset     = d.scene_saturation_offset;
    g.simulate.scene_vibrance              = d.scene_vibrance;
    g.simulate.scene_tone_key              = d.scene_tone_key;

    if (g.producer == film::session::ProducerKind::Scan) {
        if (d.scanner_tier < 1u || d.scanner_tier > 3u) { err = "scanner_tier must be 1..3"; return false; }
        if (d.scanner_backlight > 3u) { err = "Invalid scanner_backlight"; return false; }
        if (d.scanner_sensor > 1u) { err = "Invalid scanner_sensor"; return false; }
        if (d.scanner_anchor_mode > 2u) { err = "Invalid scanner_anchor_mode"; return false; }
    }
    auto resolveGenericFamily = [](const char* id) -> std::optional<film::scanner::GenericFilmFamily> {
        if (!id) return std::nullopt;
        if (std::strcmp(id, "generic-c41") == 0 || std::strcmp(id, "generic_c41_negative") == 0) {
            return film::scanner::GenericFilmFamily::MaskedColorNegative;
        }
        if (std::strcmp(id, "generic-bw") == 0 || std::strcmp(id, "generic_bw_silver") == 0) {
            return film::scanner::GenericFilmFamily::MonochromeSilver;
        }
        return std::nullopt;
    };
    g.scanner.tier = (d.scanner_tier == 1u) ? film::scanner::ScannerCalibrationTier::Tier1_PhysicallyCalibrated
                   : (d.scanner_tier == 3u) ? film::scanner::ScannerCalibrationTier::Tier3_StockAgnostic
                                            : film::scanner::ScannerCalibrationTier::Tier2_GuidedSetup;
    g.scanner.target_stock_id = d.stock_id ? d.stock_id : "vision500t";
    if (g.producer == film::session::ProducerKind::Scan) {
        if (auto genFam = resolveGenericFamily(d.stock_id)) {
            g.scanner.tier           = film::scanner::ScannerCalibrationTier::Tier3_StockAgnostic;
            g.scanner.generic_family = *genFam;
        }
    }
    g.scanner.backlight_kind  = static_cast<film::scanner::ScannerBacklightKind>(d.scanner_backlight <= 3u ? d.scanner_backlight : 0u);
    g.scanner.sensor_kind     = static_cast<film::scanner::ScannerSensorKind>(d.scanner_sensor <= 1u ? d.scanner_sensor : 0u);
    g.scanner.anchor_mode     = (d.scanner_anchor_mode == 2u)
        ? film::scanner::BaseAnchorMode::PreCalibratedNetDensity
        : (d.scanner_anchor_mode == 1u)
            ? film::scanner::BaseAnchorMode::ClearBacklight
            : film::scanner::BaseAnchorMode::FilmBorderRebate;
    for (int c = 0; c < 3; ++c) {
        g.scanner.clear_base_rgb[c]  = (d.scanner_clear_base_rgb[c] > 0.0f) ? d.scanner_clear_base_rgb[c] : 1.0f;
        g.scanner.stray_light_rgb[c] = d.scanner_stray_light_rgb[c];
        g.scanner.record_gains[c]    = (d.scanner_record_gains[c] > 0.0f) ? d.scanner_record_gains[c] : 1.0f;
        g.scanner.dye_peaks_scale[c] = (d.scanner_dye_peaks[c] > 0.0f) ? d.scanner_dye_peaks[c] : 1.0f;
        g.scanner.min_sample_rgb[c]  = d.scanner_min_sample_rgb[c];
        g.scanner.max_sample_rgb[c]  = (d.scanner_max_sample_rgb[c] > 0.0f) ? d.scanner_max_sample_rgb[c] : 1e30f;
    }
    g.scanner.uniform_separation_blend = (d.scanner_uniform_separation != 0);
    g.scanner.color_separation = g.scanner.uniform_separation_blend
        ? std::clamp(d.scanner_color_separation, 0.0f, 1.0f)
        : ((d.scanner_color_separation > 0.0f) ? std::clamp(d.scanner_color_separation, 0.0f, 1.0f) : 1.0f);
    g.scanner.force_linear_unmix  = (d.scanner_force_linear != 0);
    g.scanner.unmix_density_scale = (d.scanner_unmix_density_scale > 0.0f) ? d.scanner_unmix_density_scale : 1.0f;
    g.scanner.use_sample_bounds   = (d.scanner_use_sample_bounds != 0);
    g.scanner.opaque_density      = (d.scanner_opaque_density > 0.0f) ? d.scanner_opaque_density : 4.0f;
    g.scanner.chroma_denoise      = std::clamp(d.scanner_chroma_denoise, 0.0f, 1.0f);
    g.scanner.luma_denoise        = std::clamp(d.scanner_luma_denoise, 0.0f, 1.0f);
    g.scanner.denoise_detail      = std::clamp(d.scanner_denoise_detail, 0.0f, 1.0f);
    g.scanner.denoise_size        = std::clamp(d.scanner_denoise_size, 0.0f, 1.0f);
    g.scanner.balance_max_d       = (d.scanner_balance_max_d > 0.0f) ? d.scanner_balance_max_d : 4.0f;

    if (d.scanner_custom_response_3x81) {
        for (int c = 0; c < 3; ++c) {
            for (size_t i = 0; i < film::core::kSpectralBands; ++i) {
                float v = d.scanner_custom_response_3x81[c * 81 + i];
                if (!std::isfinite(v)) {
                    err = "scanner_custom_response_3x81 contains non-finite float";
                    return false;
                }
                g.scanner.custom_effective_response[c][i] = v;
            }
        }
        g.scanner.use_custom_effective_response = true;
    }
    if (d.scanner_custom_unmix_3x3) {
        for (int i = 0; i < 9; ++i) {
            if (!std::isfinite(d.scanner_custom_unmix_3x3[i])) {
                err = "scanner_custom_unmix_3x3 contains non-finite float";
                return false;
            }
            g.scanner.custom_unmix_matrix[i] = d.scanner_custom_unmix_3x3[i];
        }
        g.scanner.use_custom_unmix_matrix = true;
    }
    if (d.scanner_balance_lut_3x65) {
        for (int c = 0; c < 3; ++c) {
            for (int i = 0; i < 65; ++i) {
                float v = d.scanner_balance_lut_3x65[c * 65 + i];
                if (!std::isfinite(v)) {
                    err = "scanner_balance_lut_3x65 contains non-finite float";
                    return false;
                }
                g.scanner.balance_lut[c][i] = v;
            }
        }
        g.scanner.has_balance_lut = true;
    }

    g.auto_expose = (d.auto_expose != 0);

    // Preserve per-medium defaults when print_or_paper_id is nullptr or empty!
    if (d.print_or_paper_id && d.print_or_paper_id[0] != '\0') {
        if (g.medium == film::session::SessionMediumKind::TransmissionPrint) {
            g.transmission_print.print_id = d.print_or_paper_id;
        } else if (g.medium == film::session::SessionMediumKind::ReflectionPaperColor) {
            g.paper_color.paper_id = d.print_or_paper_id;
        } else if (g.medium == film::session::SessionMediumKind::ReflectionPaperVC) {
            g.paper_vc.paper_id = d.print_or_paper_id;
        }
    }
    g.transmission_print.print_exposure_ev = d.print_exposure_ev;
    g.transmission_print.print_correction  = std::clamp(d.print_correction, 0.0f, 1.0f);
    g.paper_color.print_correction         = std::clamp(d.print_correction, 0.0f, 1.0f);
    for (int c = 0; c < 3; ++c) {
        g.transmission_print.printer_lights_rgb[c] = d.printer_lights_rgb[c];
        g.paper_color.dichroic_cmy[c]              = d.dichroic_cmy[c];
        g.digital_output.cmy_balance_stops[c]      = d.dichroic_cmy[c];
    }
    if (d.digital_reference_style > static_cast<uint32_t>(FF_DIGITAL_STYLE_CINEON_LOG)) {
        err = "Invalid digital_reference_style (must be 0..4)";
        return false;
    }
    const auto digitalStyle = static_cast<film::graph::DigitalReferenceStyle>(d.digital_reference_style);
    const float effCallier  = std::clamp(d.callier_blend, 0.0f, 1.0f);
    const float effEnlarger = (d.enlarger_kelvin > 0.0f) ? std::clamp(d.enlarger_kelvin, 1500.0f, 12000.0f) : 3200.0f;
    const float effPreflash = std::clamp(d.print_preflash, 0.0f, 0.10f);
    const float effFlare    = std::clamp(d.viewing_flare, 0.0f, 0.25f);
    const float effShadowD  = std::clamp(d.shadow_detail, 0.0f, 1.0f);
    const float effHiD      = std::clamp(d.highlight_detail, 0.0f, 1.0f);

    g.transmission_print.callier_blend     = effCallier;
    g.transmission_print.preflash_linear_h = effPreflash;
    g.transmission_print.viewing_flare     = effFlare;
    g.transmission_print.shadow_detail     = effShadowD;
    g.transmission_print.highlight_detail  = effHiD;
    if (d.print_viewing_kelvin > 0.0f) {
        g.transmission_print.use_xenon_viewing_lamp = false;
        g.transmission_print.viewing_kelvin         = std::clamp(d.print_viewing_kelvin, 1000.0f, 25000.0f);
    }

    g.paper_color.exposure_ev         = d.print_exposure_ev;
    g.paper_color.enlarger_kelvin     = effEnlarger;
    g.paper_color.callier_blend       = effCallier;
    g.paper_color.preflash_linear_h   = effPreflash;
    g.paper_color.use_paper_substrate = (d.paper_use_substrate != 0) || (effFlare > 0.0f);
    g.paper_color.surface_reflectance = effFlare;
    g.paper_color.viewing_flare       = 0.0f;
    g.paper_color.use_printer_profile = (d.printer_profile_enabled != 0);
    g.paper_color.printer_magenta     = std::clamp(d.printer_magenta, 0.0f, 1.2f);
    g.paper_color.printer_yellow      = std::clamp(d.printer_yellow,  0.0f, 1.2f);
    g.paper_color.shadow_detail       = effShadowD;
    g.paper_color.highlight_detail    = effHiD;
    if (d.print_viewing_kelvin > 0.0f) {
        g.paper_color.viewing_kelvin = std::clamp(d.print_viewing_kelvin, 1000.0f, 25000.0f);
    }

    g.paper_vc.use_paper_substrate = (d.paper_use_substrate != 0) || (effFlare > 0.0f);
    g.paper_vc.surface_reflectance = effFlare;
    g.paper_vc.viewing_flare       = 0.0f;
    g.paper_vc.shadow_detail       = effShadowD;
    g.paper_vc.highlight_detail    = effHiD;
    if (d.print_viewing_kelvin > 0.0f) {
        g.paper_vc.viewing_kelvin = std::clamp(d.print_viewing_kelvin, 1000.0f, 25000.0f);
    }
    if (g.medium == film::session::SessionMediumKind::ReflectionPaperVC) {
        film::print::VcEnlargerPassConfig pass{};
        pass.enlarger_kelvin   = effEnlarger;
        pass.exposure_stops    = d.print_exposure_ev;
        pass.callier_blend     = effCallier;
        pass.preflash_linear_h = effPreflash;
        pass.filter_transmittance = vcFilterTransmittance(d.vc_magenta, d.vc_yellow);
        g.vc_passes.push_back(pass);
    }

    g.digital_output.exposure_ev           = d.print_exposure_ev;
    g.digital_output.style                 = digitalStyle;
    g.digital_output.paper_grade           = (digitalStyle == film::graph::DigitalReferenceStyle::Legacy)
        ? ((d.digital_paper_grade > 0.0f) ? d.digital_paper_grade : 1.0f)
        : std::clamp(d.digital_paper_grade, 0.0f, 5.0f);
    g.digital_output.target_headroom_stops = d.digital_hdr_headroom_stops;
    g.digital_output.callier_blend         = effCallier;
    g.digital_output.shadow_detail         = effShadowD;
    g.digital_output.highlight_detail      = effHiD;
    g.digital_output.base_read             = d.digital_base_read;
    g.digital_output.auto_shift_logh       = {d.digital_auto_shift[0], d.digital_auto_shift[1], d.digital_auto_shift[2]};
    g.digital_output.has_external_auto_shift = (d.digital_has_external_auto != 0);
    g.digital_output.receiver_bands_nm     = {d.receiver_bands_nm[0], d.receiver_bands_nm[1], d.receiver_bands_nm[2]};
    g.display.shoulder_knee                = std::clamp(d.display_shoulder_knee, 0.0f, 1.0f);

    g.scan_print.is_telecine      = (g.medium == film::session::SessionMediumKind::Telecine);
    g.scan_print.lab_scan_look    = std::clamp(d.lab_scan_look, 0.0f, 1.0f);
    g.scan_print.print_correction = std::clamp(d.print_correction, 0.0f, 1.0f);
    g.scan_print.timing_scale     = {d.lab_scan_scale[0], d.lab_scan_scale[1], d.lab_scan_scale[2]};
    g.scan_print.timing_shift     = {d.lab_scan_shift[0], d.lab_scan_shift[1], d.lab_scan_shift[2]};
    g.scan_print.exposure_ev      = (g.medium == film::session::SessionMediumKind::Telecine) ? d.print_exposure_ev : 0.0f;
    g.scan_print.callier_blend    = effCallier;
    g.scan_print.shadow_detail    = effShadowD;
    g.scan_print.highlight_detail = effHiD;

    g.direct_view.exposure_gain_ev = d.print_exposure_ev;
    g.direct_view.viewing_flare    = effFlare;
    g.direct_view.callier_blend    = effCallier;
    g.direct_view.shadow_detail    = effShadowD;
    g.direct_view.highlight_detail = effHiD;
    if (d.print_viewing_kelvin > 0.0f) {
        g.direct_view.backlight_kelvin = std::clamp(d.print_viewing_kelvin, 1000.0f, 25000.0f);
    }
    if (d.negative_viewing_mode == 1u) {
        g.direct_view.normalize_to_clear_base = false;
        g.direct_view.adapt_to_midgrey        = false;
        g.direct_view.negative_viewing_mode   = 1u;
    } else if (d.negative_viewing_mode == 2u) {
        g.direct_view.normalize_to_clear_base = true;
        g.direct_view.adapt_to_midgrey        = false;
        g.direct_view.negative_viewing_mode   = 2u;
    } else if (digitalStyle == film::graph::DigitalReferenceStyle::ReferenceExposure) {
        g.direct_view.normalize_to_clear_base = false;
        g.direct_view.adapt_to_midgrey        = true;
    } else if (digitalStyle == film::graph::DigitalReferenceStyle::GradedPrint ||
               digitalStyle == film::graph::DigitalReferenceStyle::AutoLevels) {
        g.direct_view.normalize_to_clear_base = true;
        g.direct_view.adapt_to_midgrey        = true;
    }

    g.output_grade.enable      = (d.enable_output_grade != 0);
    g.output_grade.exposure_ev = d.grade_exposure_ev;
    g.output_grade.contrast    = d.grade_contrast;
    g.output_grade.highlights  = d.grade_highlights;
    g.output_grade.shadows     = d.grade_shadows;
    g.output_grade.whites      = d.grade_whites;
    g.output_grade.blacks      = d.grade_blacks;
    g.output_grade.temperature = d.grade_temperature;
    g.output_grade.tint        = d.grade_tint;
    g.output_grade.saturation  = d.grade_saturation;
    g.output_grade.vibrance    = d.grade_vibrance;
    g.output_grade.grade_mode  = (d.grade_mode <= 2u) ? d.grade_mode : 0u;
    for (int c = 0; c < 3; ++c) {
        g.output_grade.lift_rgb[c]  = d.grade_lift_rgb[c];
        g.output_grade.gamma_rgb[c] = d.grade_gamma_rgb[c];
        g.output_grade.gain_rgb[c]  = d.grade_gain_rgb[c];
    }

    g.output_effects.sharpen_amount  = d.effects_sharpen;
    g.output_effects.clarity_amount  = d.effects_clarity;
    g.output_effects.vignette_amount = d.effects_vignette;

    g.display.dither_bits       = d.display_dither_bits;
    const bool isLabDigitalRef  = (g.medium == film::session::SessionMediumKind::DigitalOutput)
                               && (digitalStyle != film::graph::DigitalReferenceStyle::CineonLog)
                               && (d.print_tone_mode != FF_PRINT_TONE_OFF);
    applyV2DisplayAndFinish(d.delivery_intent, d.delivery_limit_gamut, d.delivery_flags,
                            d.delivery_code_lo, d.delivery_code_hi, d.delivery_ceiling_knee_l,
                            d.delivery_ceiling_max_l, d.delivery_black_floor_l, d.delivery_gamut_knee,
                            d.print_finish_enable, d.print_finish_gains, d.print_finish_highlights,
                            d.print_finish_shadows, d.print_finish_saturation, d.print_finish_vibrance,
                            isLabDigitalRef, g.display, g.output_grade);
    g.display.hdr_headroom_stops   = std::clamp(d.print_hdr_headroom_stops, 0.0f, 5.0f);
    g.display.hdr_shoulder         = std::clamp(d.print_hdr_shoulder, 0.0f, 1.0f);
    g.display.hdr_specular_expand  = std::clamp(d.print_hdr_specular_expand, -1.5f, 2.5f);
    g.display.hdr_highlight_chroma = std::clamp(d.print_hdr_highlight_chroma, 0.0f, 1.0f);
    if (!applyV2PrintTone(d.print_tone_mode, d.print_tone_midtone_bias_ev,
                          d.print_tone_shoulder_protect, d.print_tone_shadow_open,
                          d.print_tone_bpc_mode, d.print_user_trim_ev, d.meter_rect_px,
                          d.meter_rect_explicit,
                          d.use_supplied_tone_state, d.supplied_tone_state,
                          effHiD, g.medium, g.print_tone, err)) {
        return false;
    }
    g.finishing.border_fraction = d.finishing_border_fraction;
    for (int c = 0; c < 3; ++c) g.finishing.border_color[c] = d.finishing_border_rgb[c];

    if (g.medium == film::session::SessionMediumKind::DigitalOutput &&
        digitalStyle == film::graph::DigitalReferenceStyle::CineonLog) {
        // Cineon Log delivers ungraded RP-180 printing-density code values; timing, grade,
        // print correction, detail holds, effects, and display encoding cannot move them.
        g.auto_expose                    = false;
        g.print_tone                     = {};
        g.print_tone.bpc_mode            = 0;
        g.simulate.print_correction      = 0.0f;
        g.digital_output.exposure_ev     = 0.0f;
        g.digital_output.cmy_balance_stops = {0.0f, 0.0f, 0.0f};
        g.digital_output.shadow_detail   = 0.0f;
        g.digital_output.highlight_detail = 0.0f;
        g.output_grade                   = {};
        g.output_effects                 = {};
        g.finishing                      = {};
        g.display                        = {};
        g.display.gamut                  = film::graph::DisplayGamut::Rec2020;
        g.display.transfer               = film::graph::DisplayTransfer::Linear;
        g.display.dither_bits            = 0;
        g.display.white_scale            = 1.0f;
        g.display.delivery_intent        = film::graph::DisplayDeliveryIntent::Legacy;
    }
    if (g.producer != film::session::ProducerKind::Scan && !applyLightLeak(d.light_leak, g.simulate, err)) return false;
    if (g.producer != film::session::ProducerKind::Scan &&
        !applyCameraSensor(d.camera_ssf_3x81, d.capture_illuminant_81, d.capture_illuminant_kelvin,
                           d.input_is_camera_linear, d.camera_to_rec2020_3x3, g.simulate, err)) return false;
    g.frame_window = {d.frame_window_px[0], d.frame_window_px[1], d.frame_window_px[2], d.frame_window_px[3]};
    return true;
}

bool translateStream(const ff_stream_desc_t& in_d, film::session::StreamConfig& sc, std::string& err) {
    if (in_d.struct_size < kStreamDescV1Size || in_d.struct_size > sizeof(ff_stream_desc_t)) {
        err = "ff_stream_desc_t::struct_size mismatch (call ff_stream_desc_init_default)";
        return false;
    }
    ff_stream_desc_t d{};
    ff_stream_desc_init_default(&d);
    std::memcpy(&d, &in_d, in_d.struct_size);
    if (!allFinite({d.exposure_ev, d.bleach_bypass, d.print_exposure_ev,
                    d.emulsion_glow_scale, d.output_softness_scale,
                    d.lens_bloom_strength, d.lens_bloom_sigma_px, d.lens_veiling_glare,
                    d.printer_lights_rgb[0], d.printer_lights_rgb[1], d.printer_lights_rgb[2],
                    d.ema_alpha, d.push_pull_stops, d.gate_width_mm, d.gate_height_mm,
                    d.wb_gains[0], d.wb_gains[1], d.wb_gains[2],
                    d.grain_scale, d.halation_scale, d.dir_scale,
                    d.dichroic_cmy[0], d.dichroic_cmy[1], d.dichroic_cmy[2],
                    d.digital_paper_grade, d.grade_exposure_ev, d.grade_contrast,
                    d.grade_highlights, d.grade_shadows, d.grade_saturation, d.grade_vibrance,
                    d.camera_preflash, d.hdr_headroom, d.hdr_range, d.hdr_rolloff,
                    d.grain_mottle_share_override, d.grain_mottle_ratio_override,
                    d.grain_size_scale, d.grain_luma_corr_override,
                    d.grain_layer_weights_scale[0], d.grain_layer_weights_scale[1], d.grain_layer_weights_scale[2],
                    d.halation_return_ratio, d.halation_source_colour, d.halation_haze_mm,
                    d.halation_rgb_gain[0], d.halation_rgb_gain[1], d.halation_rgb_gain[2],
                    d.anti_halation_scale, d.base_thickness_scale, d.pressure_plate_reflectance,
                    d.coupler_self_scale, d.coupler_reach_scale, d.coupler_rg_scale, d.coupler_gb_scale,
                    d.chromatic_fringe_amount, d.chromatic_fringe_radius_mm,
                    d.curve_logh_shift[0], d.curve_logh_shift[1], d.curve_logh_shift[2],
                    d.curve_fog_d[0], d.curve_fog_d[1], d.curve_fog_d[2], d.print_correction,
                    d.callier_blend, d.enlarger_kelvin, d.print_viewing_kelvin, d.print_preflash,
                    d.viewing_flare, d.shadow_detail, d.highlight_detail,
                    d.grade_lift_rgb[0], d.grade_lift_rgb[1], d.grade_lift_rgb[2],
                    d.grade_gamma_rgb[0], d.grade_gamma_rgb[1], d.grade_gamma_rgb[2],
                    d.grade_gain_rgb[0], d.grade_gain_rgb[1], d.grade_gain_rgb[2],
                    d.grade_whites, d.grade_blacks, d.grade_temperature, d.grade_tint,
                    d.gate_rect_px[0], d.gate_rect_px[1], d.gate_rect_px[2], d.gate_rect_px[3],
                    d.gate_radius_px, d.gate_corner_px, d.gate_tooth_px,
                    d.carrier_rect_px[0], d.carrier_rect_px[1], d.carrier_rect_px[2], d.carrier_rect_px[3],
                    d.carrier_corner_px, d.carrier_shadow_radius_px,
                    d.carrier_filing_depth_px, d.carrier_filing_cell_px,
                    d.scene_highlights, d.scene_shadows,
                    d.scene_saturation_offset, d.scene_vibrance,
                    d.grain_softness, d.grain_colour_scale,
                    d.printer_magenta, d.printer_yellow,
                    d.lab_scan_look,
                    d.lab_scan_scale[0], d.lab_scan_scale[1], d.lab_scan_scale[2],
                    d.lab_scan_shift[0], d.lab_scan_shift[1], d.lab_scan_shift[2],
                    d.scene_tone_key, d.digital_base_read,
                    d.digital_auto_shift[0], d.digital_auto_shift[1], d.digital_auto_shift[2],
                    d.receiver_bands_nm[0], d.receiver_bands_nm[1], d.receiver_bands_nm[2],
                    d.display_shoulder_knee,
                    d.print_tone_midtone_bias_ev, d.print_tone_shoulder_protect, d.print_tone_shadow_open,
                    d.print_user_trim_ev, d.meter_rect_px[0], d.meter_rect_px[1], d.meter_rect_px[2], d.meter_rect_px[3],
                    d.delivery_code_lo, d.delivery_code_hi, d.delivery_ceiling_knee_l, d.delivery_ceiling_max_l,
                    d.delivery_black_floor_l, d.delivery_gamut_knee,
                    d.print_finish_gains[0], d.print_finish_gains[1], d.print_finish_gains[2],
                    d.print_finish_highlights, d.print_finish_shadows, d.print_finish_saturation, d.print_finish_vibrance,
                    d.vc_magenta, d.vc_yellow,
                    d.print_hdr_headroom_stops, d.print_hdr_shoulder,
                    d.print_hdr_specular_expand, d.print_hdr_highlight_chroma,
                    d.interchange_base_d[0], d.interchange_base_d[1], d.interchange_base_d[2],
                    d.base_thickness_um_override, d.base_refractive_index_override})) {
        err = "ff_stream_desc_t contains non-finite float (NaN/Inf)";
        return false;
    }
    sc = {};
    if (!toMediumKind(d.medium, sc.medium)) { err = "Invalid ff_medium_kind_t"; return false; }
    if (!toGamut(d.display_gamut, sc.display.gamut)) { err = "Invalid ff_display_gamut_t"; return false; }
    if (!toTransfer(d.display_transfer, sc.display.transfer)) { err = "Invalid ff_display_transfer_t"; return false; }

    if (!applyLens(d, sc.lens, err)) return false;
    sc.simulate.lens_filter = film::lens::lensFilterSpectrum(sc.lens);

    sc.simulate.stock_id        = d.stock_id ? d.stock_id : "vision500t";
    sc.simulate.exposure_ev     = d.exposure_ev;
    sc.simulate.push_pull_stops = d.push_pull_stops;
    sc.simulate.enable_mtf      = (d.enable_mtf != 0);
    sc.simulate.enable_halation = (d.enable_halation != 0);
    sc.simulate.enable_dir      = (d.enable_dir != 0);
    sc.simulate.enable_grain    = (d.enable_grain != 0);
    sc.simulate.bleach_bypass   = d.bleach_bypass;
    sc.simulate.gate_width_mm   = d.gate_width_mm;
    sc.simulate.gate_height_mm  = d.gate_height_mm;
    sc.simulate.wb_gains        = {d.wb_gains[0], d.wb_gains[1], d.wb_gains[2]};
    sc.simulate.grain_scale     = d.grain_scale;
    sc.simulate.halation_scale  = d.halation_scale;
    sc.simulate.emulsion_glow_scale = std::clamp(d.emulsion_glow_scale, 0.0f, 2.0f);
    {
        const float soft = film::graph::mediumMtfSettingForScale(d.output_softness_scale);
        sc.transmission_print.print_mtf_sigma_mm = soft;
        sc.paper_color.paper_mtf_sigma_mm        = soft;
        sc.paper_vc.paper_mtf_sigma_mm           = soft;
        sc.scan_print.scan_mtf_sigma_mm          = soft;
        sc.digital_output.cineon_mtf_sigma_mm    = soft;
    }
    sc.simulate.dir_scale       = d.dir_scale;
    sc.simulate.camera_preflash = d.camera_preflash;
    sc.simulate.hdr_headroom    = (d.hdr_headroom > 0.0f) ? d.hdr_headroom : 1.0f;
    sc.simulate.hdr_range       = d.hdr_range;
    sc.simulate.hdr_rolloff     = d.hdr_rolloff;
    sc.simulate.grain_mottle_share_override = d.grain_mottle_share_override;
    sc.simulate.grain_mottle_ratio_override = d.grain_mottle_ratio_override;
    sc.simulate.grain_size_scale            = (d.grain_size_scale > 0.0f) ? d.grain_size_scale : 1.0f;
    sc.simulate.grain_luma_corr_override    = d.grain_luma_corr_override;
    sc.simulate.grain_layer_weights_scale   = {d.grain_layer_weights_scale[0], d.grain_layer_weights_scale[1], d.grain_layer_weights_scale[2]};
    sc.simulate.halation_return_ratio       = d.halation_return_ratio;
    sc.simulate.halation_source_colour      = d.halation_source_colour;
    sc.simulate.halation_haze_mm            = d.halation_haze_mm;
    sc.simulate.halation_rgb_gain           = {d.halation_rgb_gain[0], d.halation_rgb_gain[1], d.halation_rgb_gain[2]};
    if (d.base_support_mode > FF_BASE_SUPPORT_GREY_BULK) {
        err = "Invalid base_support_mode (must be 0..2)";
        return false;
    }
    sc.simulate.anti_halation_scale         = d.anti_halation_scale;
    sc.simulate.base_thickness_scale        = (d.base_thickness_scale > 0.0f) ? d.base_thickness_scale : 1.0f;
    sc.simulate.base_thickness_um_override  = (d.base_thickness_um_override > 0.0f) ? d.base_thickness_um_override : 0.0f;
    sc.simulate.base_refractive_index_override = (d.base_refractive_index_override > 1.0f) ? d.base_refractive_index_override : 0.0f;
    sc.simulate.base_support_mode           = d.base_support_mode;
    sc.simulate.pressure_plate_reflectance  = d.pressure_plate_reflectance;
    sc.simulate.coupler_self_scale          = d.coupler_self_scale;
    sc.simulate.coupler_reach_scale         = d.coupler_reach_scale;
    sc.simulate.coupler_rg_scale            = d.coupler_rg_scale;
    sc.simulate.coupler_gb_scale            = d.coupler_gb_scale;
    sc.simulate.chromatic_fringe_amount     = d.chromatic_fringe_amount;
    sc.simulate.chromatic_fringe_radius_mm  = d.chromatic_fringe_radius_mm;
    sc.simulate.curve_logh_shift            = {d.curve_logh_shift[0], d.curve_logh_shift[1], d.curve_logh_shift[2]};
    sc.simulate.curve_fog_d                 = {d.curve_fog_d[0], d.curve_fog_d[1], d.curve_fog_d[2]};
    sc.simulate.print_correction            = d.print_correction;
    sc.meter_interval_frames                = std::min(d.meter_interval_frames, 60u);
    sc.realtime                             = (d.realtime != 0);
    sc.still_quality                        = (d.still_quality != 0);
    if (d.pipeline_stage < FF_STAGE_FULL || d.pipeline_stage > FF_STAGE_TEXTURE) { err = "Invalid ff_pipeline_stage_t"; return false; }
    sc.stage              = static_cast<film::session::PipelineStage>(d.pipeline_stage);
    sc.texture_stages     = d.texture_stages & static_cast<uint32_t>(FF_TEXTURE_ALL);
    sc.interchange_base_d = {d.interchange_base_d[0], d.interchange_base_d[1], d.interchange_base_d[2]};
    sc.simulate.gate_rect_px                = {d.gate_rect_px[0], d.gate_rect_px[1], d.gate_rect_px[2], d.gate_rect_px[3]};
    sc.simulate.gate_radius_px              = d.gate_radius_px;
    sc.simulate.gate_corner_px              = d.gate_corner_px;
    sc.simulate.gate_tooth_px               = d.gate_tooth_px;
    sc.simulate.carrier_rect_px             = {d.carrier_rect_px[0], d.carrier_rect_px[1], d.carrier_rect_px[2], d.carrier_rect_px[3]};
    sc.simulate.carrier_corner_px           = d.carrier_corner_px;
    sc.simulate.carrier_shadow_radius_px    = d.carrier_shadow_radius_px;
    sc.simulate.carrier_filing_depth_px     = d.carrier_filing_depth_px;
    sc.simulate.carrier_filing_cell_px      = (d.carrier_filing_cell_px > 0.0f) ? d.carrier_filing_cell_px : 1.0f;
    if (d.grain_softness < 0.0f || d.grain_softness > 3.0f) {
        err = "Invalid grain_softness (must be in [0..3])";
        return false;
    }
    if (d.grain_colour_scale < 0.0f || d.grain_colour_scale > 1.0f) {
        err = "Invalid grain_colour_scale (must be in [0..1])";
        return false;
    }
    sc.simulate.grain_softness     = d.grain_softness;
    sc.simulate.grain_colour_scale = d.grain_colour_scale;
    sc.simulate.export_width_px             = d.export_width_px;
    sc.simulate.scene_highlights            = d.scene_highlights;
    sc.simulate.scene_shadows               = d.scene_shadows;
    sc.simulate.scene_saturation_offset     = d.scene_saturation_offset;
    sc.simulate.scene_vibrance              = d.scene_vibrance;
    sc.simulate.scene_tone_key              = d.scene_tone_key;
    sc.display.dither_bits                  = d.display_dither_bits;
    sc.display.shoulder_knee                = std::clamp(d.display_shoulder_knee, 0.0f, 1.0f);

    if (d.print_id && d.print_id[0] != '\0') {
        if (sc.medium == film::session::SessionMediumKind::TransmissionPrint) {
            sc.transmission_print.print_id = d.print_id;
        } else if (sc.medium == film::session::SessionMediumKind::ReflectionPaperColor) {
            sc.paper_color.paper_id = d.print_id;
        } else if (sc.medium == film::session::SessionMediumKind::ReflectionPaperVC) {
            sc.paper_vc.paper_id = d.print_id;
        }
    }
    sc.transmission_print.print_exposure_ev = d.print_exposure_ev;
    sc.transmission_print.print_correction  = std::clamp(d.print_correction, 0.0f, 1.0f);
    sc.paper_color.print_correction         = std::clamp(d.print_correction, 0.0f, 1.0f);
    for (int c = 0; c < 3; ++c) {
        sc.transmission_print.printer_lights_rgb[c] = d.printer_lights_rgb[c];
        sc.paper_color.dichroic_cmy[c]              = d.dichroic_cmy[c];
        sc.digital_output.cmy_balance_stops[c]      = d.dichroic_cmy[c];
    }
    if (d.digital_reference_style > static_cast<uint32_t>(FF_DIGITAL_STYLE_CINEON_LOG)) {
        err = "Invalid digital_reference_style (must be 0..4)";
        return false;
    }
    const auto streamDigitalStyle = static_cast<film::graph::DigitalReferenceStyle>(d.digital_reference_style);
    const float sCallier  = std::clamp(d.callier_blend, 0.0f, 1.0f);
    const float sEnlarger = (d.enlarger_kelvin > 0.0f) ? std::clamp(d.enlarger_kelvin, 1500.0f, 12000.0f) : 3200.0f;
    const float sPreflash = std::clamp(d.print_preflash, 0.0f, 0.10f);
    const float sFlare    = std::clamp(d.viewing_flare, 0.0f, 0.25f);
    const float sShadowD  = std::clamp(d.shadow_detail, 0.0f, 1.0f);
    const float sHiD      = std::clamp(d.highlight_detail, 0.0f, 1.0f);

    sc.transmission_print.callier_blend     = sCallier;
    sc.transmission_print.preflash_linear_h = sPreflash;
    sc.transmission_print.viewing_flare     = sFlare;
    sc.transmission_print.shadow_detail     = sShadowD;
    sc.transmission_print.highlight_detail  = sHiD;
    if (d.print_viewing_kelvin > 0.0f) {
        sc.transmission_print.use_xenon_viewing_lamp = false;
        sc.transmission_print.viewing_kelvin         = std::clamp(d.print_viewing_kelvin, 1000.0f, 25000.0f);
    }

    sc.paper_color.exposure_ev         = d.print_exposure_ev;
    sc.paper_color.enlarger_kelvin     = sEnlarger;
    sc.paper_color.callier_blend       = sCallier;
    sc.paper_color.preflash_linear_h   = sPreflash;
    sc.paper_color.use_paper_substrate = (d.paper_use_substrate != 0) || (sFlare > 0.0f);
    sc.paper_color.surface_reflectance = sFlare;
    sc.paper_color.viewing_flare       = 0.0f;
    sc.paper_color.use_printer_profile = (d.printer_profile_enabled != 0);
    sc.paper_color.printer_magenta     = std::clamp(d.printer_magenta, 0.0f, 1.2f);
    sc.paper_color.printer_yellow      = std::clamp(d.printer_yellow,  0.0f, 1.2f);
    sc.paper_color.shadow_detail       = sShadowD;
    sc.paper_color.highlight_detail    = sHiD;
    if (d.print_viewing_kelvin > 0.0f) {
        sc.paper_color.viewing_kelvin = std::clamp(d.print_viewing_kelvin, 1000.0f, 25000.0f);
    }

    sc.paper_vc.use_paper_substrate = (d.paper_use_substrate != 0) || (sFlare > 0.0f);
    sc.paper_vc.surface_reflectance = sFlare;
    sc.paper_vc.viewing_flare       = 0.0f;
    sc.paper_vc.shadow_detail       = sShadowD;
    sc.paper_vc.highlight_detail    = sHiD;
    if (d.print_viewing_kelvin > 0.0f) {
        sc.paper_vc.viewing_kelvin = std::clamp(d.print_viewing_kelvin, 1000.0f, 25000.0f);
    }
    sc.vc_pass.enlarger_kelvin      = sEnlarger;
    sc.vc_pass.exposure_stops       = d.print_exposure_ev;
    sc.vc_pass.callier_blend        = sCallier;
    sc.vc_pass.preflash_linear_h    = sPreflash;
    sc.vc_pass.filter_transmittance = vcFilterTransmittance(d.vc_magenta, d.vc_yellow);

    sc.direct_view.exposure_gain_ev = d.print_exposure_ev;
    sc.direct_view.viewing_flare    = sFlare;
    sc.direct_view.callier_blend    = sCallier;
    sc.direct_view.shadow_detail    = sShadowD;
    sc.direct_view.highlight_detail = sHiD;
    if (d.print_viewing_kelvin > 0.0f) {
        sc.direct_view.backlight_kelvin = std::clamp(d.print_viewing_kelvin, 1000.0f, 25000.0f);
    }
    if (d.negative_viewing_mode == 1u) {
        sc.direct_view.normalize_to_clear_base = false;
        sc.direct_view.adapt_to_midgrey        = false;
        sc.direct_view.negative_viewing_mode   = 1u;
    } else if (d.negative_viewing_mode == 2u) {
        sc.direct_view.normalize_to_clear_base = true;
        sc.direct_view.adapt_to_midgrey        = false;
        sc.direct_view.negative_viewing_mode   = 2u;
    } else if (streamDigitalStyle == film::graph::DigitalReferenceStyle::ReferenceExposure) {
        sc.direct_view.normalize_to_clear_base = false;
        sc.direct_view.adapt_to_midgrey        = true;
    } else if (streamDigitalStyle == film::graph::DigitalReferenceStyle::GradedPrint ||
               streamDigitalStyle == film::graph::DigitalReferenceStyle::AutoLevels) {
        sc.direct_view.normalize_to_clear_base = true;
        sc.direct_view.adapt_to_midgrey        = true;
    }

    sc.digital_output.exposure_ev      = d.print_exposure_ev;
    sc.digital_output.style            = streamDigitalStyle;
    sc.digital_output.callier_blend    = sCallier;
    sc.digital_output.shadow_detail    = sShadowD;
    sc.digital_output.highlight_detail = sHiD;
    sc.digital_output.base_read        = d.digital_base_read;
    sc.digital_output.auto_shift_logh  = {d.digital_auto_shift[0], d.digital_auto_shift[1], d.digital_auto_shift[2]};
    sc.digital_output.has_external_auto_shift = (d.digital_has_external_auto != 0);
    sc.digital_output.receiver_bands_nm = {d.receiver_bands_nm[0], d.receiver_bands_nm[1], d.receiver_bands_nm[2]};

    sc.scan_print.is_telecine      = (sc.medium == film::session::SessionMediumKind::Telecine);
    sc.scan_print.lab_scan_look    = std::clamp(d.lab_scan_look, 0.0f, 1.0f);
    sc.scan_print.print_correction = std::clamp(d.print_correction, 0.0f, 1.0f);
    sc.scan_print.timing_scale     = {d.lab_scan_scale[0], d.lab_scan_scale[1], d.lab_scan_scale[2]};
    sc.scan_print.timing_shift     = {d.lab_scan_shift[0], d.lab_scan_shift[1], d.lab_scan_shift[2]};
    sc.scan_print.exposure_ev      = (sc.medium == film::session::SessionMediumKind::Telecine) ? d.print_exposure_ev : 0.0f;
    sc.scan_print.callier_blend    = sCallier;
    sc.scan_print.shadow_detail    = sShadowD;
    sc.scan_print.highlight_detail = sHiD;
    sc.digital_output.paper_grade      = (streamDigitalStyle == film::graph::DigitalReferenceStyle::Legacy)
        ? ((d.digital_paper_grade > 0.0f) ? d.digital_paper_grade : 1.0f)
        : std::clamp(d.digital_paper_grade, 0.0f, 5.0f);

    sc.output_grade.enable      = (d.enable_output_grade != 0);
    sc.output_grade.exposure_ev = d.grade_exposure_ev;
    sc.output_grade.contrast    = d.grade_contrast;
    sc.output_grade.highlights  = d.grade_highlights;
    sc.output_grade.shadows     = d.grade_shadows;
    sc.output_grade.whites      = d.grade_whites;
    sc.output_grade.blacks      = d.grade_blacks;
    sc.output_grade.temperature = d.grade_temperature;
    sc.output_grade.tint        = d.grade_tint;
    sc.output_grade.saturation  = d.grade_saturation;
    sc.output_grade.vibrance    = d.grade_vibrance;
    sc.output_grade.grade_mode  = (d.grade_mode <= 2u) ? d.grade_mode : 0u;
    for (int c = 0; c < 3; ++c) {
        sc.output_grade.lift_rgb[c]  = d.grade_lift_rgb[c];
        sc.output_grade.gamma_rgb[c] = d.grade_gamma_rgb[c];
        sc.output_grade.gain_rgb[c]  = d.grade_gain_rgb[c];
    }

    sc.ring_depth              = (d.ring_depth > 0u) ? d.ring_depth : 2u;
    sc.base_frame_seed         = d.base_frame_seed;
    sc.freeze_grain            = (d.freeze_grain != 0);
    sc.enable_temporal_stats   = (d.enable_temporal_stats != 0);
    sc.ema_alpha               = (d.ema_alpha > 0.0f) ? d.ema_alpha : 0.20f;
    sc.apply_ema_auto_exposure = (d.apply_ema_auto_exposure != 0);
    sc.ofx_io_flags            = ((d.ofx_premultiplied != 0) ? 1u : 0u) | ((d.ofx_fit_gamut != 0) ? 2u : 0u);
    const bool isStreamLabDig  = (sc.medium == film::session::SessionMediumKind::DigitalOutput)
                              && (streamDigitalStyle != film::graph::DigitalReferenceStyle::CineonLog)
                              && (d.print_tone_mode != FF_PRINT_TONE_OFF);
    applyV2DisplayAndFinish(d.delivery_intent, d.delivery_limit_gamut, d.delivery_flags,
                            d.delivery_code_lo, d.delivery_code_hi, d.delivery_ceiling_knee_l,
                            d.delivery_ceiling_max_l, d.delivery_black_floor_l, d.delivery_gamut_knee,
                            d.print_finish_enable, d.print_finish_gains, d.print_finish_highlights,
                            d.print_finish_shadows, d.print_finish_saturation, d.print_finish_vibrance,
                            isStreamLabDig, sc.display, sc.output_grade);
    sc.display.hdr_headroom_stops   = std::clamp(d.print_hdr_headroom_stops, 0.0f, 5.0f);
    sc.display.hdr_shoulder         = std::clamp(d.print_hdr_shoulder, 0.0f, 1.0f);
    sc.display.hdr_specular_expand  = std::clamp(d.print_hdr_specular_expand, -1.5f, 2.5f);
    sc.display.hdr_highlight_chroma = std::clamp(d.print_hdr_highlight_chroma, 0.0f, 1.0f);
    if (!applyV2PrintTone(d.print_tone_mode, d.print_tone_midtone_bias_ev,
                          d.print_tone_shoulder_protect, d.print_tone_shadow_open,
                          d.print_tone_bpc_mode, d.print_user_trim_ev, d.meter_rect_px,
                          d.meter_rect_explicit,
                          d.use_supplied_tone_state, d.supplied_tone_state,
                          sHiD, sc.medium, sc.print_tone, err)) {
        return false;
    }

    if (sc.medium == film::session::SessionMediumKind::DigitalOutput &&
        streamDigitalStyle == film::graph::DigitalReferenceStyle::CineonLog) {
        sc.print_tone                      = {};
        sc.print_tone.bpc_mode             = 0;
        sc.simulate.print_correction       = 0.0f;
        sc.digital_output.exposure_ev      = 0.0f;
        sc.digital_output.cmy_balance_stops = {0.0f, 0.0f, 0.0f};
        sc.digital_output.shadow_detail    = 0.0f;
        sc.digital_output.highlight_detail = 0.0f;
        sc.output_grade                    = {};
        sc.enable_temporal_stats           = false;
        sc.apply_ema_auto_exposure         = false;
        sc.display                         = {};
        sc.display.gamut                   = film::graph::DisplayGamut::Rec2020;
        sc.display.transfer                = film::graph::DisplayTransfer::Linear;
        sc.display.dither_bits             = 0;
        sc.display.white_scale             = 1.0f;
        sc.display.delivery_intent         = film::graph::DisplayDeliveryIntent::Legacy;
    }
    if (!applyLightLeak(d.light_leak, sc.simulate, err)) return false;
    if (!applyCameraSensor(d.camera_ssf_3x81, d.capture_illuminant_81, d.capture_illuminant_kelvin,
                           d.input_is_camera_linear, d.camera_to_rec2020_3x3, sc.simulate, err)) return false;
    return true;
}

// Holds mounted pack bytes BEFORE RenderContext so RenderContext ALWAYS destructs before pack bytes!
// Held via shared_ptr by both ff_context_s and live sessions so pack remount NEVER causes UAF!
struct MountedPackState {
    std::shared_ptr<film::compute::IGpuDevice>    device;       // Keeps device alive until RenderContext destroys!
    std::vector<uint8_t>                          mounted_copy; // Backing bytes for mmap mounts
    std::unique_ptr<film::session::RenderContext> render_ctx;   // Destroyed first (reverse member order!)
};

} // namespace

struct ff_context_s {
    std::shared_ptr<film::compute::IGpuDevice>              device;
    std::shared_ptr<MountedPackState>                       pack_state;
    // Film stocks registered at run time. Owned by the context and attached to every pack it
    // mounts, so they outlive a remount and are visible to sessions created before or after.
    std::shared_ptr<film::assets::RuntimeStockRegistry>     runtime_stocks =
        std::make_shared<film::assets::RuntimeStockRegistry>();
    std::shared_ptr<const film::assets::ReflectancePriorRPR1> reflectance_prior;
    ff_gpu_backend_t                                        backend = FF_GPU_METAL;
    size_t                                                  lut_cache_entries = 64;
    uint64_t                                                transient_pool_bytes = 96ull * 1024 * 1024;
    // Reads movies' frames; made with the first one. Declared after the device it uses.
    std::unique_ptr<film::graph::MovieStage>                movie_stage;
    std::once_flag                                          movie_once;

    film::graph::MovieStage& movie() {
        std::call_once(movie_once, [this] { movie_stage = std::make_unique<film::graph::MovieStage>(*device); });
        return *movie_stage;
    }
};

struct ff_surface_s {
    std::shared_ptr<film::compute::IGpuDevice> device;
    film::compute::GpuTextureHandle            handle{};
    bool                                       external = false;
};

struct ff_session_still_s {
    ff_gpu_backend_t                             backend = FF_GPU_METAL;
    std::shared_ptr<film::compute::IGpuDevice>   device;
    std::shared_ptr<MountedPackState>            pack_state; // Keeps RenderContext + pack bytes alive across remount/context destroy!
    std::unique_ptr<film::session::StillSession> session;    // Destroyed BEFORE pack_state and device!
};

struct ff_session_stream_s {
    ff_gpu_backend_t                              backend = FF_GPU_METAL;
    std::shared_ptr<film::compute::IGpuDevice>    device;
    std::shared_ptr<MountedPackState>             pack_state;
    std::unique_ptr<film::session::StreamSession> session;
};

struct ff_session_live_scan_s {
    ff_gpu_backend_t                                backend = FF_GPU_METAL;
    std::shared_ptr<film::compute::IGpuDevice>      device;
    std::shared_ptr<MountedPackState>               pack_state;
    std::unique_ptr<film::session::LiveScanSession> session;
};

namespace {

ff_status_t wrapExternalSurface(const std::shared_ptr<film::compute::IGpuDevice>& device,
                                ff_gpu_backend_t expected_backend,
                                const ff_external_gpu_surface_t* ext_desc,
                                ff_surface_t* out_surface)
{
    if (!device || !ext_desc || !out_surface || !ext_desc->native_texture ||
        ext_desc->width == 0 || ext_desc->height == 0 ||
        ext_desc->width > 16384u || ext_desc->height > 16384u) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_wrap_external: invalid descriptor");
    }
    *out_surface = nullptr;
    if (rawEnumValue(ext_desc->backend) != rawEnumValue(expected_backend)) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_wrap_external: backend mismatch with context");
    }
    if (ext_desc->color_space > 2u) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_wrap_external: invalid color_space (must be 0..2)");
    }
    film::compute::PixelFormat pf{};
    if (!toPixelFormat(ext_desc->pixel_format, pf)) return setError(FF_ERR_INVALID_ARG, "Unsupported pixel format");
    try {
        film::compute::TextureDesc td{};
        td.width       = ext_desc->width;
        td.height      = ext_desc->height;
        td.depth       = 1;
        td.dim         = film::compute::TextureDim::Tex2D;
        td.format      = pf;
        td.usage       = film::compute::TextureUsage::None; // Populate real native MTLTexture.usage in wrapExternalTexture!
        td.debug_label = "CAPI_ExternalWrap";
        auto h = device->wrapExternalTexture(ext_desc->native_texture, td);
        if (!h.valid()) return setError(FF_ERR_INVALID_ARG, "External GPU texture dimensions, type, or pixel format mismatch");
        auto surf = std::make_unique<ff_surface_s>();
        surf->device   = device;
        surf->handle   = h;
        surf->external = true;
        *out_surface = surf.release();
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_surface_wrap_external");
    }
}

ff_status_t validateRenderSurfaces(const std::shared_ptr<film::compute::IGpuDevice>& device,
                                   ff_surface_t input_surface,
                                   ff_surface_t output_surface,
                                   film::compute::TextureDesc& out_in_desc,
                                   film::compute::TextureDesc& out_out_desc)
{
    if (!device || !input_surface || !output_surface ||
        input_surface->device != device || output_surface->device != device ||
        !input_surface->handle.valid() || !output_surface->handle.valid()) {
        return setError(FF_ERR_INVALID_ARG, "Surface is invalid or belongs to a different GPU context");
    }
    out_in_desc  = device->textureDesc(input_surface->handle);
    out_out_desc = device->textureDesc(output_surface->handle);
    if (out_in_desc.width == 0 || out_in_desc.height == 0 ||
        out_out_desc.width == 0 || out_out_desc.height == 0) {
        return setError(FF_ERR_INVALID_ARG, "Invalid GPU surface dimensions");
    }
    if (!film::compute::hasUsage(out_in_desc.usage, film::compute::TextureUsage::Sampled)) {
        return setError(FF_ERR_INVALID_ARG, "Input surface lacks FF_USAGE_SAMPLED");
    }
    if (!isValidSceneInputFormat(out_in_desc.format)) {
        return setError(FF_ERR_INVALID_ARG, "Input surface pixel format is not a float/unorm color scene format");
    }
    if (!film::compute::hasUsage(out_out_desc.usage, film::compute::TextureUsage::RenderTarget)) {
        return setError(FF_ERR_INVALID_ARG, "Output surface lacks FF_USAGE_RENDER_TARGET");
    }
    if (!isValidRenderTargetFormat(out_out_desc.format)) {
        return setError(FF_ERR_INVALID_ARG, "Output surface pixel format is not a renderable display format");
    }
    return FF_OK;
}

// The pack view registrations go through: the mounted pack's, so an id the pack already defines
// is refused, or a bare view over the context's registry when nothing is mounted yet.
film::assets::AssetPackView stockRegistryView(ff_context_t ctx) {
    if (ctx->pack_state && ctx->pack_state->render_ctx) {
        return ctx->pack_state->render_ctx->pack();
    }
    film::assets::AssetPackView view;
    view.attachRuntimeStocks(ctx->runtime_stocks);
    return view;
}

ff_status_t addStockJson(ff_context_t ctx,
                         const char* json_utf8,
                         size_t json_len,
                         const char* stock_id_override,
                         bool replace_existing,
                         const char* fn)
{
    if (!ctx || !json_utf8 || json_len == 0) {
        return setError(FF_ERR_INVALID_ARG, std::string(fn) + ": null context or empty document");
    }
    try {
        const std::string_view idOverride = stock_id_override ? std::string_view(stock_id_override) : std::string_view();
        const auto result = stockRegistryView(ctx).addFilmStockJson(
            std::string_view(json_utf8, json_len), idOverride, replace_existing);
        if (result.ok) return FF_OK;
        return setError(result.id_conflict ? FF_ERR_INVALID_ARG : FF_ERR_PACK_INVALID,
                        std::string(fn) + ": " + result.error);
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, std::string("Unknown exception in ") + fn);
    }
}

} // namespace

extern "C" {

uint32_t ff_capi_version(void) {
    return FF_CAPI_VERSION;
}

const char* ff_last_error_message(void) {
    return g_last_error.c_str();
}

void ff_graph_desc_init_default(ff_graph_desc_t* desc) {
    if (!desc) return;
    std::memset(desc, 0, sizeof(*desc));
    desc->struct_size               = static_cast<uint32_t>(sizeof(*desc));
    desc->producer                  = FF_PRODUCER_SIMULATE;
    desc->stock_id                  = "vision500t";
    desc->enable_mtf                = 1;
    desc->emulsion_glow_scale       = 1.0f;
    desc->output_softness_scale     = 1.0f;
    desc->enable_halation           = 1;
    desc->enable_dir                = 1;
    desc->enable_grain              = 1;
    desc->frame_seed                = 42u;
    desc->scanner_tier              = 2u;
    desc->scanner_clear_base_rgb[0] = 1.0f;
    desc->scanner_clear_base_rgb[1] = 1.0f;
    desc->scanner_clear_base_rgb[2] = 1.0f;
    desc->scanner_color_separation  = 1.0f;
    desc->medium                    = FF_MEDIUM_DIRECT_VIEW;
    desc->print_or_paper_id         = nullptr; /* Uses each medium's canonical default id */
    desc->printer_lights_rgb[0]     = 25.0f;
    desc->printer_lights_rgb[1]     = 25.0f;
    desc->printer_lights_rgb[2]     = 25.0f;
    desc->digital_paper_grade       = 1.0f;
    desc->display_gamut             = FF_GAMUT_SRGB;
    desc->display_transfer          = FF_TRANSFER_SRGB;
    desc->finishing_border_rgb[0]   = 0.96f;
    desc->finishing_border_rgb[1]   = 0.95f;
    desc->finishing_border_rgb[2]   = 0.92f;
    desc->wb_gains[0]               = 1.0f;
    desc->wb_gains[1]               = 1.0f;
    desc->wb_gains[2]               = 1.0f;
    desc->grain_scale               = 1.0f;
    desc->halation_scale            = 1.0f;
    desc->dir_scale                 = 1.0f;
    for (size_t i = 0; i < 81; ++i) desc->lens_custom_filter_trans[i] = 1.0f;
    desc->hdr_headroom                = 1.0f;
    desc->hdr_range                   = 1.0f;
    desc->grain_mottle_share_override = -1.0f;
    desc->grain_size_scale            = 1.0f;
    desc->grain_luma_corr_override    = -1.0f;
    desc->grain_layer_weights_scale[0] = 1.0f;
    desc->grain_layer_weights_scale[1] = 1.0f;
    desc->grain_layer_weights_scale[2] = 1.0f;
    desc->halation_return_ratio       = -1.0f;
    desc->halation_rgb_gain[0]        = 1.0f;
    desc->halation_rgb_gain[1]        = 1.0f;
    desc->halation_rgb_gain[2]        = 1.0f;
    desc->anti_halation_scale         = 1.0f;
    desc->base_thickness_scale        = 1.0f;
    desc->coupler_self_scale          = 1.0f;
    desc->coupler_reach_scale         = 1.0f;
    desc->coupler_rg_scale            = 1.0f;
    desc->coupler_gb_scale            = 1.0f;
    desc->gate_radius_px              = -1.0f;
    desc->carrier_shadow_radius_px    = -1.0f;
    desc->carrier_filing_cell_px      = 1.0f;
    desc->grain_softness              = 1.0f;
    desc->grain_colour_scale          = 1.0f;
    desc->printer_magenta             = 0.4f;
    desc->printer_yellow              = 0.5f;
    desc->lab_scan_look               = 1.0f;
    desc->lab_scan_scale[0]           = 1.0f;
    desc->lab_scan_scale[1]           = 1.0f;
    desc->lab_scan_scale[2]           = 1.0f;
    desc->scanner_unmix_density_scale = 1.0f;
    desc->scanner_record_gains[0]     = 1.0f;
    desc->scanner_record_gains[1]     = 1.0f;
    desc->scanner_record_gains[2]     = 1.0f;
    desc->scanner_dye_peaks[0]        = 1.0f;
    desc->scanner_dye_peaks[1]        = 1.0f;
    desc->scanner_dye_peaks[2]        = 1.0f;
    desc->scanner_balance_max_d       = 4.0f;
    desc->scanner_max_sample_rgb[0]   = 1e30f;
    desc->scanner_max_sample_rgb[1]   = 1e30f;
    desc->scanner_max_sample_rgb[2]   = 1e30f;
    desc->scanner_opaque_density      = 4.0f;
    desc->scanner_chroma_denoise      = 0.0f;
    desc->scanner_luma_denoise        = 0.0f;
    desc->scanner_denoise_detail      = 0.5f;
    desc->scanner_denoise_size        = 0.5f;
    desc->print_tone_mode             = FF_PRINT_TONE_OFF;
    desc->print_tone_shoulder_protect = 1.0f;
    desc->print_tone_shadow_open      = 1.0f;
    desc->print_tone_bpc_mode         = -1;
    desc->delivery_intent             = FF_DELIVERY_LEGACY;
    desc->delivery_limit_gamut        = FF_LIMIT_GAMUT_MATCH_CONTAINER;
    desc->delivery_flags              = 7u;
    desc->delivery_code_lo            = -1.0f;
    desc->delivery_code_hi            = -1.0f;
    desc->delivery_ceiling_knee_l     = -1.0f;
    desc->delivery_ceiling_max_l      = -1.0f;
    desc->delivery_black_floor_l      = -1.0f;
    desc->delivery_gamut_knee         = 0.80f;
    desc->print_finish_gains[0]       = 1.0f;
    desc->print_finish_gains[1]       = 1.0f;
    desc->print_finish_gains[2]       = 1.0f;
    desc->print_finish_saturation     = 1.0f;
    desc->print_hdr_headroom_stops    = 0.0f;
    desc->print_hdr_shoulder          = 0.5f;
    desc->print_hdr_specular_expand   = 0.0f;
    desc->print_hdr_highlight_chroma  = 0.65f;
    desc->camera_ssf_3x81             = nullptr;
    desc->capture_illuminant_81       = nullptr;
    desc->capture_illuminant_kelvin   = 0.0f;
    desc->input_is_camera_linear      = 0;
}

void ff_stream_desc_init_default(ff_stream_desc_t* desc) {
    if (!desc) return;
    std::memset(desc, 0, sizeof(*desc));
    desc->struct_size           = static_cast<uint32_t>(sizeof(*desc));
    desc->stock_id              = "vision500t";
    desc->print_id              = "vision2383";
    desc->medium                = FF_MEDIUM_TRANSMISSION_PRINT;
    desc->printer_lights_rgb[0] = 25.0f;
    desc->printer_lights_rgb[1] = 25.0f;
    desc->printer_lights_rgb[2] = 25.0f;
    desc->enable_mtf            = 1;
    desc->emulsion_glow_scale   = 1.0f;
    desc->output_softness_scale = 1.0f;
    for (size_t i = 0; i < 81; ++i) desc->lens_custom_filter_trans[i] = 1.0f;
    desc->texture_stages = FF_TEXTURE_ALL;
    desc->enable_halation       = 1;
    desc->enable_dir            = 1;
    desc->enable_grain          = 1;
    desc->ring_depth            = 2u;
    desc->base_frame_seed       = 1000u;
    desc->enable_temporal_stats = 1;
    desc->ema_alpha             = 0.20f;
    desc->display_gamut         = FF_GAMUT_SRGB;
    desc->display_transfer      = FF_TRANSFER_SRGB;
    desc->wb_gains[0]           = 1.0f;
    desc->wb_gains[1]           = 1.0f;
    desc->wb_gains[2]           = 1.0f;
    desc->grain_scale           = 1.0f;
    desc->halation_scale        = 1.0f;
    desc->dir_scale             = 1.0f;
    desc->digital_paper_grade   = 1.0f;
    desc->hdr_headroom                = 1.0f;
    desc->hdr_range                   = 1.0f;
    desc->grain_mottle_share_override = -1.0f;
    desc->grain_size_scale            = 1.0f;
    desc->grain_luma_corr_override    = -1.0f;
    desc->grain_layer_weights_scale[0] = 1.0f;
    desc->grain_layer_weights_scale[1] = 1.0f;
    desc->grain_layer_weights_scale[2] = 1.0f;
    desc->halation_return_ratio       = -1.0f;
    desc->halation_rgb_gain[0]        = 1.0f;
    desc->halation_rgb_gain[1]        = 1.0f;
    desc->halation_rgb_gain[2]        = 1.0f;
    desc->anti_halation_scale         = 1.0f;
    desc->base_thickness_scale        = 1.0f;
    desc->coupler_self_scale          = 1.0f;
    desc->coupler_reach_scale         = 1.0f;
    desc->coupler_rg_scale            = 1.0f;
    desc->coupler_gb_scale            = 1.0f;
    desc->gate_radius_px              = -1.0f;
    desc->carrier_shadow_radius_px    = -1.0f;
    desc->carrier_filing_cell_px      = 1.0f;
    desc->grain_softness              = 1.0f;
    desc->grain_colour_scale          = 1.0f;
    desc->printer_magenta             = 0.4f;
    desc->printer_yellow              = 0.5f;
    desc->lab_scan_look               = 1.0f;
    desc->lab_scan_scale[0]           = 1.0f;
    desc->lab_scan_scale[1]           = 1.0f;
    desc->lab_scan_scale[2]           = 1.0f;
    desc->print_tone_mode             = FF_PRINT_TONE_OFF;
    desc->print_tone_shoulder_protect = 1.0f;
    desc->print_tone_shadow_open      = 1.0f;
    desc->print_tone_bpc_mode         = -1;
    desc->delivery_intent             = FF_DELIVERY_LEGACY;
    desc->delivery_limit_gamut        = FF_LIMIT_GAMUT_MATCH_CONTAINER;
    desc->delivery_flags              = 7u;
    desc->delivery_code_lo            = -1.0f;
    desc->delivery_code_hi            = -1.0f;
    desc->delivery_ceiling_knee_l     = -1.0f;
    desc->delivery_ceiling_max_l      = -1.0f;
    desc->delivery_black_floor_l      = -1.0f;
    desc->delivery_gamut_knee         = 0.80f;
    desc->print_finish_gains[0]       = 1.0f;
    desc->print_finish_gains[1]       = 1.0f;
    desc->print_finish_gains[2]       = 1.0f;
    desc->print_finish_saturation     = 1.0f;
    desc->print_hdr_headroom_stops    = 0.0f;
    desc->print_hdr_shoulder          = 0.5f;
    desc->print_hdr_specular_expand   = 0.0f;
    desc->print_hdr_highlight_chroma  = 0.65f;
    desc->camera_ssf_3x81             = nullptr;
    desc->capture_illuminant_81       = nullptr;
    desc->capture_illuminant_kelvin   = 0.0f;
    desc->input_is_camera_linear      = 0;
}

ff_status_t ff_context_create_metal(const ff_context_desc_t* desc,
                                    void* external_mtl_device,
                                    void* external_mtl_queue,
                                    ff_context_t* out_ctx)
{
    if (!desc || !out_ctx || !desc->compiled_shader_dir) {
        return setError(FF_ERR_INVALID_ARG, "ff_context_create: null argument or shader_dir");
    }
    *out_ctx = nullptr;
    uint32_t backendRaw = rawEnumValue(desc->backend);
    if (backendRaw > FF_GPU_WEBGPU) {
        return setError(FF_ERR_INVALID_ARG, "ff_context_create: invalid backend enum");
    }
    try {
        auto ctx = std::make_unique<ff_context_s>();
        ctx->lut_cache_entries    = desc->lut_cache_entries ? desc->lut_cache_entries : 64;
        ctx->transient_pool_bytes = desc->transient_pool_bytes ? desc->transient_pool_bytes : (96ull * 1024 * 1024);

        if (backendRaw == FF_GPU_METAL) {
#if defined(__APPLE__)
            ctx->device  = std::shared_ptr<film::compute::IGpuDevice>(
                film::compute::createMetalDevice(desc->compiled_shader_dir, external_mtl_device, external_mtl_queue));
            ctx->backend = FF_GPU_METAL;
#else
            (void)external_mtl_device;
            (void)external_mtl_queue;
            return setError(FF_ERR_UNSUPPORTED, "Metal backend unavailable on non-Apple host");
#endif
        } else if (backendRaw == FF_GPU_WEBGPU) {
#if defined(__EMSCRIPTEN__)
            (void)external_mtl_device;
            (void)external_mtl_queue;
            ctx->device  = std::shared_ptr<film::compute::IGpuDevice>(
                film::compute::createWebGpuDevice(desc->compiled_shader_dir));
            ctx->backend = FF_GPU_WEBGPU;
#else
            (void)external_mtl_device;
            (void)external_mtl_queue;
            return setError(FF_ERR_UNSUPPORTED, "WebGPU backend unavailable on non-Emscripten host");
#endif
        } else if (backendRaw == FF_GPU_VULKAN) {
            (void)external_mtl_device;
            (void)external_mtl_queue;
#if defined(FILM_ENABLE_VULKAN)
            std::string why;
            ctx->device  = std::shared_ptr<film::compute::IGpuDevice>(
                film::compute::createVulkanDevice(desc->compiled_shader_dir, &why));
            ctx->backend = FF_GPU_VULKAN;
            if (!ctx->device) return setError(FF_ERR_GPU_FAILURE, why);
#else
            return setError(FF_ERR_UNSUPPORTED, "Vulkan backend not compiled into this binary");
#endif
        } else {
            return setError(FF_ERR_UNSUPPORTED, "Requested GPU backend not compiled into this binary");
        }
        if (!ctx->device) {
            return setError(FF_ERR_GPU_FAILURE, "Failed to initialize GPU device");
        }

        if (desc->initial_pack_path) {
            auto pack = film::assets::AssetPackView::loadFile(desc->initial_pack_path);
            if (!pack) {
                return setError(FF_ERR_PACK_INVALID, "Failed to load initial AssetPack");
            }
            pack->attachRuntimeStocks(ctx->runtime_stocks);
            auto ps = std::make_shared<MountedPackState>();
            ps->device     = ctx->device;
            ps->render_ctx = std::make_unique<film::session::RenderContext>(
                *ctx->device, std::move(*pack), ctx->lut_cache_entries, ctx->transient_pool_bytes);
            ctx->pack_state = std::move(ps);
        }

        *out_ctx = ctx.release();
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Unknown exception in ff_context_create");
    }
}

ff_status_t ff_context_create(const ff_context_desc_t* desc, ff_context_t* out_ctx) {
    return ff_context_create_metal(desc, nullptr, nullptr, out_ctx);
}

void ff_context_destroy(ff_context_t ctx) {
    delete ctx;
}

ff_status_t ff_pack_mount_file(ff_context_t ctx, const char* ffpack_path) {
    if (!ctx || !ffpack_path) return setError(FF_ERR_INVALID_ARG, "ff_pack_mount_file: null arg");
    try {
        auto pack = film::assets::AssetPackView::loadFile(ffpack_path);
        if (!pack) return setError(FF_ERR_PACK_INVALID, "Invalid .ffpack file");
        pack->attachRuntimeStocks(ctx->runtime_stocks);
        // Atomic swap: existing sessions keep their shared_ptr<MountedPackState> alive (zero UAF!)
        auto ps = std::make_shared<MountedPackState>();
        ps->device     = ctx->device;
        ps->render_ctx = std::make_unique<film::session::RenderContext>(
            *ctx->device, std::move(*pack), ctx->lut_cache_entries, ctx->transient_pool_bytes);
        if (ctx->reflectance_prior) {
            ps->render_ctx->setReflectancePrior(ctx->reflectance_prior);
        }
        ctx->pack_state = std::move(ps);
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Unknown exception in ff_pack_mount_file");
    }
}

ff_status_t ff_pack_mount_mmap(ff_context_t ctx, const void* mmap_bytes, size_t len) {
    if (!ctx || !mmap_bytes || len == 0) return setError(FF_ERR_INVALID_ARG, "ff_pack_mount_mmap: invalid arg");
    try {
        // Validate into a fresh MountedPackState BEFORE touching ctx->pack_state (never corrupt live pack on error!)
        auto ps = std::make_shared<MountedPackState>();
        ps->device = ctx->device;
        ps->mounted_copy.assign(static_cast<const uint8_t*>(mmap_bytes),
                                static_cast<const uint8_t*>(mmap_bytes) + len);
        auto pack = film::assets::AssetPackView::mountBuffer(ps->mounted_copy);
        if (!pack) return setError(FF_ERR_PACK_INVALID, "FlatBuffers verifier or value validation rejected pack");
        pack->attachRuntimeStocks(ctx->runtime_stocks);
        ps->render_ctx = std::make_unique<film::session::RenderContext>(
            *ctx->device, std::move(*pack), ctx->lut_cache_entries, ctx->transient_pool_bytes);
        if (ctx->reflectance_prior) {
            ps->render_ctx->setReflectancePrior(ctx->reflectance_prior);
        }
        ctx->pack_state = std::move(ps);
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Unknown exception in ff_pack_mount_mmap");
    }
}

ff_status_t ff_context_load_reflectance_prior(ff_context_t ctx, const char* rpr1_path) {
    if (!ctx) return setError(FF_ERR_INVALID_ARG, "ff_context_load_reflectance_prior: null context");
    try {
        if (!rpr1_path || rpr1_path[0] == '\0') {
            ctx->reflectance_prior.reset();
            if (ctx->pack_state && ctx->pack_state->render_ctx) {
                ctx->pack_state->render_ctx->setReflectancePrior(nullptr);
            }
            return FF_OK;
        }
        auto prior = film::assets::ReflectancePriorRPR1::loadFile(rpr1_path);
        if (!prior) {
            return setError(FF_ERR_PACK_INVALID, "Failed to load RPR1 reflectance prior file");
        }
        ctx->reflectance_prior = prior;
        if (ctx->pack_state && ctx->pack_state->render_ctx) {
            ctx->pack_state->render_ctx->setReflectancePrior(prior);
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Unknown exception in ff_context_load_reflectance_prior");
    }
}

ff_status_t ff_context_load_reflectance_prior_memory(ff_context_t ctx, const void* rpr1_bytes, size_t len) {
    if (!ctx) return setError(FF_ERR_INVALID_ARG, "ff_context_load_reflectance_prior_memory: null context");
    try {
        if (!rpr1_bytes || len == 0) {
            ctx->reflectance_prior.reset();
            if (ctx->pack_state && ctx->pack_state->render_ctx) {
                ctx->pack_state->render_ctx->setReflectancePrior(nullptr);
            }
            return FF_OK;
        }
        auto prior = film::assets::ReflectancePriorRPR1::loadBuffer(
            std::span<const uint8_t>(static_cast<const uint8_t*>(rpr1_bytes), len));
        if (!prior) {
            return setError(FF_ERR_PACK_INVALID, "Failed to load RPR1 reflectance prior from memory");
        }
        ctx->reflectance_prior = prior;
        if (ctx->pack_state && ctx->pack_state->render_ctx) {
            ctx->pack_state->render_ctx->setReflectancePrior(prior);
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Unknown exception in ff_context_load_reflectance_prior_memory");
    }
}

ff_status_t ff_context_prewarm_pipelines(ff_context_t ctx,
                                         const char* binary_archive_path,
                                         int32_t fail_on_archive_miss)
{
    if (!ctx || !ctx->pack_state || !ctx->pack_state->render_ctx) {
        return setError(FF_ERR_NOT_READY, "Mount a valid AssetPack before prewarming");
    }
    try {
        ctx->device->clearLastError();
        if (binary_archive_path && binary_archive_path[0] != '\0') {
            ctx->device->loadBinaryArchive(binary_archive_path);
        }
        bool ok = ctx->pack_state->render_ctx->prewarmAllPipelines(fail_on_archive_miss != 0);
        if (ok) return FF_OK;
        std::string detail = ctx->device->lastError();
        if (!detail.empty()) {
            return setError(FF_ERR_GPU_FAILURE, "Pipeline prewarm failed (" + detail + ")");
        }
        return setError(FF_ERR_GPU_FAILURE, "Pipeline prewarm failed or archive miss occurred");
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Unknown exception in ff_context_prewarm_pipelines");
    }
}

ff_status_t ff_context_save_binary_archive(ff_context_t ctx, const char* binary_archive_path) {
    if (!ctx || !binary_archive_path) return setError(FF_ERR_INVALID_ARG, "Invalid archive path");
    try {
        return ctx->device->saveBinaryArchive(binary_archive_path)
            ? FF_OK
            : setError(FF_ERR_GPU_FAILURE, "Failed to save binary archive");
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception saving binary archive");
    }
}

ff_status_t ff_surface_create(ff_context_t ctx,
                              uint32_t width,
                              uint32_t height,
                              ff_pixel_format_t fmt,
                              uint32_t usage_flags,
                              ff_surface_t* out_surface)
{
    if (!ctx || !out_surface || width == 0 || height == 0 || width > 16384u || height > 16384u) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_create: invalid args or dimension > 16384");
    }
    *out_surface = nullptr;
    film::compute::PixelFormat pf{};
    if (!toPixelFormat(fmt, pf)) return setError(FF_ERR_INVALID_ARG, "Unsupported pixel format");
    try {
        film::compute::TextureDesc td{};
        td.width       = width;
        td.height      = height;
        td.depth       = 1;
        td.dim         = film::compute::TextureDim::Tex2D;
        td.format      = pf;
        td.usage       = toTextureUsage(usage_flags);
        td.debug_label = "CAPI_Surface";
        auto h = ctx->device->createTexture(td);
        if (!h.valid()) return setError(FF_ERR_GPU_FAILURE, "Failed to allocate GPU surface");
        auto surf = std::make_unique<ff_surface_s>();
        surf->device   = ctx->device;
        surf->handle   = h;
        surf->external = false;
        *out_surface = surf.release();
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_surface_create");
    }
}

ff_status_t ff_surface_wrap_external(ff_context_t ctx,
                                     const ff_external_gpu_surface_t* ext_desc,
                                     ff_surface_t* out_surface)
{
    if (!ctx) return setError(FF_ERR_INVALID_ARG, "ff_surface_wrap_external: null context");
    return wrapExternalSurface(ctx->device, ctx->backend, ext_desc, out_surface);
}

void ff_surface_destroy(ff_context_t /*ctx*/, ff_surface_t surface) {
    if (!surface) return;
    if (surface->device && surface->handle.valid()) {
        surface->device->destroyTexture(surface->handle);
    }
    delete surface;
}

uint64_t ff_surface_gpu_handle_id(ff_surface_t surface) {
    return (surface && surface->handle.valid()) ? surface->handle.id : 0ull;
}

ff_status_t ff_surface_upload_host(ff_context_t ctx,
                                   const ff_host_buffer_view_t* src,
                                   ff_surface_t* out_gpu_surface)
{
    if (!ctx || !src || !src->data || !out_gpu_surface ||
        src->width == 0 || src->height == 0 || src->width > 16384u || src->height > 16384u) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_upload_host: invalid args or dimension > 16384");
    }
    *out_gpu_surface = nullptr;
    film::compute::PixelFormat pf{};
    if (!toPixelFormat(src->pixel_format, pf)) return setError(FF_ERR_INVALID_ARG, "Unsupported pixel format");

    uint64_t bpp    = film::compute::bytesPerPixel(pf);
    uint64_t minRow = static_cast<uint64_t>(src->width) * bpp;
    uint64_t maxRow = 16384ull * bpp;
    uint64_t bpr    = src->row_stride_bytes ? static_cast<uint64_t>(src->row_stride_bytes) : minRow;
    if (bpr < minRow || bpr > maxRow || (bpr % bpp) != 0) {
        return setError(FF_ERR_INVALID_ARG, "row_stride_bytes must be pixel-aligned and within [width*bpp, 16384*bpp]");
    }
    uint64_t totalBytes = bpr * static_cast<uint64_t>(src->height);
    if (totalBytes > (2ull * 1024 * 1024 * 1024)) {
        return setError(FF_ERR_INVALID_ARG, "Host upload exceeds 2 GB surface limit");
    }

    ff_surface_t surf = nullptr;
    ff_status_t st = ff_surface_create(ctx, src->width, src->height, src->pixel_format,
                                       FF_USAGE_SAMPLED | FF_USAGE_COPY_DST | FF_USAGE_COPY_SRC, &surf);
    if (st != FF_OK) return st;

    bool ok = ctx->device->uploadTexture2D(
        surf->handle,
        std::span<const uint8_t>(static_cast<const uint8_t*>(src->data), static_cast<size_t>(totalBytes)),
        static_cast<uint32_t>(bpr));
    if (!ok) {
        ff_surface_destroy(ctx, surf);
        return setError(FF_ERR_GPU_FAILURE, "uploadTexture2D failed");
    }
    *out_gpu_surface = surf;
    return FF_OK;
}

ff_status_t ff_surface_write_movie_frame(ff_context_t ctx, const ff_movie_frame_t* frame, ff_surface_t scene)
{
    if (!ctx || !frame || !scene || scene->device != ctx->device || !scene->handle.valid() || !frame->curve) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_write_movie_frame: null arg or cross-context surface");
    }
    try {
        film::graph::MovieFrame f{};
        for (int i = 0; i < 3; ++i) {
            f.planes[i]  = static_cast<const uint8_t*>(frame->planes[i]);
            f.strides[i] = frame->row_stride_bytes[i];
        }
        f.width            = frame->width;
        f.height           = frame->height;
        f.chroma_width     = frame->chroma_width;
        f.chroma_height    = frame->chroma_height;
        f.bytes_per_sample = frame->bytes_per_sample;
        f.chroma_centred_x = frame->chroma_centred_x != 0;
        f.chroma_centred_y = frame->chroma_centred_y != 0;
        std::copy_n(frame->uv_x, 3, f.uv_x);
        std::copy_n(frame->uv_y, 3, f.uv_y);
        std::copy_n(frame->to_signal, 12, f.to_signal);
        f.curve       = {frame->curve, frame->curve_entries};
        f.curve_first = frame->curve_first;
        f.curve_last  = frame->curve_last;
        std::copy_n(frame->to_linear, 9, f.to_linear);
        f.clip = frame->clip != 0;
        std::copy_n(frame->to_scene, 9, f.to_scene);
        f.ootf_exponent = frame->ootf_exponent;
        std::string err;
        if (!ctx->movie().write(f, scene->handle, err)) return setError(FF_ERR_GPU_FAILURE, "ff_surface_write_movie_frame: " + err);
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    }
}

ff_status_t ff_surface_write_display(ff_context_t ctx, ff_surface_t light, const float matrix[9],
                                     const float* curve_rgb, uint32_t curve_entries, float peak,
                                     ff_surface_t target)
{
    if (!ctx || !light || !target || !matrix || !curve_rgb || light->device != ctx->device || target->device != ctx->device) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_write_display: null arg or cross-context surface");
    }
    try {
        std::string err;
        if (!ctx->movie().display(light->handle, matrix, {curve_rgb, size_t{curve_entries} * 3u}, peak, target->handle, err))
            return setError(FF_ERR_GPU_FAILURE, "ff_surface_write_display: " + err);
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    }
}

ff_status_t ff_surface_readback_host(ff_context_t ctx,
                                     ff_surface_t src_gpu_surface,
                                     ff_host_buffer_view_t* dst)
{
    if (!ctx || !src_gpu_surface || !dst || !dst->data || !src_gpu_surface->handle.valid() ||
        src_gpu_surface->device != ctx->device) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_readback_host: invalid args or cross-context surface");
    }
    film::compute::PixelFormat dstPf{};
    if (!toPixelFormat(dst->pixel_format, dstPf)) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_readback_host: invalid dst pixel_format");
    }
    auto td = ctx->device->textureDesc(src_gpu_surface->handle);
    if (td.width == 0 || td.height == 0) return setError(FF_ERR_INVALID_ARG, "Invalid GPU surface");
    if (dstPf != td.format) {
        return setError(FF_ERR_INVALID_ARG, "ff_surface_readback_host: dst pixel_format does not match GPU surface format");
    }

    uint64_t bpp    = film::compute::bytesPerPixel(td.format);
    uint64_t minRow = static_cast<uint64_t>(td.width) * bpp;
    uint64_t maxRow = 16384ull * bpp;
    uint64_t bpr    = dst->row_stride_bytes ? static_cast<uint64_t>(dst->row_stride_bytes) : minRow;
    if (dst->width != td.width || dst->height != td.height || bpr < minRow || bpr > maxRow || (bpr % bpp) != 0) {
        return setError(FF_ERR_INVALID_ARG, "Host buffer dimensions or pixel-aligned stride out of [width*bpp, 16384*bpp]");
    }
    uint64_t totalBytes = bpr * static_cast<uint64_t>(td.height);
    if (totalBytes > (2ull * 1024 * 1024 * 1024)) {
        return setError(FF_ERR_INVALID_ARG, "Host readback exceeds 2 GB surface limit");
    }
    bool ok = ctx->device->readbackTexture2D(
        src_gpu_surface->handle,
        std::span<uint8_t>(static_cast<uint8_t*>(dst->data), static_cast<size_t>(totalBytes)),
        static_cast<uint32_t>(bpr));
    return ok ? FF_OK : setError(FF_ERR_GPU_FAILURE, "readbackTexture2D failed");
}

ff_status_t ff_session_still_create(ff_context_t ctx,
                                    uint32_t max_proxy_edge,
                                    ff_session_still_t* out_session)
{
    if (!ctx || !out_session) {
        return setError(FF_ERR_INVALID_ARG, "ff_session_still_create: null ctx or out_session");
    }
    *out_session = nullptr;
    if (!ctx->pack_state || !ctx->pack_state->render_ctx) {
        return setError(FF_ERR_NOT_READY, "ff_session_still_create: mount an AssetPack first");
    }
    try {
        auto s = std::make_unique<ff_session_still_s>();
        s->backend    = ctx->backend;
        s->device     = ctx->device;
        s->pack_state = ctx->pack_state;
        s->session    = std::make_unique<film::session::StillSession>(
            *s->pack_state->render_ctx, max_proxy_edge ? max_proxy_edge : 1024u);
        *out_session = s.release();
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_session_still_create");
    }
}

void ff_session_still_invalidate_cache(ff_session_still_t session) {
    if (!session || !session->session) return;
    session->session->invalidateCache();
}

void ff_session_still_destroy(ff_session_still_t session) {
    delete session;
}

ff_status_t ff_still_render(ff_session_still_t session,
                            ff_surface_t input_surface,
                            uint64_t input_content_hash,
                            const ff_graph_desc_t* graph,
                            const ff_roi_rect_t* optional_roi,
                            ff_surface_t output_surface,
                            ff_still_render_result_t* out_result)
{
    if (!session || !session->session || !input_surface || !output_surface || !graph) {
        return setError(FF_ERR_INVALID_ARG, "ff_still_render: null argument");
    }
    try {
        film::compute::TextureDesc inDesc{}, outDesc{};
        ff_status_t vst = validateRenderSurfaces(session->device, input_surface, output_surface, inDesc, outDesc);
        if (vst != FF_OK) return vst;

        film::session::UnifiedGraphConfig cfg{};
        std::string err;
        if (!translateGraph(*graph, cfg, err)) {
            return setError(FF_ERR_INVALID_ARG, err);
        }
        film::graph::RoiRect roi{};
        if (optional_roi) {
            roi = {optional_roi->x, optional_roi->y, optional_roi->w, optional_roi->h};
            if (!roi.empty()) {
                if (roi.x >= inDesc.width || roi.y >= inDesc.height ||
                    roi.w > inDesc.width - roi.x || roi.h > inDesc.height - roi.y ||
                    roi.w > 16384u || roi.h > 16384u ||
                    roi.w != outDesc.width || roi.h != outDesc.height) {
                    return setError(FF_ERR_INVALID_ARG, "ff_still_render: ROI out of bounds or mismatched with output_surface");
                }
            }
        }
        auto rr = session->session->render(input_surface->handle, input_content_hash, cfg,
                                           output_surface->handle, roi);
        if (!rr.ok) {
            return setError(FF_ERR_GPU_FAILURE,
                            rr.error.empty() ? "StillSession::render failed" : ("StillSession::render failed: " + rr.error));
        }
        if (out_result) {
            out_result->proxy_cache_hit     = rr.proxy_cache_hit ? 1 : 0;
            out_result->developed_cache_hit = rr.developed_cache_hit ? 1 : 0;
            out_result->total_gpu_ms        = rr.total_gpu_ms;
            out_result->solved_exposure_ev  = rr.solved_exposure_ev;
            for (int c = 0; c < 3; ++c) out_result->proxy_p50_d[c] = rr.canonical_proxy_stats.p50_d[c];
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_still_render");
    }
}

ff_status_t ff_still_render_external(ff_session_still_t session,
                                     const ff_external_gpu_surface_t* input_ext,
                                     uint64_t input_content_hash,
                                     const ff_graph_desc_t* graph,
                                     const ff_roi_rect_t* optional_roi,
                                     const ff_external_gpu_surface_t* output_ext,
                                     ff_still_render_result_t* out_result)
{
    if (!session || !session->device || !input_ext || !output_ext || !graph) {
        return setError(FF_ERR_INVALID_ARG, "ff_still_render_external: null arg");
    }
    ff_surface_t inSurf = nullptr, outSurf = nullptr;
    ff_status_t st = wrapExternalSurface(session->device, session->backend, input_ext, &inSurf);
    if (st != FF_OK) return st;
    st = wrapExternalSurface(session->device, session->backend, output_ext, &outSurf);
    if (st != FF_OK) {
        ff_surface_destroy(nullptr, inSurf);
        return st;
    }
    st = ff_still_render(session, inSurf, input_content_hash, graph, optional_roi, outSurf, out_result);
    ff_surface_destroy(nullptr, outSurf);
    ff_surface_destroy(nullptr, inSurf);
    return st;
}

ff_status_t ff_still_get_print_tone_state(ff_session_still_t session,
                                          ff_print_tone_state_t* out_state)
{
    if (!session || !session->session || !out_state) {
        return setError(FF_ERR_INVALID_ARG, "ff_still_get_print_tone_state: null arg");
    }
    *out_state = toCPrintToneState(session->session->lastPrintToneState());
    return FF_OK;
}

ff_status_t ff_still_get_digital_auto_shift(ff_session_still_t session, float out_shift[3]) {
    if (!session || !session->session || !out_shift) {
        return setError(FF_ERR_INVALID_ARG, "ff_still_get_digital_auto_shift: null arg");
    }
    const auto& shift = session->session->lastDigitalAutoShift();
    std::copy(shift.begin(), shift.end(), out_shift);
    return FF_OK;
}

ff_status_t ff_session_stream_create(ff_context_t ctx, ff_session_stream_t* out_session) {
    if (!ctx || !out_session) {
        return setError(FF_ERR_INVALID_ARG, "ff_session_stream_create: null ctx or out_session");
    }
    *out_session = nullptr;
    if (!ctx->pack_state || !ctx->pack_state->render_ctx) {
        return setError(FF_ERR_NOT_READY, "ff_session_stream_create: mount an AssetPack first");
    }
    try {
        auto s = std::make_unique<ff_session_stream_s>();
        s->backend    = ctx->backend;
        s->device     = ctx->device;
        s->pack_state = ctx->pack_state;
        s->session    = std::make_unique<film::session::StreamSession>(*s->pack_state->render_ctx);
        *out_session = s.release();
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_session_stream_create");
    }
}

void ff_session_stream_destroy(ff_session_stream_t session) {
    delete session;
}

ff_status_t ff_stream_prepare(ff_session_stream_t session,
                              uint32_t width,
                              uint32_t height,
                              ff_pixel_format_t target_format,
                              const ff_stream_desc_t* desc)
{
    if (!session || !session->session || !desc ||
        width == 0 || height == 0 || width > 16384u || height > 16384u) {
        return setError(FF_ERR_INVALID_ARG, "ff_stream_prepare: invalid arg or dimension > 16384");
    }
    film::compute::PixelFormat pf{};
    if (!toPixelFormat(target_format, pf) || !isValidRenderTargetFormat(pf)) {
        return setError(FF_ERR_INVALID_ARG, "Unsupported or non-renderable target format");
    }
    try {
        film::session::StreamConfig sc{};
        std::string err;
        if (!translateStream(*desc, sc, err)) {
            return setError(FF_ERR_INVALID_ARG, err);
        }
        if (session->session->prepare(width, height, pf, sc)) {
            return FF_OK;
        }
        const auto& reason = session->session->lastError();
        return setError(FF_ERR_GPU_FAILURE,
                        reason.empty() ? "StreamSession::prepare failed" : ("StreamSession::prepare failed: " + reason));
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_stream_prepare");
    }
}

ff_status_t ff_stream_render(ff_session_stream_t session,
                             ff_surface_t input_surface,
                             const ff_stream_desc_t* desc,
                             ff_surface_t output_surface,
                             ff_stream_frame_result_t* out_result)
{
    if (!session || !session->session || !input_surface || !output_surface || !desc) {
        return setError(FF_ERR_INVALID_ARG, "ff_stream_render: invalid arg");
    }
    try {
        if (!session->session->isPrepared()) {
            return setError(FF_ERR_NOT_READY, "ff_stream_render: stream session is not prepared");
        }
        film::compute::TextureDesc inDesc{}, outDesc{};
        ff_status_t vst = validateRenderSurfaces(session->device, input_surface, output_surface, inDesc, outDesc);
        if (vst != FF_OK) return vst;
        if (inDesc.width  != session->session->preparedWidth()  ||
            inDesc.height != session->session->preparedHeight() ||
            outDesc.width != session->session->preparedWidth()  ||
            outDesc.height != session->session->preparedHeight() ||
            outDesc.format != session->session->preparedTargetFormat()) {
            return setError(FF_ERR_INVALID_ARG, "ff_stream_render: surface dimensions or target format do not match prepared stream");
        }

        film::session::StreamConfig sc{};
        std::string err;
        if (!translateStream(*desc, sc, err)) {
            return setError(FF_ERR_INVALID_ARG, err);
        }
        auto fr = session->session->renderFrame(input_surface->handle, sc, output_surface->handle);
        if (!fr.ok) {
            return setError(FF_ERR_GPU_FAILURE,
                            fr.error.empty() ? "StreamSession::renderFrame failed" : ("StreamSession::renderFrame failed: " + fr.error));
        }
        if (out_result) {
            out_result->frame_index        = fr.frame_index;
            out_result->ring_slot          = fr.ring_slot;
            out_result->effective_seed     = fr.effective_seed;
            out_result->gpu_ms             = fr.gpu_ms;
            out_result->smoothed_ev_offset = fr.smoothed_ev_offset;
            for (int c = 0; c < 3; ++c) out_result->ema_p50_d[c] = fr.ema_stats.p50_d[c];
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_stream_render");
    }
}

void ff_context_trim_memory(ff_context_t ctx) {
    if (!ctx) return;
    if (ctx->pack_state && ctx->pack_state->render_ctx) {
        ctx->pack_state->render_ctx->runtime().clearDevelopedCache();
        ctx->pack_state->render_ctx->runtime().transientPool().purge();
        ctx->pack_state->render_ctx->runtime().lutCache().releaseCameraSolve();
    }
    if (ctx->device) {
        if (ctx->movie_stage) ctx->movie_stage->trim();
        ctx->device->trimScratch();
    }
}

int32_t ff_pack_has_stock(ff_context_t ctx, const char* stock_id) {
    if (!ctx || !stock_id || !ctx->pack_state || !ctx->pack_state->render_ctx) return 0;
    if (std::strcmp(stock_id, "generic-c41") == 0 || std::strcmp(stock_id, "generic_c41_negative") == 0 ||
        std::strcmp(stock_id, "generic-bw") == 0  || std::strcmp(stock_id, "generic_bw_silver") == 0) {
        return 1;
    }
    return ctx->pack_state->render_ctx->pack().resolveFilmStock(stock_id).has_value() ? 1 : 0;
}

ff_status_t ff_pack_add_stock_json(ff_context_t ctx,
                                   const char* json_utf8,
                                   size_t json_len,
                                   const char* stock_id_override)
{
    return addStockJson(ctx, json_utf8, json_len, stock_id_override, false, "ff_pack_add_stock_json");
}

ff_status_t ff_pack_replace_stock_json(ff_context_t ctx,
                                       const char* json_utf8,
                                       size_t json_len,
                                       const char* stock_id_override)
{
    return addStockJson(ctx, json_utf8, json_len, stock_id_override, true, "ff_pack_replace_stock_json");
}

ff_status_t ff_pack_remove_stock(ff_context_t ctx, const char* stock_id) {
    if (!ctx || !stock_id) return setError(FF_ERR_INVALID_ARG, "ff_pack_remove_stock: null arg");
    try {
        if (stockRegistryView(ctx).removeFilmStock(stock_id)) return FF_OK;
        return setError(FF_ERR_INVALID_ARG,
                        std::string("ff_pack_remove_stock: no run-time stock is registered as '") + stock_id + "'");
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Unknown exception in ff_pack_remove_stock");
    }
}

int32_t ff_pack_stock_is_runtime(ff_context_t ctx, const char* stock_id) {
    if (!ctx || !stock_id) return 0;
    try {
        return stockRegistryView(ctx).isRuntimeFilmStock(stock_id) ? 1 : 0;
    } catch (...) {
        return 0;
    }
}

int32_t ff_pack_has_print(ff_context_t ctx, const char* print_id) {
    if (!ctx || !print_id || !ctx->pack_state || !ctx->pack_state->render_ctx) return 0;
    return ctx->pack_state->render_ctx->pack().resolveTransmissionPrint(print_id).has_value() ? 1 : 0;
}

int32_t ff_pack_has_paper(ff_context_t ctx, const char* paper_id) {
    if (!ctx || !paper_id || !ctx->pack_state || !ctx->pack_state->render_ctx) return 0;
    return ctx->pack_state->render_ctx->pack().resolveReflectionPaper(paper_id).has_value() ? 1 : 0;
}

ff_status_t ff_stream_render_external(ff_session_stream_t session,
                                      const ff_external_gpu_surface_t* input_ext,
                                      const ff_stream_desc_t* desc,
                                      const ff_external_gpu_surface_t* output_ext,
                                      ff_stream_frame_result_t* out_result)
{
    if (!session || !session->device || !input_ext || !output_ext || !desc) {
        return setError(FF_ERR_INVALID_ARG, "ff_stream_render_external: null arg");
    }
    ff_surface_t inSurf = nullptr, outSurf = nullptr;
    ff_status_t st = wrapExternalSurface(session->device, session->backend, input_ext, &inSurf);
    if (st != FF_OK) return st;
    st = wrapExternalSurface(session->device, session->backend, output_ext, &outSurf);
    if (st != FF_OK) {
        ff_surface_destroy(nullptr, inSurf);
        return st;
    }
    st = ff_stream_render(session, inSurf, desc, outSurf, out_result);
    ff_surface_destroy(nullptr, outSurf);
    ff_surface_destroy(nullptr, inSurf);
    return st;
}

ff_status_t ff_stream_get_print_tone_state(ff_session_stream_t session,
                                           ff_print_tone_state_t* out_state)
{
    if (!session || !session->session || !out_state) {
        return setError(FF_ERR_INVALID_ARG, "ff_stream_get_print_tone_state: null arg");
    }
    *out_state = toCPrintToneState(session->session->lastPrintToneState());
    return FF_OK;
}

ff_status_t ff_stream_render_metal_buffers(ff_session_stream_t session,
                                           const ff_ofx_metal_buffer_io_t* io,
                                           const ff_stream_desc_t* desc,
                                           ff_stream_frame_result_t* out_result)
{
    if (!session || !session->session || !io || !io->src_mtl_buffer || !io->dst_mtl_buffer || !desc) {
        return setError(FF_ERR_INVALID_ARG, "ff_stream_render_metal_buffers: invalid arg");
    }
    try {
        if (!session->session->isPrepared()) {
            return setError(FF_ERR_NOT_READY, "ff_stream_render_metal_buffers: stream session not prepared");
        }
        film::session::StreamConfig sc{};
        std::string err;
        if (!translateStream(*desc, sc, err)) {
            return setError(FF_ERR_INVALID_ARG, err);
        }
        auto fr = session->session->renderMetalBuffers(
            io->external_mtl_queue,
            io->src_mtl_buffer, io->src_row_stride_bytes,
            io->dst_mtl_buffer, io->dst_row_stride_bytes,
            io->flip_y != 0,
            io->input_transfer_mode, io->input_mat3x3,
            io->output_transfer_mode, io->output_mat3x3,
            io->wait_for_completion != 0,
            sc);
        if (!fr.ok) {
            return setError(FF_ERR_GPU_FAILURE,
                            fr.error.empty() ? "StreamSession::renderMetalBuffers failed"
                                             : ("StreamSession::renderMetalBuffers failed: " + fr.error));
        }
        if (out_result) {
            out_result->frame_index        = fr.frame_index;
            out_result->ring_slot          = fr.ring_slot;
            out_result->effective_seed     = fr.effective_seed;
            out_result->gpu_ms             = fr.gpu_ms;
            out_result->smoothed_ev_offset = fr.smoothed_ev_offset;
            for (int c = 0; c < 3; ++c) out_result->ema_p50_d[c] = fr.ema_stats.p50_d[c];
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_stream_render_metal_buffers");
    }
}

ff_status_t ff_stream_read_metal_scene(ff_session_stream_t session,
                                       const ff_ofx_metal_buffer_io_t* io,
                                       const ff_stream_desc_t* desc,
                                       uint32_t max_edge,
                                       float* out_rgba,
                                       uint32_t capacity_px,
                                       uint32_t* out_width,
                                       uint32_t* out_height)
{
    if (!session || !session->session || !io || !io->src_mtl_buffer || !desc || !out_rgba || !out_width || !out_height || max_edge == 0u) {
        return setError(FF_ERR_INVALID_ARG, "ff_stream_read_metal_scene: invalid arg");
    }
    try {
        if (!session->session->isPrepared()) {
            return setError(FF_ERR_NOT_READY, "ff_stream_read_metal_scene: stream session not prepared");
        }
        film::session::StreamConfig sc{};
        std::string err;
        if (!translateStream(*desc, sc, err)) return setError(FF_ERR_INVALID_ARG, err);
        uint32_t w = 0, h = 0;
        const auto scene = session->session->readMetalScene(
            io->external_mtl_queue, io->src_mtl_buffer, io->src_row_stride_bytes, io->flip_y != 0,
            io->input_transfer_mode, io->input_mat3x3, sc.ofx_io_flags, max_edge, w, h);
        if (scene.empty()) return setError(FF_ERR_GPU_FAILURE, "ff_stream_read_metal_scene: the GPU did not return the scene");
        if (static_cast<uint64_t>(w) * h > capacity_px) {
            return setError(FF_ERR_INVALID_ARG, "ff_stream_read_metal_scene: out_rgba is too small");
        }
        std::memcpy(out_rgba, scene.data(), scene.size() * sizeof(float));
        *out_width = w;
        *out_height = h;
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_stream_read_metal_scene");
    }
}

ff_status_t ff_stream_encode_metal_command_buffer(ff_session_stream_t session,
                                                  void* external_mtl_cmd_buf,
                                                  const ff_external_gpu_surface_t* input_ext,
                                                  const ff_stream_desc_t* desc,
                                                  const ff_external_gpu_surface_t* output_ext,
                                                  ff_stream_frame_result_t* out_result)
{
    if (!session || !session->session || !session->device || !external_mtl_cmd_buf || !input_ext || !output_ext || !desc) {
        return setError(FF_ERR_INVALID_ARG, "ff_stream_encode_metal_command_buffer: null arg");
    }
    try {
        if (!session->session->isPrepared()) {
            return setError(FF_ERR_NOT_READY, "ff_stream_encode_metal_command_buffer: stream session not prepared");
        }
        ff_surface_t inSurf = nullptr, outSurf = nullptr;
        ff_status_t st = wrapExternalSurface(session->device, session->backend, input_ext, &inSurf);
        if (st != FF_OK) return st;
        st = wrapExternalSurface(session->device, session->backend, output_ext, &outSurf);
        if (st != FF_OK) {
            ff_surface_destroy(nullptr, inSurf);
            return st;
        }
        film::session::StreamConfig sc{};
        std::string err;
        if (!translateStream(*desc, sc, err)) {
            ff_surface_destroy(nullptr, outSurf);
            ff_surface_destroy(nullptr, inSurf);
            return setError(FF_ERR_INVALID_ARG, err);
        }
        auto fr = session->session->encodeMetalCommandBuffer(
            external_mtl_cmd_buf, inSurf->handle, nullptr, sc, outSurf->handle);
        ff_surface_destroy(nullptr, outSurf);
        ff_surface_destroy(nullptr, inSurf);
        if (!fr.ok) {
            return setError(FF_ERR_GPU_FAILURE,
                            fr.error.empty() ? "StreamSession::encodeMetalCommandBuffer failed"
                                             : ("StreamSession::encodeMetalCommandBuffer failed: " + fr.error));
        }
        if (out_result) {
            out_result->frame_index        = fr.frame_index;
            out_result->ring_slot          = fr.ring_slot;
            out_result->effective_seed     = fr.effective_seed;
            out_result->gpu_ms             = fr.gpu_ms;
            out_result->smoothed_ev_offset = fr.smoothed_ev_offset;
            for (int c = 0; c < 3; ++c) out_result->ema_p50_d[c] = fr.ema_stats.p50_d[c];
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_stream_encode_metal_command_buffer");
    }
}

ff_status_t ff_stream_encode_metal_ycbcr_command_buffer(ff_session_stream_t session,
                                                        void* external_mtl_cmd_buf,
                                                        const ff_ycbcr_input_desc_t* ycbcr_in,
                                                        const ff_stream_desc_t* desc,
                                                        const ff_external_gpu_surface_t* output_ext,
                                                        ff_stream_frame_result_t* out_result)
{
    if (!session || !session->session || !session->device || !external_mtl_cmd_buf || !ycbcr_in || !output_ext || !desc) {
        return setError(FF_ERR_INVALID_ARG, "ff_stream_encode_metal_ycbcr_command_buffer: null arg");
    }
    try {
        if (!session->session->isPrepared()) {
            return setError(FF_ERR_NOT_READY, "ff_stream_encode_metal_ycbcr_command_buffer: stream session not prepared");
        }
        if (!allFinite({ycbcr_in->scene_scale, ycbcr_in->chroma_offset_x, ycbcr_in->chroma_offset_y, ycbcr_in->input_gain,
                        ycbcr_in->mat_to_rec2020[0], ycbcr_in->mat_to_rec2020[1], ycbcr_in->mat_to_rec2020[2],
                        ycbcr_in->mat_to_rec2020[3], ycbcr_in->mat_to_rec2020[4], ycbcr_in->mat_to_rec2020[5],
                        ycbcr_in->mat_to_rec2020[6], ycbcr_in->mat_to_rec2020[7], ycbcr_in->mat_to_rec2020[8]})) {
            return setError(FF_ERR_INVALID_ARG, "ff_stream_encode_metal_ycbcr_command_buffer: non-finite YCbCr param");
        }
        ff_surface_t lumaSurf = nullptr, chromaSurf = nullptr, outSurf = nullptr;
        ff_status_t st = wrapExternalSurface(session->device, session->backend, &ycbcr_in->luma, &lumaSurf);
        if (st != FF_OK) return st;
        st = wrapExternalSurface(session->device, session->backend, &ycbcr_in->chroma, &chromaSurf);
        if (st != FF_OK) {
            ff_surface_destroy(nullptr, lumaSurf);
            return st;
        }
        st = wrapExternalSurface(session->device, session->backend, output_ext, &outSurf);
        if (st != FF_OK) {
            ff_surface_destroy(nullptr, chromaSurf);
            ff_surface_destroy(nullptr, lumaSurf);
            return st;
        }
        film::session::StreamConfig sc{};
        std::string err;
        if (!translateStream(*desc, sc, err)) {
            ff_surface_destroy(nullptr, outSurf);
            ff_surface_destroy(nullptr, chromaSurf);
            ff_surface_destroy(nullptr, lumaSurf);
            return setError(FF_ERR_INVALID_ARG, err);
        }
        film::session::StreamYCbCrInput yIn{};
        yIn.luma_tex        = lumaSurf->handle;
        yIn.chroma_tex      = chromaSurf->handle;
        yIn.mode            = ycbcr_in->mode;
        yIn.source_a        = ycbcr_in->source_a;
        yIn.scene_scale     = ycbcr_in->scene_scale;
        yIn.chroma_offset_x = ycbcr_in->chroma_offset_x;
        yIn.chroma_offset_y = ycbcr_in->chroma_offset_y;
        yIn.input_gain      = ycbcr_in->input_gain;
        for (int i = 0; i < 9; ++i) yIn.mat_to_rec2020[i] = ycbcr_in->mat_to_rec2020[i];

        auto fr = session->session->encodeMetalCommandBuffer(
            external_mtl_cmd_buf, {}, &yIn, sc, outSurf->handle);
        ff_surface_destroy(nullptr, outSurf);
        ff_surface_destroy(nullptr, chromaSurf);
        ff_surface_destroy(nullptr, lumaSurf);
        if (!fr.ok) {
            return setError(FF_ERR_GPU_FAILURE,
                            fr.error.empty() ? "StreamSession::encodeMetalCommandBuffer(YCbCr) failed"
                                             : ("StreamSession::encodeMetalCommandBuffer(YCbCr) failed: " + fr.error));
        }
        if (out_result) {
            out_result->frame_index        = fr.frame_index;
            out_result->ring_slot          = fr.ring_slot;
            out_result->effective_seed     = fr.effective_seed;
            out_result->gpu_ms             = fr.gpu_ms;
            out_result->smoothed_ev_offset = fr.smoothed_ev_offset;
            for (int c = 0; c < 3; ++c) out_result->ema_p50_d[c] = fr.ema_stats.p50_d[c];
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_stream_encode_metal_ycbcr_command_buffer");
    }
}

ff_status_t ff_scanner_unmix_point(ff_context_t ctx,
                                   const char* stock_id,
                                   const float response_3x81[243],
                                   const float raw_net_d[3],
                                   float out_analytical_d[3])
{
    if (!ctx || !ctx->pack_state || !ctx->pack_state->render_ctx || !stock_id || !response_3x81 || !raw_net_d || !out_analytical_d) {
        return setError(FF_ERR_INVALID_ARG, "ff_scanner_unmix_point: invalid arg");
    }
    try {
        std::shared_ptr<film::core::FilmMaterial> mat;
        if (std::strcmp(stock_id, "generic-c41") == 0 || std::strcmp(stock_id, "generic_c41_negative") == 0) {
            static const auto kGenericC41 = film::scanner::buildGenericFilmMaterial(
                film::scanner::GenericFilmFamily::MaskedColorNegative);
            mat = kGenericC41;
        } else if (std::strcmp(stock_id, "generic-bw") == 0 || std::strcmp(stock_id, "generic_bw_silver") == 0) {
            static const auto kGenericBW = film::scanner::buildGenericFilmMaterial(
                film::scanner::GenericFilmFamily::MonochromeSilver);
            mat = kGenericBW;
        } else {
            auto stockOpt = ctx->pack_state->render_ctx->pack().resolveFilmStock(stock_id);
            if (!stockOpt || !stockOpt->material) {
                return setError(FF_ERR_NOT_READY, "ff_scanner_unmix_point: stock not found");
            }
            mat = stockOpt->material;
        }
        std::array<film::core::Spectrum81, 3> resp{};
        for (int c = 0; c < 3; ++c) {
            for (size_t i = 0; i < film::core::kSpectralBands; ++i) {
                float v = response_3x81[c * 81 + i];
                if (!std::isfinite(v)) return setError(FF_ERR_INVALID_ARG, "ff_scanner_unmix_point: non-finite response");
                resp[c][i] = v;
            }
        }
        if (!std::isfinite(raw_net_d[0]) || !std::isfinite(raw_net_d[1]) || !std::isfinite(raw_net_d[2])) {
            return setError(FF_ERR_INVALID_ARG, "ff_scanner_unmix_point: non-finite density");
        }
        auto res = film::scanner::FilmScanner::unmixSignedNetDensity(
            *mat, resp, {raw_net_d[0], raw_net_d[1], raw_net_d[2]});
        out_analytical_d[0] = res[0];
        out_analytical_d[1] = res[1];
        out_analytical_d[2] = res[2];
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_scanner_unmix_point");
    }
}

ff_status_t ff_scanner_unmix_points(ff_context_t ctx,
                                    const char* stock_id,
                                    const float response_3x81[243],
                                    const float* raw_net_d_xyz,
                                    float* out_analytical_d_xyz,
                                    uint32_t count)
{
    if (!ctx || !ctx->pack_state || !ctx->pack_state->render_ctx || !stock_id || !response_3x81 ||
        (count > 0u && (!raw_net_d_xyz || !out_analytical_d_xyz))) {
        return setError(FF_ERR_INVALID_ARG, "ff_scanner_unmix_points: invalid arg");
    }
    if (count == 0u) return FF_OK;
    try {
        std::shared_ptr<film::core::FilmMaterial> mat;
        if (std::strcmp(stock_id, "generic-c41") == 0 || std::strcmp(stock_id, "generic_c41_negative") == 0) {
            static const auto kGenericC41 = film::scanner::buildGenericFilmMaterial(
                film::scanner::GenericFilmFamily::MaskedColorNegative);
            mat = kGenericC41;
        } else if (std::strcmp(stock_id, "generic-bw") == 0 || std::strcmp(stock_id, "generic_bw_silver") == 0) {
            static const auto kGenericBW = film::scanner::buildGenericFilmMaterial(
                film::scanner::GenericFilmFamily::MonochromeSilver);
            mat = kGenericBW;
        } else {
            auto stockOpt = ctx->pack_state->render_ctx->pack().resolveFilmStock(stock_id);
            if (!stockOpt || !stockOpt->material) {
                return setError(FF_ERR_NOT_READY, "ff_scanner_unmix_points: stock not found");
            }
            mat = stockOpt->material;
        }
        std::array<film::core::Spectrum81, 3> resp{};
        for (int c = 0; c < 3; ++c) {
            for (size_t i = 0; i < film::core::kSpectralBands; ++i) {
                float v = response_3x81[c * 81 + i];
                if (!std::isfinite(v)) return setError(FF_ERR_INVALID_ARG, "ff_scanner_unmix_points: non-finite response");
                resp[c][i] = v;
            }
        }
        film::scanner::FilmScanner::unmixSignedNetDensities(*mat, resp, raw_net_d_xyz, out_analytical_d_xyz, count);
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_scanner_unmix_points");
    }
}

ff_status_t ff_session_live_scan_create(ff_context_t ctx, ff_session_live_scan_t* out_session) {
    if (!ctx || !out_session) {
        return setError(FF_ERR_INVALID_ARG, "ff_session_live_scan_create: null ctx or out_session");
    }
    *out_session = nullptr;
    if (!ctx->pack_state || !ctx->pack_state->render_ctx) {
        return setError(FF_ERR_NOT_READY, "ff_session_live_scan_create: mount an AssetPack first");
    }
    try {
        auto s = std::make_unique<ff_session_live_scan_s>();
        s->backend    = ctx->backend;
        s->device     = ctx->device;
        s->pack_state = ctx->pack_state;
        s->session    = std::make_unique<film::session::LiveScanSession>(*s->pack_state->render_ctx);
        *out_session = s.release();
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_session_live_scan_create");
    }
}

void ff_session_live_scan_destroy(ff_session_live_scan_t session) {
    delete session;
}

void ff_session_live_scan_reset_tone(ff_session_live_scan_t session) {
    if (!session || !session->session) return;
    session->session->resetToneState();
}

ff_status_t ff_live_scan_prepare(ff_session_live_scan_t session,
                                 uint32_t width,
                                 uint32_t height,
                                 ff_pixel_format_t input_format,
                                 ff_pixel_format_t output_format,
                                 const ff_graph_desc_t* graph)
{
    if (!session || !session->session || !graph ||
        width == 0 || height == 0 || width > 16384u || height > 16384u) {
        return setError(FF_ERR_INVALID_ARG, "ff_live_scan_prepare: invalid arg or dimension > 16384");
    }
    film::compute::PixelFormat inPf{}, outPf{};
    if (!toPixelFormat(input_format, inPf) || !toPixelFormat(output_format, outPf) ||
        !isValidRenderTargetFormat(outPf)) {
        return setError(FF_ERR_INVALID_ARG, "ff_live_scan_prepare: unsupported input or output pixel format");
    }
    try {
        film::session::UnifiedGraphConfig cfg{};
        std::string err;
        if (!translateGraph(*graph, cfg, err)) {
            return setError(FF_ERR_INVALID_ARG, err);
        }
        if (cfg.producer != film::session::ProducerKind::Scan) {
            return setError(FF_ERR_INVALID_ARG, "ff_live_scan_prepare requires producer == FF_PRODUCER_SCAN");
        }
        if (session->session->prepare(width, height, inPf, outPf, cfg)) {
            return FF_OK;
        }
        const auto& reason = session->session->lastError();
        return setError(FF_ERR_GPU_FAILURE,
                        reason.empty() ? "LiveScanSession::prepare failed"
                                       : ("LiveScanSession::prepare failed: " + reason));
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_live_scan_prepare");
    }
}

ff_status_t ff_live_scan_render_host(ff_session_live_scan_t session,
                                     const ff_host_buffer_view_t* src,
                                     const ff_graph_desc_t* graph,
                                     float ema_alpha,
                                     ff_host_buffer_view_t* dst,
                                     ff_live_scan_result_t* out_result)
{
    if (!session || !session->session || !src || !src->data || !dst || !dst->data || !graph ||
        !std::isfinite(ema_alpha)) {
        return setError(FF_ERR_INVALID_ARG, "ff_live_scan_render_host: invalid arg");
    }
    try {
        if (!session->session->isPrepared()) {
            return setError(FF_ERR_NOT_READY, "ff_live_scan_render_host: session is not prepared");
        }
        film::compute::PixelFormat inPf{}, outPf{};
        if (!toPixelFormat(src->pixel_format, inPf) || !toPixelFormat(dst->pixel_format, outPf)) {
            return setError(FF_ERR_INVALID_ARG, "ff_live_scan_render_host: unsupported pixel format");
        }
        const uint32_t w = session->session->preparedWidth();
        const uint32_t h = session->session->preparedHeight();
        if (src->width != w || src->height != h || dst->width != w || dst->height != h ||
            inPf != session->session->preparedInputFormat() ||
            outPf != session->session->preparedOutputFormat()) {
            return setError(FF_ERR_INVALID_ARG, "ff_live_scan_render_host: buffer dimensions or formats do not match prepared session");
        }

        const uint64_t inBpp    = film::compute::bytesPerPixel(inPf);
        const uint64_t inMinRow = static_cast<uint64_t>(w) * inBpp;
        const uint64_t inBpr    = src->row_stride_bytes ? static_cast<uint64_t>(src->row_stride_bytes) : inMinRow;
        if (inBpr < inMinRow || inBpr > 16384ull * inBpp || (inBpr % inBpp) != 0) {
            return setError(FF_ERR_INVALID_ARG, "ff_live_scan_render_host: invalid src row_stride_bytes");
        }
        const uint64_t outBpp    = film::compute::bytesPerPixel(outPf);
        const uint64_t outMinRow = static_cast<uint64_t>(w) * outBpp;
        const uint64_t outBpr    = dst->row_stride_bytes ? static_cast<uint64_t>(dst->row_stride_bytes) : outMinRow;
        if (outBpr < outMinRow || outBpr > 16384ull * outBpp || (outBpr % outBpp) != 0) {
            return setError(FF_ERR_INVALID_ARG, "ff_live_scan_render_host: invalid dst row_stride_bytes");
        }
        const uint64_t inTotal  = inBpr * static_cast<uint64_t>(h);
        const uint64_t outTotal = outBpr * static_cast<uint64_t>(h);
        if (inTotal > (2ull * 1024 * 1024 * 1024) || outTotal > (2ull * 1024 * 1024 * 1024)) {
            return setError(FF_ERR_INVALID_ARG, "ff_live_scan_render_host: buffer exceeds 2 GB limit");
        }

        film::session::UnifiedGraphConfig cfg{};
        std::string err;
        if (!translateGraph(*graph, cfg, err)) {
            return setError(FF_ERR_INVALID_ARG, err);
        }
        if (cfg.producer != film::session::ProducerKind::Scan) {
            return setError(FF_ERR_INVALID_ARG, "ff_live_scan_render_host requires producer == FF_PRODUCER_SCAN");
        }

        auto fr = session->session->renderHostFrame(
            std::span<const uint8_t>(static_cast<const uint8_t*>(src->data), static_cast<size_t>(inTotal)),
            static_cast<uint32_t>(inBpr),
            cfg,
            ema_alpha,
            std::span<uint8_t>(static_cast<uint8_t*>(dst->data), static_cast<size_t>(outTotal)),
            static_cast<uint32_t>(outBpr));
        if (!fr.ok) {
            return setError(FF_ERR_GPU_FAILURE,
                            fr.error.empty() ? "LiveScanSession::renderHostFrame failed"
                                             : ("LiveScanSession::renderHostFrame failed: " + fr.error));
        }
        if (out_result) {
            out_result->frame_index        = fr.frame_index;
            out_result->gpu_ms             = fr.gpu_ms;
            out_result->solved_exposure_ev = fr.solved_exposure_ev;
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_live_scan_render_host");
    }
}

ff_status_t ff_live_scan_get_print_tone_state(ff_session_live_scan_t session,
                                              ff_print_tone_state_t* out_state)
{
    if (!session || !session->session || !out_state) {
        return setError(FF_ERR_INVALID_ARG, "ff_live_scan_get_print_tone_state: null arg");
    }
    *out_state = toCPrintToneState(session->session->lastPrintToneState());
    return FF_OK;
}

ff_status_t ff_hdr_compute_histogram(ff_context_t ctx,
                                     ff_surface_t linear_surface,
                                     ff_display_gamut_t gamut,
                                     float target_headroom_stops,
                                     float display_headroom_stops,
                                     int32_t is_hdr,
                                     uint32_t max_sample_edge,
                                     ff_hdr_histogram_t* out_histogram)
{
    if (!ctx || !ctx->pack_state || !ctx->pack_state->render_ctx || !linear_surface || !out_histogram) {
        return setError(FF_ERR_INVALID_ARG, "ff_hdr_compute_histogram: null arg or unmounted context");
    }
    if (!std::isfinite(target_headroom_stops) || !std::isfinite(display_headroom_stops)) {
        return setError(FF_ERR_INVALID_ARG, "ff_hdr_compute_histogram: non-finite headroom");
    }
    film::graph::DisplayGamut g{};
    if (!toGamut(gamut, g)) {
        return setError(FF_ERR_INVALID_ARG, "ff_hdr_compute_histogram: invalid gamut");
    }
    try {
        auto res = ctx->pack_state->render_ctx->runtime().computeHdrHistogram(
            linear_surface->handle, g, target_headroom_stops, display_headroom_stops,
            is_hdr != 0, max_sample_edge ? max_sample_edge : 512u);
        if (!res.ok) {
            return setError(FF_ERR_GPU_FAILURE, "ff_hdr_compute_histogram: GPU dispatch failed");
        }
        std::memset(out_histogram, 0, sizeof(*out_histogram));
        std::memcpy(out_histogram->red,       res.red.data(),       sizeof(out_histogram->red));
        std::memcpy(out_histogram->green,     res.green.data(),     sizeof(out_histogram->green));
        std::memcpy(out_histogram->blue,      res.blue.data(),      sizeof(out_histogram->blue));
        std::memcpy(out_histogram->luma,      res.luma.data(),      sizeof(out_histogram->luma));
        std::memcpy(out_histogram->chroma_cb, res.chroma_cb.data(), sizeof(out_histogram->chroma_cb));
        std::memcpy(out_histogram->chroma_cr, res.chroma_cr.data(), sizeof(out_histogram->chroma_cr));
        std::memcpy(out_histogram->oklab_l,   res.oklab_l.data(),   sizeof(out_histogram->oklab_l));
        std::memcpy(out_histogram->oklab_a,   res.oklab_a.data(),   sizeof(out_histogram->oklab_a));
        std::memcpy(out_histogram->oklab_b,   res.oklab_b.data(),   sizeof(out_histogram->oklab_b));
        out_histogram->valid_pixel_count = res.valid_pixel_count;
        for (int c = 0; c < 3; ++c) {
            out_histogram->shadow_clip_rgb[c]     = res.shadow_clip_rgb[c];
            out_histogram->sdr_clip_rgb[c]        = res.sdr_clip_rgb[c];
            out_histogram->hdr_target_clip_rgb[c] = res.hdr_target_clip_rgb[c];
            out_histogram->display_clip_rgb[c]    = res.display_clip_rgb[c];
        }
        out_histogram->hdr_pixel_count = res.hdr_pixel_count;
        out_histogram->max_peak_linear = res.max_peak_linear;
        out_histogram->gpu_ms          = res.gpu_ms;
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_hdr_compute_histogram");
    }
}

ff_status_t ff_hdr_composite_preview(ff_context_t ctx,
                                     ff_surface_t hdr_linear_surface,
                                     ff_surface_t sdr_linear_surface,
                                     const ff_hdr_composite_desc_t* desc,
                                     ff_surface_t out_rgba16f_surface,
                                     double* out_gpu_ms)
{
    if (!ctx || !ctx->pack_state || !ctx->pack_state->render_ctx ||
        !hdr_linear_surface || !sdr_linear_surface || !desc || !out_rgba16f_surface) {
        return setError(FF_ERR_INVALID_ARG, "ff_hdr_composite_preview: null arg or unmounted context");
    }
    if (!allFinite({desc->target_headroom_stops, desc->display_headroom_stops,
                    desc->sdr_trim_ev, desc->sdr_rolloff})) {
        return setError(FF_ERR_INVALID_ARG, "ff_hdr_composite_preview: non-finite float");
    }
    try {
        film::graph::HdrPreviewCompositeControls ctrl{};
        ctrl.overlay_flags          = desc->overlay_flags;
        ctrl.preview_sdr            = (desc->preview_sdr != 0);
        ctrl.encode_srgb            = (desc->encode_srgb != 0);
        ctrl.is_hdr_mode            = (desc->is_hdr_mode != 0);
        ctrl.target_headroom_stops  = desc->target_headroom_stops;
        ctrl.display_headroom_stops = desc->display_headroom_stops;
        ctrl.sdr_trim_ev            = desc->sdr_trim_ev;
        ctrl.sdr_rolloff            = desc->sdr_rolloff;
        if (!ctx->pack_state->render_ctx->runtime().compositeHdrPreview(
                hdr_linear_surface->handle, sdr_linear_surface->handle,
                ctrl, out_rgba16f_surface->handle, out_gpu_ms)) {
            return setError(FF_ERR_GPU_FAILURE, "ff_hdr_composite_preview: GPU dispatch failed");
        }
        return FF_OK;
    } catch (const std::exception& e) {
        return setError(FF_ERR_INTERNAL, e.what());
    } catch (...) {
        return setError(FF_ERR_INTERNAL, "Exception in ff_hdr_composite_preview");
    }
}

} // extern "C"
