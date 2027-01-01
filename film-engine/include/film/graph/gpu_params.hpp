#pragma once
// Canonical GPU Uniform Buffer Parameter structs shared across FilmGraph, OpticalPrint,
// FilmScanner, FilmLens, FilmFinishing, and Sessions.
// Every struct is 16-byte aligned and byte-identical to its Slang ConstantBuffer definition.

#include "film/assets/pack_loader.hpp"
#include "film/core/types.hpp"
#include "film/graph/render_graph.hpp"
#include "film/physics/halation_physics.hpp"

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
    float    w_prim[7][4] = {};
    float    w_sec[3][4] = {};
    float    share[4] = {1.0f, 1.0f, 1.0f, 1.0f};
};
static_assert(sizeof(StreamMtf2DParamsGPU) == 208, "StreamMtf2DParamsGPU layout mismatch");

struct alignas(16) StreamScatterCombineParamsGPU {
    uint32_t out_width = 0;
    uint32_t out_height = 0;
    int32_t  tn_radius = 0;
    int32_t  mw_radius = 0;
    uint32_t flags = 0;
    uint32_t pad0 = 0;
    uint32_t pad1 = 0;
    uint32_t pad2 = 0;
    float    w_turb_near[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_turb_wide[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_halo_near[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_halo_base[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    w_mtf_wide[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
    float    ret_row0[4]    = {1.0f, 0.0f, 0.0f, 0.0f};
    float    ret_row1[4]    = {0.0f, 1.0f, 0.0f, 0.0f};
    float    ret_row2[4]    = {0.0f, 0.0f, 1.0f, 0.0f};
    float    w_tn[5][4]     = {};
    float    w_mw[5][4]     = {};
};
static_assert(sizeof(StreamScatterCombineParamsGPU) == 320, "StreamScatterCombineParamsGPU layout mismatch");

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

struct alignas(16) HalationRingParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t flags = 0; // bit0=per_channel_radii
    uint32_t pad0 = 0;
    float    ring_uv_x[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float    ring_uv_y[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float    alpha_inner[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(HalationRingParamsGPU) == 64, "HalationRingParamsGPU layout mismatch");

struct alignas(16) ScatterCombineParamsGPU {
    uint32_t out_width = 0;
    uint32_t out_height = 0;
    uint32_t turb_near_w = 1;
    uint32_t turb_near_h = 1;
    uint32_t turb_wide_w = 1;
    uint32_t turb_wide_h = 1;
    uint32_t halo_near_w = 1;
    uint32_t halo_near_h = 1;
    uint32_t halo_base_w = 1;
    uint32_t halo_base_h = 1;
    uint32_t flags = 0; // bit0=turb_near, bit1=turb_wide, bit2=halo_near, bit3=halo_base, bit4=has_ret_mat
    uint32_t pad0 = 0;
    float    w_turb_near[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_turb_wide[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_halo_near[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_halo_base[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    ret_row0[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    float    ret_row1[4] = {0.0f, 1.0f, 0.0f, 0.0f};
    float    ret_row2[4] = {0.0f, 0.0f, 1.0f, 0.0f};
};
static_assert(sizeof(ScatterCombineParamsGPU) == 160, "ScatterCombineParamsGPU layout mismatch");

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
    float    halo_weights[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float    direct_weights[4] = {1.0f, 1.0f, 1.0f, 0.0f};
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
static_assert(sizeof(DevelopPreDirParamsGPU) == 240, "DevelopPreDirParamsGPU layout mismatch");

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
    float                  halo_weights[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float                  direct_weights[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    uint32_t               dst_offset_x = 0;
    uint32_t               dst_offset_y = 0;
    uint32_t               grain_origin_x = 0;
    uint32_t               grain_origin_y = 0;
    float                  carrier_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                  carrier_geom[4] = {0.0f, -1.0f, 0.0f, 1.0f};
    EmulsionGrainParamsGPU grain{};
};
static_assert(sizeof(DevelopFinalizeEmulsionU16ParamsGPU) == 208, "DevelopFinalizeEmulsionU16ParamsGPU layout mismatch");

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
    uint32_t               grain_origin_x = 0;
    uint32_t               grain_origin_y = 0;
    float                  direct_weight = 1.0f;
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
    float                  halo_weights[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float                  direct_weights[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float                  carrier_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float                  carrier_geom[4] = {0.0f, -1.0f, 0.0f, 1.0f};
    float                  inline_mtf[4]   = {0.0f, 0.0f, 0.0f, 0.0f}; // xyz = per-channel blur blend, w = bilinear tap offset px (0=off)
    EmulsionGrainParamsGPU grain{};
};
static_assert(sizeof(StreamDevelopParamsGPU) == 176, "StreamDevelopParamsGPU layout mismatch");

// Tables of the real-time stream (UpstreamExposeBaked, StreamBake*, StreamDeliverBakedFrag).
struct alignas(16) ExposeBakeParamsGPU {
    uint32_t size[4]  = {0u, 0u, 0u, 0u};             // nodes along luma, Cb, Cr
    float    range[4] = {0.0f, 1.0f, 0.0f, 1.0f};     // first and last luma sample, first and last chroma sample
};
static_assert(sizeof(ExposeBakeParamsGPU) == 32, "ExposeBakeParamsGPU layout mismatch");

struct alignas(16) ExposeBakedParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t halo_stride = 0;                         // 0 = no reduced halation source
    uint32_t write_half = 0;
    float    inv_size[4] = {0.0f, 0.0f, 0.0f, 0.0f};  // xy = 1 / luma size, zw = chroma siting offset
    float    code_to_table[4] = {1.0f, 0.0f, 1.0f, 0.0f};
    float    gate_rect[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    gate_geom[4] = {-1.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(ExposeBakedParamsGPU) == 80, "ExposeBakedParamsGPU layout mismatch");

struct alignas(16) BakeCurvesParamsGPU {
    uint32_t width = 511u;
    uint32_t curve_n = 256u;
    uint32_t is_mono = 0u;
    uint32_t has_grain = 0u;
    float    logh_min = -4.0f;
    float    logh_max = 3.0f;
    float    grain_scale = 0.0f;
    float    rho = 0.0f;
    float    table_d_max[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    grain_d_max[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    layer_scale[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    dir_lo[4] = {0.0f, 0.0f, 0.0f, 1.0f};    // w = rows per layer
    float    dir_range[4] = {0.0f, 0.0f, 0.0f, 0.0f}; // w = 1 with DIR on
};
static_assert(sizeof(BakeCurvesParamsGPU) == 112, "BakeCurvesParamsGPU layout mismatch");

struct alignas(16) BakeDeliverParamsGPU {
    uint32_t size[4] = {0u, 0u, 0u, 0u};              // xyz = nodes, w = 1: linear output, stored through deliverTableEncode
    float    film[4] = {0.0f, 0.0f, 0.0f, 0.0f};      // x = bleach bypass, y = 1 for monochrome
};
static_assert(sizeof(BakeDeliverParamsGPU) == 32, "BakeDeliverParamsGPU layout mismatch");

struct alignas(16) StreamBakedParamsGPU {
    float    inv_size[4]       = {0.0f, 0.0f, 0.0f, 0.0f};
    float    inline_mtf[4]     = {0.0f, 0.0f, 0.0f, 0.0f};
    float    halo_weights[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float    direct_weights[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    curve_map[4]      = {0.0f, 0.0f, 0.0f, 0.0f};
    float    table_scale[4]    = {1.0f, 1.0f, 1.0f, 0.0f};
    float    table_bias[4]     = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dir_map_scale[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dir_map_bias[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float    grain_geom[4]     = {0.0f, 0.0f, 0.0f, 0.0f}; // x = grain level entries per level, zw = dither offset
    float    grain_mix[4]      = {1.0f, 0.0f, 1.0f, 0.0f};
    float    grain_tile[4]     = {0.0f, 0.0f, 1.0f, 1.0f};
    int32_t  grain_cells[4]    = {0, 0, 0, 1};          // z = cells per row
    uint32_t grain_flags[4]    = {0u, 0u, 0u, 0u};
};
static_assert(sizeof(StreamBakedParamsGPU) == 224, "StreamBakedParamsGPU layout mismatch");

struct alignas(16) PackGrainParamsGPU {
    uint32_t tile_w = 1;
    uint32_t tile_h = 1;
    uint32_t phases = 1;
    uint32_t border = 0;
    float    scale = 1.0f;
    float    bias = 0.0f;
    float    pad1 = 0.0f;
    float    pad2 = 0.0f;
};
static_assert(sizeof(PackGrainParamsGPU) == 32, "PackGrainParamsGPU layout mismatch");

struct alignas(16) StreamScatterTapsParamsGPU {
    uint32_t out_width = 0;
    uint32_t out_height = 0;
    uint32_t flags = 0;
    uint32_t pad0 = 0;
    float    tn_centre[4]    = {1.0f, 1.0f, 1.0f, 0.0f};
    float    tn_inner[4]     = {0.0f, 0.0f, 0.0f, 0.0f};
    float    tn_outer[4]     = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_turb_near[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_turb_wide[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_halo_near[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
    float    w_halo_base[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
    float    ret_row0[4]     = {1.0f, 0.0f, 0.0f, 0.0f};
    float    ret_row1[4]     = {0.0f, 1.0f, 0.0f, 0.0f};
    float    ret_row2[4]     = {0.0f, 0.0f, 1.0f, 0.0f};
    float    halo_weights[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float    direct_weights[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    dir_row0[4]       = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dir_row1[4]       = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dir_row2[4]       = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(StreamScatterTapsParamsGPU) == 256, "StreamScatterTapsParamsGPU layout mismatch");

struct alignas(16) GrainCellsParamsGPU {
    int32_t  origin_x = 0;
    int32_t  origin_y = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t seed = 0;
    uint32_t isotropic = 1u;
    uint32_t mono = 0;
    uint32_t phases = 1;
    float    cell_px[2] = {1.0f, 1.0f};
    float    tile[2] = {1.0f, 1.0f};
    float    border = 0.0f;
    float    pad0 = 0.0f;
    float    pad1 = 0.0f;
    float    pad2 = 0.0f;
};
static_assert(sizeof(GrainCellsParamsGPU) == 64, "GrainCellsParamsGPU layout mismatch");

struct alignas(16) GrainAxesParamsGPU {
    uint32_t count = 0;
    int32_t  origin_x = 0;
    int32_t  origin_y = 0;
    uint32_t pad0 = 0;
    float    cells_per_px[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(GrainAxesParamsGPU) == 32, "GrainAxesParamsGPU layout mismatch");

struct alignas(16) StreamTapBlurParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t pairs = 0;
    uint32_t pad0 = 0;
    float    step_uv[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    centre[4]  = {1.0f, 1.0f, 1.0f, 0.0f};
    float    taps[32][4] = {};                        // xyz = weight per layer, w = distance in texels
};
static_assert(sizeof(StreamTapBlurParamsGPU) == 560, "StreamTapBlurParamsGPU layout mismatch");

struct alignas(16) BakeReleaseParamsGPU {
    uint32_t width = 511u;
    uint32_t curve_n = 256u;
    uint32_t polarity = 0u;
    float    logh_min = -4.0f;
    float    dmax_inv[4]  = {1.0f, 1.0f, 1.0f, 3.0f}; // w = logh_max
    float    dir_kappa[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    dir_gamma[4] = {1.0f, 1.0f, 1.0f, 0.0f};
};
static_assert(sizeof(BakeReleaseParamsGPU) == 64, "BakeReleaseParamsGPU layout mismatch");

struct alignas(16) PreDirBakedParamsGPU {
    uint32_t width = 0;
    uint32_t height = 0;
    float    curve_scale = 0.0f;
    float    curve_bias = 0.0f;
    float    halo_weights[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float    direct_weights[4] = {1.0f, 1.0f, 1.0f, 0.0f};
    float    dir_row0[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dir_row1[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float    dir_row2[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(PreDirBakedParamsGPU) == 96, "PreDirBakedParamsGPU layout mismatch");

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
    float    chroma_width = 1.0f;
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
    float    glare_strength = 0.0f;
    uint32_t glare_width = 0;
    uint32_t glare_height = 0;
    uint32_t pad0 = 0;
    uint32_t pad1 = 0;
    float    filter_row0[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    float    filter_row1[4] = {0.0f, 1.0f, 0.0f, 0.0f};
    float    filter_row2[4] = {0.0f, 0.0f, 1.0f, 0.0f};
    float    mean_scene_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(LensPreGateParamsGPU) == 112, "LensPreGateParamsGPU layout mismatch");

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
    if (out.two_scale && out.secondary_radius > out.primary_radius) {
        // Always keep the wider scale as primary so one code path serves both orders.
        for (int c = 0; c < 3; ++c) {
            std::swap(out.primary_px[c], out.secondary_px[c]);
            out.share[c] = 1.0f - out.share[c];
        }
        std::swap(out.primary_radius, out.secondary_radius);
    }
    if (out.primary_radius == 0) out.two_scale = false;
    return out;
}

inline StreamMtf2DParamsGPU buildStreamBlur2DParams(uint32_t width,
                                                    uint32_t height,
                                                    const float sigma_px[3],
                                                    int32_t radius) noexcept {
    StreamMtf2DParamsGPU p{};
    p.width            = width;
    p.height           = height;
    p.primary_radius   = std::clamp(radius, 1, 6);
    p.secondary_radius = 0;
    p.two_scale        = 0u;
    p.write_half       = 0u;
    for (int c = 0; c < 3; ++c) {
        p.share[c] = 1.0f;
        float sumP = computeGaussianTapWeightCPU(sigma_px[c], 0);
        float wp[7] = {sumP, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f};
        for (int k = 1; k <= p.primary_radius; ++k) {
            wp[k] = computeGaussianTapWeightCPU(sigma_px[c], k);
            sumP += 2.0f * wp[k];
        }
        const float invP = 1.0f / std::max(sumP, 1e-12f);
        for (int k = 0; k < 7; ++k) p.w_prim[k][c] = wp[k] * invP;
        p.w_sec[0][c] = 1.0f;
    }
    while (p.primary_radius > 1 &&
           std::max({p.w_prim[p.primary_radius][0], p.w_prim[p.primary_radius][1], p.w_prim[p.primary_radius][2]}) < 1e-5f) {
        --p.primary_radius;
    }
    return p;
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
    p.primary_radius   = std::clamp(mtf.primary_radius, 1, 6);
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
        float wp[7] = {sumP, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f};
        for (int k = 1; k <= p.primary_radius; ++k) {
            wp[k] = computeGaussianTapWeightCPU(mtf.primary_px[c], k);
            sumP += 2.0f * wp[k];
        }
        const float invP = 1.0f / std::max(sumP, 1e-12f);
        for (int k = 0; k < 7; ++k) p.w_prim[k][c] = wp[k] * invP;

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
// Matches emulsion MTF (and optional output-medium MTF/DoG) across DC..Nyquist within <= max_err (0.10)
// max 2D MTF error for 4K streaming, eliminating the full-res 149 MB MTF compute pass (~3.5-15 ms saved!).
inline bool fitInlineBilinearMtf(const ResolvedEmulsionMtf& mtf,
                                 float out_wb_and_d[4],
                                 const float* med_weights_5 = nullptr,
                                 int med_radius = 0,
                                 bool med_sharpen = false,
                                 float max_err = 0.10f) noexcept {
    out_wb_and_d[0] = out_wb_and_d[1] = out_wb_and_d[2] = out_wb_and_d[3] = 0.0f;
    if (mtf.primary_radius <= 0 && med_radius <= 0) return false;
    if (mtf.primary_radius > 12) return false;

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

    float medMtf2D[kFreqs];
    for (int fi = 0; fi < kFreqs; ++fi) {
        if (med_weights_5 && med_radius > 0) {
            const float f = static_cast<float>(fi + 1) * 0.02f;
            float m1d = med_weights_5[0];
            const int mr = std::min(med_radius, 4);
            for (int k = 1; k <= mr; ++k) {
                m1d += 2.0f * med_weights_5[k] * std::cos(kTwoPi * f * static_cast<float>(k));
            }
            medMtf2D[fi] = m1d * m1d;
        } else {
            medMtf2D[fi] = 1.0f;
        }
    }

    for (int c = 0; c < 3; ++c) {
        const float sh = mtf.two_scale ? std::clamp(mtf.share[c], 0.0f, 1.0f) : 1.0f;
        for (int fi = 0; fi < kFreqs; ++fi) {
            const float f = static_cast<float>(fi + 1) * 0.02f;
            const float m1 = (mtf.primary_radius > 0) ? evalGaussMtf1D(mtf.primary_px[c], mtf.primary_radius, f) : 1.0f;
            const float m2 = (mtf.primary_radius > 0 && mtf.two_scale)
                ? evalGaussMtf1D(mtf.secondary_px[c], mtf.secondary_radius, f) : 1.0f;
            const float em = (mtf.primary_radius > 0) ? (sh * (m1 * m1) + (1.0f - sh) * (m2 * m2)) : 1.0f;
            exactMtf[c][fi] = em * medMtf2D[fi];
        }
    }

    const float wbMin = med_sharpen ? -0.50f : 0.0f;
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
            const float wb = std::clamp(num / std::max(den, 1e-12f), wbMin, 1.0f);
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
    if (bestErr > max_err) return false;
    out_wb_and_d[0] = bestWb[0];
    out_wb_and_d[1] = bestWb[1];
    out_wb_and_d[2] = bestWb[2];
    out_wb_and_d[3] = bestTd;
    return true;
}

// Decomposes a wide 4K emulsion MTF (primary sigma >= 1.25 px) into:
//   - Wide lobe folded onto Tier-A (half-res 1920x1080) with exact variance compensation (rad <= 4),
//   - Residual fine lobe (+ optional medium MTF) fitted to 5-tap inline bilinear MTF!
// Eliminates 4-pass 4K separable blur (~15 ms -> 0 ms) while preserving exact uniform-field energy.
struct WideMtfTierASplit {
    bool  active = false;
    float wide_share[3] = {0.0f, 0.0f, 0.0f};
    float tier_a_sigma[3] = {0.0f, 0.0f, 0.0f};
    int32_t tier_a_radius = 0;
    float inline_mtf[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};

inline WideMtfTierASplit trySplitWideMtfToTierA(const ResolvedEmulsionMtf& mtf,
                                                float med_sigma_px,
                                                const float* med_weights_5,
                                                int med_radius,
                                                bool med_sharpen) noexcept {
    WideMtfTierASplit out{};
    if (mtf.primary_radius <= 0) return out;

    ResolvedEmulsionMtf fine{};
    bool anyWide = false;
    float maxSigA = 0.0f;
    float fineMax1 = 0.0f, fineMax2 = 0.0f;
    for (int c = 0; c < 3; ++c) {
        const float sh = mtf.two_scale ? std::clamp(mtf.share[c], 0.0f, 1.0f) : 1.0f;
        const float p = mtf.primary_px[c];
        const float s = mtf.two_scale ? mtf.secondary_px[c] : 0.0f;
        const float effWide = (!med_sharpen && med_sigma_px > 0.05f)
            ? std::sqrt(p * p + med_sigma_px * med_sigma_px) : p;
        if (effWide >= 1.05f && sh > 1e-4f) {
            anyWide = true;
            out.wide_share[c] = sh;
            const float sigA = std::sqrt(std::max((effWide * 0.5f) * (effWide * 0.5f) - 0.1875f, 0.0f));
            out.tier_a_sigma[c] = sigA;
            maxSigA = std::max(maxSigA, sigA);
            if (sh < 0.999f) {
                fine.primary_px[c] = s;
                fine.share[c] = 1.0f;
                fineMax1 = std::max(fineMax1, s);
            } else {
                fine.primary_px[c] = 0.0f;
                fine.share[c] = 1.0f;
            }
        } else {
            out.wide_share[c] = 0.0f;
            out.tier_a_sigma[c] = 0.0f;
            fine.primary_px[c] = p;
            fine.share[c] = sh;
            fineMax1 = std::max(fineMax1, p);
            if (mtf.two_scale && sh < 1.0f) {
                fine.two_scale = true;
                fine.secondary_px[c] = s;
                fineMax2 = std::max(fineMax2, s);
            }
        }
    }
    if (!anyWide || maxSigA > 1.65f) return out;
    out.tier_a_radius = (maxSigA > 0.05f) ? clampCeilToInt(3.0f * maxSigA, 1, 4) : 0;
    fine.primary_radius = (fineMax1 > 0.05f) ? clampCeilToInt(3.0f * fineMax1, 1, 12) : 0;
    fine.secondary_radius = (fine.two_scale && fineMax2 > 0.05f) ? clampCeilToInt(3.0f * fineMax2, 1, 12) : 0;
    if (fine.primary_radius == 0) fine.two_scale = false;

    if (fine.primary_radius > 0 || med_radius > 0) {
        if (!fitInlineBilinearMtf(fine, out.inline_mtf, med_weights_5, med_radius, med_sharpen)) {
            return {};
        }
    }
    out.active = true;
    return out;
}

// Shared physical parameter resolution helpers (single source of truth for Still & Stream!)
struct ResolvedHalationParams {
    // Summary scalars (for inspection / backward-compatible tests)
    float base_halo_mm = 0.35f;
    float weights_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float mono_weight = 0.0f;
    float near_halo_mm = 0.0f;
    float near_share   = 0.0f;
    float return_matrix[9] = {1.0f, 0.0f, 0.0f,
                              0.0f, 1.0f, 0.0f,
                              0.0f, 0.0f, 1.0f};
    bool  has_return_matrix = false;

    // Physical per-channel multi-layer halation solver outputs:
    float r_nominal[4]       = {0.0f, 0.0f, 0.0f, 0.0f};
    float r_live[4]          = {0.0f, 0.0f, 0.0f, 0.0f};
    float w_inner[4]         = {0.0f, 0.0f, 0.0f, 0.0f};
    float w_ring[4]          = {0.0f, 0.0f, 0.0f, 0.0f};
    float w_tail[4]          = {1.0f, 1.0f, 1.0f, 0.0f};
    float near_share_rgb[4]  = {0.0f, 0.0f, 0.0f, 0.0f};
    float alpha_inner_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float r_ring_mm[4]       = {0.0f, 0.0f, 0.0f, 0.0f};
    float sigma_ring_mm[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float sigma_tail_mm[4]   = {0.14f, 0.14f, 0.14f, 0.0f};

    bool  ring_active           = false;
    bool  near_lobe_active      = false;
    bool  base_lobe_active      = false;
    bool  use_spectral_halo_lut = false;
    uint64_t halo_sens_hash     = 0;
    std::array<core::Spectrum81, 3> halo_spectral_sensitivities{};
};

inline ResolvedHalationParams resolveEffectiveHalation(const assets::ResolvedFilmStock& stock,
                                                       const FilmSimulateParams& sim) noexcept {
    ResolvedHalationParams out{};
    const float stockHaloMM = (!stock.halo_components_mm.empty() && stock.halo_components_mm.back() > 0.0f)
        ? stock.halo_components_mm.back() : 0.14f;
    const float thickScale = std::clamp(sim.base_thickness_scale, 0.25f, 4.0f);
    const float hazeMM = (sim.halation_haze_mm > 0.0f) ? sim.halation_haze_mm : 0.0f;
    out.base_halo_mm = std::hypot(stockHaloMM * thickScale, hazeMM);
    if (!sim.enable_halation) return out;

    const bool isMono = (stock.material && stock.material->layout == core::DensityLayout::MonoSilver);
    const bool isRev  = (stock.material && stock.material->polarity == core::FilmPolarity::Positive);

    // Build physical optical stack specification from resolved stock + pack metadata.
    physics::FilmOpticalStackSpec spec{};
    spec.stock_hash = (stock.material ? stock.material->content_hash : 0ull)
                    ^ (stock.runtime_revision * 0x9e3779b97f4a7c15ull);
    spec.is_monochrome               = isMono;
    spec.is_reversal                 = isRev;
    spec.reference_illuminant_kelvin = stock.reference_illuminant_kelvin;
    spec.backing_kind                = static_cast<physics::BackingKind>(std::min<uint8_t>(stock.backing_kind, 5u));
    spec.base_thickness_um           = stock.base_thickness_um;
    spec.base_refractive_index       = stock.base_refractive_index;
    spec.base_haze_sigma_mm          = stock.base_haze_sigma_mm;
    spec.emulsion_depths_um          = stock.emulsion_depths_um;
    spec.has_backing_absorber        = stock.has_backing_absorber;
    spec.backing_absorber_od         = stock.backing_absorber_od;
    spec.spectral_sensitivities      = stock.spectral_sensitivities;
    if (stock.material) {
        spec.base_mask_spectrum = stock.material->base_mask_spectrum;
    }
    spec.has_stack_params = stock.has_halo_stack_params;
    spec.stack_params     = stock.halo_stack_params;

    if (stock.has_halo_strength_rgb) {
        for (int c = 0; c < 3; ++c) spec.nominal_halo_strength[c] = std::max(stock.halo_strength_rgb[c], 0.0f);
    } else {
        float sumHaloW = 0.0f;
        for (float hw : stock.halo_weights) sumHaloW += std::max(hw, 0.0f);
        if (sumHaloW > 0.0f) {
            spec.nominal_halo_strength[0] = sumHaloW;
            spec.nominal_halo_strength[1] = isMono ? sumHaloW : (sumHaloW * 0.05f);
            spec.nominal_halo_strength[2] = isMono ? sumHaloW : 0.0f;
        }
    }
    spec.legacy_base_mm = stockHaloMM;
    if (stock.halo_components_mm.size() >= 2 && stock.halo_components_mm[0] > 0.0f) {
        spec.legacy_near_mm = stock.halo_components_mm[0];
        if (stock.halo_weights.size() >= 2) {
            const float w0 = std::max(stock.halo_weights[0], 0.0f);
            const float w1 = std::max(stock.halo_weights[1], 0.0f);
            if (w0 + w1 > 1e-8f) spec.legacy_near_share = std::clamp(w0 / (w0 + w1), 0.0f, 0.95f);
        }
    }

    physics::HalationLiveControls ctrl{};
    ctrl.anti_halation_scale            = sim.anti_halation_scale;
    ctrl.base_thickness_scale           = sim.base_thickness_scale;
    ctrl.pressure_plate_reflectance     = sim.pressure_plate_reflectance;
    ctrl.halation_haze_mm               = sim.halation_haze_mm;
    ctrl.halation_scale                 = sim.halation_scale;
    ctrl.halation_return_ratio          = sim.halation_return_ratio;
    ctrl.halation_source_colour         = sim.halation_source_colour;
    ctrl.halation_near_share            = sim.halation_near_share;
    ctrl.halation_rgb_gain              = sim.halation_rgb_gain;
    ctrl.base_thickness_um_override     = sim.base_thickness_um_override;
    ctrl.base_refractive_index_override = sim.base_refractive_index_override;
    ctrl.base_support_mode              = static_cast<physics::BaseSupportMode>(std::min<uint32_t>(sim.base_support_mode, 2u));

    const physics::SolvedHalationPhysics solved = physics::solvePhysicalHalationCached(spec, ctrl);

    for (int c = 0; c < 3; ++c) {
        out.r_nominal[c]     = solved.r_nominal[c];
        out.r_live[c]        = solved.r_live[c];
        out.w_inner[c]       = solved.w_inner[c];
        out.w_ring[c]        = solved.w_ring[c];
        out.w_tail[c]        = solved.w_tail[c];
        const float nearS    = std::clamp(solved.w_inner[c] + solved.w_ring[c], 0.0f, 1.0f);
        out.near_share_rgb[c]  = nearS;
        out.alpha_inner_rgb[c] = (nearS > 1e-6f) ? std::clamp(solved.w_inner[c] / nearS, 0.0f, 1.0f) : 1.0f;
        out.r_ring_mm[c]       = solved.r_ring_mm[c];
        out.sigma_ring_mm[c]   = solved.sigma_ring_mm[c];
        out.sigma_tail_mm[c]   = solved.sigma_tail_mm[c];
        const float dNorm      = 1.0f + std::min(solved.r_live[c], solved.r_nominal[c]);
        out.weights_rgb[c]     = solved.r_live[c] / std::max(dNorm, 1e-6f);
    }
    out.mono_weight           = out.weights_rgb[0];
    out.ring_active           = solved.ring_active;
    out.near_lobe_active      = solved.near_lobe_active;
    out.base_lobe_active      = solved.base_lobe_active;
    out.use_spectral_halo_lut = solved.use_spectral_halo_lut;
    out.halo_sens_hash        = solved.halo_sens_hash;
    out.halo_spectral_sensitivities = solved.halo_spectral_sensitivities;

    out.base_halo_mm = solved.sigma_tail_mm[0];
    out.near_share   = out.near_lobe_active ? out.near_share_rgb[0] : 0.0f;
    out.near_halo_mm = out.near_lobe_active
        ? (out.ring_active ? std::hypot(solved.r_ring_mm[0], solved.sigma_ring_mm[0]) : solved.sigma_ring_mm[0])
        : 0.0f;

    // When true 81-band spectral halation launch LUT is active, cross-band behavior comes directly
    // from S_c(lambda) * F_c(lambda) rather than a post-hoc flat-field 3x3 matrix bleed.
    // Only fall back to legacy halo_return_matrix_3x3 when spectral launch is inactive.
    if (!isMono && !out.use_spectral_halo_lut && stock.has_halo_return_matrix) {
        bool nonIdentity = false;
        for (int row = 0; row < 3; ++row) {
            float v[3] = {
                std::max(stock.halo_return_matrix_3x3[row * 3 + 0], 0.0f),
                std::max(stock.halo_return_matrix_3x3[row * 3 + 1], 0.0f),
                std::max(stock.halo_return_matrix_3x3[row * 3 + 2], 0.0f),
            };
            const float rowSum = v[0] + v[1] + v[2];
            for (int col = 0; col < 3; ++col) {
                const float norm = (rowSum > 1e-8f) ? (v[col] / rowSum) : ((col == row) ? 1.0f : 0.0f);
                out.return_matrix[row * 3 + col] = norm;
                if (col != row && norm > 1e-4f) nonIdentity = true;
            }
        }
        out.has_return_matrix = nonIdentity;
    }
    return out;
}

// Frieser two-tier emulsion turbidity / irradiation skirt (pure emulsion scatter, gated by enable_mtf).
struct ResolvedEmulsionTurbidity {
    float near_mm[4]     = {0.0f, 0.0f, 0.0f, 0.0f};
    float wide_mm[4]     = {0.0f, 0.0f, 0.0f, 0.0f};
    float near_share[4]  = {0.65f, 0.65f, 0.65f, 0.65f};
    float weights_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float mono_weight    = 0.0f;
    bool  active         = false;
};

inline ResolvedEmulsionTurbidity resolveEmulsionTurbidity(const assets::ResolvedFilmStock& stock,
                                                          bool enable_mtf,
                                                          float glow_scale = 1.0f) noexcept {
    ResolvedEmulsionTurbidity out{};
    if (!enable_mtf) return out;
    // The user's multiple of the stock's scatter: 0 switches the skirt off, and 2 scatters twice the
    // share twice as far. The share alone only brightens a rim a few hundredths of a millimetre wide,
    // which a whole photograph hardly shows, so the reach grows with it.
    const float glow = std::isfinite(glow_scale) ? std::clamp(glow_scale, 0.0f, 2.0f) : 1.0f;
    if (glow <= 0.0f) return out;
    const bool isMono = (stock.material && stock.material->layout == core::DensityLayout::MonoSilver);
    for (int c = 0; c < 3; ++c) {
        const int ci = isMono ? 0 : c;
        const float w  = std::clamp(std::clamp(stock.turb_strength_rgb[ci], 0.0f, 0.45f) * glow, 0.0f, 0.75f);
        const float sn = std::max(stock.turb_near_sigma_mm[ci], 0.0f) * glow;
        const float sw = std::max(stock.turb_wide_sigma_mm[ci], 0.0f) * glow;
        const float sh = std::clamp(stock.turb_near_share[ci], 0.0f, 1.0f);
        if (w > 1e-6f && (sn > 1e-6f || sw > 1e-6f)) {
            out.near_mm[c]     = sn;
            out.wide_mm[c]     = sw;
            out.near_share[c]  = sh;
            out.weights_rgb[c] = w;
            out.active         = true;
        }
    }
    out.mono_weight = out.weights_rgb[0];
    return out;
}

// Unified baseline-normalized additive combination of Frieser emulsion turbidity + physical
// 3-component base-reflection halation (sub-critical inner disk + TIR ring + multi-bounce tail):
//   d_norm[c] = 1 + min(r_live[c], r_nominal[c])
//   directW[c]  = (1 - w_T[c]) / d_norm[c]
//   scatterW[c] = (w_T[c] + r_live[c]) / d_norm[c]
//   E_total = directW * E_fine + scatterW * (w_tn*E_tn + w_tw*E_tw + w_hn*E_hn + w_hb*E_hb)
// At nominal/reduced halation (r <= r_0), directW + scatterW == 1.0 identically (0/255 uniform invariance).
// When excess reflected photons open (r > r_0: remjet stripped, pressure plate, halation_scale > 1),
// directW stays locked at (1 - w_T)/(1 + r_0) so sharp direct cores are never darkened or softened!
struct ResolvedOpticalScatter {
    ResolvedEmulsionTurbidity turb{};
    ResolvedHalationParams    halo{};
    float direct_weights_rgb[4]  = {1.0f, 1.0f, 1.0f, 0.0f};
    float scatter_weights_rgb[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float direct_mono_weight     = 1.0f;
    float scatter_mono_weight    = 0.0f;
    // Compatibility aliases matching scatter_weights_rgb / scatter_mono_weight
    float total_weights_rgb[4]   = {0.0f, 0.0f, 0.0f, 0.0f};
    float total_mono_weight      = 0.0f;
    float w_turb_near[4]         = {0.0f, 0.0f, 0.0f, 0.0f};
    float w_turb_wide[4]         = {0.0f, 0.0f, 0.0f, 0.0f};
    float w_halo_near[4]         = {0.0f, 0.0f, 0.0f, 0.0f};
    float w_halo_base[4]         = {1.0f, 1.0f, 1.0f, 0.0f};
    bool  active_turb_near       = false;
    bool  active_turb_wide       = false;
    bool  active_halo_near       = false;
    bool  active_halo_base       = false;
    bool  any_active             = false;
};

inline ResolvedOpticalScatter resolveOpticalScatter(const assets::ResolvedFilmStock& stock,
                                                    const FilmSimulateParams& sim) noexcept {
    ResolvedOpticalScatter out{};
    out.turb = resolveEmulsionTurbidity(stock, sim.enable_mtf, sim.emulsion_glow_scale);
    out.halo = resolveEffectiveHalation(stock, sim);
    const bool isMono = (stock.material && stock.material->layout == core::DensityLayout::MonoSilver);

    for (int c = 0; c < 3; ++c) {
        const float wT    = isMono ? out.turb.mono_weight : out.turb.weights_rgb[c];
        const float r0    = isMono ? out.halo.r_nominal[0] : out.halo.r_nominal[c];
        const float rLive = isMono ? out.halo.r_live[0]    : out.halo.r_live[c];
        const float dNorm = 1.0f + std::min(std::max(rLive, 0.0f), std::max(r0, 0.0f));
        const float sT    = out.turb.near_share[c];
        const float sH    = out.halo.near_lobe_active ? out.halo.near_share_rgb[isMono ? 0 : c] : 0.0f;

        const float aTN = wT * sT;
        const float aTW = wT * (1.0f - sT);
        const float aHN = rLive * sH;
        const float aHB = rLive * (1.0f - sH);
        const float sum = aTN + aTW + aHN + aHB;

        out.direct_weights_rgb[c]  = (1.0f - wT) / dNorm;
        out.scatter_weights_rgb[c] = sum / dNorm;
        out.total_weights_rgb[c]   = out.scatter_weights_rgb[c];

        if (sum > 1e-7f) {
            const float inv = 1.0f / sum;
            out.w_turb_near[c] = aTN * inv;
            out.w_turb_wide[c] = aTW * inv;
            out.w_halo_near[c] = aHN * inv;
            out.w_halo_base[c] = aHB * inv;
            if (aTN > 1e-7f) out.active_turb_near = true;
            if (aTW > 1e-7f) out.active_turb_wide = true;
            if (aHN > 1e-7f) out.active_halo_near = true;
            if (aHB > 1e-7f) out.active_halo_base = true;
            out.any_active = true;
        } else {
            out.w_turb_near[c] = 0.0f;
            out.w_turb_wide[c] = 0.0f;
            out.w_halo_near[c] = 0.0f;
            out.w_halo_base[c] = 1.0f;
        }
    }
    out.direct_mono_weight  = out.direct_weights_rgb[0];
    out.scatter_mono_weight = out.scatter_weights_rgb[0];
    out.total_mono_weight   = out.scatter_mono_weight;
    return out;
}

// Shared 3-tier global optical scatter pyramid topology (identical across StillSession & StreamSession):
//   Tier A (<= 2048 px): Frieser turbidity near skirt (10-25 um) + combined scatter output when active
//   Tier B (<= 1024 px): Frieser turbidity wide skirt (30-65 um) + near base-reflection halation (35 um)
//   Tier C (<=  512 px): Wide base-reflection halation (140+ um)
struct ScatterPyramidTopology {
    uint32_t stride_a = 1u;
    uint32_t tier_a_w = 0u;
    uint32_t tier_a_h = 0u;
    bool     has_b_ds = false;
    uint32_t stride_b = 1u;
    uint32_t tier_b_w = 0u;
    uint32_t tier_b_h = 0u;
    struct DsStep { uint32_t src_w = 0, src_h = 0, dst_w = 0, dst_h = 0; };
    std::vector<DsStep> b_to_c_steps;
    uint32_t stride_c = 1u;
    uint32_t tier_c_w = 0u;
    uint32_t tier_c_h = 0u;
};

inline ScatterPyramidTopology computeScatterPyramidTopology(uint32_t full_w, uint32_t full_h) {
    ScatterPyramidTopology t{};
    if (full_w == 0 || full_h == 0) return t;
    const uint32_t maxDim = std::max(full_w, full_h);
    uint32_t sA = 1u;
    while ((maxDim + sA - 1u) / sA > 2048u) sA *= 2u;
    t.stride_a = sA;
    t.tier_a_w = std::max(1u, (full_w + sA - 1u) / sA);
    t.tier_a_h = std::max(1u, (full_h + sA - 1u) / sA);

    if (std::max(t.tier_a_w, t.tier_a_h) > 1024u && t.tier_a_w >= 32u && t.tier_a_h >= 32u) {
        t.has_b_ds = true;
        t.stride_b = sA * 2u;
        t.tier_b_w = std::max((t.tier_a_w + 1u) / 2u, 16u);
        t.tier_b_h = std::max((t.tier_a_h + 1u) / 2u, 16u);
    } else {
        t.has_b_ds = false;
        t.stride_b = sA;
        t.tier_b_w = t.tier_a_w;
        t.tier_b_h = t.tier_a_h;
    }

    uint32_t curW = t.tier_b_w;
    uint32_t curH = t.tier_b_h;
    uint32_t curS = t.stride_b;
    while ((std::max(curW, curH) > 512u || (curS == 1u && t.b_to_c_steps.empty())) && curW >= 32u && curH >= 32u) {
        const uint32_t nw = std::max((curW + 1u) / 2u, 16u);
        const uint32_t nh = std::max((curH + 1u) / 2u, 16u);
        t.b_to_c_steps.push_back({curW, curH, nw, nh});
        curW = nw;
        curH = nh;
        curS *= 2u;
    }
    t.tier_c_w = curW;
    t.tier_c_h = curH;
    t.stride_c = curS;
    return t;
}

// Shrink a Gaussian blur sigma (in tier pixels) by the blur the pyramid itself adds, so the lobe
// keeps its width in millimetres at every image size: the S x S box of the downsample, variance
// (1 - 1/S^2) / 12, and the bilinear read back up to full size, variance (1 - 1/S^2) / 6.
inline float compensateBoxDownsampleSigma(float target_sig_tier, uint32_t effective_stride) noexcept {
    if (target_sig_tier <= 0.0f) return 0.0f;
    if (effective_stride <= 1u) return target_sig_tier;
    const float invS = 1.0f / static_cast<float>(effective_stride);
    const float pyramidVarTier = (1.0f - invS * invS) * (1.0f / 12.0f + 1.0f / 6.0f);
    const float remVar = target_sig_tier * target_sig_tier - pyramidVarTier;
    return (remVar > 1e-6f) ? std::sqrt(remVar) : 0.0f;
}

inline ScatterCombineParamsGPU buildScatterCombineParams(const ResolvedOpticalScatter& scatter,
                                                         uint32_t out_w, uint32_t out_h,
                                                         uint32_t tn_w, uint32_t tn_h,
                                                         uint32_t tw_w, uint32_t tw_h,
                                                         uint32_t hn_w, uint32_t hn_h,
                                                         uint32_t hb_w, uint32_t hb_h) noexcept {
    ScatterCombineParamsGPU p{};
    p.out_width   = out_w;
    p.out_height  = out_h;
    p.turb_near_w = std::max(tn_w, 1u);
    p.turb_near_h = std::max(tn_h, 1u);
    p.turb_wide_w = std::max(tw_w, 1u);
    p.turb_wide_h = std::max(tw_h, 1u);
    p.halo_near_w = std::max(hn_w, 1u);
    p.halo_near_h = std::max(hn_h, 1u);
    p.halo_base_w = std::max(hb_w, 1u);
    p.halo_base_h = std::max(hb_h, 1u);
    p.flags = (scatter.active_turb_near ? 1u : 0u)
            | (scatter.active_turb_wide ? 2u : 0u)
            | (scatter.active_halo_near ? 4u : 0u)
            | (scatter.active_halo_base ? 8u : 0u)
            | (scatter.halo.has_return_matrix ? 16u : 0u);
    for (int c = 0; c < 3; ++c) {
        p.w_turb_near[c] = scatter.w_turb_near[c];
        p.w_turb_wide[c] = scatter.w_turb_wide[c];
        p.w_halo_near[c] = scatter.w_halo_near[c];
        p.w_halo_base[c] = scatter.w_halo_base[c];
        p.ret_row0[c]    = scatter.halo.return_matrix[0 + c];
        p.ret_row1[c]    = scatter.halo.return_matrix[3 + c];
        p.ret_row2[c]    = scatter.halo.return_matrix[6 + c];
    }
    return p;
}

inline StreamScatterCombineParamsGPU buildStreamScatterCombineParams(
    const ResolvedOpticalScatter& scatter,
    uint32_t out_w, uint32_t out_h,
    bool blur_tn_inline,
    const float tn_sigma[3], int32_t tn_radius,
    const WideMtfTierASplit* mtf_wide,
    float out_effective_direct_w[4],
    float out_effective_halo_w[4]) noexcept {
    StreamScatterCombineParamsGPU p{};
    p.out_width  = out_w;
    p.out_height = out_h;
    p.tn_radius  = blur_tn_inline ? std::clamp(tn_radius, 0, 4) : 0;
    const bool hasMw = (mtf_wide != nullptr && mtf_wide->active);
    p.mw_radius  = hasMw ? std::clamp(mtf_wide->tier_a_radius, 0, 4) : 0;
    p.flags = (scatter.active_turb_near ? 1u : 0u)
            | (scatter.active_turb_wide ? 2u : 0u)
            | (scatter.active_halo_near ? 4u : 0u)
            | (scatter.active_halo_base ? 8u : 0u)
            | (scatter.halo.has_return_matrix ? 16u : 0u)
            | ((blur_tn_inline && p.tn_radius > 0) ? 32u : 0u)
            | (hasMw ? 64u : 0u);

    auto fillGauss5 = [](float dst[5][4], const float sig[3], int32_t& rad) {
        if (rad <= 0) return;
        for (int c = 0; c < 3; ++c) {
            float sum = computeGaussianTapWeightCPU(sig[c], 0);
            float w[5] = {sum, 0.0f, 0.0f, 0.0f, 0.0f};
            for (int k = 1; k <= rad; ++k) {
                w[k] = computeGaussianTapWeightCPU(sig[c], k);
                sum += 2.0f * w[k];
            }
            const float inv = 1.0f / std::max(sum, 1e-12f);
            for (int k = 0; k < 5; ++k) dst[k][c] = w[k] * inv;
        }
        while (rad > 1 && std::max({dst[rad][0], dst[rad][1], dst[rad][2]}) < 1e-5f) --rad;
    };
    if ((p.flags & 32u) != 0u) fillGauss5(p.w_tn, tn_sigma, p.tn_radius);
    if (hasMw && p.mw_radius > 0) fillGauss5(p.w_mw, mtf_wide->tier_a_sigma, p.mw_radius);

    for (int c = 0; c < 3; ++c) {
        const float wDir  = scatter.direct_weights_rgb[c];
        const float wScat = scatter.scatter_weights_rgb[c];
        const float wWide = hasMw ? std::clamp(mtf_wide->wide_share[c], 0.0f, 1.0f) : 0.0f;
        const float wDirEff  = wDir * (1.0f - wWide);
        const float wScatEff = wScat + wDir * wWide;
        out_effective_direct_w[c] = wDirEff;
        out_effective_halo_w[c]   = wScatEff;
        const float scatScale = (wScatEff > 1e-7f) ? (wScat / wScatEff) : 1.0f;
        const float wideScale = (wScatEff > 1e-7f) ? ((wDir * wWide) / wScatEff) : 0.0f;
        p.w_turb_near[c] = scatter.w_turb_near[c] * scatScale;
        p.w_turb_wide[c] = scatter.w_turb_wide[c] * scatScale;
        p.w_halo_near[c] = scatter.w_halo_near[c] * scatScale;
        p.w_halo_base[c] = scatter.w_halo_base[c] * scatScale;
        p.w_mtf_wide[c]  = wideScale;
        p.ret_row0[c]    = scatter.halo.return_matrix[0 + c];
        p.ret_row1[c]    = scatter.halo.return_matrix[3 + c];
        p.ret_row2[c]    = scatter.halo.return_matrix[6 + c];
    }
    out_effective_direct_w[3] = 0.0f;
    out_effective_halo_w[3]   = 0.0f;
    return p;
}

inline HalationRingParamsGPU buildHalationRingParams(const ResolvedHalationParams& halo,
                                                     uint32_t width, uint32_t height,
                                                     float gate_width_mm) noexcept {
    HalationRingParamsGPU p{};
    p.width  = std::max(width, 1u);
    p.height = std::max(height, 1u);
    const float gateW   = std::max(gate_width_mm, 1.0f);
    const float pxPerMM = static_cast<float>(p.width) / gateW;
    const float invW    = 1.0f / static_cast<float>(p.width);
    const float invH    = 1.0f / static_cast<float>(p.height);

    float rLiveMax = 0.0f;
    int   domCh    = 0;
    for (int c = 0; c < 3; ++c) {
        if (halo.r_live[c] > rLiveMax) {
            rLiveMax = halo.r_live[c];
            domCh    = c;
        }
    }
    // Only consider channels carrying >= 5% of peak halation return when deciding whether
    // chromatic per-channel ring taps (73 fetches/px vs 25) are visually warranted.
    const float sigThresh = std::max(1e-6f, 0.05f * rLiveMax);

    float rMin = 1e9f, rMax = 0.0f;
    for (int c = 0; c < 3; ++c) {
        const float rPx = std::max(halo.r_ring_mm[c], 0.0f) * pxPerMM;
        p.ring_uv_x[c]   = rPx * invW;
        p.ring_uv_y[c]   = rPx * invH; // Isotropic pixel pitch keeps circular rings round at every aspect ratio!
        p.alpha_inner[c] = std::clamp(halo.alpha_inner_rgb[c], 0.0f, 1.0f);
        if (halo.r_live[c] > sigThresh && rPx > 1e-4f) {
            rMin = std::min(rMin, rPx);
            rMax = std::max(rMax, rPx);
        }
    }
    // Enable per-channel chromatic dispersion path only when significant active channels differ by > 2%
    if (rMax > 1e-4f && rMin < 1e8f && (rMax - rMin) > 0.02f * rMax) {
        p.flags = 1u;
    } else {
        // Shared 25-tap path reads ring_uv_x.x / ring_uv_y.x: use dominant channel's exact caustic radius
        p.ring_uv_x[0] = p.ring_uv_x[domCh];
        p.ring_uv_y[0] = p.ring_uv_y[domCh];
    }
    return p;
}

// A Gaussian per layer as bilinear taps: one on the centre texel, one on each of the first
// `singles` neighbours, and from there out one between every two texels. The layers' widths differ by up to four times but they share
// the tap positions, so a pair is split between its texels as the layers' mean is; the pair's sum, and
// the texels near the centre that carry most of a narrow layer, are exact for every layer. Texels past the last
// pair allowed are folded into it.
inline StreamTapBlurParamsGPU buildStreamTapBlurParams(uint32_t width, uint32_t height, bool vertical,
                                                       const float sigma[3], int radius, int maxPairs = 32, int singles = 1) noexcept {
    StreamTapBlurParamsGPU p{};
    p.width      = width;
    p.height     = height;
    p.step_uv[2] = 1.0f / static_cast<float>(std::max(width, 1u));
    p.step_uv[3] = 1.0f / static_cast<float>(std::max(height, 1u));
    p.step_uv[vertical ? 1 : 0] = p.step_uv[vertical ? 3 : 2];
    const int rad = std::clamp(radius, 0, 63);
    float w[3][64] = {};
    float mean[64] = {};
    for (int c = 0; c < 3; ++c) {
        float sum = 0.0f;
        for (int k = 0; k <= rad; ++k) {
            w[c][k] = computeGaussianTapWeightCPU(sigma[c], k);
            sum += (k == 0 ? 1.0f : 2.0f) * w[c][k];
        }
        for (int k = 0; k <= rad; ++k) {
            w[c][k] /= std::max(sum, 1e-12f);
            mean[k] += w[c][k];
        }
        p.centre[c] = w[c][0];
    }
    float at[32] = {}, total[32] = {};
    for (int k = 1; k <= rad; ++k) {
        const int i = std::min((k <= singles) ? k - 1 : singles + (k - singles - 1) / 2, std::min(maxPairs, 32) - 1);
        for (int c = 0; c < 3; ++c) p.taps[i][c] += w[c][k];
        at[i]    += mean[k] * static_cast<float>(k);
        total[i] += mean[k];
        p.pairs = static_cast<uint32_t>(i + 1);
    }
    for (uint32_t i = 0; i < p.pairs; ++i) {
        const int  lone  = std::max(singles, 1);
        const float first = static_cast<float>(lone + 1 + 2 * (static_cast<int>(i) - lone));
        p.taps[i][3] = (static_cast<int>(i) < lone) ? static_cast<float>(i + 1u) : ((total[i] > 1e-20f) ? std::min(at[i] / total[i], first + 1.0f) : first);
    }
    return p;
}

struct ScatterBlurSet {
    BlurParamsGPU bh_tn{}, bv_tn{};
    BlurParamsGPU bh_tw{}, bv_tw{};
    BlurParamsGPU bh_hn{}, bv_hn{};
    BlurParamsGPU bh_hb{}, bv_hb{};
};

inline ScatterBlurSet computeScatterBlurParams(const ResolvedOpticalScatter& scatter,
                                               const ScatterPyramidTopology& topo,
                                               float gate_width_mm) noexcept {
    ScatterBlurSet out{};
    const float gateW = std::max(gate_width_mm, 1.0f);
    auto fillPair = [](BlurParamsGPU& bh, BlurParamsGPU& bv, uint32_t w, uint32_t h,
                       float s0, float s1, float s2, bool active) noexcept {
        bh = BlurParamsGPU{w, h, 1, 0, {0.0f, 0.0f, 0.0f, 0.0f}, 0, 0.0f, 0.0f, 0.0f};
        bv = BlurParamsGPU{w, h, 0, 1, {0.0f, 0.0f, 0.0f, 0.0f}, 0, 0.0f, 0.0f, 0.0f};
        if (!active) return;
        const float maxS = std::max({s0, s1, s2});
        const int32_t rad = (maxS > 0.05f) ? clampCeilToInt(3.0f * maxS, 1, 64) : 0;
        bh.sigma_px[0] = s0; bh.sigma_px[1] = s1; bh.sigma_px[2] = s2; bh.radius = rad;
        bv.sigma_px[0] = s0; bv.sigma_px[1] = s1; bv.sigma_px[2] = s2; bv.radius = rad;
    };

    const float pxPerMM_A = static_cast<float>(topo.tier_a_w) / gateW;
    const float pxPerMM_B = static_cast<float>(topo.tier_b_w) / gateW;
    const float pxPerMM_C = static_cast<float>(topo.tier_c_w) / gateW;

    fillPair(out.bh_tn, out.bv_tn, topo.tier_a_w, topo.tier_a_h,
             compensateBoxDownsampleSigma(scatter.turb.near_mm[0] * pxPerMM_A, topo.stride_a),
             compensateBoxDownsampleSigma(scatter.turb.near_mm[1] * pxPerMM_A, topo.stride_a),
             compensateBoxDownsampleSigma(scatter.turb.near_mm[2] * pxPerMM_A, topo.stride_a),
             scatter.active_turb_near);

    fillPair(out.bh_tw, out.bv_tw, topo.tier_b_w, topo.tier_b_h,
             compensateBoxDownsampleSigma(scatter.turb.wide_mm[0] * pxPerMM_B, topo.stride_b),
             compensateBoxDownsampleSigma(scatter.turb.wide_mm[1] * pxPerMM_B, topo.stride_b),
             compensateBoxDownsampleSigma(scatter.turb.wide_mm[2] * pxPerMM_B, topo.stride_b),
             scatter.active_turb_wide);

    fillPair(out.bh_hn, out.bv_hn, topo.tier_b_w, topo.tier_b_h,
             compensateBoxDownsampleSigma(scatter.halo.sigma_ring_mm[0] * pxPerMM_B, topo.stride_b),
             compensateBoxDownsampleSigma(scatter.halo.sigma_ring_mm[1] * pxPerMM_B, topo.stride_b),
             compensateBoxDownsampleSigma(scatter.halo.sigma_ring_mm[2] * pxPerMM_B, topo.stride_b),
             scatter.active_halo_near);

    fillPair(out.bh_hb, out.bv_hb, topo.tier_c_w, topo.tier_c_h,
             compensateBoxDownsampleSigma(scatter.halo.sigma_tail_mm[0] * pxPerMM_C, topo.stride_c),
             compensateBoxDownsampleSigma(scatter.halo.sigma_tail_mm[1] * pxPerMM_C, topo.stride_c),
             compensateBoxDownsampleSigma(scatter.halo.sigma_tail_mm[2] * pxPerMM_C, topo.stride_c),
             scatter.active_halo_base);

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
    // Color negatives honor each stock's calibrated grain_luma_corr_share, compensated for
    // DigitalReference Screen spectral dye-unmixing (negative off-diagonals amplify differential
    // chroma noise ~2.5x in variance relative to common-mode luma noise). Mapping calibrated
    // stocks (stockRho >= 0.30, e.g. 0.60 -> 0.84) keeps natural organic chroma grain in neutral
    // midtones while eliminating anti-correlated purple/magenta grain blotches in blue skies.
    // Intentionally uncalibrated/artistic low-rho stocks (< 0.30, e.g. Phoenix 200) keep their
    // authored value. Color reversal slides view positive dyes directly without negative unmixing,
    // retaining natural tri-pack optical/dye-overlap coherence (~0.28 base) without excess yellow/blue
    // chroma speckle. Explicit grain_luma_corr_override and grain_colour_scale still override cleanly.
    const bool isColorNeg = (stock.material &&
                             stock.material->polarity == core::FilmPolarity::Negative &&
                             stock.material->layout != core::DensityLayout::MonoSilver);
    constexpr float kReversalBaseRho = 0.28f;
    const float clampedStockRho = std::clamp(stock.grain_luma_corr_share, 0.0f, 0.999f);
    const float colorNegRho = (clampedStockRho >= 0.30f)
        ? (1.0f - 0.40f * (1.0f - clampedStockRho))
        : clampedStockRho;
    const float stockRho = isColorNeg ? colorNegRho : std::min(clampedStockRho, kReversalBaseRho);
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

// ============================================================================
// Output-Medium Optical Transmittance MTF (enlarger, contact printer, lab scanner)
// ============================================================================
inline constexpr float kDefaultTransmissionPrintMtfMM = 0.0030f; // Cinema contact/optical release print
inline constexpr float kDefaultReflectionPaperMtfMM   = 0.0040f; // Enlarger lens + reflection paper (film plane)
inline constexpr float kDefaultLabScanMtfMM           = 0.0070f; // Lab minilab scanner optics + sensor (film plane)
inline constexpr float kDefaultLabScanSharpen         = 0.65f;   // Lab scanner aperture unsharp mask in transmittance
inline constexpr float kDefaultTelecineMtfMM          = 0.0065f; // Telecine optical scan (film plane)
inline constexpr float kDefaultTelecineSharpen        = 0.80f;   // Telecine aperture correction in transmittance
inline constexpr float kDefaultCineonMtfMM            = 0.0030f; // 4K cinema film scanner optical MTF (film plane)

// A medium's blur sigma on the film plane. A negative setting is a multiple of the medium's own
// default: -1 is the default itself, -0.5 half as soft, -2 twice as soft. 0 switches it off and a
// positive value is the sigma in millimetres.
inline float resolveMediumMtfMM(float cfg_sigma_mm, float default_mm) noexcept {
    if (!std::isfinite(cfg_sigma_mm)) return 0.0f;
    if (cfg_sigma_mm < 0.0f) return std::clamp(std::max(default_mm, 0.0f) * -cfg_sigma_mm, 0.0f, 5.0f);
    return std::clamp(cfg_sigma_mm, 0.0f, 5.0f);
}

// The setting that asks for `scale` times a medium's default blur (see resolveMediumMtfMM).
inline float mediumMtfSettingForScale(float scale) noexcept {
    if (!std::isfinite(scale)) return -1.0f;
    return (scale <= 0.0f) ? 0.0f : -std::clamp(scale, 0.0f, 4.0f);
}

inline float resolveMediumSharpen(float cfg_sharpen, float default_sharpen) noexcept {
    if (!std::isfinite(cfg_sharpen)) return 0.0f;
    if (cfg_sharpen < 0.0f) return std::clamp(default_sharpen, 0.0f, 3.0f);
    return std::clamp(cfg_sharpen, 0.0f, 3.0f);
}

struct alignas(16) MediumMtf2DParamsGPU {
    uint32_t src_width    = 0;
    uint32_t src_height   = 0;
    uint32_t dst_width    = 0;
    uint32_t dst_height   = 0;
    uint32_t src_offset_x = 0;
    uint32_t src_offset_y = 0;
    int32_t  radius       = 0;
    uint32_t flags        = 0;
    float    sharpen      = 0.0f;
    float    pad0         = 0.0f;
    float    pad1         = 0.0f;
    float    pad2         = 0.0f;
    float    w0_3[4]      = {1.0f, 0.0f, 0.0f, 0.0f};
    float    w4_pad[4]    = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(MediumMtf2DParamsGPU) == 80, "MediumMtf2DParamsGPU must match MediumMtfDensity2D.slang");

struct alignas(16) PipelineStageParamsGPU {
    uint32_t width           = 0;
    uint32_t height          = 0;
    float    carry_sign      = 1.0f;
    float    bleach_bypass   = 0.0f;
    float    base_density[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};
static_assert(sizeof(PipelineStageParamsGPU) == 32, "PipelineStageParamsGPU must match PipelineStage.slang");

inline MediumMtf2DParamsGPU buildMediumMtf2DParams(uint32_t src_width,
                                                   uint32_t src_height,
                                                   uint32_t dst_width,
                                                   uint32_t dst_height,
                                                   uint32_t src_offset_x,
                                                   uint32_t src_offset_y,
                                                   float sigma_mm,
                                                   float px_per_mm,
                                                   float sharpen = 0.0f) noexcept {
    MediumMtf2DParamsGPU p{};
    p.src_width    = src_width;
    p.src_height   = src_height;
    p.dst_width    = dst_width;
    p.dst_height   = dst_height;
    p.src_offset_x = src_offset_x;
    p.src_offset_y = src_offset_y;
    p.sharpen      = std::isfinite(sharpen) ? std::clamp(sharpen, 0.0f, 3.0f) : 0.0f;

    const float sMM = std::isfinite(sigma_mm) ? std::max(sigma_mm, 0.0f) : 0.0f;
    const float ppm = std::isfinite(px_per_mm) ? std::max(px_per_mm, 0.0f) : 0.0f;
    const float sigPx = sMM * ppm;
    if (sigPx < 0.05f || src_width == 0u || src_height == 0u || dst_width == 0u || dst_height == 0u) {
        p.radius = 0;
        return p;
    }

    int rad = clampCeilToInt(3.0f * sigPx, 1, 4);
    float g1[5] = {computeGaussianTapWeightCPU(sigPx, 0), 0.0f, 0.0f, 0.0f, 0.0f};
    float sum1 = g1[0];
    for (int k = 1; k <= rad; ++k) {
        g1[k] = computeGaussianTapWeightCPU(sigPx, k);
        sum1 += 2.0f * g1[k];
    }
    const float invSum1 = 1.0f / std::max(sum1, 1e-12f);
    for (int k = 0; k < 5; ++k) g1[k] *= invSum1;

    float w[5] = {g1[0], g1[1], g1[2], g1[3], g1[4]};
    if (p.sharpen > 1e-5f) {
        // Separable Difference-of-Gaussians bandpass scanner aperture sharpening:
        //   h = (1 + s1d) * G(sigma_opt) - s1d * G(1.65 * sigma_opt)
        // Exact sum(h) == 1.0 (0.0000 dE00 uniform-field invariance), authentic mid-frequency
        // Frontier/Noritsu bite, and true optical rolloff toward Nyquist (0 aliasing).
        const float sigWide = sigPx * 1.65f;
        const int radWide = clampCeilToInt(3.0f * sigWide, 1, 4);
        rad = std::max(rad, radWide);
        float g2[5] = {computeGaussianTapWeightCPU(sigWide, 0), 0.0f, 0.0f, 0.0f, 0.0f};
        float sum2 = g2[0];
        for (int k = 1; k <= rad; ++k) {
            g2[k] = computeGaussianTapWeightCPU(sigWide, k);
            sum2 += 2.0f * g2[k];
        }
        const float invSum2 = 1.0f / std::max(sum2, 1e-12f);
        for (int k = 0; k < 5; ++k) g2[k] *= invSum2;
        const float s1d = 0.45f * p.sharpen;
        for (int k = 0; k < 5; ++k) {
            w[k] = (1.0f + s1d) * g1[k] - s1d * g2[k];
        }
    }

    while (rad > 1 && std::abs(w[rad]) < 1e-5f) --rad;
    if (rad == 1 && std::abs(w[1]) < 1e-6f) {
        p.radius = 0;
        return p;
    }

    p.radius    = rad;
    p.w0_3[0]   = w[0];
    p.w0_3[1]   = w[1];
    p.w0_3[2]   = w[2];
    p.w0_3[3]   = w[3];
    p.w4_pad[0] = w[4];
    return p;
}

inline uint32_t mediumMtfRadiusPx(float sigma_mm, float px_per_mm, float sharpen = 0.0f) noexcept {
    const auto p = buildMediumMtf2DParams(16u, 16u, 16u, 16u, 0u, 0u, sigma_mm, px_per_mm, sharpen);
    return static_cast<uint32_t>(std::max(p.radius, 0));
}

// Analytical 2D Gaussian-field grain variance attenuation through the output medium's
// optical MTF (+ optional separable DoG sharpening) so Cholesky GH preview-vs-export
// matches the true post-MTF export grain variance hitting the print/scan H&D curve!
inline float mediumMtfGrainVarScale(float sigma_mm, float sharpen = 0.0f) noexcept {
    const float s1 = std::isfinite(sigma_mm) ? std::max(sigma_mm, 0.0f) : 0.0f;
    if (s1 <= 1e-6f) return 1.0f;
    constexpr float kGrainCorrMM = 0.0038f; // Typical export dye-cloud + aperture correlation sigma (~3.8 um)
    const float g2 = kGrainCorrMM * kGrainCorrMM;
    const float s1Sq = s1 * s1;
    const float s1d = std::isfinite(sharpen) ? (0.45f * std::clamp(sharpen, 0.0f, 3.0f)) : 0.0f;
    if (s1d <= 1e-5f) {
        return std::clamp(g2 / (g2 + s1Sq), 0.05f, 1.0f);
    }
    const float s2 = 1.65f * s1;
    const float s2Sq = s2 * s2;
    const float a = 1.0f + s1d;
    const float atten = g2 * (
        (a * a) / (g2 + s1Sq)
        - (2.0f * a * s1d) / (g2 + 0.5f * (s1Sq + s2Sq))
        + (s1d * s1d) / (g2 + s2Sq));
    return std::clamp(atten, 0.05f, 1.5f);
}

struct alignas(16) StreamDeliverMediumParamsGPU {
    float inv_size[4]    = {0.0f, 0.0f, 0.0f, 0.0f};  // xy = 1 / frame size, z = taps per axis, w = 1 for monochrome
    float taps[5][4]     = {};                        // x = distance in pixels, y = weight
};
static_assert(sizeof(StreamDeliverMediumParamsGPU) == 96, "StreamDeliverMediumParamsGPU layout mismatch");

// The kernel of MediumMtfDensity2D as at most five bilinear taps an axis with the same weight on every
// texel. Returns 0 where it does not come out in five: neighbours of opposite sign cannot share a tap.
inline uint32_t buildMediumMtfTaps(const MediumMtf2DParamsGPU& m, float taps[5][4]) noexcept {
    const float w[5] = {m.w0_3[0], m.w0_3[1], m.w0_3[2], m.w0_3[3], m.w4_pad[0]};
    const int rad = std::clamp(m.radius, 0, 4);
    uint32_t n = 0;
    auto put = [&](float at, float weight) { taps[n][0] = at; taps[n][1] = weight; ++n; };
    if (rad == 1 && w[0] > 0.0f && w[1] >= 0.0f) {
        const float half = 0.5f * w[0] + w[1];
        put(-w[1] / half, half);
        put(w[1] / half, half);
        return n;
    }
    put(0.0f, w[0]);
    for (int k = 1; k <= rad; k += 2) {
        const float a = w[k], b = (k < rad) ? w[k + 1] : 0.0f;
        const float sum = a + b;
        if (a * b < 0.0f) return 0u;
        if (std::abs(sum) < 1e-9f) continue;
        put(-(static_cast<float>(k) + b / sum), sum);
        put(static_cast<float>(k) + b / sum, sum);
    }
    return n;
}

} // namespace film::graph
