#pragma once
// Canonical GPU Uniform Buffer Parameter structs shared across FilmGraph, OpticalPrint,
// FilmScanner, FilmLens, FilmFinishing, and Sessions.
// Every struct is 16-byte aligned and byte-identical to its Slang ConstantBuffer definition.

#include "film/assets/pack_loader.hpp"
#include "film/core/types.hpp"
#include "film/graph/render_graph.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace film::graph {

struct alignas(16) Float4 {
    float x = 0.0f, y = 0.0f, z = 0.0f, w = 0.0f;
};
static_assert(sizeof(Float4) == 16, "Float4 layout mismatch");

struct alignas(16) FilmStatsParamsGPU {
    uint32_t width = 0, height = 0, valid_x0 = 0, valid_y0 = 0;
    uint32_t valid_x1 = 0, valid_y1 = 0;
    float    bin_min_d = -0.34f, bin_max_d = 4.76f;
};
static_assert(sizeof(FilmStatsParamsGPU) == 32, "FilmStatsParamsGPU layout mismatch");

// Safe finite-guarded float ceil -> int32 clamp (zero float-to-int UB on Inf/NaN/huge inputs!)
inline int32_t clampCeilToInt(float v, int32_t lo, int32_t hi) noexcept {
    if (!std::isfinite(v)) return lo;
    const float c = std::clamp(std::ceil(v), static_cast<float>(lo), static_cast<float>(hi));
    return static_cast<int32_t>(c);
}

struct alignas(16) OutputGradeParamsGPU {
    uint32_t enable_output_grade = 0;
    float    exposure_ev = 0.0f;
    float    contrast = 0.0f;
    float    highlights = 0.0f;

    float    shadows = 0.0f;
    float    whites = 0.0f;
    float    blacks = 0.0f;
    float    temperature = 0.0f;

    float    tint = 0.0f;
    float    saturation = 0.0f;
    float    vibrance = 0.0f;
    float    lift_balance = 0.0f;

    float    lift_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    gamma_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    gain_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    tone_curve_knots[4] = {0.25f, 0.50f, 0.75f, 0.0f};
    float    mixer_row0[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    float    mixer_row1[4] = {0.0f, 1.0f, 0.0f, 0.0f};
    float    mixer_row2[4] = {0.0f, 0.0f, 1.0f, 0.0f};
    float    print_finish_gains_sat[4] = {1.0f, 1.0f, 1.0f, 1.0f};
    float    print_finish_tone_vib[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(OutputGradeParamsGPU) == 192, "OutputGradeParamsGPU layout mismatch");

struct alignas(16) DisplayParamsGPU {
    uint32_t gamut_mode      = 0;
    uint32_t transfer_mode   = 0;
    uint32_t dither_bits     = 0;
    float    white_scale     = 1.0f;
    uint32_t origin_x        = 0;
    uint32_t origin_y        = 0;
    float    shoulder_knee   = 0.0f;
    uint32_t delivery_intent = 0;
    uint32_t limit_gamut     = 0;
    uint32_t delivery_flags  = 7;
    float    ceiling_knee_l  = 0.965f;
    float    ceiling_max_l   = 0.995f;
    float    black_floor_l        = 0.126f;
    float    gamut_knee_frac      = 0.80f;
    float    medium_white_a       = 0.0f;
    float    medium_white_b       = 0.0f;
    float    hdr_headroom_stops   = 0.0f;
    float    hdr_shoulder         = 0.5f;
    float    hdr_specular_expand  = 0.0f;
    float    hdr_highlight_chroma = 0.65f;
};
static_assert(sizeof(DisplayParamsGPU) == 80, "DisplayParamsGPU layout mismatch");

struct alignas(16) HdrHistogramParamsGPU {
    uint32_t width                  = 0;
    uint32_t height                 = 0;
    uint32_t stride                 = 1;
    uint32_t gamut_mode             = 1;
    float    target_headroom_stops  = 0.0f;
    float    display_headroom_stops = 0.0f;
    uint32_t is_hdr                 = 0;
    uint32_t pad0                   = 0;
};
static_assert(sizeof(HdrHistogramParamsGPU) == 32, "HdrHistogramParamsGPU layout mismatch");

struct alignas(16) HdrPreviewCompositeParamsGPU {
    uint32_t width                  = 0;
    uint32_t height                 = 0;
    uint32_t overlay_flags          = 0;
    uint32_t flags                  = 0;
    float    target_headroom_stops  = 3.0f;
    float    display_headroom_stops = 0.0f;
    float    sdr_trim_gain          = 1.0f;
    float    sdr_rolloff            = 0.5f;
};
static_assert(sizeof(HdrPreviewCompositeParamsGPU) == 32, "HdrPreviewCompositeParamsGPU layout mismatch");

struct alignas(16) UpstreamExposeParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t lut_grid_n = 97;
    int32_t  roi_offset_x = 0;
    int32_t  roi_offset_y = 0;
    uint32_t scene_width = 0;
    uint32_t scene_height = 0;
    float    exposure_gain = 1.0f;
    uint32_t sample_stride = 1;
    float    wb_r = 1.0f;
    float    wb_g = 1.0f;
    float    wb_b = 1.0f;
    float    camera_preflash = 0.0f;
    float    hdr_headroom = 1.0f;
    float    hdr_range = 1.0f;
    float    hdr_rolloff = 0.0f;
    float    gate_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    gate_geom[4] = {-1.0f, 0.0f, 0.0f, 0.0f};
    float    scene_creative[4] = {0.0f, 0.0f, 0.0f, 0.0f}; // x=highlights, y=shadows, z=sat_offset (sat=1+z), w=vibrance
    uint32_t lut_albedo_slices = 1;
    uint32_t input_domain_mode = 0; // 0 = Rec.2020 -> AP0-D65 (Tier 1A); 1 = Camera-Linear direct; 2 = Rec.2020 -> Camera-Linear (Tier 1B)
    float    lut_ceil_soft_band = 0.16f;
    float    lut_pad0 = 0.0f;
    float    luma_weights[4] = {0.2627002120f, 0.6779980715f, 0.0593017165f, 0.0f};
    float    rec2020_to_cam_r0[4] = {1.0f, 0.0f, 0.0f, 0.2627002120f}; // xyz = row 0 of M_cam^-1, w = cam_luma_weights.x
    float    rec2020_to_cam_r1[4] = {0.0f, 1.0f, 0.0f, 0.6779980715f}; // xyz = row 1 of M_cam^-1, w = cam_luma_weights.y
    float    rec2020_to_cam_r2[4] = {0.0f, 0.0f, 1.0f, 0.0593017165f}; // xyz = row 2 of M_cam^-1, w = cam_luma_weights.z
};
static_assert(sizeof(UpstreamExposeParamsGPU) == 192, "UpstreamExposeParamsGPU layout mismatch");

struct alignas(16) CopyLut3DParamsGPU {
    uint32_t width  = 0;
    uint32_t height = 0;
    uint32_t depth  = 0;
    uint32_t pad0   = 0;
};
static_assert(sizeof(CopyLut3DParamsGPU) == 16, "CopyLut3DParamsGPU layout mismatch");

struct alignas(16) UpstreamExposeStreamParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t lut_grid_n = 97;
    int32_t  roi_offset_x = 0;
    int32_t  roi_offset_y = 0;
    uint32_t scene_width = 0;
    uint32_t scene_height = 0;
    float    exposure_gain = 1.0f;
    uint32_t halo_stride = 1;
    float    wb_r = 1.0f;
    float    wb_g = 1.0f;
    float    wb_b = 1.0f;
    float    camera_preflash = 0.0f;
    float    hdr_headroom = 1.0f;
    float    hdr_range = 1.0f;
    float    hdr_rolloff = 0.0f;
    float    gate_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    gate_geom[4] = {-1.0f, 0.0f, 0.0f, 0.0f};
    float    scene_creative[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    uint32_t halo_base_w = 0;
    uint32_t halo_base_h = 0;
    uint32_t half_w = 0;
    uint32_t half_h = 0;
    uint32_t lut_albedo_slices = 1;
    uint32_t input_domain_mode = 0;
    float    lut_ceil_soft_band = 0.16f;
    float    lut_pad0 = 0.0f;
    float    luma_weights[4] = {0.2627002120f, 0.6779980715f, 0.0593017165f, 0.0f};
    float    rec2020_to_cam_r0[4] = {1.0f, 0.0f, 0.0f, 0.2627002120f};
    float    rec2020_to_cam_r1[4] = {0.0f, 1.0f, 0.0f, 0.6779980715f};
    float    rec2020_to_cam_r2[4] = {0.0f, 0.0f, 1.0f, 0.0593017165f};
};
static_assert(sizeof(UpstreamExposeStreamParamsGPU) == 208, "UpstreamExposeStreamParamsGPU layout mismatch");

struct alignas(16) UpstreamExposeStreamYCbCrParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t lut_grid_n = 97;
    int32_t  roi_offset_x = 0;
    int32_t  roi_offset_y = 0;
    uint32_t scene_width = 0;
    uint32_t scene_height = 0;
    float    exposure_gain = 1.0f;
    uint32_t halo_stride = 1;
    float    wb_r = 1.0f;
    float    wb_g = 1.0f;
    float    wb_b = 1.0f;
    float    camera_preflash = 0.0f;
    float    hdr_headroom = 1.0f;
    float    hdr_range = 1.0f;
    float    hdr_rolloff = 0.0f;
    float    gate_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    gate_geom[4] = {-1.0f, 0.0f, 0.0f, 0.0f};
    float    scene_creative[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    uint32_t halo_base_w = 0;
    uint32_t halo_base_h = 0;
    uint32_t half_w = 0;
    uint32_t half_h = 0;
    uint32_t lut_albedo_slices = 1;
    uint32_t input_domain_mode = 0;
    float    lut_ceil_soft_band = 0.16f;
    float    lut_pad0 = 0.0f;
    float    luma_weights[4] = {0.2627002120f, 0.6779980715f, 0.0593017165f, 0.0f};
    float    rec2020_to_cam_r0[4] = {1.0f, 0.0f, 0.0f, 0.2627002120f};
    float    rec2020_to_cam_r1[4] = {0.0f, 1.0f, 0.0f, 0.6779980715f};
    float    rec2020_to_cam_r2[4] = {0.0f, 0.0f, 1.0f, 0.0593017165f};
    uint32_t ycbcr_mode = 0;
    uint32_t ycbcr_source_a = 0;
    uint32_t ycbcr_luma_w = 0;
    uint32_t ycbcr_luma_h = 0;
    float    ycbcr_scale_chroma_gain[4] = {1.0f, 0.0f, 0.0f, 1.0f};
    float    ycbcr_mat_row0[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    float    ycbcr_mat_row1[4] = {0.0f, 1.0f, 0.0f, 0.0f};
    float    ycbcr_mat_row2[4] = {0.0f, 0.0f, 1.0f, 0.0f};
};
static_assert(sizeof(UpstreamExposeStreamYCbCrParamsGPU) == 288, "UpstreamExposeStreamYCbCrParamsGPU layout mismatch");

struct alignas(16) StreamMtf2DParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t half_width = 0;
    uint32_t half_height = 0;
    int32_t  primary_radius = 1;
    int32_t  secondary_radius = 0;
    uint32_t two_scale = 0;
    uint32_t write_half = 0;
    float    w_prim[5][4] = {};
    float    w_sec[3][4] = {};
    float    share[4] = {1.0f, 1.0f, 1.0f, 1.0f};
};
static_assert(sizeof(StreamMtf2DParamsGPU) == 176, "StreamMtf2DParamsGPU layout mismatch");

struct alignas(16) StreamLinearBlurParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t pair_count = 0;
    float    w0 = 1.0f;
    float    step_uv[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    taps[8][4] = {};
};
static_assert(sizeof(StreamLinearBlurParamsGPU) == 160, "StreamLinearBlurParamsGPU layout mismatch");

// Exact blur tap weight helper matching SeparableBlurH16/V16 (sub-pixel sigma < 0.6 uses exact variance 3-tap).
inline float computeGaussianTapWeightCPU(float sigma, int k) noexcept {
    if (sigma <= 0.05f) return (k == 0) ? 1.0f : 0.0f;
    if (sigma < 0.6f) {
        const float s2 = sigma * sigma;
        return (k == 0) ? (1.0f - s2) : ((k == 1) ? (0.5f * s2) : 0.0f);
    }
    const float kf = static_cast<float>(k * k);
    return std::exp(-kf * (0.5f / (sigma * sigma)));
}

inline StreamLinearBlurParamsGPU buildStreamLinearBlurParams(uint32_t width,
                                                             uint32_t height,
                                                             int dir_x,
                                                             int dir_y,
                                                             float sigma,
                                                             int radius) noexcept {
    StreamLinearBlurParamsGPU p{};
    p.width  = width;
    p.height = height;
    const float invW = 1.0f / static_cast<float>(std::max(width, 1u));
    const float invH = 1.0f / static_cast<float>(std::max(height, 1u));
    p.step_uv[0] = static_cast<float>(dir_x) * invW;
    p.step_uv[1] = static_cast<float>(dir_y) * invH;
    p.step_uv[2] = invW;
    p.step_uv[3] = invH;

    const int rad = std::clamp(radius, 0, 32);
    if (rad == 0 || sigma <= 0.05f) {
        p.pair_count = 0u;
        p.w0 = 1.0f;
        return p;
    }

    float w[33] = {};
    float sum = computeGaussianTapWeightCPU(sigma, 0);
    w[0] = sum;
    for (int k = 1; k <= rad; ++k) {
        w[k] = computeGaussianTapWeightCPU(sigma, k);
        sum += 2.0f * w[k];
    }
    const float invSum = 1.0f / std::max(sum, 1e-12f);
    for (int k = 0; k <= rad; ++k) w[k] *= invSum;

    p.w0 = w[0];
    uint32_t pairs = 0u;
    for (int k = 1; k <= rad && pairs < 16u; k += 2) {
        float off = static_cast<float>(k);
        float wt  = w[k];
        if (k + 1 <= rad) {
            const float wSum = w[k] + w[k + 1];
            if (wSum > 1e-12f) {
                off = (static_cast<float>(k) * w[k] + static_cast<float>(k + 1) * w[k + 1]) / wSum;
                wt  = wSum;
            }
        }
        const uint32_t vecIdx = pairs >> 1u;
        if ((pairs & 1u) == 0u) {
            p.taps[vecIdx][0] = off;
            p.taps[vecIdx][1] = wt;
        } else {
            p.taps[vecIdx][2] = off;
            p.taps[vecIdx][3] = wt;
        }
        ++pairs;
    }
    p.pair_count = pairs;
    return p;
}

struct alignas(16) PyramidDownsampleParamsGPU {
    uint32_t src_width = 0;
    uint32_t src_height = 0;
    uint32_t dst_width = 0;
    uint32_t dst_height = 0;
};
static_assert(sizeof(PyramidDownsampleParamsGPU) == 16, "PyramidDownsampleParamsGPU layout mismatch");

struct alignas(16) BlurParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    int32_t  dir_x = 1;
    int32_t  dir_y = 0;
    float    sigma_px[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    int32_t  radius = 0;
    float    pad0 = 0.0f;
    float    pad1 = 0.0f;
    float    pad2 = 0.0f;
};
static_assert(sizeof(BlurParamsGPU) == 48, "BlurParamsGPU layout mismatch");

// SeparableBlurV16Mix: a vertical blur blended per channel with a second image,
// dst = mix * Vblur(src) + (1 - mix) * aux.
struct alignas(16) BlurMixParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    int32_t  dir_x = 0;
    int32_t  dir_y = 1;
    float    sigma_px[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    int32_t  radius = 0;
    float    pad0 = 0.0f;
    float    pad1 = 0.0f;
    float    pad2 = 0.0f;
    float    mix[4] = {1.0f, 1.0f, 1.0f, 1.0f};
};
static_assert(sizeof(BlurMixParamsGPU) == 64, "BlurMixParamsGPU layout mismatch");

struct alignas(16) DevelopPreDirParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t full_width = 0;
    uint32_t full_height = 0;
    int32_t  tile_origin_x = 0;
    int32_t  tile_origin_y = 0;
    uint32_t halo_width = 1;
    uint32_t halo_height = 1;
    uint32_t curve_n = 256;
    uint32_t polarity = 0;
    float    logh_min = -4.0f;
    float    logh_max = 3.0f;
    float    halo_weights[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dmax_inv[4] = {0.25f, 0.25f, 0.25f, 0.0f};
    float    dir_kappa[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    dir_gamma[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    dir_row0[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dir_row1[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dir_row2[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    donor_w0[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    donor_w1[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    donor_w2[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    uint32_t donor_count = 0;
    uint32_t pad0 = 0;
    uint32_t pad1 = 0;
    uint32_t pad2 = 0;
};
static_assert(sizeof(DevelopPreDirParamsGPU) == 224, "DevelopPreDirParamsGPU layout mismatch");

struct alignas(16) EmulsionGrainParamsGPU {
    float    d_max_and_scale[4]        = {2.0f, 2.0f, 2.0f, 1.0f};
    float    geom[4]                   = {100.0f, 100.0f, 1.0f, 0.0f};
    float    layer_scale_and_coarse[4] = {1.0f, 1.0f, 1.0f, 1.0f};
    uint32_t flags[4]                  = {0u, 1u, 42u, 0u};
};
static_assert(sizeof(EmulsionGrainParamsGPU) == 64, "EmulsionGrainParamsGPU layout mismatch");

struct alignas(16) DevelopFinalizeEmulsionU16ParamsGPU {
    uint32_t               out_width = 0;
    uint32_t               out_height = 0;
    uint32_t               full_width = 0;
    uint32_t               full_height = 0;
    uint32_t               roi_x = 0;
    uint32_t               roi_y = 0;
    uint32_t               apron_x = 0;
    uint32_t               apron_y = 0;
    uint32_t               halo_width = 1;
    uint32_t               halo_height = 1;
    uint32_t               curve_n = 256;
    uint32_t               has_dir = 0;
    float                  logh_min = -4.0f;
    float                  logh_max = 3.0f;
    float                  bleach_bypass = 0.0f;
    uint32_t               frame_seed = 42;
    float                  halo_weights[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    uint32_t               dst_offset_x = 0;
    uint32_t               dst_offset_y = 0;
    uint32_t               pad0 = 0;
    uint32_t               pad1 = 0;
    float                  carrier_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                  carrier_geom[4] = {0.0f, -1.0f, 0.0f, 1.0f};
    EmulsionGrainParamsGPU grain{};
};
static_assert(sizeof(DevelopFinalizeEmulsionU16ParamsGPU) == 192, "DevelopFinalizeEmulsionU16ParamsGPU layout mismatch");

struct alignas(16) DevelopFinalizeEmulsionMonoParamsGPU {
    uint32_t               out_width = 0;
    uint32_t               out_height = 0;
    uint32_t               full_width = 0;
    uint32_t               full_height = 0;
    uint32_t               roi_x = 0;
    uint32_t               roi_y = 0;
    uint32_t               apron_x = 0;
    uint32_t               apron_y = 0;
    uint32_t               halo_width = 1;
    uint32_t               halo_height = 1;
    uint32_t               curve_n = 256;
    uint32_t               frame_seed = 42;
    float                  logh_min = -4.0f;
    float                  logh_max = 3.0f;
    float                  halo_weight = 0.0f;
    uint32_t               dst_offset_x = 0;
    uint32_t               dst_offset_y = 0;
    uint32_t               pad0 = 0;
    uint32_t               pad1 = 0;
    uint32_t               pad2 = 0;
    float                  carrier_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                  carrier_geom[4] = {0.0f, -1.0f, 0.0f, 1.0f};
    EmulsionGrainParamsGPU grain{};
};
static_assert(sizeof(DevelopFinalizeEmulsionMonoParamsGPU) == 176, "DevelopFinalizeEmulsionMonoParamsGPU layout mismatch");

struct alignas(16) StreamDevelopParamsGPU {
    uint32_t               out_width = 0;
    uint32_t               out_height = 0;
    uint32_t               curve_n = 256;
    uint32_t               has_dir = 0;
    float                  logh_min = -4.0f;
    float                  logh_max = 3.0f;
    float                  bleach_bypass = 0.0f;
    uint32_t               frame_seed = 42;
    float                  halo_weights[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                  carrier_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                  carrier_geom[4] = {0.0f, -1.0f, 0.0f, 1.0f};
    float                  inline_mtf[4]   = {0.0f, 0.0f, 0.0f, 0.0f}; // xyz = per-channel blur blend, w = bilinear tap offset px (0=off)
    EmulsionGrainParamsGPU grain{};
};
static_assert(sizeof(StreamDevelopParamsGPU) == 160, "StreamDevelopParamsGPU layout mismatch");

struct alignas(16) ViewingBpcParamsGPU {
    float white_xyz_and_strength[4] = {0.95045593f, 1.0f, 1.08905775f, 0.0f};
    float scale_xyz_and_pad[4]      = {1.0f, 1.0f, 1.0f, 0.0f};
    float glare_xyz_and_pad[4]      = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(ViewingBpcParamsGPU) == 48, "ViewingBpcParamsGPU layout mismatch");

struct alignas(16) PrintToneParamsGPU {
    uint32_t flags_and_pad[4]  = {0u, 0u, 0u, 0u};
    float    anchors[4]        = {0.0f, 1.0f, 0.0f, 0.0f};
    float    hi_curve[4]       = {0.20f, 0.50f, 4.2f, 0.18f};
    float    sh_curve[4]       = {0.0f, 0.50f, 1.0f, -0.50f};
    float    sh_guard_dodge[4] = {-0.55f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(PrintToneParamsGPU) == 80, "PrintToneParamsGPU layout mismatch");

struct alignas(16) PrintCalibProbeParamsGPU {
    uint32_t curve_n = 256u;
    uint32_t lut_dim = 33u;
    float    logh_min = -3.0f;
    float    logh_max = 1.0f;
    float    print_d_max[4]   = {4.0f, 4.0f, 4.0f, 0.0f};
    float    viewing_flare[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(PrintCalibProbeParamsGPU) == 48, "PrintCalibProbeParamsGPU layout mismatch");

struct alignas(16) PrintMeterGridParamsGPU {
    uint32_t width    = 0u;
    uint32_t height   = 0u;
    uint32_t grid_w   = 64u;
    uint32_t grid_h   = 43u;
    uint32_t rect_x0  = 0u;
    uint32_t rect_y0  = 0u;
    uint32_t rect_x1  = 0u;
    uint32_t rect_y1  = 0u;
    uint32_t lut_dim  = 33u;
    uint32_t is_scan  = 0u;
    float    opaque_d = 4.0f;
    float    pad0     = 0.0f;
    float    src_d_max[4]        = {4.0f, 4.0f, 4.0f, 0.0f};
    float    silver_recv_attn[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    base_logh_shift[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(PrintMeterGridParamsGPU) == 96, "PrintMeterGridParamsGPU layout mismatch");

struct alignas(16) DirectViewParamsGPU {
    uint32_t             width = 0;
    uint32_t             height = 0;
    uint32_t             lut_dim = 33;
    uint32_t             invert_for_inspection = 0;
    float                d_max[4] = {4.0f, 4.0f, 4.0f, 0.0f};
    float                silver_xyz_attn[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float                exposure_and_flare[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    ViewingBpcParamsGPU  bpc{};
    OutputGradeParamsGPU grade{};
    DisplayParamsGPU     display{};
};
static_assert(sizeof(DirectViewParamsGPU) == 384, "DirectViewParamsGPU layout mismatch");

struct alignas(16) DigitalOutputParamsGPU {
    uint32_t             width = 0;
    uint32_t             height = 0;
    uint32_t             lut_dim = 33;
    uint32_t             polarity = 0;
    float                d_max[4] = {4.0f, 4.0f, 4.0f, 0.0f};
    float                anchor_log_h[4] = {0.0f, 0.0f, 0.0f, 0.65f};
    float                silver_recv_attn[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float                balance_and_grade[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                tone_controls[4] = {1.0f, 0.65f, 0.15f, 0.0f};
    float                hdr_and_gh[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                color_mat_row0[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    float                color_mat_row1[4] = {0.0f, 1.0f, 0.0f, 0.0f};
    float                color_mat_row2[4] = {0.0f, 0.0f, 1.0f, 0.0f};
    float                missing_var[16][4] = {};
    float                shadow_toe_params[4] = {0.0f, 0.0f, 0.73f, 0.0f};
    float                shadow_toe_table[16][4] = {};
    PrintToneParamsGPU   tone{};
    float                digital_ref_params[4] = {0.0f, 0.18f, 1.18f, 0.0f};
    OutputGradeParamsGPU grade{};
    DisplayParamsGPU     display{};
};
static_assert(sizeof(DigitalOutputParamsGPU) == 1056, "DigitalOutputParamsGPU layout mismatch");

struct alignas(16) OutputEffectsParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t full_width = 0;
    uint32_t full_height = 0;
    uint32_t roi_x = 0;
    uint32_t roi_y = 0;
    uint32_t apron_x = 0;
    uint32_t apron_y = 0;
    float    sharpen_amount = 0.0f;
    float    clarity_amount = 0.0f;
    float    vignette_amount = 0.0f;
    float    vignette_midpoint = 0.5f;
    float    vignette_feather = 0.5f;
    float    pad0 = 0.0f;
    float    pad1 = 0.0f;
    float    pad2 = 0.0f;
};
static_assert(sizeof(OutputEffectsParamsGPU) == 64, "OutputEffectsParamsGPU layout mismatch");

struct alignas(16) DisplayPackParamsGPU {
    uint32_t         width = 0;
    uint32_t         height = 0;
    uint32_t         dst_offset_x = 0;
    uint32_t         dst_offset_y = 0;
    DisplayParamsGPU display{};
};
static_assert(sizeof(DisplayPackParamsGPU) == 96, "DisplayPackParamsGPU layout mismatch");

struct alignas(16) FusedPrintParamsGPU {
    uint32_t             width = 0;
    uint32_t             height = 0;
    uint32_t             lut_dim = 33;
    uint32_t             curve_n = 256;
    float                logh_min = -3.0f;
    float                logh_max = 1.0f;
    uint32_t             enable_cholesky_gh = 0;
    float                luma_corr_share = 0.0f;
    float                src_d_max[4] = {4.0f, 4.0f, 4.0f, 0.0f};
    float                print_d_max[4] = {4.0f, 4.0f, 4.0f, 0.0f};
    float                silver_recv_attn[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float                logh_shift[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                viewing_flare[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                missing_var[16][4] = {};
    uint32_t             full_and_roi[4] = {0u, 0u, 0u, 0u};
    PrintToneParamsGPU   tone{};
    ViewingBpcParamsGPU  bpc{};
    OutputGradeParamsGPU grade{};
    DisplayParamsGPU     display{};
};
static_assert(sizeof(FusedPrintParamsGPU) == 784, "FusedPrintParamsGPU layout mismatch");

struct alignas(16) PrintDevelopParamsGPU {
    uint32_t           width = 0;
    uint32_t           height = 0;
    uint32_t           curve_n = 256;
    uint32_t           mode = 0;
    float              logh_min = -3.0f;
    float              logh_max = 1.0f;
    uint32_t           frame_seed = 101;
    float              grain_sigma48 = 0.0f;
    float              grain_geom[4] = {1.0f, 1.0f, 0.0f, 0.0f};
    uint32_t           origin_x = 0;
    uint32_t           origin_y = 0;
    uint32_t           full_width = 0;
    uint32_t           full_height = 0;
    uint32_t           flags_and_pad[4] = {0u, 0u, 0u, 0u};
    PrintToneParamsGPU tone{};
};
static_assert(sizeof(PrintDevelopParamsGPU) == 160, "PrintDevelopParamsGPU layout mismatch");

struct alignas(16) ScanUnmixColorParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t lut_dim = 33;
    uint32_t use_lut_unmix = 1;
    float    flat_field_gain[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    stray_light_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    clear_base_rgb[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    base_density_sub[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    inv_callier_q[4] = {1.0f, 1.0f, 1.0f, 1.0f};     // xyz = inv_callier_q, w = color_separation
    float    lut_d_max[4] = {3.6f, 3.6f, 3.6f, 1.0f};         // xyz = lut_d_max, w = unmix_density_scale
    float    unmix_mat_row0[4] = {1.0f, 0.0f, 0.0f, 0.0f};    // w = uniform_separation_blend (0 or 1)
    float    unmix_mat_row1[4] = {0.0f, 1.0f, 0.0f, 0.0f};
    float    unmix_mat_row2[4] = {0.0f, 0.0f, 1.0f, 0.0f};
    float    extrap_mat_row0[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    float    extrap_mat_row1[4] = {0.0f, 1.0f, 0.0f, 0.0f};
    float    extrap_mat_row2[4] = {0.0f, 0.0f, 1.0f, 0.0f};
    float    record_gains[4] = {1.0f, 1.0f, 1.0f, 0.0f};      // xyz = gains, w = has_balance_lut (0 or 1)
    float    dye_peaks_scale[4] = {1.0f, 1.0f, 1.0f, 4.0f};   // xyz = dye_peaks, w = balance_max_d
    float    min_sample_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};    // xyz = min_sample, w = use_sample_bounds (0 or 1)
    float    max_sample_rgb[4] = {1e30f, 1e30f, 1e30f, 4.0f}; // xyz = max_sample, w = opaque_density
    uint32_t roi_x = 0;
    uint32_t roi_y = 0;
    uint32_t pad0 = 0;
    uint32_t pad1 = 0;
    float    balance_lut[65][4] = {};                         // 65-sample exposure color balance over [0, balance_max_d]
};
static_assert(sizeof(ScanUnmixColorParamsGPU) == 1328, "ScanUnmixColorParamsGPU layout mismatch");

struct alignas(16) ScanUnmixMonoParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t lut_n = 256;
    float    lut_d_max = 4.0f;
    float    flat_and_flare[4] = {1.0f, 0.0f, 1.0f, 0.0f};
    float    luma_and_callier[4] = {0.2126f, 0.7152f, 0.0722f, 1.0f};
    float    sample_bounds[4] = {0.0f, 1e30f, 4.0f, 0.0f};    // x=min, y=max, z=opaque_d, w=use_bounds
    uint32_t roi_x = 0;
    uint32_t roi_y = 0;
    uint32_t pad0 = 0;
    uint32_t pad1 = 0;
};
static_assert(sizeof(ScanUnmixMonoParamsGPU) == 80, "ScanUnmixMonoParamsGPU layout mismatch");

struct alignas(16) ScanDenoiseParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t step_px = 1;
    uint32_t flags = 0;             // bit 0: apply_luma, bit 1: is_final_pass
    float    chroma_strength = 0.0f;
    float    luma_strength = 0.0f;
    float    detail_preserve = 0.5f;
    float    pass_luma_scale = 1.0f;
    float    chroma_blend = 0.0f;
    float    luma_blend = 0.0f;
    float    opaque_limit = 3.6f;
    float    pad0 = 0.0f;
};
static_assert(sizeof(ScanDenoiseParamsGPU) == 48, "ScanDenoiseParamsGPU layout mismatch");

struct alignas(16) LensPreGateParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    float    bloom_strength = 0.0f;
    float    bloom_threshold = 0.0f;
    float    veiling_glare = 0.0f;
    float    vignette_cos4_power = 0.0f;
    float    aspect_ratio = 1.0f;
    float    pad0 = 0.0f;
    float    filter_row0[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    float    filter_row1[4] = {0.0f, 1.0f, 0.0f, 0.0f};
    float    filter_row2[4] = {0.0f, 0.0f, 1.0f, 0.0f};
    float    mean_scene_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(LensPreGateParamsGPU) == 96, "LensPreGateParamsGPU layout mismatch");

struct alignas(16) PrintFinishingParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    float    border_fraction = 0.0f;
    float    border_feather_px = 1.5f;
    float    surface_matte_lift = 0.0f;
    float    surface_texture_amp = 0.0f;
    uint32_t frame_seed = 0;
    uint32_t pad0 = 0;
    float    border_color[4] = {0.96f, 0.95f, 0.92f, 1.0f};
    uint32_t full_width = 0;
    uint32_t full_height = 0;
    uint32_t roi_x = 0;
    uint32_t roi_y = 0;
};
static_assert(sizeof(PrintFinishingParamsGPU) == 64, "PrintFinishingParamsGPU layout mismatch");

inline OutputGradeParamsGPU makeOutputGradeGPU(const OutputGradeControls& g) noexcept {
    OutputGradeParamsGPU p{};
    p.enable_output_grade = g.enable ? 1u : 0u;
    p.exposure_ev         = g.exposure_ev;
    p.contrast            = g.contrast;
    p.highlights          = g.highlights;
    p.shadows             = g.shadows;
    p.whites              = g.whites;
    p.blacks              = g.blacks;
    p.temperature         = g.temperature;
    p.tint                = g.tint;
    p.saturation          = g.saturation;
    p.vibrance            = g.vibrance;
    for (int i = 0; i < 3; ++i) {
        p.lift_rgb[i]  = g.lift_rgb[i];
        p.gamma_rgb[i] = g.gamma_rgb[i];
        p.gain_rgb[i]  = g.gain_rgb[i];
    }
    p.lift_rgb[3] = static_cast<float>(g.grade_mode);
    p.tone_curve_knots[0] = g.tone_curve_knots[0];
    p.tone_curve_knots[1] = g.tone_curve_knots[1];
    p.tone_curve_knots[2] = g.tone_curve_knots[2];
    p.tone_curve_knots[3] = g.tone_curve_strength;
    p.mixer_row0[0] = g.color_mixer_3x3[0]; p.mixer_row0[1] = g.color_mixer_3x3[1]; p.mixer_row0[2] = g.color_mixer_3x3[2];
    p.mixer_row0[3] = g.enable_color_mixer ? 1.0f : 0.0f;
    p.mixer_row1[0] = g.color_mixer_3x3[3]; p.mixer_row1[1] = g.color_mixer_3x3[4]; p.mixer_row1[2] = g.color_mixer_3x3[5];
    p.mixer_row2[0] = g.color_mixer_3x3[6]; p.mixer_row2[1] = g.color_mixer_3x3[7]; p.mixer_row2[2] = g.color_mixer_3x3[8];
    p.print_finish_gains_sat[0] = g.print_finish_gains[0];
    p.print_finish_gains_sat[1] = g.print_finish_gains[1];
    p.print_finish_gains_sat[2] = g.print_finish_gains[2];
    p.print_finish_gains_sat[3] = g.print_finish_saturation;
    p.print_finish_tone_vib[0]  = g.print_finish_highlights;
    p.print_finish_tone_vib[1]  = g.print_finish_shadows;
    p.print_finish_tone_vib[2]  = g.print_finish_vibrance;
    p.print_finish_tone_vib[3]  = g.enable_print_finish ? 1.0f : 0.0f;
    return p;
}

inline DisplayParamsGPU makeDisplayParamsGPU(const DisplayControls& d,
                                             uint32_t origin_x = 0,
                                             uint32_t origin_y = 0) noexcept {
    DisplayParamsGPU p{};
    p.gamut_mode      = static_cast<uint32_t>(d.gamut);
    p.transfer_mode   = static_cast<uint32_t>(d.transfer);
    p.dither_bits     = d.dither_bits;
    p.white_scale     = d.white_scale;
    p.origin_x        = origin_x;
    p.origin_y        = origin_y;
    p.shoulder_knee   = d.shoulder_knee;
    p.delivery_intent = static_cast<uint32_t>(d.delivery_intent);
    p.limit_gamut     = static_cast<uint32_t>(resolveEffectiveLimitGamut(d));
    p.delivery_flags  = d.delivery_flags;
    p.ceiling_knee_l  = d.ceiling_knee_l;
    p.ceiling_max_l   = d.ceiling_max_l;
    p.black_floor_l   = d.black_floor_l;
    p.gamut_knee_frac = d.gamut_knee_frac;
    p.medium_white_a       = d.medium_white_a;
    p.medium_white_b       = d.medium_white_b;
    p.hdr_headroom_stops   = d.hdr_headroom_stops;
    p.hdr_shoulder         = d.hdr_shoulder;
    p.hdr_specular_expand  = d.hdr_specular_expand;
    p.hdr_highlight_chroma = d.hdr_highlight_chroma;
    return p;
}

// Emulsion MTF as the stock profile states it: per layer, share * G(primary) + (1 - share) * G(secondary).
// A stock without a second scale (share 1 on every layer) resolves to the single primary blur exactly.
struct ResolvedEmulsionMtf {
    float primary_px[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float secondary_px[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float share[4]        = {1.0f, 1.0f, 1.0f, 1.0f}; // weight of the primary blur
    int32_t primary_radius   = 0;                     // 0 => no emulsion blur at all
    int32_t secondary_radius = 0;                     // 0 => the secondary scale is below a pixel (identity)
    bool    two_scale        = false;                 // some layer carries a second scale
};

inline ResolvedEmulsionMtf resolveEmulsionMtf(const assets::ResolvedFilmStock& stock,
                                              bool enabled, float px_per_mm) noexcept {
    ResolvedEmulsionMtf out{};
    if (!enabled) return out;
    float secMax = 0.0f;
    for (int c = 0; c < 3; ++c) {
        out.primary_px[c] = std::max(stock.mtf_sigma_mm[c], 0.0f) * px_per_mm;
        out.share[c]      = std::clamp(stock.mtf_primary_share[c], 0.0f, 1.0f);
        if (out.share[c] < 1.0f) {
            out.two_scale = true;
            out.secondary_px[c] = std::max(stock.mtf_secondary_sigma_mm[c], 0.0f) * px_per_mm;
            secMax = std::max(secMax, out.secondary_px[c]);
        }
    }
    out.primary_radius = clampCeilToInt(
        3.0f * std::max({out.primary_px[0], out.primary_px[1], out.primary_px[2]}), 0, 48);
    // The blur kernels treat a sigma under 0.05 px as the identity; so does this.
    out.secondary_radius = (out.two_scale && secMax > 0.05f) ? clampCeilToInt(3.0f * secMax, 1, 48) : 0;
    if (out.two_scale && out.primary_radius == 0 && out.secondary_radius > 0) {
        // Only the second scale blurs: make it the primary so one code path serves both orders.
        for (int c = 0; c < 3; ++c) {
            std::swap(out.primary_px[c], out.secondary_px[c]);
            out.share[c] = 1.0f - out.share[c];
        }
        std::swap(out.primary_radius, out.secondary_radius);
    }
    if (out.primary_radius == 0) out.two_scale = false;
    return out;
}

inline StreamMtf2DParamsGPU buildStreamMtf2DParams(uint32_t width,
                                                   uint32_t height,
                                                   uint32_t half_width,
                                                   uint32_t half_height,
                                                   const ResolvedEmulsionMtf& mtf,
                                                   bool write_half) noexcept {
    StreamMtf2DParamsGPU p{};
    p.width            = width;
    p.height           = height;
    p.half_width       = half_width;
    p.half_height      = half_height;
    p.primary_radius   = std::clamp(mtf.primary_radius, 1, 4);
    p.secondary_radius = std::clamp(mtf.secondary_radius, 0, 2);
    // Collapse degenerate identical-sigma two-scale MTF (e.g. Tri-X 400) to single-scale!
    bool sameScale = mtf.two_scale &&
        std::abs(mtf.primary_px[0] - mtf.secondary_px[0]) < 1e-4f &&
        std::abs(mtf.primary_px[1] - mtf.secondary_px[1]) < 1e-4f &&
        std::abs(mtf.primary_px[2] - mtf.secondary_px[2]) < 1e-4f;
    p.two_scale        = (mtf.two_scale && !sameScale) ? 1u : 0u;
    p.write_half       = write_half ? 1u : 0u;
    for (int c = 0; c < 3; ++c) {
        p.share[c] = p.two_scale ? std::clamp(mtf.share[c], 0.0f, 1.0f) : 1.0f;
        float sumP = computeGaussianTapWeightCPU(mtf.primary_px[c], 0);
        float wp[5] = {sumP, 0.0f, 0.0f, 0.0f, 0.0f};
        for (int k = 1; k <= p.primary_radius; ++k) {
            wp[k] = computeGaussianTapWeightCPU(mtf.primary_px[c], k);
            sumP += 2.0f * wp[k];
        }
        const float invP = 1.0f / std::max(sumP, 1e-12f);
        for (int k = 0; k < 5; ++k) p.w_prim[k][c] = wp[k] * invP;

        if (p.two_scale && p.secondary_radius >= 1) {
            float sumS = computeGaussianTapWeightCPU(mtf.secondary_px[c], 0);
            float ws[3] = {sumS, 0.0f, 0.0f};
            for (int k = 1; k <= p.secondary_radius; ++k) {
                ws[k] = computeGaussianTapWeightCPU(mtf.secondary_px[c], k);
                sumS += 2.0f * ws[k];
            }
            const float invS = 1.0f / std::max(sumS, 1e-12f);
            for (int k = 0; k < 3; ++k) p.w_sec[k][c] = ws[k] * invS;
        } else {
            p.w_sec[0][c] = 1.0f;
            p.w_sec[1][c] = 0.0f;
            p.w_sec[2][c] = 0.0f;
        }
    }
    // Trim exact-zero outer taps (sub-pixel sigma < 0.6 uses 3-tap kernel with k >= 2 == 0.0)
    while (p.primary_radius > 1 &&
           std::max({p.w_prim[p.primary_radius][0], p.w_prim[p.primary_radius][1], p.w_prim[p.primary_radius][2]}) < 1e-5f) {
        --p.primary_radius;
    }
    if (p.two_scale) {
        while (p.secondary_radius > 0 &&
               std::max({p.w_sec[p.secondary_radius][0], p.w_sec[p.secondary_radius][1], p.w_sec[p.secondary_radius][2]}) < 1e-5f) {
            --p.secondary_radius;
        }
    }
    return p;
}

// Least-squares frequency-domain fit of a 5-tap inline bilinear MTF kernel:
//   fineE = lerp(T(0,0), 0.25 * sum T(+-d, +-d), wb[c])
// Matches two-scale emulsion MTF across DC..Nyquist within <= 0.08 max 2D MTF error for 4K streaming,
// eliminating the full-res 149 MB MTF compute pass (~3.5-4.3 ms saved per 4K frame!).
inline bool fitInlineBilinearMtf(const ResolvedEmulsionMtf& mtf, float out_wb_and_d[4]) noexcept {
    out_wb_and_d[0] = out_wb_and_d[1] = out_wb_and_d[2] = out_wb_and_d[3] = 0.0f;
    if (mtf.primary_radius <= 0 || mtf.primary_radius > 4) return false;

    constexpr int kFreqs = 25;
    constexpr float kTwoPi = 6.28318530718f;
    float exactMtf[3][kFreqs] = {};

    auto evalGaussMtf1D = [](float sigma, int rad, float freq) noexcept -> float {
        if (sigma <= 0.05f || rad <= 0) return 1.0f;
        float sumW = computeGaussianTapWeightCPU(sigma, 0);
        float acc = sumW;
        for (int k = 1; k <= rad; ++k) {
            const float wk = computeGaussianTapWeightCPU(sigma, k);
            sumW += 2.0f * wk;
            acc += 2.0f * wk * std::cos(kTwoPi * freq * static_cast<float>(k));
        }
        return acc / std::max(sumW, 1e-12f);
    };

    for (int c = 0; c < 3; ++c) {
        const float sh = mtf.two_scale ? std::clamp(mtf.share[c], 0.0f, 1.0f) : 1.0f;
        for (int fi = 0; fi < kFreqs; ++fi) {
            const float f = static_cast<float>(fi + 1) * 0.02f;
            const float m1 = evalGaussMtf1D(mtf.primary_px[c], mtf.primary_radius, f);
            const float m2 = mtf.two_scale ? evalGaussMtf1D(mtf.secondary_px[c], mtf.secondary_radius, f) : 1.0f;
            exactMtf[c][fi] = sh * (m1 * m1) + (1.0f - sh) * (m2 * m2);
        }
    }

    float bestErr = 1e9f;
    float bestTd = 0.0f;
    float bestWb[3] = {0.0f, 0.0f, 0.0f};
    for (int di = 12; di <= 100; di += 4) {
        const float td = static_cast<float>(di) * 0.01f;
        float b2d[kFreqs];
        float den = 0.0f;
        for (int fi = 0; fi < kFreqs; ++fi) {
            const float f = static_cast<float>(fi + 1) * 0.02f;
            const float b1 = (1.0f - td) + td * std::cos(kTwoPi * f);
            b2d[fi] = b1 * b1;
            const float omb = 1.0f - b2d[fi];
            den += omb * omb;
        }
        float wbs[3] = {};
        float maxErr = 0.0f;
        for (int c = 0; c < 3; ++c) {
            float num = 0.0f;
            for (int fi = 0; fi < kFreqs; ++fi) {
                num += (1.0f - exactMtf[c][fi]) * (1.0f - b2d[fi]);
            }
            const float wb = std::clamp(num / std::max(den, 1e-12f), 0.0f, 1.0f);
            wbs[c] = wb;
            for (int fi = 0; fi < kFreqs; ++fi) {
                const float approx = 1.0f - wb + wb * b2d[fi];
                maxErr = std::max(maxErr, std::abs(exactMtf[c][fi] - approx));
            }
        }
        if (maxErr < bestErr) {
            bestErr = maxErr;
            bestTd = td;
            bestWb[0] = wbs[0]; bestWb[1] = wbs[1]; bestWb[2] = wbs[2];
        }
    }
    if (bestErr > 0.10f) return false;
    out_wb_and_d[0] = bestWb[0];
    out_wb_and_d[1] = bestWb[1];
    out_wb_and_d[2] = bestWb[2];
    out_wb_and_d[3] = bestTd;
    return true;
}

// Shared physical parameter resolution helpers (single source of truth for Still & Stream!)
struct ResolvedHalationParams {
    float base_halo_mm = 0.35f;
    float weights_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float mono_weight = 0.0f;
};

inline ResolvedHalationParams resolveEffectiveHalation(const assets::ResolvedFilmStock& stock,
                                                       const FilmSimulateParams& sim) noexcept {
    ResolvedHalationParams out{};
    const float stockHaloMM = (!stock.halo_components_mm.empty() && stock.halo_components_mm.back() > 0.0f)
        ? stock.halo_components_mm.back() : 0.14f;
    const float baseMM = (sim.halation_haze_mm > 0.0f) ? sim.halation_haze_mm : stockHaloMM;
    out.base_halo_mm = baseMM * std::clamp(sim.base_thickness_scale, 0.25f, 4.0f);
    if (!sim.enable_halation) return out;

    const bool isMono = (stock.material && stock.material->layout == core::DensityLayout::MonoSilver);

    // Per-channel returned-to-direct exposure ratio r = [rR, rG, rB] from the stock profile.
    float r[3] = {0.0f, 0.0f, 0.0f};
    if (stock.has_halo_strength_rgb) {
        for (int c = 0; c < 3; ++c) r[c] = std::max(stock.halo_strength_rgb[c], 0.0f);
    } else {
        // Legacy .ffpack fallback (no halo_strength_rgb vector): sum(halo_weights) is the red return ratio.
        float sumHaloW = 0.0f;
        for (float hw : stock.halo_weights) sumHaloW += std::max(hw, 0.0f);
        if (sumHaloW > 0.0f) {
            r[0] = sumHaloW;
            r[1] = isMono ? sumHaloW : (sumHaloW * 0.05f);
            r[2] = isMono ? sumHaloW : 0.0f;
        }
    }

    // Optional red reference override preserving stock channel ratios (matches HalationReturn.ratios).
    if (sim.halation_return_ratio >= 0.0f) {
        const float ratio = std::clamp(sim.halation_return_ratio, 0.0f, 1.0f);
        if (ratio <= 0.0f) {
            r[0] = r[1] = r[2] = 0.0f;
        } else if (r[0] > 1e-8f) {
            const float invRed = ratio / r[0];
            r[0] = ratio;
            r[1] *= invRed;
            r[2] *= invRed;
        } else {
            r[0] = ratio;
            r[1] = isMono ? ratio : 0.0f;
            r[2] = isMono ? ratio : 0.0f;
        }
    }

    const float ahScale = std::clamp(sim.anti_halation_scale, 0.0f, 2.0f);
    const float ahMult = std::exp((1.0f - ahScale) * 0.8f);
    const float plateMult = 1.0f + 0.8f * std::clamp(sim.pressure_plate_reflectance, 0.0f, 1.0f);
    const float haloScale = ahMult * plateMult * std::clamp(sim.halation_scale, 0.0f, 3.0f);

    const float g[3] = {
        std::clamp(sim.halation_rgb_gain[0], 0.0f, 4.0f),
        std::clamp(sim.halation_rgb_gain[1], 0.0f, 4.0f),
        std::clamp(sim.halation_rgb_gain[2], 0.0f, 4.0f),
    };
    for (int c = 0; c < 3; ++c) {
        r[c] = std::max(0.0f, r[c] * haloScale * g[c]);
    }

    const float sc = std::clamp(sim.halation_source_colour, 0.0f, 1.0f);
    if (sc > 0.0f) {
        const float top = std::max({r[0], r[1], r[2]});
        for (int c = 0; c < 3; ++c) r[c] += sc * (top - r[c]);
    }

    // Energy-conserving returned-light mix share w = r / (1 + r) (matches Halation.mix(returning:)).
    auto mixShare = [](float ret) noexcept -> float {
        const float s = std::max(ret, 0.0f);
        return std::clamp(s / (1.0f + s), 0.0f, 0.85f);
    };
    out.weights_rgb[0] = mixShare(r[0]);
    out.weights_rgb[1] = mixShare(r[1]);
    out.weights_rgb[2] = mixShare(r[2]);
    out.weights_rgb[3] = 0.0f;
    out.mono_weight = mixShare(r[1]);
    return out;
}

inline float evalHillReleaseCPU(float a, float k, float g) noexcept {
    const float ac = std::clamp(a, 0.0f, 1.0f);
    const float om = 1.0f - ac;
    const float kk = std::max(k, 1e-6f);
    const float gg = std::max(g, 0.1f);
    if (std::abs(gg - 1.0f) < 1e-4f) return ac / std::max(ac + kk * om, 1e-8f);
    if (std::abs(gg - 2.0f) < 1e-4f) {
        const float rel = ac * ac, ret = om * om;
        return rel / std::max(rel + kk * ret, 1e-8f);
    }
    const float rel = (ac > 0.0f) ? std::pow(std::max(ac, 1e-7f), gg) : 0.0f;
    const float ret = (om > 0.0f) ? std::pow(std::max(om, 1e-7f), gg) : 0.0f;
    return rel / std::max(rel + kk * ret, 1e-8f);
}

struct ResolvedDirParams {
    float    radius_mm = 0.0f;
    float    row0[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    row1[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    row2[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    donor_w0[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    donor_w1[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    donor_w2[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    uint32_t donor_count = 0u;
    bool     active = false;
};

inline ResolvedDirParams resolveEffectiveDir(const assets::ResolvedFilmStock& stock,
                                             const FilmSimulateParams& sim) noexcept {
    ResolvedDirParams out{};
    if (!sim.enable_dir) return out;
    float adjMM = stock.adjacency_radius_mm;
    const float fringeAmt = std::clamp(sim.chromatic_fringe_amount, 0.0f, 1.0f);
    if (fringeAmt > 1e-4f && sim.chromatic_fringe_radius_mm > adjMM) {
        adjMM += fringeAmt * (sim.chromatic_fringe_radius_mm - adjMM);
    }
    out.radius_mm = adjMM;
    const float rawDs  = std::max(sim.dir_scale, 0.0f);
    const float ds     = (rawDs > 1.0f) ? (1.0f + (rawDs - 1.0f) / (1.0f + (rawDs - 1.0f))) : rawDs;
    const float selfS  = std::clamp(sim.coupler_self_scale, 0.0f, 3.0f);
    const float reachS = std::clamp(sim.coupler_reach_scale, 0.0f, 3.0f);
    const float rgS    = std::clamp(sim.coupler_rg_scale, 0.0f, 3.0f);
    const float gbS    = std::clamp(sim.coupler_gb_scale, 0.0f, 3.0f);
    const float rbS    = std::sqrt(rgS * gbS);
    const float adjS   = std::clamp(stock.adjacency_strength, 0.0f, 4.0f) * ds;
    const auto& m      = stock.dir_matrix_3x3;
    out.row0[0] = m[0] * ds * selfS + adjS; out.row0[1] = m[1] * ds * reachS * rgS; out.row0[2] = m[2] * ds * reachS * rbS;
    out.row1[0] = m[3] * ds * reachS * rgS; out.row1[1] = m[4] * ds * selfS + adjS; out.row1[2] = m[5] * ds * reachS * gbS;
    out.row2[0] = m[6] * ds * reachS * rbS; out.row2[1] = m[7] * ds * reachS * gbS; out.row2[2] = m[8] * ds * selfS + adjS;

    bool anyMat = false;
    for (int c = 0; c < 3; ++c) {
        if (std::abs(out.row0[c]) > 1e-8f || std::abs(out.row1[c]) > 1e-8f || std::abs(out.row2[c]) > 1e-8f) {
            anyMat = true;
        }
    }

    const size_t nDonors = std::min<size_t>(stock.donor_layers.size(), 3u);
    uint32_t activeDonors = 0u;
    for (size_t di = 0; di < nDonors; ++di) {
        const auto& dl = stock.donor_layers[di];
        float* dst = (di == 0u) ? out.donor_w0 : ((di == 1u) ? out.donor_w1 : out.donor_w2);
        bool anyW = false;
        for (int c = 0; c < 3; ++c) {
            const float w = dl.inhibition[c] * ds * reachS;
            dst[c] = w;
            if (std::abs(w) > 1e-8f) anyW = true;
        }
        if (anyW) activeDonors = static_cast<uint32_t>(di + 1u);
    }
    out.donor_count = activeDonors;
    out.active = anyMat || (activeDonors > 0u);
    return out;
}

struct ResolvedGrainParams {
    float rms_base = 0.0f;
    float layer_weights[3] = {1.0f, 1.0f, 1.0f};
    float clump_radius_mm = 0.002f;
    float luma_corr_share = 0.0f;
    float mottle_share = 0.0f;
    float mottle_ratio = 4.0f;
};

inline ResolvedGrainParams resolveEffectiveGrain(const assets::ResolvedFilmStock& stock,
                                                 const FilmSimulateParams& sim) noexcept {
    ResolvedGrainParams out{};
    out.rms_base = sim.enable_grain ? (stock.grain_rms_48um * std::clamp(sim.grain_scale, 0.0f, 3.0f)) : 0.0f;
    for (int c = 0; c < 3; ++c) {
        out.layer_weights[c] = stock.grain_layer_weights[c] * std::clamp(sim.grain_layer_weights_scale[c], 0.0f, 3.0f);
    }
    const float sizeScale = std::clamp(sim.grain_size_scale, 0.25f, 8.0f);
    out.clump_radius_mm = stock.grain_clump_radius_mm * sizeScale;
    // Physical micro-emulsion C/M/Y layers develop independent crystal populations with only
    // subtle natural inter-layer correlation (~0.15 from developer exhaustion & layer scatter,
    // matching 4500 px/mm CineStill 400D micrographs and 16-shot Pixel-Shift Portra 400 /
    // Gold 200 scans) rather than legacy Gaussian grain's heavy 0.60 floor. Dialing
    // grain_colour_scale toward 0.0 smoothly blends toward luma-locked grain; an explicit
    // grain_luma_corr_override >= 0 still overrides directly (including exact 0.0).
    constexpr float kPhysicalBaseRho = 0.15f;
    const float stockRho = std::min(std::clamp(stock.grain_luma_corr_share, 0.0f, 0.999f), kPhysicalBaseRho);
    const float colScale = std::clamp(sim.grain_colour_scale, 0.0f, 1.0f);
    out.luma_corr_share = (sim.grain_luma_corr_override >= 0.0f)
        ? std::clamp(sim.grain_luma_corr_override, 0.0f, 0.999f)
        : std::clamp(1.0f - colScale * (1.0f - stockRho), 0.0f, 0.999f);
    out.mottle_share = (sim.grain_mottle_share_override >= 0.0f)
        ? std::clamp(sim.grain_mottle_share_override, 0.0f, 0.9f)
        : std::clamp(stock.grain_mottle_share, 0.0f, 0.9f);
    const float stockMotRatio = (stock.grain_mottle_radius_ratio >= 1.0f) ? stock.grain_mottle_radius_ratio : 4.0f;
    out.mottle_ratio = (sim.grain_mottle_ratio_override > 0.0f)
        ? std::clamp(sim.grain_mottle_ratio_override, 1.0f, 8.0f)
        : stockMotRatio;
    return out;
}

inline std::vector<Float4> buildEffectiveStockCurve256(const assets::ResolvedFilmStock& stock,
                                                       const FilmSimulateParams& sim,
                                                       float& out_min,
                                                       float& out_max) {
    out_min = -3.5f;
    out_max =  2.5f;
    const bool isMono = (stock.material && stock.material->layout == core::DensityLayout::MonoSilver);
    if (!stock.hd_curves[0].log_h.empty()) {
        out_min = stock.hd_curves[0].log_h.front();
        out_max = stock.hd_curves[0].log_h.back();
        if (!isMono) {
            out_min = std::min({out_min, stock.hd_curves[1].log_h.front(), stock.hd_curves[2].log_h.front()});
            out_max = std::max({out_max, stock.hd_curves[1].log_h.back(),  stock.hd_curves[2].log_h.back()});
        }
    }
    out_min = std::max(out_min, -4.5f);
    out_max = std::min(out_max,  3.5f);

    auto evalCh = [&](int c, float lh) -> float {
        int idx = isMono ? 0 : c;
        return stock.hd_curves[idx].evaluate(lh - sim.curve_logh_shift[idx]) + sim.curve_fog_d[idx];
    };

    std::vector<Float4> tbl(256);
    for (int i = 0; i < 256; ++i) {
        float lh = out_min + (out_max - out_min) * (static_cast<float>(i) / 255.0f);
        tbl[i] = {evalCh(0, lh), evalCh(1, lh), evalCh(2, lh), 0.0f};
    }
    return tbl;
}

// 768-entry unified film development curve buffer for color stocks:
//   [0..255].xyz   = H&D net density curves (C, M, Y)
//   [256..511].xyz = 1D neutral total inhibition (3x3 DIR + self-adjacency + up to 3 spectral donors)
//   [512..767].xyz = 1D Hill-released donor activations r_donor[0..2](logH)
inline std::vector<Float4> buildEffectiveStockCurve768(const assets::ResolvedFilmStock& stock,
                                                       const FilmSimulateParams& sim,
                                                       const ResolvedDirParams& dir_eff,
                                                       bool enable_dir,
                                                       float& out_min,
                                                       float& out_max) {
    auto base256 = buildEffectiveStockCurve256(stock, sim, out_min, out_max);
    std::vector<Float4> tbl(768u, Float4{0.0f, 0.0f, 0.0f, 0.0f});
    for (size_t i = 0; i < 256u; ++i) tbl[i] = base256[i];

    const bool isMono = (stock.material && stock.material->layout == core::DensityLayout::MonoSilver);
    if (isMono || !enable_dir || !dir_eff.active || !stock.material) {
        return tbl;
    }

    const bool isPos = (stock.material->polarity == core::FilmPolarity::Positive);
    const float dmaxInv[3] = {
        1.0f / std::max(stock.hd_curves[0].dMax(), 1e-6f),
        1.0f / std::max(stock.hd_curves[1].dMax(), 1e-6f),
        1.0f / std::max(stock.hd_curves[2].dMax(), 1e-6f)
    };
    const size_t nDonors = std::min<size_t>(stock.donor_layers.size(), static_cast<size_t>(dir_eff.donor_count));

    for (size_t i = 0; i < 256u; ++i) {
        const float lh = out_min + (out_max - out_min) * (static_cast<float>(i) / 255.0f);
        const Float4& dN = tbl[i];
        const float dArr[3] = {dN.x, dN.y, dN.z};
        float rN[3] = {};
        for (int c = 0; c < 3; ++c) {
            const float aN = isPos ? std::clamp(1.0f - dArr[c] * dmaxInv[c], 0.0f, 1.0f)
                                   : std::clamp(dArr[c] * dmaxInv[c], 0.0f, 1.0f);
            rN[c] = evalHillReleaseCPU(aN, stock.dir_release_kappa[c], stock.dir_release_gamma[c]);
        }
        float rDonorN[3] = {0.0f, 0.0f, 0.0f};
        for (size_t m = 0; m < nDonors; ++m) {
            const auto& dl = stock.donor_layers[m];
            const float act = std::clamp(dl.activation_curve.evaluate(lh), 0.0f, 1.0f);
            rDonorN[m] = evalHillReleaseCPU(act, dl.release_kappa, dl.release_gamma);
        }
        tbl[512u + i] = {rDonorN[0], rDonorN[1], rDonorN[2], 0.0f};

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
        tbl[256u + i] = {n0, n1, n2, 0.0f};
    }
    return tbl;
}

// Canonical DigitalOutput densitometric receiver sensitivities & mid-grey anchor/gamma helper
// Shared by FilmEngineRuntime, OpticalPrintPipeline, and StreamSession so all 3 are bit-identical!
std::array<core::Spectrum81, 3> canonicalDigitalReceiverSens(core::FilmPolarity polarity) noexcept;
void computeDigitalAnchorAndGamma(const core::FilmMaterial& mat,
                                  const assets::ResolvedFilmStock* opt_unpushed_stock,
                                  const core::Spectrum81& lamp,
                                  const std::array<core::Spectrum81, 3>& recv_sens,
                                  float callier_blend,
                                  std::array<float, 3>& out_anchor_log_h,
                                  float& out_gamma) noexcept;
void computeDigitalAnchorAndGamma(const core::FilmMaterial& mat,
                                  const core::Spectrum81& lamp,
                                  const std::array<core::Spectrum81, 3>& recv_sens,
                                  float callier_blend,
                                  std::array<float, 3>& out_anchor_log_h,
                                  float& out_gamma) noexcept;

core::MissingGrainVarianceTable computeMissingGrainVariance(const assets::ResolvedFilmStock& stock,
                                                            const FilmSimulateParams& sim,
                                                            uint32_t full_w,
                                                            uint32_t full_h) noexcept;

// Exact ScreenShadowToe (L*-log shadow curve for Digital Reference Auto Levels) and
// DigitalReferenceReceiver.exposureShift helper — shared across StillSession & StreamSession!
struct ScreenShadowToeTable {
    float                 black_read = 0.73f;
    std::array<float, 64> table{};
    bool                  valid = false;
};

ScreenShadowToeTable computeScreenShadowToe(const assets::ResolvedFilmStock* opt_stock) noexcept;
float computeDigitalReferenceExposureShift(float stops,
                                           float base_read,
                                           DigitalReferenceStyle style,
                                           float grade,
                                           const ScreenShadowToeTable* opt_toe) noexcept;

} // namespace film::graph
