#include "film/graph/render_graph.hpp"
#include "film/assets/spectral.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace film::graph {

namespace {

using namespace film::core;
using namespace film::assets;
using namespace film::compute;

constexpr double kLn10 = 2.30258509299404568402;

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

uint64_t hashSimulateKey(uint64_t scene_tex_id, uint64_t scene_hash, uint64_t stock_mat_hash,
                         uint32_t scene_w, uint32_t scene_h,
                         RoiRect roi, const FilmSimulateParams& sim) noexcept
{
    uint64_t h = 0x51A00001ull;
    h = hashPod(scene_tex_id, h);
    h = hashPod(scene_hash, h);
    h = hashPod(stock_mat_hash, h);
    h = hashPod(scene_w, h);
    h = hashPod(scene_h, h);
    h = hashPod(roi, h);
    h = fnv1a(sim.stock_id.data(), sim.stock_id.size(), h);
    h = hashPod(sim.exposure_ev, h);
    h = hashPod(sim.push_pull_stops, h);
    h = hashPod(sim.enable_mtf, h);
    h = hashPod(sim.enable_halation, h);
    h = hashPod(sim.enable_dir, h);
    h = hashPod(sim.enable_grain, h);
    h = hashPod(sim.bleach_bypass, h);
    h = hashPod(sim.frame_seed, h);
    h = hashPod(sim.gate_width_mm, h);
    h = hashPod(sim.gate_height_mm, h);
    h = hashPod(sim.export_width_px, h);
    h = hashPod(sim.match_working_white_balance, h);
    h = hashPod(sim.wb_gains, h);
    h = hashPod(sim.grain_scale, h);
    h = hashPod(sim.halation_scale, h);
    h = hashPod(sim.emulsion_glow_scale, h);
    h = hashPod(sim.halation_near_share, h);
    h = hashPod(sim.dir_scale, h);
    h = hashPod(sim.camera_preflash, h);
    h = hashPod(sim.hdr_headroom, h);
    h = hashPod(sim.hdr_range, h);
    h = hashPod(sim.hdr_rolloff, h);
    h = hashPod(sim.scene_highlights, h);
    h = hashPod(sim.scene_shadows, h);
    h = hashPod(sim.scene_saturation_offset, h);
    h = hashPod(sim.scene_vibrance, h);
    h = hashPod(sim.scene_tone_key, h);
    h = hashPod(sim.grain_mottle_share_override, h);
    h = hashPod(sim.grain_mottle_ratio_override, h);
    h = hashPod(sim.grain_size_scale, h);
    h = hashPod(sim.grain_luma_corr_override, h);
    h = hashPod(sim.grain_colour_scale, h);
    h = hashPod(sim.grain_layer_weights_scale, h);
    h = hashPod(sim.grain_softness, h);
    h = hashPod(sim.halation_return_ratio, h);
    h = hashPod(sim.halation_source_colour, h);
    h = hashPod(sim.halation_haze_mm, h);
    h = hashPod(sim.halation_rgb_gain, h);
    h = hashPod(sim.anti_halation_scale, h);
    h = hashPod(sim.base_thickness_scale, h);
    h = hashPod(sim.pressure_plate_reflectance, h);
    h = hashPod(sim.base_thickness_um_override, h);
    h = hashPod(sim.base_refractive_index_override, h);
    h = hashPod(sim.base_support_mode, h);
    h = hashPod(sim.coupler_self_scale, h);
    h = hashPod(sim.coupler_reach_scale, h);
    h = hashPod(sim.coupler_rg_scale, h);
    h = hashPod(sim.coupler_gb_scale, h);
    h = hashPod(sim.chromatic_fringe_amount, h);
    h = hashPod(sim.chromatic_fringe_radius_mm, h);
    h = hashPod(sim.curve_logh_shift, h);
    h = hashPod(sim.curve_fog_d, h);
    h = hashPod(sim.print_correction, h);
    h = hashPod(sim.gate_rect_px, h);
    h = hashPod(sim.gate_radius_px, h);
    h = hashPod(sim.gate_corner_px, h);
    h = hashPod(sim.gate_tooth_px, h);
    h = hashPod(sim.carrier_rect_px, h);
    h = hashPod(sim.carrier_corner_px, h);
    h = hashPod(sim.carrier_shadow_radius_px, h);
    h = hashPod(sim.carrier_filing_depth_px, h);
    h = hashPod(sim.carrier_filing_cell_px, h);
    h = hashLightLeak(sim.light_leak, h);
    h = hashPod(sim.frame_origin_px, h);
    if (sim.camera_sensor.active) {
        h = hashPod(sim.camera_sensor.active, h);
        h = hashPod(sim.camera_sensor.input_is_camera_linear, h);
        h = hashPod(sim.camera_sensor.has_rec2020_to_cam, h);
        h = hashPod(sim.camera_sensor.camera_ssf, h);
        h = hashPod(sim.camera_sensor.capture_illum, h);
        h = hashPod(sim.camera_sensor.luma_weights, h);
        if (sim.camera_sensor.has_rec2020_to_cam) {
            h = hashPod(sim.camera_sensor.rec2020_to_cam, h);
        }
    }
    if (sim.lens_filter.active) {
        h = hashPod(sim.lens_filter.metering, h);
        h = hashPod(sim.lens_filter.transmittance, h);
    }
    return h;
}

template <typename ExposeParamsT>
void populateExposureLutDomain(ExposeParamsT& up,
                               const TextureDesc& lut_desc,
                               const assets::ReflectancePriorRPR1* prior,
                               const CameraSensorObservation& cam) noexcept
{
    up.lut_grid_n = std::max(lut_desc.width, 2u);
    const uint32_t slices = (lut_desc.depth >= 9u && (lut_desc.depth % 3u) == 0u) ? (lut_desc.depth / 3u) : 1u;
    up.lut_albedo_slices = slices;
    up.lut_ceil_soft_band = (prior && prior->isRPR3()) ? prior->ceilSoftBand() : 0.16f;

    const bool hasRpr3Tier1B = (slices >= 3u && cam.active && prior && prior->isRPR3() && prior->generativePrior().valid());
    if (hasRpr3Tier1B && cam.input_is_camera_linear) {
        up.input_domain_mode = 1u;
        up.luma_weights[0] = cam.luma_weights[0];
        up.luma_weights[1] = cam.luma_weights[1];
        up.luma_weights[2] = cam.luma_weights[2];
        up.luma_weights[3] = 0.0f;
        up.rec2020_to_cam_r0[0] = 1.0f; up.rec2020_to_cam_r0[1] = 0.0f; up.rec2020_to_cam_r0[2] = 0.0f; up.rec2020_to_cam_r0[3] = cam.luma_weights[0];
        up.rec2020_to_cam_r1[0] = 0.0f; up.rec2020_to_cam_r1[1] = 1.0f; up.rec2020_to_cam_r1[2] = 0.0f; up.rec2020_to_cam_r1[3] = cam.luma_weights[1];
        up.rec2020_to_cam_r2[0] = 0.0f; up.rec2020_to_cam_r2[1] = 0.0f; up.rec2020_to_cam_r2[2] = 1.0f; up.rec2020_to_cam_r2[3] = cam.luma_weights[2];
    } else if (hasRpr3Tier1B) {
        up.input_domain_mode = 2u;
        up.luma_weights[0] = 0.2627002120f;
        up.luma_weights[1] = 0.6779980715f;
        up.luma_weights[2] = 0.0593017165f;
        up.luma_weights[3] = 0.0f;
        std::array<float, 9> r2c = cam.rec2020_to_cam;
        if (!cam.has_rec2020_to_cam) {
            double illSum = 0.0;
            for (float v : cam.capture_illum) illSum += std::max(static_cast<double>(v), 0.0);
            const auto capIll = (illSum > 1e-6) ? cam.capture_illum : assets::illuminantD65Norm();
            r2c = fitRec2020ToCameraMatrix(cam.camera_ssf, capIll, prior);
        }
        up.rec2020_to_cam_r0[0] = r2c[0]; up.rec2020_to_cam_r0[1] = r2c[1]; up.rec2020_to_cam_r0[2] = r2c[2]; up.rec2020_to_cam_r0[3] = cam.luma_weights[0];
        up.rec2020_to_cam_r1[0] = r2c[3]; up.rec2020_to_cam_r1[1] = r2c[4]; up.rec2020_to_cam_r1[2] = r2c[5]; up.rec2020_to_cam_r1[3] = cam.luma_weights[1];
        up.rec2020_to_cam_r2[0] = r2c[6]; up.rec2020_to_cam_r2[1] = r2c[7]; up.rec2020_to_cam_r2[2] = r2c[8]; up.rec2020_to_cam_r2[3] = cam.luma_weights[2];
    } else {
        up.input_domain_mode = 0u;
        up.luma_weights[0] = 0.2627002120f;
        up.luma_weights[1] = 0.6779980715f;
        up.luma_weights[2] = 0.0593017165f;
        up.luma_weights[3] = 0.0f;
        up.rec2020_to_cam_r0[0] = 1.0f; up.rec2020_to_cam_r0[1] = 0.0f; up.rec2020_to_cam_r0[2] = 0.0f; up.rec2020_to_cam_r0[3] = 0.2627002120f;
        up.rec2020_to_cam_r1[0] = 0.0f; up.rec2020_to_cam_r1[1] = 1.0f; up.rec2020_to_cam_r1[2] = 0.0f; up.rec2020_to_cam_r1[3] = 0.6779980715f;
        up.rec2020_to_cam_r2[0] = 0.0f; up.rec2020_to_cam_r2[1] = 0.0f; up.rec2020_to_cam_r2[2] = 1.0f; up.rec2020_to_cam_r2[3] = 0.0593017165f;
    }
}

float grainVarScaleAtPitch(float px_per_mm_x, float px_per_mm_y, float r_clump_mm,
                           float mottle_share, float mottle_ratio) noexcept
{
    constexpr float kR48 = 0.024f;
    constexpr float kA48 = 3.14159265359f * kR48 * kR48;
    float pxX = std::max(px_per_mm_x, 1.0f);
    float pxY = std::max(px_per_mm_y, 1.0f);
    float pxArea = 1.0f / (pxX * pxY);
    float rClump = std::max(r_clump_mm, 0.0f);
    float sigClumpPx = 0.5f * rClump * 0.5f * (pxX + pxY);
    int rad = (sigClumpPx > 0.05f) ? clampCeilToInt(2.5f * std::max(sigClumpPx, 0.4f), 1, 4) : 0;

    float sumW = 0.0f, sumW2 = 0.0f;
    if (rad > 0) {
        float invS2 = 1.0f / (std::max(sigClumpPx, 1e-4f) * 1.41421356f);
        auto w1d = [&](int k) {
            float a = (static_cast<float>(k) + 0.5f) * invS2;
            float b = (static_cast<float>(k) - 0.5f) * invS2;
            return std::max(0.5f * (std::erff(a) - std::erff(b)), 0.0f);
        };
        for (int dy = -rad; dy <= rad; ++dy) {
            float wy = w1d(dy);
            for (int dx = -rad; dx <= rad; ++dx) {
                float w = wy * w1d(dx);
                sumW += w;
                sumW2 += w * w;
            }
        }
    } else {
        sumW = 1.0f;
        sumW2 = 1.0f;
    }

    float nCorr = (sumW * sumW) / std::max(sumW2, 1e-6f);
    float effArea = nCorr * pxArea;
    float sigEffMM = std::sqrt(effArea / (4.0f * 3.14159265359f));
    float perim = 1.0f + 1.1283791671f * (sigEffMM / kR48);
    float varClump = (kA48 * perim) / std::max(effArea, 1e-9f);

    float ms = std::clamp(mottle_share, 0.0f, 0.9f);
    float totalVar = (1.0f - ms) * varClump;
    if (ms > 1e-4f) {
        float rMot = std::max(rClump * std::max(mottle_ratio, 1.0f), 0.008f);
        float stepMM = std::max(rMot, 2.0f / std::max(0.5f * (pxX + pxY), 1.0f));
        float aMot = 2.25f * stepMM * stepMM; // Exact 2D bilinear grid autocorrelation area
        totalVar += ms * ((kA48 + aMot) / std::max(pxArea + aMot, 1e-9f));
    }
    return totalVar;
}

template <typename T>
GpuBufferHandle uploadUniform(IGpuDevice& dev, const T& pod, const char* label) {
    auto buf = dev.createBuffer({sizeof(T), BufferUsage::Uniform | BufferUsage::CopyDst, label});
    if (!buf.valid()) return {};
    dev.uploadBuffer(buf, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&pod), sizeof(T)));
    return buf;
}

void computeDigitalAnchorAndGammaImpl(const FilmMaterial& mat,
                                      const ResolvedFilmStock* opt_stock,
                                      const Spectrum81& lamp,
                                      const std::array<Spectrum81, 3>& recv_sens,
                                      float callier_blend,
                                      std::array<float, 3>& out_anchor_logh,
                                      float& out_gamma) noexcept
{
    auto evalRecvLogH = [&](const std::array<double, 3>& d) {
        std::array<double, 3> lh{0.0, 0.0, 0.0};
        for (int c = 0; c < 3; ++c) {
            double e = 0.0;
            for (size_t w = 0; w < kSpectralBands; ++w) {
                double D = mat.base_mask_spectrum[w];
                if (mat.layout == DensityLayout::MonoSilver) {
                    double q0 = 1.0 + callier_blend * (mat.callier_q[0] - 1.0);
                    D += q0 * d[0] * mat.unit_dyes[0][w];
                } else {
                    for (int k = 0; k < 3; ++k) {
                        double qk = 1.0 + callier_blend * (mat.callier_q[k] - 1.0);
                        D += qk * d[k] * mat.unit_dyes[k][w];
                    }
                }
                e += static_cast<double>(lamp[w]) * std::exp(-D * kLn10) * static_cast<double>(recv_sens[c][w]);
            }
            lh[c] = std::log10(std::max(e, 1e-12));
        }
        return lh;
    };

    std::array<double, 3> mgD = {mat.nominal_midgrey_d[0], mat.nominal_midgrey_d[1], mat.nominal_midgrey_d[2]};
    auto mgLH = evalRecvLogH(mgD);
    for (int c = 0; c < 3; ++c) out_anchor_logh[c] = static_cast<float>(mgLH[c]);

    if (opt_stock != nullptr && !opt_stock->hd_curves[0].log_h.empty()) {
        std::array<double, 3> dPlus{}, dMinus{};
        for (int c = 0; c < 3; ++c) {
            dPlus[c]  = opt_stock->hd_curves[c].evaluate( 0.30103f);
            dMinus[c] = opt_stock->hd_curves[c].evaluate(-0.30103f);
        }
        auto lhPlus  = evalRecvLogH(dPlus);
        auto lhMinus = evalRecvLogH(dMinus);
        double gSlope = std::abs(lhPlus[1] - lhMinus[1]) / (2.0 * 0.30103);
        out_gamma = static_cast<float>(std::clamp(gSlope, 0.25, 4.0));
    } else {
        out_gamma = (mat.polarity == FilmPolarity::Positive) ? 1.85f : 0.65f;
    }
}

bool validateRoiWithinScene(const RoiRect& roi, uint32_t scene_w, uint32_t scene_h, RoiRect& out_eff) noexcept {
    if (scene_w == 0 || scene_h == 0) return false;
    if (roi.empty()) {
        out_eff = {0u, 0u, scene_w, scene_h};
        return (out_eff.w <= 16384u && out_eff.h <= 16384u);
    }
    if (roi.x >= scene_w || roi.y >= scene_h) return false;
    if (roi.w > scene_w - roi.x || roi.h > scene_h - roi.y) return false;
    if (roi.w > 16384u || roi.h > 16384u) return false;
    out_eff = roi;
    return true;
}

} // namespace

MissingGrainVarianceTable computeMissingGrainVariance(const ResolvedFilmStock& stock,
                                                      const FilmSimulateParams& sim,
                                                      uint32_t full_w,
                                                      uint32_t full_h) noexcept
{
    MissingGrainVarianceTable out{};
    if (!sim.enable_grain || !stock.material || stock.grain_rms_48um <= 0.0f) return out;
    if (sim.export_width_px <= full_w || full_w == 0 || full_h == 0) return out;

    float gateW = (sim.gate_width_mm  > 0.0f) ? sim.gate_width_mm  : stock.default_gauge_mm_w;
    float gateH = (sim.gate_height_mm > 0.0f) ? sim.gate_height_mm : stock.default_gauge_mm_h;
    float scaleUp = static_cast<float>(sim.export_width_px) / static_cast<float>(full_w);
    float prevPxX = static_cast<float>(full_w) / std::max(gateW, 1.0f);
    float prevPxY = static_cast<float>(full_h) / std::max(gateH, 1.0f);
    float expPxX  = prevPxX * scaleUp;
    float expPxY  = prevPxY * scaleUp;

    const auto gEff = resolveEffectiveGrain(stock, sim);
    if (gEff.rms_base <= 0.0f) return out;
    float vExp  = grainVarScaleAtPitch(expPxX,  expPxY,  gEff.clump_radius_mm, gEff.mottle_share, gEff.mottle_ratio);
    float vPrev = grainVarScaleAtPitch(prevPxX, prevPxY, gEff.clump_radius_mm, gEff.mottle_share, gEff.mottle_ratio);
    float deltaScale = std::max(vExp - vPrev, 0.0f);
    if (deltaScale <= 1e-8f) return out;

    out.luma_corr_share = std::clamp(gEff.luma_corr_share, 0.0f, 0.99f);
    const bool isMono = (stock.material->layout == DensityLayout::MonoSilver);
    float maxMidSigma = 0.0f;

    for (int c = 0; c < 3; ++c) {
        float w_c = isMono ? 1.0f : gEff.layer_weights[c];
        float s48 = gEff.rms_base * w_c;
        float dMax = std::max(stock.material->nominal_dmax[c], 1e-4f);
        for (int b = 0; b < 16; ++b) {
            float d = dMax * (static_cast<float>(b) / 15.0f);
            float dMod2 = std::pow(stock.evaluateGranularityModulation(isMono ? 0 : c, d), 2.0f);
            out.var_by_density[c][b] = (s48 * s48) * dMod2 * deltaScale;
        }
        float dMid = std::max(stock.material->nominal_midgrey_d[c], 0.01f);
        float dMidMod2 = std::pow(stock.evaluateGranularityModulation(isMono ? 0 : c, dMid), 2.0f);
        float midSig = std::sqrt((s48 * s48) * dMidMod2 * deltaScale);
        maxMidSigma = std::max(maxMidSigma, midSig);
    }

    out.active = (maxMidSigma >= 0.02f);
    return out;
}

std::array<Spectrum81, 3> canonicalDigitalReceiverSens(FilmPolarity polarity) noexcept {
    if (polarity == FilmPolarity::Positive) {
        return isoStatusAWeights();
    }
    return isoStatusMWeights();
}

void computeDigitalAnchorAndGamma(const FilmMaterial& mat,
                                  const ResolvedFilmStock* opt_unpushed_stock,
                                  const Spectrum81& lamp,
                                  const std::array<Spectrum81, 3>& recv_sens,
                                  float callier_blend,
                                  std::array<float, 3>& out_anchor_log_h,
                                  float& out_gamma) noexcept
{
    computeDigitalAnchorAndGammaImpl(mat, opt_unpushed_stock, lamp, recv_sens, callier_blend, out_anchor_log_h, out_gamma);
}

void computeDigitalAnchorAndGamma(const FilmMaterial& mat,
                                  const Spectrum81& lamp,
                                  const std::array<Spectrum81, 3>& recv_sens,
                                  float callier_blend,
                                  std::array<float, 3>& out_anchor_log_h,
                                  float& out_gamma) noexcept
{
    computeDigitalAnchorAndGammaImpl(mat, nullptr, lamp, recv_sens, callier_blend, out_anchor_log_h, out_gamma);
}

std::vector<TileRegion> computeTilePlan(uint32_t full_w,
                                        uint32_t full_h,
                                        RoiRect roi,
                                        uint32_t max_tile_edge,
                                        uint32_t apron_px)
{
    if (full_w == 0 || full_h == 0) return {};
    uint32_t rx = roi.empty() ? 0u : std::min(roi.x, full_w);
    uint32_t ry = roi.empty() ? 0u : std::min(roi.y, full_h);
    uint32_t rw = roi.empty() ? full_w : std::min(roi.w, full_w - rx);
    uint32_t rh = roi.empty() ? full_h : std::min(roi.h, full_h - ry);
    if (rw == 0 || rh == 0) return {};

    uint32_t ts = std::max(max_tile_edge, 64u);
    uint32_t nx = (rw + ts - 1u) / ts;
    uint32_t ny = (rh + ts - 1u) / ts;
    uint32_t tileW = (rw + nx - 1u) / nx;
    uint32_t tileH = (rh + ny - 1u) / ny;
    std::vector<TileRegion> tiles;
    tiles.reserve(static_cast<size_t>(nx) * ny);
    for (uint32_t ty = 0; ty < rh; ty += tileH) {
        for (uint32_t tx = 0; tx < rw; tx += tileW) {
            TileRegion tr{};
            tr.out_x = rx + tx;
            tr.out_y = ry + ty;
            tr.out_w = std::min(tileW, rw - tx);
            tr.out_h = std::min(tileH, rh - ty);
            // Clamp tile work box strictly within [0, full_w) x [0, full_h):
            // interior tile seams retain full apron_px overlap on both sides (0/255 seam parity),
            // while outer frame edges share the exact same per-pass clamp as un-tiled StreamSession (0/255 border parity!).
            uint32_t wx0 = (tr.out_x > apron_px) ? (tr.out_x - apron_px) : 0u;
            uint32_t wy0 = (tr.out_y > apron_px) ? (tr.out_y - apron_px) : 0u;
            uint32_t wx1 = std::min(full_w, tr.out_x + tr.out_w + apron_px);
            uint32_t wy1 = std::min(full_h, tr.out_y + tr.out_h + apron_px);
            tr.apron_origin_x = static_cast<int32_t>(wx0);
            tr.apron_origin_y = static_cast<int32_t>(wy0);
            tr.apron_x        = tr.out_x - wx0;
            tr.apron_y        = tr.out_y - wy0;
            tr.work_w         = wx1 - wx0;
            tr.work_h         = wy1 - wy0;
            tiles.push_back(tr);
        }
    }
    return tiles;
}

FilmEngineRuntime::FilmEngineRuntime(IGpuDevice& device,
                                     const AssetPackView& pack,
                                     size_t lut_cache_entries,
                                     uint64_t transient_pool_budget_bytes)
    : device_(device)
    , pack_(pack)
    , pool_(device, transient_pool_budget_bytes)
    , lut_cache_(device, lut_cache_entries)
    , grain_engine_(device)
    , light_leak_(device)
{}

FilmEngineRuntime::~FilmEngineRuntime() {
    clearDevelopedCache();
    grain_engine_.clearCache();
    if (linear_clamp_sampler_.valid()) {
        device_.destroySampler(linear_clamp_sampler_);
        linear_clamp_sampler_ = {};
    }
}

void FilmEngineRuntime::clearDevelopedCache() {
    if (cached_dev_.tex.valid()) {
        device_.destroyTexture(cached_dev_.tex);
        cached_dev_ = {};
    }
}

std::optional<grain::PitchGrainAtlas> FilmEngineRuntime::prepareEmulsionPitchAtlas(
    const ResolvedFilmStock& stock,
    const FilmSimulateParams& sim,
    uint32_t full_w,
    uint32_t full_h)
{
    if (!sim.enable_grain || full_w == 0 || full_h == 0) {
        return std::nullopt;
    }
    const auto gEff = resolveEffectiveGrain(stock, sim);
    if (gEff.rms_base <= 0.0f) return std::nullopt;

    const float gateW = (sim.gate_width_mm  > 0.0f) ? sim.gate_width_mm  : stock.default_gauge_mm_w;
    const float gateH = (sim.gate_height_mm > 0.0f) ? sim.gate_height_mm : stock.default_gauge_mm_h;

    std::optional<ResolvedFilmStock> unpushedRef;
    if (std::abs(sim.push_pull_stops) > 1e-4f) {
        unpushedRef = pack_.resolveFilmStock(stock.id, 0.0f);
    }

    grain::EmulsionGrainRequest greq{};
    greq.stock                 = &stock;
    greq.reference_stock       = unpushedRef ? &(*unpushedRef) : nullptr;
    greq.extra_fog_d           = sim.curve_fog_d;
    greq.px_per_mm_x           = static_cast<float>(full_w) / std::max(gateW, 1.0f);
    greq.px_per_mm_y           = static_cast<float>(full_h) / std::max(gateH, 1.0f);
    greq.grain_size_scale      = std::clamp(sim.grain_size_scale, 0.25f, 8.0f);
    greq.grain_softness        = std::clamp(sim.grain_softness, 0.0f, 3.0f);
    // Subtle physical intrinsic coating/developer-agitation Cox clumping (~8% 48 um variance share on
    // negative emulsions & B&W silver, ~5% on tighter E-6 reversal emulsions) reproduces natural
    // 18-48 um mesoscale grain grouping unless explicitly overridden by the caller.
    const bool isMonoStock = (stock.material && stock.material->layout == DensityLayout::MonoSilver);
    const bool isRevStock  = (stock.material && stock.material->polarity == FilmPolarity::Positive);
    const float defaultCoxShare = isMonoStock ? 0.08f : (isRevStock ? 0.05f : 0.08f);
    greq.mottle_share          = (sim.grain_mottle_share_override >= 0.0f)
                                   ? std::clamp(sim.grain_mottle_share_override, 0.0f, 0.9f)
                                   : defaultCoxShare;
    greq.mottle_ratio          = gEff.mottle_ratio;
    greq.include_bleach_silver = (stock.material && stock.material->layout == DensityLayout::ColorCMY_Silver
                                  && sim.bleach_bypass > 1e-4f);
    return grain_engine_.preparePitchAtlas(greq);
}

MissingGrainVarianceTable FilmEngineRuntime::computeMissingGrainVarianceForRuntime(
    const ResolvedFilmStock& stock,
    const FilmSimulateParams& sim,
    uint32_t full_w,
    uint32_t full_h)
{
    MissingGrainVarianceTable out{};
    if (!sim.enable_grain || !stock.material || stock.grain_rms_48um <= 0.0f) return out;
    if (sim.export_width_px <= full_w || full_w == 0 || full_h == 0) return out;

    const auto gEff = resolveEffectiveGrain(stock, sim);
    if (gEff.rms_base <= 0.0f) return out;

    const uint32_t expW = sim.export_width_px;
    const uint32_t expH = std::max(1u, static_cast<uint32_t>(std::lround(
        static_cast<double>(full_h) * (static_cast<double>(expW) / static_cast<double>(full_w)))));

    // Fetch export pitch atlas first, then preview pitch atlas (keeps preview MRU in the pitch LRU).
    auto expAtlas  = prepareEmulsionPitchAtlas(stock, sim, expW, expH);
    auto prevAtlas = prepareEmulsionPitchAtlas(stock, sim, full_w, full_h);
    if (!expAtlas || !prevAtlas) {
        return computeMissingGrainVariance(stock, sim, full_w, full_h);
    }

    auto evalAtlasSigma = [](const grain::PitchGrainAtlas& a, uint32_t rec, float net_d) noexcept -> float {
        const float t = grain::CrystalEmulsion::densityToLevelT(net_d, a.d_max[rec]);
        const uint32_t k0 = std::min(static_cast<uint32_t>(std::floor(t)), grain::kEmulsionLevels - 2u);
        const float w = std::clamp(t - static_cast<float>(k0), 0.0f, 1.0f);
        return (1.0f - w) * a.sigma_full[rec][k0] + w * a.sigma_full[rec][k0 + 1u];
    };

    out.luma_corr_share = std::clamp(gEff.luma_corr_share, 0.0f, 0.99f);
    const bool isMono = (stock.material->layout == DensityLayout::MonoSilver);
    const float globalScale = std::clamp(sim.grain_scale, 0.0f, 3.0f);
    float maxMidSigma = 0.0f;

    for (int c = 0; c < 3; ++c) {
        const uint32_t rec = isMono ? 0u : static_cast<uint32_t>(c);
        const float layerScale = isMono ? 1.0f : std::clamp(sim.grain_layer_weights_scale[c], 0.0f, 3.0f);
        const float expMul  = globalScale * layerScale * expAtlas->coarse_footprint_scale;
        const float prevMul = globalScale * layerScale * prevAtlas->coarse_footprint_scale;
        const float dMax = std::max(stock.material->nominal_dmax[c], 1e-4f);

        for (int b = 0; b < 16; ++b) {
            const float d = dMax * (static_cast<float>(b) / 15.0f);
            const float sExp  = evalAtlasSigma(*expAtlas,  rec, d) * expMul;
            const float sPrev = evalAtlasSigma(*prevAtlas, rec, d) * prevMul;
            out.var_by_density[c][b] = std::max(sExp * sExp - sPrev * sPrev, 0.0f);
        }
        const float dMid = std::max(stock.material->nominal_midgrey_d[c], 0.01f);
        const float sExpM  = evalAtlasSigma(*expAtlas,  rec, dMid) * expMul;
        const float sPrevM = evalAtlasSigma(*prevAtlas, rec, dMid) * prevMul;
        const float midSig = std::sqrt(std::max(sExpM * sExpM - sPrevM * sPrevM, 0.0f));
        maxMidSigma = std::max(maxMidSigma, midSig);
    }

    out.active = (maxMidSigma >= 0.015f);
    return out;
}

GpuRenderPipelineHandle FilmEngineRuntime::getOrCreateRenderPipeline(const std::string& fs_stem,
                                                                     const std::string& fs_entry,
                                                                     PixelFormat fmt,
                                                                     bool fail_on_archive_miss)
{
    uint64_t key = fnv1a(fs_stem.data(), fs_stem.size(), 0x88112233ull);
    key = hashPod(fmt, key);
    auto it = render_psos_.find(key);
    if (it != render_psos_.end()) return it->second;

    auto pso = device_.createFullscreenRenderPipeline("fullscreen_vs", "fullscreenVS",
                                                      fs_stem, fs_entry, fmt, fail_on_archive_miss);
    if (pso.valid()) render_psos_[key] = pso;
    return pso;
}

bool FilmEngineRuntime::prewarmPipelines(bool fail_on_archive_miss) {
    if (!lut_cache_.initPipelines(fail_on_archive_miss)) return false;
    pso_upstream_expose_ = device_.createComputePipeline("upstream_expose",           "upstreamExpose",          fail_on_archive_miss);
    pso_downsample_      = device_.createComputePipeline("pyramid_downsample",        "pyramidDownsample",       fail_on_archive_miss);
    pso_blur_            = device_.createComputePipeline("separable_blur",            "separableBlur",           fail_on_archive_miss);
    pso_blur_h16_        = device_.createComputePipeline("separable_blur_h16",        "separableBlurH16",        fail_on_archive_miss);
    pso_blur_v16_        = device_.createComputePipeline("separable_blur_v16",        "separableBlurV16",        fail_on_archive_miss);
    pso_blur_v16_mix_    = device_.createComputePipeline("separable_blur_v16_mix",    "separableBlurV16Mix",     fail_on_archive_miss);
    pso_halation_ring_   = device_.createComputePipeline("halation_ring",             "halationRing",            fail_on_archive_miss);
    pso_scatter_combine_ = device_.createComputePipeline("scatter_combine",           "scatterCombine",          fail_on_archive_miss);
    if (!linear_clamp_sampler_.valid()) {
        linear_clamp_sampler_ = device_.createSampler({true, true});
    }
    pso_medium_mtf_u16_  = device_.createComputePipeline("medium_mtf_density_2d",     "mediumMtfDensity2D",      fail_on_archive_miss);
    pso_medium_mtf_mono_ = device_.createComputePipeline("medium_mtf_density_mono_2d","mediumMtfDensityMono2D",  fail_on_archive_miss);
    pso_dev_pre_dir_       = device_.createComputePipeline("develop_pre_dir",                    "developPreDir",                   fail_on_archive_miss);
    pso_dev_emulsion_u16_  = device_.createComputePipeline("develop_finalize_emulsion_u16",       "developFinalizeEmulsionU16",      fail_on_archive_miss);
    pso_dev_emulsion_mono_ = device_.createComputePipeline("develop_finalize_emulsion_mono_r32f", "developFinalizeEmulsionMonoR32F", fail_on_archive_miss);
    pso_dv_linear_       = device_.createComputePipeline("direct_view_to_linear",     "directViewToLinear",      fail_on_archive_miss);
    pso_dv_mono_linear_  = device_.createComputePipeline("direct_view_mono_to_linear","directViewMonoToLinear",  fail_on_archive_miss);
    pso_dig_linear_      = device_.createComputePipeline("digital_to_linear",         "digitalToLinear",         fail_on_archive_miss);
    pso_dig_mono_linear_ = device_.createComputePipeline("digital_mono_to_linear",    "digitalMonoToLinear",     fail_on_archive_miss);
    pso_effects_         = device_.createComputePipeline("output_effects",            "outputEffects",           fail_on_archive_miss);
    pso_hdr_histogram_   = device_.createComputePipeline("hdr_histogram_reduce",      "hdrHistogramReduce",      fail_on_archive_miss);
    pso_hdr_composite_   = device_.createComputePipeline("hdr_preview_composite",     "hdrPreviewComposite",     fail_on_archive_miss);

    bool ok = grain_engine_.prewarmPipelines(fail_on_archive_miss) &&
              pso_upstream_expose_.valid() && pso_downsample_.valid() && pso_blur_.valid() &&
              pso_blur_h16_.valid() && pso_blur_v16_.valid() && pso_blur_v16_mix_.valid() &&
              pso_halation_ring_.valid() && linear_clamp_sampler_.valid() &&
              pso_scatter_combine_.valid() && pso_medium_mtf_u16_.valid() && pso_medium_mtf_mono_.valid() &&
              pso_dev_pre_dir_.valid() &&
              pso_dev_emulsion_u16_.valid() && pso_dev_emulsion_mono_.valid() &&
              pso_dv_linear_.valid() && pso_dv_mono_linear_.valid() &&
              pso_dig_linear_.valid() && pso_dig_mono_linear_.valid() && pso_effects_.valid() &&
              pso_hdr_histogram_.valid() && pso_hdr_composite_.valid();

    for (PixelFormat fmt : {PixelFormat::RGBA8Unorm, PixelFormat::RGBA16Unorm, PixelFormat::RGBA16Float}) {
        if (fmt == PixelFormat::RGBA16Unorm && !device_.canRenderTo(fmt)) continue;
        ok &= getOrCreateRenderPipeline("fused_direct_view_frag",      "fusedDirectViewFrag",     fmt, fail_on_archive_miss).valid();
        ok &= getOrCreateRenderPipeline("fused_direct_view_mono_frag", "fusedDirectViewMonoFrag", fmt, fail_on_archive_miss).valid();
        ok &= getOrCreateRenderPipeline("fused_digital_frag",          "fusedDigitalFrag",        fmt, fail_on_archive_miss).valid();
        ok &= getOrCreateRenderPipeline("fused_digital_mono_frag",     "fusedDigitalMonoFrag",    fmt, fail_on_archive_miss).valid();
        ok &= getOrCreateRenderPipeline("display_pack_frag",           "displayPackFrag",         fmt, fail_on_archive_miss).valid();
    }
    return ok;
}

namespace {

struct GlobalScatterPlan {
    enum class OutSlot : uint8_t { TierATmp, TierBTmp, TierCTmp, TierCHb, TierCLast, TierBSrc, TierBHaloSrc };

    ScatterPyramidTopology      topo{};
    ResolvedOpticalScatter      scatter{};
    ScatterBlurSet              blurs{};
    UpstreamExposeParamsGPU     expose_up{};
    UpstreamExposeParamsGPU     halo_expose_up{};
    GpuTextureHandle            halo_exp_lut{};
    SpectralLUTCache::ScopedPin halo_exp_pin;
    float                       gate_width_mm = 36.0f;
    uint32_t                    out_w = 1u;
    uint32_t                    out_h = 1u;
    bool                        expose_direct_needed = true;
    bool                        expose_at_tier_a = false;
    bool                        use_spec_halo = false;
    bool                        use_halo_ring = false;
    bool                        need_b_ds = false;
    bool                        need_c_ds = false;
    bool                        need_combine = false;
    OutSlot                     out_slot = OutSlot::TierCHb;

    TransientTexturePool::Lease              tier_a_src;
    TransientTexturePool::Lease              tier_a_tmp;
    TransientTexturePool::Lease              tier_a_tn;
    TransientTexturePool::Lease              tier_b_src;
    TransientTexturePool::Lease              tier_b_halo_src;
    TransientTexturePool::Lease              tier_b_tmp;
    TransientTexturePool::Lease              tier_b_tw;
    TransientTexturePool::Lease              tier_b_hn;
    TransientTexturePool::Lease              tier_b_ring;
    std::vector<TransientTexturePool::Lease> b_to_c_chain;
    TransientTexturePool::Lease              tier_c_tmp;
    TransientTexturePool::Lease              tier_c_hb;

    GpuTextureHandle outHandle() const noexcept {
        switch (out_slot) {
            case OutSlot::TierATmp:     return tier_a_tmp.handle();
            case OutSlot::TierBTmp:     return tier_b_tmp.handle();
            case OutSlot::TierCTmp:     return tier_c_tmp.handle();
            case OutSlot::TierCHb:      return tier_c_hb.handle();
            case OutSlot::TierCLast:    return b_to_c_chain.empty()
                                            ? (use_spec_halo ? tier_b_halo_src.handle() : tier_b_src.handle())
                                            : b_to_c_chain.back().handle();
            case OutSlot::TierBSrc:     return tier_b_src.handle();
            case OutSlot::TierBHaloSrc: return tier_b_halo_src.handle();
        }
        return {};
    }

    TransientTexturePool::Lease takeOutputLease() noexcept {
        switch (out_slot) {
            case OutSlot::TierATmp:     return std::move(tier_a_tmp);
            case OutSlot::TierBTmp:     return std::move(tier_b_tmp);
            case OutSlot::TierCTmp:     return std::move(tier_c_tmp);
            case OutSlot::TierCHb:      return std::move(tier_c_hb);
            case OutSlot::TierCLast:    return b_to_c_chain.empty()
                                            ? (use_spec_halo ? std::move(tier_b_halo_src) : std::move(tier_b_src))
                                            : std::move(b_to_c_chain.back());
            case OutSlot::TierBSrc:     return std::move(tier_b_src);
            case OutSlot::TierBHaloSrc: return std::move(tier_b_halo_src);
        }
        return {};
    }
};

bool prepareGlobalScatterPlan(IGpuDevice& device,
                              TransientTexturePool& pool,
                              SpectralLUTCache& lut_cache,
                              const ResolvedFilmStock& stock,
                              const FilmSimulateParams& sim,
                              GpuTextureHandle scene_tex,
                              GpuTextureHandle exp_lut,
                              GlobalScatterPlan& plan)
{
    const TextureDesc sd = device.textureDesc(scene_tex);
    if (sd.width == 0 || sd.height == 0) return false;

    const assets::ReflectancePriorRPR1* prior = lut_cache.reflectancePrior().get();
    plan = {};
    plan.topo    = computeScatterPyramidTopology(sd.width, sd.height);
    plan.scatter = resolveOpticalScatter(stock, sim);
    const float gateW = (sim.gate_width_mm > 0.0f) ? sim.gate_width_mm
                      : ((stock.default_gauge_mm_w > 0.0f) ? stock.default_gauge_mm_w : 36.0f);
    plan.gate_width_mm = gateW;
    plan.blurs = computeScatterBlurParams(plan.scatter, plan.topo, gateW);

    auto acquireF16 = [&](uint32_t w, uint32_t h, const char* label) {
        return pool.acquire({w, h, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                             TextureUsage::Sampled | TextureUsage::Storage, label});
    };

    const bool useTierA = plan.scatter.active_turb_near;
    const bool useTierB = plan.scatter.active_turb_wide || plan.scatter.active_halo_near;
    const bool useTierC = plan.scatter.active_halo_base;

    // 81-band spectral halation launch LUT at Tier B (only when base halation is active and F_c(lambda) varies)
    if (plan.scatter.halo.use_spectral_halo_lut && (plan.scatter.active_halo_near || plan.scatter.active_halo_base)) {
        GpuTextureHandle hLut = lut_cache.getOrBuildHalationExposureLUT(
            stock, plan.scatter.halo.halo_spectral_sensitivities, sim.match_working_white_balance, nullptr,
            sim.camera_sensor.active ? &sim.camera_sensor : nullptr,
            &sim.lens_filter);
        if (hLut.valid()) {
            plan.halo_exp_lut  = hLut;
            plan.halo_exp_pin  = SpectralLUTCache::ScopedPin(lut_cache, hLut);
            plan.use_spec_halo = true;
        }
    }
    plan.use_halo_ring        = plan.scatter.active_halo_near && plan.scatter.halo.ring_active;
    plan.expose_direct_needed = useTierA || plan.scatter.active_turb_wide || !plan.use_spec_halo;
    plan.expose_at_tier_a     = useTierA;

    const uint32_t expW   = useTierA ? plan.topo.tier_a_w : plan.topo.tier_b_w;
    const uint32_t expH   = useTierA ? plan.topo.tier_a_h : plan.topo.tier_b_h;
    const uint32_t expStr = useTierA ? plan.topo.stride_a : plan.topo.stride_b;

    plan.expose_up = {};
    plan.expose_up.width           = expW;
    plan.expose_up.height          = expH;
    populateExposureLutDomain(plan.expose_up, device.textureDesc(exp_lut), prior, sim.camera_sensor);
    plan.expose_up.scene_width     = sd.width;
    plan.expose_up.scene_height    = sd.height;
    plan.expose_up.exposure_gain   = std::pow(2.0f, sim.exposure_ev);
    plan.expose_up.sample_stride   = expStr;
    plan.expose_up.wb_r            = sim.wb_gains[0];
    plan.expose_up.wb_g            = sim.wb_gains[1];
    plan.expose_up.wb_b            = sim.wb_gains[2];
    plan.expose_up.camera_preflash = std::clamp(sim.camera_preflash, 0.0f, 0.25f);
    plan.expose_up.hdr_headroom    = std::max(sim.hdr_headroom, 1.0f);
    plan.expose_up.hdr_range       = std::clamp(sim.hdr_range, 0.0f, 1.0f);
    plan.expose_up.hdr_rolloff     = std::clamp(sim.hdr_rolloff, 0.0f, 2.0f);
    for (int i = 0; i < 4; ++i) plan.expose_up.gate_rect[i] = sim.gate_rect_px[i];
    plan.expose_up.gate_geom[0]    = sim.gate_radius_px;
    plan.expose_up.gate_geom[1]    = std::max(sim.gate_corner_px, 0.0f);
    plan.expose_up.gate_geom[2]    = sim.scene_tone_key;
    plan.expose_up.gate_geom[3]    = std::max(sim.gate_tooth_px, 0.0f);
    plan.expose_up.scene_creative[0] = std::clamp(sim.scene_highlights, -1.0f, 1.0f);
    plan.expose_up.scene_creative[1] = std::clamp(sim.scene_shadows, -1.0f, 1.0f);
    plan.expose_up.scene_creative[2] = std::clamp(sim.scene_saturation_offset, -1.0f, 1.0f);
    plan.expose_up.scene_creative[3] = std::clamp(sim.scene_vibrance, -1.0f, 1.0f);

    if (plan.use_spec_halo) {
        plan.halo_expose_up               = plan.expose_up;
        plan.halo_expose_up.width         = plan.topo.tier_b_w;
        plan.halo_expose_up.height        = plan.topo.tier_b_h;
        plan.halo_expose_up.sample_stride = plan.topo.stride_b;
        populateExposureLutDomain(plan.halo_expose_up, device.textureDesc(plan.halo_exp_lut), prior, sim.camera_sensor);
        plan.tier_b_halo_src = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterHaloSpecSrc");
        if (!plan.tier_b_halo_src.valid()) return false;
    }

    if (plan.use_halo_ring) {
        plan.tier_b_ring = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterHaloRing");
        if (!plan.tier_b_ring.valid()) return false;
    }

    if (useTierA) {
        plan.tier_a_src = acquireF16(plan.topo.tier_a_w, plan.topo.tier_a_h, "ScatterTierASrc");
        plan.tier_a_tmp = acquireF16(plan.topo.tier_a_w, plan.topo.tier_a_h, "ScatterTierATmp");
        if (!plan.tier_a_src.valid() || !plan.tier_a_tmp.valid()) return false;
        if (plan.blurs.bh_tn.radius > 0) {
            plan.tier_a_tn = acquireF16(plan.topo.tier_a_w, plan.topo.tier_a_h, "ScatterTurbNear");
            if (!plan.tier_a_tn.valid()) return false;
        }
        const bool directNeedsB = plan.scatter.active_turb_wide || (!plan.use_spec_halo && (useTierB || useTierC));
        plan.need_b_ds = directNeedsB && plan.topo.has_b_ds;
        if (plan.need_b_ds) {
            plan.tier_b_src = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterTierBSrc");
            if (!plan.tier_b_src.valid()) return false;
        }
        if (useTierB) {
            if (plan.blurs.bh_tw.radius > 0 || plan.blurs.bh_hn.radius > 0) {
                plan.tier_b_tmp = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterTierBTmp");
                if (!plan.tier_b_tmp.valid()) return false;
            }
            if (plan.scatter.active_turb_wide && plan.blurs.bh_tw.radius > 0) {
                plan.tier_b_tw = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterTurbWide");
                if (!plan.tier_b_tw.valid()) return false;
            }
            if (plan.scatter.active_halo_near && plan.blurs.bh_hn.radius > 0) {
                plan.tier_b_hn = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterHaloNear");
                if (!plan.tier_b_hn.valid()) return false;
            }
        }
        plan.need_c_ds = useTierC && !plan.topo.b_to_c_steps.empty();
        if (plan.need_c_ds) {
            for (const auto& step : plan.topo.b_to_c_steps) {
                auto lv = acquireF16(step.dst_w, step.dst_h, "ScatterPyrBC");
                if (!lv.valid()) return false;
                plan.b_to_c_chain.push_back(std::move(lv));
            }
        }
        if (useTierC && plan.blurs.bh_hb.radius > 0) {
            plan.tier_c_tmp = acquireF16(plan.topo.tier_c_w, plan.topo.tier_c_h, "ScatterTierCTmp");
            plan.tier_c_hb  = acquireF16(plan.topo.tier_c_w, plan.topo.tier_c_h, "ScatterHaloBase");
            if (!plan.tier_c_tmp.valid() || !plan.tier_c_hb.valid()) return false;
        }
        plan.out_w        = plan.topo.tier_a_w;
        plan.out_h        = plan.topo.tier_a_h;
        plan.need_combine = true;
        plan.out_slot     = GlobalScatterPlan::OutSlot::TierATmp;
    } else if (useTierB) {
        if (plan.expose_direct_needed) {
            plan.tier_b_src = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterTierBSrc");
            if (!plan.tier_b_src.valid()) return false;
        }
        plan.tier_b_tmp = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterTierBTmp");
        if (!plan.tier_b_tmp.valid()) return false;
        if (plan.scatter.active_turb_wide && plan.blurs.bh_tw.radius > 0) {
            plan.tier_b_tw = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterTurbWide");
            if (!plan.tier_b_tw.valid()) return false;
        }
        if (plan.scatter.active_halo_near && plan.blurs.bh_hn.radius > 0) {
            plan.tier_b_hn = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "ScatterHaloNear");
            if (!plan.tier_b_hn.valid()) return false;
        }
        plan.need_c_ds = useTierC && !plan.topo.b_to_c_steps.empty();
        if (plan.need_c_ds) {
            for (const auto& step : plan.topo.b_to_c_steps) {
                auto lv = acquireF16(step.dst_w, step.dst_h, "ScatterPyrBC");
                if (!lv.valid()) return false;
                plan.b_to_c_chain.push_back(std::move(lv));
            }
        }
        if (useTierC && plan.blurs.bh_hb.radius > 0) {
            plan.tier_c_tmp = acquireF16(plan.topo.tier_c_w, plan.topo.tier_c_h, "ScatterTierCTmp");
            plan.tier_c_hb  = acquireF16(plan.topo.tier_c_w, plan.topo.tier_c_h, "ScatterHaloBase");
            if (!plan.tier_c_tmp.valid() || !plan.tier_c_hb.valid()) return false;
        }
        plan.out_w        = plan.topo.tier_b_w;
        plan.out_h        = plan.topo.tier_b_h;
        plan.need_combine = true;
        plan.out_slot     = GlobalScatterPlan::OutSlot::TierBTmp;
    } else {
        if (plan.expose_direct_needed) {
            plan.tier_b_src = acquireF16(plan.topo.tier_b_w, plan.topo.tier_b_h, "HaloBaseExpose");
            if (!plan.tier_b_src.valid()) return false;
        }
        plan.need_c_ds = !plan.topo.b_to_c_steps.empty();
        if (plan.need_c_ds) {
            for (const auto& step : plan.topo.b_to_c_steps) {
                auto lv = acquireF16(step.dst_w, step.dst_h, "HaloPyrLevel");
                if (!lv.valid()) return false;
                plan.b_to_c_chain.push_back(std::move(lv));
            }
        }
        if (useTierC && plan.blurs.bh_hb.radius > 0) {
            plan.tier_c_tmp = acquireF16(plan.topo.tier_c_w, plan.topo.tier_c_h, "HaloBlurTmp");
            plan.tier_c_hb  = acquireF16(plan.topo.tier_c_w, plan.topo.tier_c_h, "HaloBlurOut");
            if (!plan.tier_c_tmp.valid() || !plan.tier_c_hb.valid()) return false;
        }
        plan.out_w = plan.topo.tier_c_w;
        plan.out_h = plan.topo.tier_c_h;
        if (useTierC && plan.scatter.halo.has_return_matrix) {
            if (!plan.tier_c_tmp.valid()) {
                plan.tier_c_tmp = acquireF16(plan.topo.tier_c_w, plan.topo.tier_c_h, "HaloRetOut");
                if (!plan.tier_c_tmp.valid()) return false;
            }
            plan.need_combine = true;
            plan.out_slot     = GlobalScatterPlan::OutSlot::TierCTmp;
        } else {
            plan.need_combine = false;
            if (useTierC && plan.blurs.bh_hb.radius > 0) {
                plan.out_slot = GlobalScatterPlan::OutSlot::TierCHb;
            } else if (!plan.b_to_c_chain.empty()) {
                plan.out_slot = GlobalScatterPlan::OutSlot::TierCLast;
            } else {
                plan.out_slot = plan.use_spec_halo
                    ? GlobalScatterPlan::OutSlot::TierBHaloSrc
                    : GlobalScatterPlan::OutSlot::TierBSrc;
            }
        }
    }
    return true;
}

void encodeGlobalScatterPlan(IGpuCommandEncoder& enc,
                             const GlobalScatterPlan& plan,
                             const LightLeakStage::Pass& leakPass,
                             GpuTextureHandle scene_tex,
                             GpuTextureHandle exp_lut,
                             GpuComputePipelineHandle pso_expose,
                             GpuComputePipelineHandle pso_downsample,
                             GpuComputePipelineHandle pso_blur_h16,
                             GpuComputePipelineHandle pso_blur_v16,
                             GpuComputePipelineHandle pso_halation_ring,
                             GpuSamplerHandle linear_sampler,
                             GpuComputePipelineHandle pso_scatter_combine)
{
    GpuTextureHandle tierBHandle{};
    if (plan.expose_direct_needed) {
        const GpuTextureHandle expDst = plan.expose_at_tier_a ? plan.tier_a_src.handle() : plan.tier_b_src.handle();
        if (leakPass.active()) {
            leakPass.dispatch(enc, plan.expose_up, scene_tex, exp_lut, expDst);
        } else {
            BufferBinding bUp[1] = {BufferBinding::inlineBytes(&plan.expose_up, sizeof(plan.expose_up))};
            TextureBinding tUp[3] = {{scene_tex}, {exp_lut}, {expDst}};
            enc.dispatchCompute(pso_expose, {bUp, tUp, {}}, plan.expose_up.width, plan.expose_up.height, 1, 16, 16, 1);
        }

        tierBHandle = plan.expose_at_tier_a ? plan.tier_a_src.handle() : plan.tier_b_src.handle();
        if (plan.need_b_ds) {
            PyramidDownsampleParamsGPU dp{plan.topo.tier_a_w, plan.topo.tier_a_h, plan.topo.tier_b_w, plan.topo.tier_b_h};
            BufferBinding bD[1] = {BufferBinding::inlineBytes(&dp, sizeof(dp))};
            TextureBinding tD[2] = {{plan.tier_a_src.handle()}, {plan.tier_b_src.handle()}};
            enc.dispatchCompute(pso_downsample, {bD, tD, {}}, dp.dst_width, dp.dst_height, 1, 16, 16, 1);
            tierBHandle = plan.tier_b_src.handle();
        }
    }

    if (plan.use_spec_halo) {
        if (leakPass.active()) {
            leakPass.dispatch(enc, plan.halo_expose_up, scene_tex, plan.halo_exp_lut, plan.tier_b_halo_src.handle());
        } else {
            BufferBinding bH[1] = {BufferBinding::inlineBytes(&plan.halo_expose_up, sizeof(plan.halo_expose_up))};
            TextureBinding tH[3] = {{scene_tex}, {plan.halo_exp_lut}, {plan.tier_b_halo_src.handle()}};
            enc.dispatchCompute(pso_expose, {bH, tH, {}}, plan.halo_expose_up.width, plan.halo_expose_up.height, 1, 16, 16, 1);
        }
    }

    const GpuTextureHandle haloTierBHandle = plan.use_spec_halo ? plan.tier_b_halo_src.handle() : tierBHandle;
    if (!tierBHandle.valid()) tierBHandle = haloTierBHandle;

    GpuTextureHandle tierCHandle = haloTierBHandle;
    if (plan.need_c_ds) {
        for (size_t i = 0; i < plan.b_to_c_chain.size(); ++i) {
            const auto& st = plan.topo.b_to_c_steps[i];
            PyramidDownsampleParamsGPU dp{st.src_w, st.src_h, st.dst_w, st.dst_h};
            BufferBinding bD[1] = {BufferBinding::inlineBytes(&dp, sizeof(dp))};
            TextureBinding tD[2] = {{tierCHandle}, {plan.b_to_c_chain[i].handle()}};
            enc.dispatchCompute(pso_downsample, {bD, tD, {}}, dp.dst_width, dp.dst_height, 1, 16, 16, 1);
            tierCHandle = plan.b_to_c_chain[i].handle();
        }
    }

    auto dispatchBlurHV = [&](const BlurParamsGPU& bh, const BlurParamsGPU& bv,
                              GpuTextureHandle src, GpuTextureHandle tmp, GpuTextureHandle dst) {
        BufferBinding bH[1] = {BufferBinding::inlineBytes(&bh, sizeof(bh))};
        TextureBinding tH[2] = {{src}, {tmp}};
        enc.dispatchCompute(pso_blur_h16, {bH, tH, {}}, bh.width, bh.height, 1, 128, 1, 1);
        BufferBinding bV[1] = {BufferBinding::inlineBytes(&bv, sizeof(bv))};
        TextureBinding tV[2] = {{tmp}, {dst}};
        enc.dispatchCompute(pso_blur_v16, {bV, tV, {}}, bv.width, bv.height, 1, 4, 64, 1);
    };

    GpuTextureHandle hbTex = tierCHandle;
    if (plan.scatter.active_halo_base && plan.blurs.bh_hb.radius > 0) {
        dispatchBlurHV(plan.blurs.bh_hb, plan.blurs.bv_hb, tierCHandle, plan.tier_c_tmp.handle(), plan.tier_c_hb.handle());
        hbTex = plan.tier_c_hb.handle();
    }

    GpuTextureHandle twTex = tierBHandle;
    if (plan.scatter.active_turb_wide && plan.blurs.bh_tw.radius > 0) {
        dispatchBlurHV(plan.blurs.bh_tw, plan.blurs.bv_tw, tierBHandle, plan.tier_b_tmp.handle(), plan.tier_b_tw.handle());
        twTex = plan.tier_b_tw.handle();
    }

    GpuTextureHandle hnTex = haloTierBHandle;
    if (plan.scatter.active_halo_near && plan.blurs.bh_hn.radius > 0) {
        dispatchBlurHV(plan.blurs.bh_hn, plan.blurs.bv_hn, haloTierBHandle, plan.tier_b_tmp.handle(), plan.tier_b_hn.handle());
        hnTex = plan.tier_b_hn.handle();
    }
    if (plan.use_halo_ring && pso_halation_ring.valid() && linear_sampler.valid()) {
        const HalationRingParamsGPU rp = buildHalationRingParams(
            plan.scatter.halo, plan.topo.tier_b_w, plan.topo.tier_b_h, plan.gate_width_mm);
        BufferBinding bR[1] = {BufferBinding::inlineBytes(&rp, sizeof(rp))};
        TextureBinding tR[2] = {{hnTex}, {plan.tier_b_ring.handle()}};
        SamplerBinding sR[1] = {{linear_sampler}};
        enc.dispatchCompute(pso_halation_ring, {bR, tR, sR}, rp.width, rp.height, 1, 16, 16, 1);
        hnTex = plan.tier_b_ring.handle();
    }

    GpuTextureHandle tnTex = plan.expose_at_tier_a ? plan.tier_a_src.handle() : tierBHandle;
    if (plan.scatter.active_turb_near && plan.blurs.bh_tn.radius > 0) {
        dispatchBlurHV(plan.blurs.bh_tn, plan.blurs.bv_tn, plan.tier_a_src.handle(), plan.tier_a_tmp.handle(), plan.tier_a_tn.handle());
        tnTex = plan.tier_a_tn.handle();
    }

    if (plan.need_combine) {
        ScatterCombineParamsGPU cp = buildScatterCombineParams(
            plan.scatter, plan.out_w, plan.out_h,
            plan.topo.tier_a_w, plan.topo.tier_a_h,
            plan.topo.tier_b_w, plan.topo.tier_b_h,
            plan.topo.tier_b_w, plan.topo.tier_b_h,
            plan.topo.tier_c_w, plan.topo.tier_c_h);
        BufferBinding bC[1] = {BufferBinding::inlineBytes(&cp, sizeof(cp))};
        TextureBinding tC[5] = {{tnTex}, {twTex}, {hnTex}, {hbTex}, {plan.outHandle()}};
        enc.dispatchCompute(pso_scatter_combine, {bC, tC, {}}, plan.out_w, plan.out_h, 1, 16, 16, 1);
    }
}

} // namespace

TransientTexturePool::Lease FilmEngineRuntime::buildGlobalHalationPyramid(const ResolvedFilmStock& stock,
                                                                          const FilmSimulateParams& sim,
                                                                          GpuTextureHandle scene_tex,
                                                                          GpuTextureHandle exp_lut,
                                                                          double& accum_gpu_ms)
{
    GlobalScatterPlan plan{};
    if (!prepareGlobalScatterPlan(device_, pool_, lut_cache_,
                                  stock, sim, scene_tex, exp_lut, plan)) {
        return {};
    }
    LightLeakStage::Pass leakPass;
    if (!light_leak_.prepare(sim.light_leak, leakPass)) {
        return {};
    }

    DispatchStats st{};
    const bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        encodeGlobalScatterPlan(enc, plan, leakPass, scene_tex, exp_lut,
                                pso_upstream_expose_, pso_downsample_,
                                pso_blur_h16_, pso_blur_v16_,
                                pso_halation_ring_, linear_clamp_sampler_,
                                pso_scatter_combine_);
    }, &st);
    accum_gpu_ms += st.gpu_ms;
    if (!ok) return {};
    return plan.takeOutputLease();
}

// Emulsion MTF on a tile's exposure, share * G(primary) + (1 - share) * G(secondary) per layer.
// Returns the texture holding the result: `exp` untouched when there is no blur, `out` for one scale or
// a sub-pixel second scale, and `exp` itself (overwritten) when both scales are blurred. `tmp` is scratch.
static GpuTextureHandle encodeEmulsionMtf(IGpuCommandEncoder& enc, const ResolvedEmulsionMtf& mtf,
                                          GpuComputePipelineHandle pso_h, GpuComputePipelineHandle pso_v,
                                          GpuComputePipelineHandle pso_v_mix,
                                          uint32_t w, uint32_t h,
                                          GpuTextureHandle exp, GpuTextureHandle tmp, GpuTextureHandle out) {
    if (mtf.primary_radius <= 0) return exp;
    const int32_t r1 = mtf.primary_radius;
    BlurParamsGPU h1{w, h, 1, 0, {mtf.primary_px[0], mtf.primary_px[1], mtf.primary_px[2], 0.0f}, r1, 0, 0, 0};
    BufferBinding bH1[1] = {BufferBinding::inlineBytes(&h1, sizeof(h1))};
    TextureBinding tH1[2] = {{exp}, {tmp}};
    enc.dispatchCompute(pso_h, {bH1, tH1, {}}, w, h, 1, 128, 1, 1);

    if (!mtf.two_scale) {
        BlurParamsGPU v1{w, h, 0, 1, {mtf.primary_px[0], mtf.primary_px[1], mtf.primary_px[2], 0.0f}, r1, 0, 0, 0};
        BufferBinding bV1[1] = {BufferBinding::inlineBytes(&v1, sizeof(v1))};
        TextureBinding tV1[2] = {{tmp}, {out}};
        enc.dispatchCompute(pso_v, {bV1, tV1, {}}, w, h, 1, 4, 64, 1);
        return out;
    }
    if (mtf.secondary_radius <= 0) {
        // Second scale under a pixel: out = share * blur(primary) + (1 - share) * exposure.
        BlurMixParamsGPU v1{};
        v1.width = w; v1.height = h; v1.radius = r1;
        for (int c = 0; c < 3; ++c) { v1.sigma_px[c] = mtf.primary_px[c]; v1.mix[c] = mtf.share[c]; }
        BufferBinding bV1[1] = {BufferBinding::inlineBytes(&v1, sizeof(v1))};
        TextureBinding tV1[3] = {{tmp}, {exp}, {out}};
        enc.dispatchCompute(pso_v_mix, {bV1, tV1, {}}, w, h, 1, 4, 64, 1);
        return out;
    }
    // Both scales blur: finish the primary in `out`, blur the secondary through `tmp`, blend into `exp`.
    BlurParamsGPU v1{w, h, 0, 1, {mtf.primary_px[0], mtf.primary_px[1], mtf.primary_px[2], 0.0f}, r1, 0, 0, 0};
    BufferBinding bV1[1] = {BufferBinding::inlineBytes(&v1, sizeof(v1))};
    TextureBinding tV1[2] = {{tmp}, {out}};
    enc.dispatchCompute(pso_v, {bV1, tV1, {}}, w, h, 1, 4, 64, 1);

    const int32_t r2 = mtf.secondary_radius;
    BlurParamsGPU h2{w, h, 1, 0, {mtf.secondary_px[0], mtf.secondary_px[1], mtf.secondary_px[2], 0.0f}, r2, 0, 0, 0};
    BufferBinding bH2[1] = {BufferBinding::inlineBytes(&h2, sizeof(h2))};
    TextureBinding tH2[2] = {{exp}, {tmp}};
    enc.dispatchCompute(pso_h, {bH2, tH2, {}}, w, h, 1, 128, 1, 1);

    BlurMixParamsGPU v2{};
    v2.width = w; v2.height = h; v2.radius = r2;
    for (int c = 0; c < 3; ++c) { v2.sigma_px[c] = mtf.secondary_px[c]; v2.mix[c] = 1.0f - mtf.share[c]; }
    BufferBinding bV2[1] = {BufferBinding::inlineBytes(&v2, sizeof(v2))};
    TextureBinding tV2[3] = {{tmp}, {out}, {exp}};
    enc.dispatchCompute(pso_v_mix, {bV2, tV2, {}}, w, h, 1, 4, 64, 1);
    return exp;
}

bool FilmEngineRuntime::simulateRegion(const ResolvedFilmStock& stock,
                                       const FilmSimulateParams& sim,
                                       GpuTextureHandle scene_tex,
                                       GpuTextureHandle exp_lut,
                                       GpuTextureHandle global_halo_tex,
                                       const TileRegion& tile,
                                       uint32_t full_w,
                                       uint32_t full_h,
                                       GpuTextureHandle out_developed_tex,
                                       double& out_gpu_ms,
                                       uint32_t dst_offset_x,
                                       uint32_t dst_offset_y,
                                       uint32_t scratch_w,
                                       uint32_t scratch_h)
{
    TextureDesc sd = device_.textureDesc(scene_tex);
    TextureDesc hd = device_.textureDesc(global_halo_tex);
    if (sd.width == 0 || hd.width == 0) return false;
    const bool isMono = (stock.material->layout == DensityLayout::MonoSilver);

    float gateW = (sim.gate_width_mm  > 0.0f) ? sim.gate_width_mm  : stock.default_gauge_mm_w;
    float gateH = (sim.gate_height_mm > 0.0f) ? sim.gate_height_mm : stock.default_gauge_mm_h;
    float pxPerMMX = static_cast<float>(full_w) / std::max(gateW, 1.0f);
    float pxPerMMY = static_cast<float>(full_h) / std::max(gateH, 1.0f);
    float pxPerMM  = 0.5f * (pxPerMMX + pxPerMMY);

    const uint32_t sw = std::max(tile.work_w, scratch_w);
    const uint32_t sh = std::max(tile.work_h, scratch_h);
    auto expTex  = pool_.acquire({sw, sh, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "TileExpose"});
    auto mtfTmp  = pool_.acquire({sw, sh, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "TileMtfTmp"});
    auto mtfOut  = pool_.acquire({sw, sh, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "TileMtfOut"});
    if (!expTex.valid() || !mtfTmp.valid() || !mtfOut.valid()) return false;

    const ResolvedEmulsionMtf mtf = resolveEmulsionMtf(stock, sim.enable_mtf, pxPerMM);
    const auto scatter  = resolveOpticalScatter(stock, sim);
    const auto dirEff   = resolveEffectiveDir(stock, sim);
    const auto grainEff = resolveEffectiveGrain(stock, sim);
    const bool dirActive = !isMono && sim.enable_dir && dirEff.active;
    const bool hasDonors = dirActive && dirEff.donor_count > 0u && !stock.donor_layers.empty();

    float logHMin = -3.5f, logHMax = 2.5f;
    auto hdTable = isMono
        ? buildEffectiveStockCurve256(stock, sim, logHMin, logHMax)
        : buildEffectiveStockCurve768(stock, sim, dirEff, sim.enable_dir, logHMin, logHMax);
    auto bufHd = device_.createBuffer({hdTable.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "HdCurveBuf"});
    device_.uploadBuffer(bufHd, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(hdTable.data()), hdTable.size() * sizeof(Float4)));

    GpuTextureHandle donorExpLut{};
    SpectralLUTCache::ScopedPin donorExpPin;
    TransientTexturePool::Lease donorExpTex;
    if (hasDonors) {
        donorExpLut = lut_cache_.getOrBuildDonorExposureLUT(
            stock, sim.match_working_white_balance, nullptr,
            sim.camera_sensor.active ? &sim.camera_sensor : nullptr,
            &sim.lens_filter);
        if (!donorExpLut.valid()) {
            device_.destroyBuffer(bufHd);
            return false;
        }
        donorExpPin = SpectralLUTCache::ScopedPin(lut_cache_, donorExpLut);
        donorExpTex = pool_.acquire({sw, sh, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::Storage, "TileDonorExpose"});
        if (!donorExpTex.valid()) {
            device_.destroyBuffer(bufHd);
            return false;
        }
    }

    UpstreamExposeParamsGPU up{};
    up.width           = tile.work_w;
    up.height          = tile.work_h;
    populateExposureLutDomain(up, device_.textureDesc(exp_lut), lut_cache_.reflectancePrior().get(), sim.camera_sensor);
    up.roi_offset_x    = tile.apron_origin_x;
    up.roi_offset_y    = tile.apron_origin_y;
    up.scene_width     = sd.width;
    up.scene_height    = sd.height;
    up.exposure_gain   = std::pow(2.0f, sim.exposure_ev);
    up.sample_stride   = 1u;
    up.wb_r            = sim.wb_gains[0];
    up.wb_g            = sim.wb_gains[1];
    up.wb_b            = sim.wb_gains[2];
    up.camera_preflash = std::clamp(sim.camera_preflash, 0.0f, 0.25f);
    up.hdr_headroom    = std::max(sim.hdr_headroom, 1.0f);
    up.hdr_range       = std::clamp(sim.hdr_range, 0.0f, 1.0f);
    up.hdr_rolloff     = std::clamp(sim.hdr_rolloff, 0.0f, 2.0f);
    for (int i = 0; i < 4; ++i) up.gate_rect[i] = sim.gate_rect_px[i];
    up.gate_geom[0]    = sim.gate_radius_px;
    up.gate_geom[1]    = std::max(sim.gate_corner_px, 0.0f);
    up.gate_geom[2]    = sim.scene_tone_key;
    up.gate_geom[3]    = std::max(sim.gate_tooth_px, 0.0f);
    up.scene_creative[0] = std::clamp(sim.scene_highlights, -1.0f, 1.0f);
    up.scene_creative[1] = std::clamp(sim.scene_shadows, -1.0f, 1.0f);
    up.scene_creative[2] = std::clamp(sim.scene_saturation_offset, -1.0f, 1.0f);
    up.scene_creative[3] = std::clamp(sim.scene_vibrance, -1.0f, 1.0f);
    auto uboUp = uploadUniform(device_, up, "TileExposeUBO");
    UpstreamExposeParamsGPU donorUp = up;
    GpuBufferHandle uboDonorUp{};
    if (hasDonors) {
        populateExposureLutDomain(donorUp, device_.textureDesc(donorExpLut),
                                  lut_cache_.reflectancePrior().get(), sim.camera_sensor);
        uboDonorUp = uploadUniform(device_, donorUp, "TileDonorExposeUBO");
    }
    LightLeakStage::Pass leakPass;
    const bool leakOk = light_leak_.prepare(sim.light_leak, leakPass);

    float haloW[4]   = {scatter.scatter_weights_rgb[0], scatter.scatter_weights_rgb[1], scatter.scatter_weights_rgb[2], 0.0f};
    float directW[4] = {scatter.direct_weights_rgb[0],  scatter.direct_weights_rgb[1],  scatter.direct_weights_rgb[2],  0.0f};

    std::optional<grain::PitchGrainAtlas> pitchAtlas;
    const bool grainActive = sim.enable_grain && grainEff.rms_base > 0.0f;
    if (grainActive) {
        pitchAtlas = prepareEmulsionPitchAtlas(stock, sim, full_w, full_h);
    }
    const bool applyGrain = grainActive && pitchAtlas.has_value() && pitchAtlas->valid();
    if (!applyGrain) {
        pitchAtlas = grain_engine_.dummyPitchAtlas();
    }
    if (!pitchAtlas || !pitchAtlas->valid() || !leakOk) {
        device_.destroyBuffer(bufHd);
        device_.destroyBuffer(uboUp);
        if (uboDonorUp.valid()) device_.destroyBuffer(uboDonorUp);
        return false;
    }

    bool ok = false;
    DispatchStats st{};
    if (isMono) {
        DevelopFinalizeEmulsionMonoParamsGPU mp{};
        mp.out_width    = tile.out_w;
        mp.out_height   = tile.out_h;
        mp.full_width   = full_w;
        mp.full_height  = full_h;
        mp.roi_x        = tile.out_x;
        mp.roi_y        = tile.out_y;
        mp.apron_x      = tile.apron_x;
        mp.apron_y      = tile.apron_y;
        mp.halo_width   = hd.width;
        mp.halo_height  = hd.height;
        mp.curve_n      = 256u;
        mp.frame_seed   = sim.frame_seed;
        mp.logh_min     = logHMin;
        mp.logh_max     = logHMax;
        mp.halo_weight    = scatter.scatter_mono_weight;
        mp.dst_offset_x   = dst_offset_x;
        mp.dst_offset_y   = dst_offset_y;
        mp.grain_origin_x = sim.frame_origin_px[0];
        mp.grain_origin_y = sim.frame_origin_px[1];
        mp.direct_weight  = scatter.direct_mono_weight;
        for (int i = 0; i < 4; ++i) mp.carrier_rect[i] = sim.carrier_rect_px[i];
        mp.carrier_geom[0] = std::max(sim.carrier_corner_px, 0.0f);
        mp.carrier_geom[1] = sim.carrier_shadow_radius_px;
        mp.carrier_geom[2] = std::max(sim.carrier_filing_depth_px, 0.0f);
        mp.carrier_geom[3] = std::max(sim.carrier_filing_cell_px, 1.0f);
        mp.grain.d_max_and_scale[0]        = pitchAtlas->d_max[0];
        mp.grain.d_max_and_scale[1]        = pitchAtlas->d_max[0];
        mp.grain.d_max_and_scale[2]        = pitchAtlas->d_max[0];
        mp.grain.d_max_and_scale[3]        = applyGrain ? std::clamp(sim.grain_scale, 0.0f, 3.0f) : 0.0f;
        mp.grain.geom[0]                   = pxPerMMX;
        mp.grain.geom[1]                   = pxPerMMY;
        mp.grain.geom[2]                   = std::clamp(sim.grain_size_scale, 0.25f, 8.0f);
        mp.grain.geom[3]                   = 0.0f;
        mp.grain.layer_scale_and_coarse[0] = 1.0f;
        mp.grain.layer_scale_and_coarse[1] = 1.0f;
        mp.grain.layer_scale_and_coarse[2] = 1.0f;
        mp.grain.layer_scale_and_coarse[3] = pitchAtlas->coarse_footprint_scale;
        mp.grain.flags[0]                  = applyGrain ? 1u : 0u;
        mp.grain.flags[1]                  = pitchAtlas->isotropic_rot ? 1u : 0u;
        mp.grain.flags[2]                  = sim.frame_seed;
        mp.grain.flags[3]                  = 0u;
        auto uboMono = uploadUniform(device_, mp, "DevEmulsionMonoUBO");

        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bUp[1] = {{uboUp, 0}};
            TextureBinding tUp[3] = {{scene_tex}, {exp_lut}, {expTex.handle()}};
            if (leakPass.active()) {
                leakPass.dispatch(enc, up, scene_tex, exp_lut, expTex.handle());
            } else {
                enc.dispatchCompute(pso_upstream_expose_, {bUp, tUp, {}}, tile.work_w, tile.work_h, 1, 16, 16, 1);
            }

            const GpuTextureHandle mtfSrc = encodeEmulsionMtf(
                enc, mtf, pso_blur_h16_, pso_blur_v16_, pso_blur_v16_mix_, tile.work_w, tile.work_h,
                expTex.handle(), mtfTmp.handle(), mtfOut.handle());

            BufferBinding bM[3]  = {{uboMono, 0}, {bufHd, 0}, {pitchAtlas->table_buf, 0}};
            TextureBinding tM[4] = {{mtfSrc}, {global_halo_tex}, {pitchAtlas->atlas_tex}, {out_developed_tex}};
            SamplerBinding sM[1] = {{pitchAtlas->sampler}};
            enc.dispatchCompute(pso_dev_emulsion_mono_, {bM, tM, sM}, tile.out_w, tile.out_h, 1, 8, 8, 1);
        }, &st);
        device_.destroyBuffer(uboMono);
    } else {
        TransientTexturePool::Lease preDir;
        if (dirActive) {
            preDir = pool_.acquire({sw, sh, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                    TextureUsage::Sampled | TextureUsage::Storage, "TilePreDir"});
            if (!preDir.valid()) {
                device_.destroyBuffer(bufHd);
                device_.destroyBuffer(uboUp);
                if (uboDonorUp.valid()) device_.destroyBuffer(uboDonorUp);
                return false;
            }
        }

        GpuBufferHandle uboPreDir{};
        GpuBufferHandle uboDirH{};
        GpuBufferHandle uboDirV{};
        float dirSig = (dirActive && dirEff.radius_mm > 0.0f) ? (dirEff.radius_mm * pxPerMM) : 0.0f;
        int dirRad = (dirSig > 0.05f) ? clampCeilToInt(3.0f * dirSig, 1, 48) : 0;

        if (dirActive) {
            float dmaxInv[4] = {
                1.0f / std::max(stock.hd_curves[0].dMax(), 1e-6f),
                1.0f / std::max(stock.hd_curves[1].dMax(), 1e-6f),
                1.0f / std::max(stock.hd_curves[2].dMax(), 1e-6f),
                0.0f
            };
            float dirKappa[4] = {stock.dir_release_kappa[0], stock.dir_release_kappa[1], stock.dir_release_kappa[2], 0.0f};
            float dirGamma[4] = {stock.dir_release_gamma[0], stock.dir_release_gamma[1], stock.dir_release_gamma[2], 0.0f};

            DevelopPreDirParamsGPU pdp{};
            pdp.width         = tile.work_w;
            pdp.height        = tile.work_h;
            pdp.full_width    = full_w;
            pdp.full_height   = full_h;
            pdp.tile_origin_x = tile.apron_origin_x;
            pdp.tile_origin_y = tile.apron_origin_y;
            pdp.halo_width    = hd.width;
            pdp.halo_height   = hd.height;
            pdp.curve_n       = 256u;
            pdp.polarity      = (stock.material->polarity == FilmPolarity::Positive) ? 1u : 0u;
            pdp.logh_min      = logHMin;
            pdp.logh_max      = logHMax;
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
            pdp.donor_count   = hasDonors ? dirEff.donor_count : 0u;
            uboPreDir = uploadUniform(device_, pdp, "PreDirUBO");

            if (dirRad > 0) {
                BlurParamsGPU bDirH{tile.work_w, tile.work_h, 1, 0, {dirSig, dirSig, dirSig, 0.0f}, dirRad, 0, 0, 0};
                BlurParamsGPU bDirV{tile.work_w, tile.work_h, 0, 1, {dirSig, dirSig, dirSig, 0.0f}, dirRad, 0, 0, 0};
                uboDirH = uploadUniform(device_, bDirH, "DirH");
                uboDirV = uploadUniform(device_, bDirV, "DirV");
            }
        }

        DevelopFinalizeEmulsionU16ParamsGPU fp{};
        fp.out_width     = tile.out_w;
        fp.out_height    = tile.out_h;
        fp.full_width    = full_w;
        fp.full_height   = full_h;
        fp.roi_x         = tile.out_x;
        fp.roi_y         = tile.out_y;
        fp.apron_x       = tile.apron_x;
        fp.apron_y       = tile.apron_y;
        fp.halo_width    = hd.width;
        fp.halo_height   = hd.height;
        fp.curve_n       = 256u;
        fp.has_dir       = dirActive ? 1u : 0u;
        fp.logh_min      = logHMin;
        fp.logh_max      = logHMax;
        fp.bleach_bypass = (stock.material->layout == DensityLayout::ColorCMY_Silver) ? std::clamp(sim.bleach_bypass, 0.0f, 1.0f) : 0.0f;
        fp.frame_seed    = sim.frame_seed;
        std::memcpy(fp.halo_weights,   haloW,   sizeof(haloW));
        std::memcpy(fp.direct_weights, directW, sizeof(directW));
        fp.dst_offset_x     = dst_offset_x;
        fp.dst_offset_y     = dst_offset_y;
        fp.grain_origin_x   = sim.frame_origin_px[0];
        fp.grain_origin_y   = sim.frame_origin_px[1];
        for (int i = 0; i < 4; ++i) fp.carrier_rect[i] = sim.carrier_rect_px[i];
        fp.carrier_geom[0]  = std::max(sim.carrier_corner_px, 0.0f);
        fp.carrier_geom[1]  = sim.carrier_shadow_radius_px;
        fp.carrier_geom[2]  = std::max(sim.carrier_filing_depth_px, 0.0f);
        fp.carrier_geom[3]  = std::max(sim.carrier_filing_cell_px, 1.0f);
        fp.grain.d_max_and_scale[0]        = pitchAtlas->d_max[0];
        fp.grain.d_max_and_scale[1]        = pitchAtlas->d_max[1];
        fp.grain.d_max_and_scale[2]        = pitchAtlas->d_max[2];
        fp.grain.d_max_and_scale[3]        = applyGrain ? std::clamp(sim.grain_scale, 0.0f, 3.0f) : 0.0f;
        fp.grain.geom[0]                   = pxPerMMX;
        fp.grain.geom[1]                   = pxPerMMY;
        fp.grain.geom[2]                   = std::clamp(sim.grain_size_scale, 0.25f, 8.0f);
        fp.grain.geom[3]                   = grainEff.luma_corr_share;
        fp.grain.layer_scale_and_coarse[0] = std::clamp(sim.grain_layer_weights_scale[0], 0.0f, 3.0f);
        fp.grain.layer_scale_and_coarse[1] = std::clamp(sim.grain_layer_weights_scale[1], 0.0f, 3.0f);
        fp.grain.layer_scale_and_coarse[2] = std::clamp(sim.grain_layer_weights_scale[2], 0.0f, 3.0f);
        fp.grain.layer_scale_and_coarse[3] = pitchAtlas->coarse_footprint_scale;
        fp.grain.flags[0]                  = applyGrain ? 1u : 0u;
        fp.grain.flags[1]                  = pitchAtlas->isotropic_rot ? 1u : 0u;
        fp.grain.flags[2]                  = sim.frame_seed;
        fp.grain.flags[3]                  = (applyGrain && pitchAtlas->has_bleach_silver) ? 1u : 0u;
        GpuBufferHandle uboFin = uploadUniform(device_, fp, "DevEmulsionFinUBO");

        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            BufferBinding bUp[1] = {{uboUp, 0}};
            TextureBinding tUp[3] = {{scene_tex}, {exp_lut}, {expTex.handle()}};
            if (leakPass.active()) {
                leakPass.dispatch(enc, up, scene_tex, exp_lut, expTex.handle());
            } else {
                enc.dispatchCompute(pso_upstream_expose_, {bUp, tUp, {}}, tile.work_w, tile.work_h, 1, 16, 16, 1);
            }

            if (hasDonors) {
                if (leakPass.active()) {
                    leakPass.dispatch(enc, donorUp, scene_tex, donorExpLut, donorExpTex.handle());
                } else {
                    BufferBinding bDUp[1] = {{uboDonorUp, 0}};
                    TextureBinding tDUp[3] = {{scene_tex}, {donorExpLut}, {donorExpTex.handle()}};
                    enc.dispatchCompute(pso_upstream_expose_, {bDUp, tDUp, {}}, tile.work_w, tile.work_h, 1, 16, 16, 1);
                }
            }

            const GpuTextureHandle mtfSrc = encodeEmulsionMtf(
                enc, mtf, pso_blur_h16_, pso_blur_v16_, pso_blur_v16_mix_, tile.work_w, tile.work_h,
                expTex.handle(), mtfTmp.handle(), mtfOut.handle());

            GpuTextureHandle dirSrc = mtfSrc;
            if (dirActive) {
                BufferBinding bPD[2] = {{uboPreDir, 0}, {bufHd, 0}};
                TextureBinding tPD[4] = {{mtfSrc}, {global_halo_tex},
                                         {hasDonors ? donorExpTex.handle() : mtfSrc},
                                         {preDir.handle()}};
                enc.dispatchCompute(pso_dev_pre_dir_, {bPD, tPD, {}}, tile.work_w, tile.work_h, 1, 16, 16, 1);

                dirSrc = preDir.handle();
                if (dirRad > 0) {
                    BufferBinding bDH[1] = {{uboDirH, 0}};
                    TextureBinding tDH[2] = {{preDir.handle()}, {mtfTmp.handle()}};
                    enc.dispatchCompute(pso_blur_h16_, {bDH, tDH, {}}, tile.work_w, tile.work_h, 1, 128, 1, 1);
                    BufferBinding bDV[1] = {{uboDirV, 0}};
                    TextureBinding tDV[2] = {{mtfTmp.handle()}, {preDir.handle()}};
                    enc.dispatchCompute(pso_blur_v16_, {bDV, tDV, {}}, tile.work_w, tile.work_h, 1, 4, 64, 1);
                    dirSrc = preDir.handle();
                }
            }

            BufferBinding bF[3]  = {{uboFin, 0}, {bufHd, 0}, {pitchAtlas->table_buf, 0}};
            TextureBinding tF[5] = {{mtfSrc}, {global_halo_tex}, {dirSrc}, {pitchAtlas->atlas_tex}, {out_developed_tex}};
            SamplerBinding sF[1] = {{pitchAtlas->sampler}};
            enc.dispatchCompute(pso_dev_emulsion_u16_, {bF, tF, sF}, tile.out_w, tile.out_h, 1, 8, 8, 1);
        }, &st);

        if (uboPreDir.valid()) device_.destroyBuffer(uboPreDir);
        if (uboDirH.valid())   device_.destroyBuffer(uboDirH);
        if (uboDirV.valid())   device_.destroyBuffer(uboDirV);
        device_.destroyBuffer(uboFin);
    }

    device_.destroyBuffer(bufHd);
    device_.destroyBuffer(uboUp);
    if (uboDonorUp.valid()) device_.destroyBuffer(uboDonorUp);
    out_gpu_ms = st.gpu_ms;
    return ok;
}

bool FilmEngineRuntime::deliverRegion(const DevelopedFilm& dev,
                                      const RenderRequest& req,
                                      uint32_t full_w,
                                      uint32_t full_h,
                                      uint32_t roi_x,
                                      uint32_t roi_y,
                                      GpuTextureHandle target_tex,
                                      bool& out_used_fused,
                                      double& out_gpu_ms,
                                      uint32_t dev_apron_x,
                                      uint32_t dev_apron_y)
{
    if (!dev.material || !dev.density_tex.valid() || !target_tex.valid()) return false;
    if (!pso_upstream_expose_.valid() && !prewarmPipelines(false)) return false;

    TextureDesc td = device_.textureDesc(target_tex);
    GpuTextureHandle devTex{dev.density_tex.id};
    TextureDesc devDesc = device_.textureDesc(devTex);
    if (td.width == 0 || td.height == 0 || devDesc.width == 0 || devDesc.height == 0) return false;
    const bool isCineonDigital = (req.medium == OutputMediumKind::DigitalOutput)
        && (req.digital_output.style == DigitalReferenceStyle::CineonLog);
    const bool useEffects = req.output_effects.isActive() && !isCineonDigital;
    if (dev_apron_x + td.width > devDesc.width || dev_apron_y + td.height > devDesc.height) return false;

    const auto& mat = *dev.material;
    const bool isMono = (mat.layout == DensityLayout::MonoSilver);

    out_used_fused = !useEffects;
    const uint32_t linW = useEffects ? devDesc.width  : td.width;
    const uint32_t linH = useEffects ? devDesc.height : td.height;

    GpuTextureHandle lutTex{};
    SpectralLUTCache::ScopedPin lutPin;
    GpuBufferHandle uboMedium{};
    DirectViewParamsGPU dvP{};
    DigitalOutputParamsGPU dgP{};

    if (req.medium == OutputMediumKind::DirectView) {
        Spectrum81 lamp = directViewLampForKelvin(req.direct_view.backlight_kelvin, mat.polarity);
        const bool useSlideMidgrey = req.direct_view.adapt_to_midgrey
            && (mat.polarity == FilmPolarity::Positive) && !isMono;
        const bool adaptLad = useSlideMidgrey && req.direct_view.normalize_to_clear_base;
        const bool adapt18  = useSlideMidgrey && !req.direct_view.normalize_to_clear_base;
        lutTex = lut_cache_.getOrBuildPrintToXYZLUT(mat, lamp,
                                                    req.direct_view.normalize_to_clear_base,
                                                    req.direct_view.adapt_to_d65,
                                                    req.direct_view.callier_blend,
                                                    nullptr,
                                                    adaptLad,
                                                    mat.curves_are_status_a,
                                                    adapt18,
                                                    0.0f,
                                                    req.direct_view.negative_viewing_mode);
        if (!lutTex.valid()) return false;
        lutPin = SpectralLUTCache::ScopedPin(lut_cache_, lutTex);

        auto agAttn = SpectralLUTCache::computeSilverXYZAttenuation(mat, lamp, req.direct_view.callier_blend);
        dvP.width                 = linW;
        dvP.height                = linH;
        dvP.lut_dim               = 33u;
        dvP.invert_for_inspection = req.direct_view.invert_for_inspection ? 1u : 0u;
        dvP.d_max[0]              = mat.nominal_dmax[0];
        dvP.d_max[1]              = mat.nominal_dmax[1];
        dvP.d_max[2]              = mat.nominal_dmax[2];
        dvP.d_max[3]              = std::clamp(req.direct_view.shadow_detail, 0.0f, 1.0f);
        dvP.silver_xyz_attn[0]    = agAttn[0];
        dvP.silver_xyz_attn[1]    = agAttn[1];
        dvP.silver_xyz_attn[2]    = agAttn[2];
        dvP.exposure_and_flare[0] = std::pow(2.0f, req.direct_view.exposure_gain_ev);
        dvP.exposure_and_flare[1] = req.direct_view.viewing_flare;
        dvP.exposure_and_flare[2] = isMono ? 1.0f : 0.0f;
        dvP.exposure_and_flare[3] = std::clamp(req.direct_view.highlight_detail, 0.0f, 1.0f);
        dvP.grade                 = makeOutputGradeGPU(req.output_grade);
        dvP.display               = makeDisplayParamsGPU(req.display, roi_x, roi_y);
        if (useEffects) uboMedium = uploadUniform(device_, dvP, "DirectViewUBO");
    } else {
        auto optStock = pack_.resolveFilmStock(mat.id, 0.0f);
        const bool isCineonLog = (req.digital_output.style == DigitalReferenceStyle::CineonLog)
            && (mat.polarity == FilmPolarity::Negative);
        const bool isLabRefV2 = req.digital_output.lab_tone_active
            && ((req.digital_output.lab_tone_flags & 1u) != 0u)
            && !isCineonLog && (mat.polarity == FilmPolarity::Negative);
        const bool useDigitalRef = (isLabRefV2 || req.digital_output.style != DigitalReferenceStyle::Legacy)
            && !isCineonLog && (mat.polarity == FilmPolarity::Negative) && !isMono;
        std::array<float, 3> anchorLH{0.0f, 0.0f, 0.0f};
        float gamma = 1.0f;
        std::array<float, 3> agAttn{0.0f, 0.0f, 0.0f};
        if (isCineonLog) {
            const auto& recvSens = smpteRp180TelecineWeights();
            Spectrum81 eqEnergy{};
            eqEnergy.fill(1.0f);
            lutTex = lut_cache_.getOrBuildFilmToReceiverLUT(mat, recvSens, eqEnergy, {0.0f, 0.0f, 0.0f},
                                                            req.digital_output.callier_blend);
            if (!lutTex.valid()) return false;
            lutPin = SpectralLUTCache::ScopedPin(lut_cache_, lutTex);
            computeDigitalAnchorAndGammaImpl(mat, optStock ? &(*optStock) : nullptr, eqEnergy, recvSens,
                                             req.digital_output.callier_blend, anchorLH, gamma);
            agAttn = SpectralLUTCache::computeSilverReceiverAttenuation(mat, recvSens, eqEnergy,
                                                                        req.digital_output.callier_blend);
            if (req.simulate.bleach_bypass > 0.0f && mat.layout == DensityLayout::ColorCMY_Silver) {
                const float midSilver = std::clamp(req.simulate.bleach_bypass, 0.0f, 1.0f) *
                    (0.2126f * mat.nominal_midgrey_d[0] + 0.7152f * mat.nominal_midgrey_d[1] + 0.0722f * mat.nominal_midgrey_d[2]);
                for (int c = 0; c < 3; ++c) anchorLH[c] -= midSilver * agAttn[c];
            }
        } else if (useDigitalRef) {
            std::array<Spectrum81, 3> paperSens = isoStatusMWeights();
            if (auto edge = pack_.resolveReflectionPaper("ektacolor-edge");
                edge && !edge->components.empty() && edge->components[0].spectral_sensitivities.size() == 3) {
                paperSens = {
                    edge->components[0].spectral_sensitivities[0],
                    edge->components[0].spectral_sensitivities[1],
                    edge->components[0].spectral_sensitivities[2]
                };
            }
            Spectrum81 eqEnergy{};
            eqEnergy.fill(1.0f);
            const bool applyToe = !isLabRefV2 && (req.digital_output.style == DigitalReferenceStyle::AutoLevels);
            lutTex = lut_cache_.getOrBuildDigitalReferenceLUT(mat, optStock ? &(*optStock) : nullptr,
                                                              paperSens, req.digital_output.callier_blend,
                                                              applyToe, nullptr,
                                                              req.digital_output.receiver_bands_nm);
            if (!lutTex.valid()) return false;
            lutPin = SpectralLUTCache::ScopedPin(lut_cache_, lutTex);
            anchorLH = {0.0f, 0.0f, 0.0f};
            std::array<float, 3> unusedAnchor{};
            computeDigitalAnchorAndGammaImpl(mat, optStock ? &(*optStock) : nullptr, eqEnergy, paperSens,
                                             req.digital_output.callier_blend, unusedAnchor, gamma);
            agAttn = SpectralLUTCache::computeSilverReceiverAttenuation(mat, paperSens, eqEnergy,
                                                                        req.digital_output.callier_blend);
        } else {
            auto recvSens = canonicalDigitalReceiverSens(mat.polarity);
            const auto& lamp = illuminantD65Norm();
            lutTex = lut_cache_.getOrBuildFilmToReceiverLUT(mat, recvSens, lamp, {0.0f, 0.0f, 0.0f}, req.digital_output.callier_blend);
            if (!lutTex.valid()) return false;
            lutPin = SpectralLUTCache::ScopedPin(lut_cache_, lutTex);
            computeDigitalAnchorAndGammaImpl(mat, optStock ? &(*optStock) : nullptr, lamp, recvSens,
                                             req.digital_output.callier_blend, anchorLH, gamma);
            agAttn = SpectralLUTCache::computeSilverReceiverAttenuation(mat, recvSens, lamp, req.digital_output.callier_blend);
        }

        const bool useGh = req.digital_output.enable_cholesky_gh && dev.missing_grain_var.active;
        dgP.width                = linW;
        dgP.height               = linH;
        dgP.lut_dim              = 33u;
        dgP.polarity             = (mat.polarity == FilmPolarity::Positive) ? 1u : 0u;
        dgP.d_max[0]             = mat.nominal_dmax[0];
        dgP.d_max[1]             = mat.nominal_dmax[1];
        dgP.d_max[2]             = mat.nominal_dmax[2];
        dgP.d_max[3]             = isMono ? 1.0f : 0.0f;
        dgP.anchor_log_h[0]      = anchorLH[0];
        dgP.anchor_log_h[1]      = anchorLH[1];
        dgP.anchor_log_h[2]      = anchorLH[2];
        dgP.anchor_log_h[3]      = gamma;
        dgP.silver_recv_attn[0]  = agAttn[0];
        dgP.silver_recv_attn[1]  = agAttn[1];
        dgP.silver_recv_attn[2]  = agAttn[2];
        const uint32_t rawStyleCode = static_cast<uint32_t>(req.digital_output.style);
        const bool activeDigitalRefStyle = (rawStyleCode != 0u) && (mat.polarity == FilmPolarity::Negative);
        const uint32_t effStyleCode = activeDigitalRefStyle ? rawStyleCode : 0u;
        if (isLabRefV2) {
            // Lab-Grade Digital Reference v2: timing/crossover owns auto-balance; user CMY/warmth applies post-crossover.
            dgP.balance_and_grade[0] = req.digital_output.cmy_balance_stops[0] * 0.30f;
            dgP.balance_and_grade[1] = req.digital_output.cmy_balance_stops[1] * 0.30f;
            dgP.balance_and_grade[2] = req.digital_output.cmy_balance_stops[2] * 0.30f;
        } else if (!activeDigitalRefStyle) {
            dgP.balance_and_grade[0] = req.digital_output.cmy_balance_stops[0];
            dgP.balance_and_grade[1] = req.digital_output.cmy_balance_stops[1];
            dgP.balance_and_grade[2] = req.digital_output.cmy_balance_stops[2];
        } else {
            // Digital Reference styles (ReferenceExposure, GradedPrint, AutoLevels) on negative stocks:
            // balance_and_grade.xyz carries per-channel log10 receiver shift (manual CMY * 0.30 + Auto Levels shift).
            dgP.balance_and_grade[0] = req.digital_output.cmy_balance_stops[0] * 0.30f + req.digital_output.auto_shift_logh[0];
            dgP.balance_and_grade[1] = req.digital_output.cmy_balance_stops[1] * 0.30f + req.digital_output.auto_shift_logh[1];
            dgP.balance_and_grade[2] = req.digital_output.cmy_balance_stops[2] * 0.30f + req.digital_output.auto_shift_logh[2];
        }
        dgP.balance_and_grade[3] = req.digital_output.exposure_ev;
        float effGrade = req.digital_output.paper_grade;
        if (!activeDigitalRefStyle && rawStyleCode != 0u) {
            // Positive stock requested with Digital Reference style: map 0..5 darkroom grade cleanly to contrast multiplier
            effGrade = (rawStyleCode == 1u)
                ? 1.0f
                : std::exp(0.225f * (std::clamp(req.digital_output.paper_grade, 0.0f, 5.0f) - 2.0f));
        }
        dgP.tone_controls[0]     = effGrade;
        dgP.tone_controls[1]     = req.digital_output.highlight_rolloff;
        dgP.tone_controls[2]     = req.digital_output.shadow_toe;
        dgP.tone_controls[3]     = req.digital_output.black_anchor;
        dgP.hdr_and_gh[0]        = req.digital_output.target_headroom_stops;
        dgP.hdr_and_gh[1]        = useGh ? 1.0f : 0.0f;
        dgP.hdr_and_gh[2]        = dev.missing_grain_var.luma_corr_share;
        dgP.hdr_and_gh[3]        = static_cast<float>(effStyleCode);
        if (!isMono) {
            if (isLabRefV2) {
                // Pre-multiplied (Display P3 -> Rec.2020) * (Calibrated Film-to-P3 3x3) with exact unit row sums
                // preserving neutrals identically while rendering rich crimson/burgundy & natural leaf greens!
                dgP.color_mat_row0[0] =  0.8040695f; dgP.color_mat_row0[1] =  0.1680516f; dgP.color_mat_row0[2] =  0.0278789f;
                dgP.color_mat_row1[0] =  0.0764922f; dgP.color_mat_row1[1] =  0.9487413f; dgP.color_mat_row1[2] = -0.0252335f;
                dgP.color_mat_row2[0] = -0.0204270f; dgP.color_mat_row2[1] = -0.0313543f; dgP.color_mat_row2[2] =  1.0517813f;
            } else {
                // Map calibrated Display P3 receiver channels cleanly into working linear Rec.2020
                // (exact row sums = 1.0 preserve achromatic grey identically while eliminating Rec.2020 gamut over-stretch)
                dgP.color_mat_row0[0] =  0.7538330f; dgP.color_mat_row0[1] = 0.1985974f; dgP.color_mat_row0[2] = 0.0475696f;
                dgP.color_mat_row1[0] =  0.0457438f; dgP.color_mat_row1[1] = 0.9417772f; dgP.color_mat_row1[2] = 0.0124789f;
                dgP.color_mat_row2[0] = -0.0012103f; dgP.color_mat_row2[1] = 0.0176017f; dgP.color_mat_row2[2] = 0.9836086f;
            }
        }
        if (isLabRefV2) {
            dgP.tone.flags_and_pad[0] = req.digital_output.lab_tone_flags;
            for (int c = 0; c < 4; ++c) {
                dgP.tone.anchors[c]        = req.digital_output.lab_tone_anchors[c];
                dgP.tone.hi_curve[c]       = req.digital_output.lab_tone_hi_curve[c];
                dgP.tone.sh_curve[c]       = req.digital_output.lab_tone_sh_curve[c];
                dgP.tone.sh_guard_dodge[c] = req.digital_output.lab_tone_sh_guard[c];
            }
            const float grade05 = (rawStyleCode == 0u)
                ? std::clamp(req.digital_output.paper_grade * 2.0f, 0.0f, 5.0f)
                : std::clamp(req.digital_output.paper_grade, 0.0f, 5.0f);
            const float baseGamma = 1.18f * std::exp(0.18f * (grade05 - 2.0f));
            dgP.digital_ref_params[0] = isMono ? 0.0f : std::clamp(req.digital_output.lab_color_finish_str, 0.0f, 1.0f);
            dgP.digital_ref_params[1] = std::clamp(req.digital_output.lab_k_per_stop, 0.08f, 0.45f);
            dgP.digital_ref_params[2] = baseGamma;
            dgP.digital_ref_params[3] = 0.0f;
        }
        dgP.color_mat_row0[3] = std::clamp(req.digital_output.shadow_detail, 0.0f, 1.0f);
        dgP.color_mat_row1[3] = std::clamp(req.digital_output.highlight_detail, 0.0f, 1.0f);
        for (int i = 0; i < 16; ++i) {
            dgP.missing_var[i][0] = dev.missing_grain_var.var_by_density[0][i];
            dgP.missing_var[i][1] = dev.missing_grain_var.var_by_density[1][i];
            dgP.missing_var[i][2] = dev.missing_grain_var.var_by_density[2][i];
        }
        if (activeDigitalRefStyle && effStyleCode != 4u) {
            const float effBaseRead = (req.digital_output.base_read > 0.01f)
                ? req.digital_output.base_read
                : std::max(isMono ? mat.nominal_midgrey_d[0] : mat.nominal_midgrey_d[1], 0.05f);
            ScreenShadowToeTable toeTbl{};
            if (req.digital_output.style == DigitalReferenceStyle::AutoLevels) {
                toeTbl = computeScreenShadowToe(optStock ? &(*optStock) : nullptr);
            }
            const float expShiftLogH = computeDigitalReferenceExposureShift(
                std::clamp(req.digital_output.exposure_ev, -6.0f, 6.0f),
                effBaseRead, req.digital_output.style, effGrade,
                toeTbl.valid ? &toeTbl : nullptr);
            dgP.shadow_toe_params[0] = (req.digital_output.base_read > 0.01f) ? req.digital_output.base_read : 0.0f;
            dgP.shadow_toe_params[1] = expShiftLogH;
            dgP.shadow_toe_params[2] = toeTbl.valid ? toeTbl.black_read : 0.73f;
            dgP.shadow_toe_params[3] = toeTbl.valid ? 1.0f : 0.0f;
            if (toeTbl.valid) {
                for (int i = 0; i < 16; ++i) {
                    for (int c = 0; c < 4; ++c) {
                        dgP.shadow_toe_table[i][c] = toeTbl.table[static_cast<size_t>(i * 4 + c)];
                    }
                }
            }
        }
        dgP.grade   = makeOutputGradeGPU(req.output_grade);
        dgP.display = makeDisplayParamsGPU(req.display, roi_x, roi_y);
        if (useEffects) uboMedium = uploadUniform(device_, dgP, "DigitalOutUBO");
    }

    double totalGpuMs = 0.0;
    bool ok = false;

    const bool hullActive = isSDRBoundedDeliveryActive(req.display);
    const DisplayGamut limGamut = resolveEffectiveLimitGamut(req.display);
    auto gamutHullTex = lut_cache_.getOrBuildGamutHullTexture(
        static_cast<uint32_t>(limGamut), req.display.code_lo, req.display.code_hi, hullActive);
    if (!gamutHullTex.valid()) {
        if (uboMedium.valid()) device_.destroyBuffer(uboMedium);
        return false;
    }
    SpectralLUTCache::ScopedPin pinHull(lut_cache_, gamutHullTex);

    if (!useEffects) {
        std::string fsStem, fsEntry;
        if (req.medium == OutputMediumKind::DirectView) {
            fsStem  = isMono ? "fused_direct_view_mono_frag" : "fused_direct_view_frag";
            fsEntry = isMono ? "fusedDirectViewMonoFrag"     : "fusedDirectViewFrag";
        } else {
            fsStem  = isMono ? "fused_digital_mono_frag" : "fused_digital_frag";
            fsEntry = isMono ? "fusedDigitalMonoFrag"    : "fusedDigitalFrag";
        }
        auto rpso = getOrCreateRenderPipeline(fsStem, fsEntry, td.format, false);
        if (!rpso.valid()) {
            return false;
        }
        const bool runCineonMtf = isCineonDigital && (mat.polarity == FilmPolarity::Negative);
        const float cineonMtfMM = runCineonMtf
            ? resolveMediumMtfMM(req.digital_output.cineon_mtf_sigma_mm, kDefaultCineonMtfMM)
            : 0.0f;
        const float pxPerMM = (dev.domain.px_per_mm_x > 0.0f)
            ? dev.domain.px_per_mm_x
            : (static_cast<float>(devDesc.width) / 36.0f);
        const MediumMtf2DParamsGPU mtfP = buildMediumMtf2DParams(
            devDesc.width, devDesc.height, td.width, td.height,
            dev_apron_x, dev_apron_y, cineonMtfMM, pxPerMM, 0.0f);
        const bool applyMediumMtf = (mtfP.radius > 0);
        const bool needsCrop = !applyMediumMtf &&
            (devDesc.width != td.width || devDesc.height != td.height ||
             dev_apron_x != 0u || dev_apron_y != 0u);
        std::optional<TransientTexturePool::Lease> croppedDev;
        GpuTextureHandle sampleDevTex = devTex;
        if (applyMediumMtf) {
            croppedDev.emplace(pool_.acquire({td.width, td.height, 1, devDesc.format, TextureDim::Tex2D,
                                              TextureUsage::Sampled | TextureUsage::Storage, "CineonMediumMtfOut"}));
            if (!croppedDev->valid()) return false;
            sampleDevTex = croppedDev->handle();
        } else if (needsCrop) {
            croppedDev.emplace(pool_.acquire({td.width, td.height, 1, devDesc.format, TextureDim::Tex2D,
                                              TextureUsage::Sampled | TextureUsage::CopyDst, "DeliverCroppedDev"}));
            if (!croppedDev->valid()) return false;
            sampleDevTex = croppedDev->handle();
        }
        const BufferBinding inlineUbo = (req.medium == OutputMediumKind::DirectView)
            ? BufferBinding::inlineBytes(&dvP, sizeof(dvP))
            : BufferBinding::inlineBytes(&dgP, sizeof(dgP));
        DispatchStats st{};
        ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
            if (applyMediumMtf) {
                BufferBinding bM[1] = {BufferBinding::inlineBytes(&mtfP, sizeof(mtfP))};
                TextureBinding tM[2] = {{devTex}, {sampleDevTex}};
                enc.dispatchCompute(isMono ? pso_medium_mtf_mono_ : pso_medium_mtf_u16_,
                                    {bM, tM, {}}, td.width, td.height, 1, 16, 16, 1);
            } else if (needsCrop) {
                enc.copyTexture2DRegion(devTex, dev_apron_x, dev_apron_y, sampleDevTex, 0u, 0u, td.width, td.height);
            }
            BufferBinding bufs[1] = {inlineUbo};
            TextureBinding texs[3] = {{sampleDevTex}, {lutTex}, {gamutHullTex}};
            enc.drawFullscreenFragment(rpso, target_tex, {bufs, texs, {}});
        }, &st);
        totalGpuMs = st.gpu_ms;
    } else {
        float sig = std::isfinite(req.output_effects.sharpen_sigma_px)
            ? std::max(req.output_effects.sharpen_sigma_px, 0.5f) : 0.5f;
        int rad = clampCeilToInt(3.0f * sig, 1, 48);
        auto packPso = getOrCreateRenderPipeline("display_pack_frag", "displayPackFrag", td.format, false);
        auto linPso  = (req.medium == OutputMediumKind::DirectView)
            ? (isMono ? pso_dv_mono_linear_  : pso_dv_linear_)
            : (isMono ? pso_dig_mono_linear_ : pso_dig_linear_);

        constexpr uint32_t kMaxFxTile = 1024u;
        if (td.width <= kMaxFxTile && td.height <= kMaxFxTile) {
            // Single-pass effects using 3 RGBA32F buffers (reuses blurTmp as OutputEffects output -> < 200 MB tiled VRAM!)
            auto linTex  = pool_.acquire({linW, linH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage, "OutputLinear"});
            auto blurTmp = pool_.acquire({linW, linH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage, "EffectsBlurTmp"});
            auto blurOut = pool_.acquire({linW, linH, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage, "EffectsBlurOut"});

            BlurParamsGPU bH{linW, linH, 1, 0, {sig, sig, sig, 0.0f}, rad, 0, 0, 0};
            BlurParamsGPU bV{linW, linH, 0, 1, {sig, sig, sig, 0.0f}, rad, 0, 0, 0};
            auto uboBH = uploadUniform(device_, bH, "FxBlurH");
            auto uboBV = uploadUniform(device_, bV, "FxBlurV");

            OutputEffectsParamsGPU fxP{};
            fxP.width             = td.width;
            fxP.height            = td.height;
            fxP.full_width        = full_w;
            fxP.full_height       = full_h;
            fxP.roi_x             = roi_x;
            fxP.roi_y             = roi_y;
            fxP.apron_x           = dev_apron_x;
            fxP.apron_y           = dev_apron_y;
            fxP.sharpen_amount    = req.output_effects.sharpen_amount;
            fxP.clarity_amount    = req.output_effects.clarity_amount;
            fxP.vignette_amount   = req.output_effects.vignette_amount;
            fxP.vignette_midpoint = req.output_effects.vignette_midpoint;
            fxP.vignette_feather  = req.output_effects.vignette_feather;
            auto uboFx = uploadUniform(device_, fxP, "OutputEffectsUBO");

            DisplayPackParamsGPU dp{td.width, td.height, 0, 0, makeDisplayParamsGPU(req.display, roi_x, roi_y)};
            auto uboDP = uploadUniform(device_, dp, "DisplayPackUBO");

            DispatchStats st{};
            ok = packPso.valid() && linPso.valid() && linTex.valid() && blurTmp.valid() && blurOut.valid() &&
                 device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                BufferBinding bL[1] = {{uboMedium, 0}};
                TextureBinding tL[3] = {{devTex}, {lutTex}, {linTex.handle()}};
                enc.dispatchCompute(linPso, {bL, tL, {}}, linW, linH, 1, 16, 16, 1);

                BufferBinding bBH[1] = {{uboBH, 0}};
                TextureBinding tBH[2] = {{linTex.handle()}, {blurTmp.handle()}};
                enc.dispatchCompute(pso_blur_, {bBH, tBH, {}}, linW, linH, 1, 16, 16, 1);

                BufferBinding bBV[1] = {{uboBV, 0}};
                TextureBinding tBV[2] = {{blurTmp.handle()}, {blurOut.handle()}};
                enc.dispatchCompute(pso_blur_, {bBV, tBV, {}}, linW, linH, 1, 16, 16, 1);

                // Reuse blurTmp as OutputEffects destination (no 4th RGBA32F buffer!)
                BufferBinding bFx[1] = {{uboFx, 0}};
                TextureBinding tFx[3] = {{linTex.handle()}, {blurOut.handle()}, {blurTmp.handle()}};
                enc.dispatchCompute(pso_effects_, {bFx, tFx, {}}, td.width, td.height, 1, 16, 16, 1);

                BufferBinding bDP[1] = {{uboDP, 0}};
                TextureBinding tDP[2] = {{blurTmp.handle()}, {gamutHullTex}};
                enc.drawFullscreenFragment(packPso, target_tex, {bDP, tDP, {}});
            }, &st);
            totalGpuMs = st.gpu_ms;

            device_.destroyBuffer(uboBH);
            device_.destroyBuffer(uboBV);
            device_.destroyBuffer(uboFx);
            device_.destroyBuffer(uboDP);
        } else {
            // Bounded <= 1024^2 tiled effects delivery with apron + fixed scratch (~70 MB constant even at 24 MP!)
            pool_.purge();
            const uint32_t radU  = static_cast<uint32_t>(rad);
            const uint32_t maxAw = std::min(devDesc.width,  kMaxFxTile + 2u * radU);
            const uint32_t maxAh = std::min(devDesc.height, kMaxFxTile + 2u * radU);

            auto tileDev = pool_.acquire({maxAw, maxAh, 1, devDesc.format, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::CopyDst, "FxTileDev"});
            auto linTex  = pool_.acquire({maxAw, maxAh, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage, "FxTileLin"});
            auto blurTmp = pool_.acquire({maxAw, maxAh, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage, "FxTileBlurTmp"});
            auto blurOut = pool_.acquire({maxAw, maxAh, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                          TextureUsage::Sampled | TextureUsage::Storage, "FxTileBlurOut"});

            auto uboBH = device_.createBuffer({sizeof(BlurParamsGPU),          BufferUsage::Uniform | BufferUsage::CopyDst, "FxTileBH"});
            auto uboBV = device_.createBuffer({sizeof(BlurParamsGPU),          BufferUsage::Uniform | BufferUsage::CopyDst, "FxTileBV"});
            auto uboFx = device_.createBuffer({sizeof(OutputEffectsParamsGPU), BufferUsage::Uniform | BufferUsage::CopyDst, "FxTileFx"});
            auto uboDP = device_.createBuffer({sizeof(DisplayPackParamsGPU),   BufferUsage::Uniform | BufferUsage::CopyDst, "FxTileDP"});

            ok = packPso.valid() && linPso.valid() && tileDev.valid() && linTex.valid() &&
                 blurTmp.valid() && blurOut.valid() && uboBH.valid() && uboBV.valid() && uboFx.valid() && uboDP.valid();

            for (uint32_t ty = 0; ok && ty < td.height; ty += kMaxFxTile) {
                const uint32_t th = std::min(kMaxFxTile, td.height - ty);
                for (uint32_t tx = 0; ok && tx < td.width; tx += kMaxFxTile) {
                    const uint32_t tw  = std::min(kMaxFxTile, td.width - tx);
                    const uint32_t cx0 = dev_apron_x + tx;
                    const uint32_t cy0 = dev_apron_y + ty;
                    const uint32_t cx1 = cx0 + tw;
                    const uint32_t cy1 = cy0 + th;
                    const uint32_t ax0 = (cx0 > radU) ? (cx0 - radU) : 0u;
                    const uint32_t ay0 = (cy0 > radU) ? (cy0 - radU) : 0u;
                    const uint32_t ax1 = std::min(devDesc.width,  cx1 + radU);
                    const uint32_t ay1 = std::min(devDesc.height, cy1 + radU);
                    const uint32_t aw  = ax1 - ax0;
                    const uint32_t ah  = ay1 - ay0;
                    const uint32_t tileApronX = cx0 - ax0;
                    const uint32_t tileApronY = cy0 - ay0;

                    if (req.medium == OutputMediumKind::DirectView) {
                        dvP.width  = aw;
                        dvP.height = ah;
                        device_.uploadBuffer(uboMedium, {reinterpret_cast<const uint8_t*>(&dvP), sizeof(dvP)});
                    } else {
                        dgP.width  = aw;
                        dgP.height = ah;
                        device_.uploadBuffer(uboMedium, {reinterpret_cast<const uint8_t*>(&dgP), sizeof(dgP)});
                    }

                    BlurParamsGPU bH{aw, ah, 1, 0, {sig, sig, sig, 0.0f}, rad, 0, 0, 0};
                    BlurParamsGPU bV{aw, ah, 0, 1, {sig, sig, sig, 0.0f}, rad, 0, 0, 0};
                    device_.uploadBuffer(uboBH, {reinterpret_cast<const uint8_t*>(&bH), sizeof(bH)});
                    device_.uploadBuffer(uboBV, {reinterpret_cast<const uint8_t*>(&bV), sizeof(bV)});

                    OutputEffectsParamsGPU fxP{};
                    fxP.width             = tw;
                    fxP.height            = th;
                    fxP.full_width        = full_w;
                    fxP.full_height       = full_h;
                    fxP.roi_x             = roi_x + tx;
                    fxP.roi_y             = roi_y + ty;
                    fxP.apron_x           = tileApronX;
                    fxP.apron_y           = tileApronY;
                    fxP.sharpen_amount    = req.output_effects.sharpen_amount;
                    fxP.clarity_amount    = req.output_effects.clarity_amount;
                    fxP.vignette_amount   = req.output_effects.vignette_amount;
                    fxP.vignette_midpoint = req.output_effects.vignette_midpoint;
                    fxP.vignette_feather  = req.output_effects.vignette_feather;
                    device_.uploadBuffer(uboFx, {reinterpret_cast<const uint8_t*>(&fxP), sizeof(fxP)});

                    DisplayPackParamsGPU dp{tw, th, tx, ty, makeDisplayParamsGPU(req.display, roi_x + tx, roi_y + ty)};
                    device_.uploadBuffer(uboDP, {reinterpret_cast<const uint8_t*>(&dp), sizeof(dp)});

                    DispatchStats st{};
                    ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
                        enc.copyTexture2DRegion(devTex, ax0, ay0, tileDev.handle(), 0u, 0u, aw, ah);

                        BufferBinding bL[1] = {{uboMedium, 0}};
                        TextureBinding tL[3] = {{tileDev.handle()}, {lutTex}, {linTex.handle()}};
                        enc.dispatchCompute(linPso, {bL, tL, {}}, aw, ah, 1, 16, 16, 1);

                        BufferBinding bBH[1] = {{uboBH, 0}};
                        TextureBinding tBH[2] = {{linTex.handle()}, {blurTmp.handle()}};
                        enc.dispatchCompute(pso_blur_, {bBH, tBH, {}}, aw, ah, 1, 16, 16, 1);

                        BufferBinding bBV[1] = {{uboBV, 0}};
                        TextureBinding tBV[2] = {{blurTmp.handle()}, {blurOut.handle()}};
                        enc.dispatchCompute(pso_blur_, {bBV, tBV, {}}, aw, ah, 1, 16, 16, 1);

                        BufferBinding bFx[1] = {{uboFx, 0}};
                        TextureBinding tFx[3] = {{linTex.handle()}, {blurOut.handle()}, {blurTmp.handle()}};
                        enc.dispatchCompute(pso_effects_, {bFx, tFx, {}}, tw, th, 1, 16, 16, 1);

                        BufferBinding bDP[1] = {{uboDP, 0}};
                        TextureBinding tDP[2] = {{blurTmp.handle()}, {gamutHullTex}};
                        enc.drawSubrectFragment(packPso, target_tex, tx, ty, tw, th, {bDP, tDP, {}});
                    }, &st);
                    totalGpuMs += st.gpu_ms;
                }
            }

            if (uboBH.valid()) device_.destroyBuffer(uboBH);
            if (uboBV.valid()) device_.destroyBuffer(uboBV);
            if (uboFx.valid()) device_.destroyBuffer(uboFx);
            if (uboDP.valid()) device_.destroyBuffer(uboDP);
        }
    }

    if (uboMedium.valid()) device_.destroyBuffer(uboMedium);
    out_gpu_ms = totalGpuMs;
    return ok;
}

bool FilmEngineRuntime::deliverDevelopedFilm(const DevelopedFilm& dev,
                                             const RenderRequest& req,
                                             uint32_t full_w,
                                             uint32_t full_h,
                                             uint32_t roi_x,
                                             uint32_t roi_y,
                                             GpuTextureHandle target_tex,
                                             bool& out_used_fused,
                                             double& out_gpu_ms,
                                             uint32_t dev_apron_x,
                                             uint32_t dev_apron_y)
{
    return deliverRegion(dev, req, full_w, full_h, roi_x, roi_y, target_tex, out_used_fused, out_gpu_ms,
                         dev_apron_x, dev_apron_y);
}

bool FilmEngineRuntime::packDisplayLinear(GpuTextureHandle linear_rec2020_in,
                                          const DisplayControls& display,
                                          GpuTextureHandle target_out,
                                          uint32_t roi_x,
                                          uint32_t roi_y,
                                          double* out_gpu_ms)
{
    if (!linear_rec2020_in.valid() || !target_out.valid()) return false;
    TextureDesc id = device_.textureDesc(linear_rec2020_in);
    TextureDesc od = device_.textureDesc(target_out);
    if (id.width == 0 || od.width == 0 || id.width != od.width || id.height != od.height) return false;

    auto packPso = getOrCreateRenderPipeline("display_pack_frag", "displayPackFrag", od.format, false);
    if (!packPso.valid()) return false;

    const bool hullActive = isSDRBoundedDeliveryActive(display);
    const DisplayGamut limGamut = resolveEffectiveLimitGamut(display);
    auto gamutHullTex = lut_cache_.getOrBuildGamutHullTexture(
        static_cast<uint32_t>(limGamut), display.code_lo, display.code_hi, hullActive);
    if (!gamutHullTex.valid()) return false;
    SpectralLUTCache::ScopedPin pinHull(lut_cache_, gamutHullTex);

    DisplayPackParamsGPU dp{od.width, od.height, 0u, 0u, makeDisplayParamsGPU(display, roi_x, roi_y)};
    DispatchStats st{};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        BufferBinding bDP[1] = {BufferBinding::inlineBytes(&dp, sizeof(dp))};
        TextureBinding tDP[2] = {{linear_rec2020_in}, {gamutHullTex}};
        enc.drawFullscreenFragment(packPso, target_out, {bDP, tDP, {}});
    }, &st);
    if (out_gpu_ms) *out_gpu_ms = st.gpu_ms;
    return ok;
}

HdrHistogramResult FilmEngineRuntime::computeHdrHistogram(GpuTextureHandle linear_in,
                                                          DisplayGamut gamut,
                                                          float target_headroom_stops,
                                                          float display_headroom_stops,
                                                          bool is_hdr,
                                                          uint32_t max_sample_edge)
{
    HdrHistogramResult out{};
    if (!linear_in.valid()) return out;
    if (!pso_hdr_histogram_.valid()) {
        pso_hdr_histogram_ = device_.createComputePipeline("hdr_histogram_reduce", "hdrHistogramReduce", false);
        if (!pso_hdr_histogram_.valid()) return out;
    }

    TextureDesc td = device_.textureDesc(linear_in);
    if (td.width == 0 || td.height == 0) return out;

    const uint32_t maxEdge = std::max(td.width, td.height);
    const uint32_t capEdge = std::max(max_sample_edge, 64u);
    const uint32_t stride  = (maxEdge > capEdge) ? ((maxEdge + capEdge - 1u) / capEdge) : 1u;
    const uint32_t sampleW = (td.width + stride - 1u) / stride;
    const uint32_t sampleH = (td.height + stride - 1u) / stride;

    constexpr uint32_t kTotalUints = 2832u;
    constexpr size_t   kBufBytes   = static_cast<size_t>(kTotalUints) * sizeof(uint32_t);
    auto histBuf = device_.createBuffer(
        {kBufBytes, BufferUsage::Storage | BufferUsage::CopySrc | BufferUsage::CopyDst, "HdrHistogramBuf"});
    if (!histBuf.valid()) return out;

    std::vector<uint8_t> zeros(kBufBytes, 0u);
    device_.uploadBuffer(histBuf, zeros);

    HdrHistogramParamsGPU hp{};
    hp.width                  = td.width;
    hp.height                 = td.height;
    hp.stride                 = stride;
    hp.gamut_mode             = static_cast<uint32_t>(gamut);
    hp.target_headroom_stops  = std::max(target_headroom_stops, 0.0f);
    hp.display_headroom_stops = std::max(display_headroom_stops, 0.0f);
    hp.is_hdr                 = is_hdr ? 1u : 0u;
    hp.pad0                   = 0u;

    DispatchStats st{};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        BufferBinding b[2]  = {BufferBinding::inlineBytes(&hp, sizeof(hp)), {histBuf, 0}};
        TextureBinding t[1] = {{linear_in}};
        enc.dispatchCompute(pso_hdr_histogram_,
                            {b, t, {}},
                            sampleW, sampleH, 1u,
                            16u, 16u, 1u);
    }, &st);

    if (ok) {
        std::vector<uint32_t> raw(kTotalUints, 0u);
        device_.readbackBuffer(histBuf, std::span<uint8_t>(reinterpret_cast<uint8_t*>(raw.data()), kBufBytes));
        std::copy_n(raw.data() +    0u, 384u, out.red.begin());
        std::copy_n(raw.data() +  384u, 384u, out.green.begin());
        std::copy_n(raw.data() +  768u, 384u, out.blue.begin());
        std::copy_n(raw.data() + 1152u, 384u, out.luma.begin());
        std::copy_n(raw.data() + 1536u, 256u, out.chroma_cb.begin());
        std::copy_n(raw.data() + 1792u, 256u, out.chroma_cr.begin());
        std::copy_n(raw.data() + 2048u, 256u, out.oklab_l.begin());
        std::copy_n(raw.data() + 2304u, 256u, out.oklab_a.begin());
        std::copy_n(raw.data() + 2560u, 256u, out.oklab_b.begin());
        out.valid_pixel_count   = raw[2816u];
        out.shadow_clip_rgb     = {raw[2817u], raw[2818u], raw[2819u]};
        out.sdr_clip_rgb        = {raw[2820u], raw[2821u], raw[2822u]};
        out.hdr_target_clip_rgb = {raw[2823u], raw[2824u], raw[2825u]};
        out.display_clip_rgb    = {raw[2826u], raw[2827u], raw[2828u]};
        out.hdr_pixel_count     = raw[2829u];
        out.max_peak_linear     = static_cast<float>(raw[2830u]) / 1024.0f;
        out.gpu_ms              = st.gpu_ms;
        out.ok                  = true;
    }

    device_.destroyBuffer(histBuf);
    return out;
}

bool FilmEngineRuntime::compositeHdrPreview(GpuTextureHandle hdr_linear_in,
                                            GpuTextureHandle sdr_linear_in,
                                            const HdrPreviewCompositeControls& ctrl,
                                            GpuTextureHandle out_rgba16f,
                                            double* out_gpu_ms)
{
    if (!hdr_linear_in.valid() || !sdr_linear_in.valid() || !out_rgba16f.valid()) return false;
    if (!pso_hdr_composite_.valid()) {
        pso_hdr_composite_ = device_.createComputePipeline("hdr_preview_composite", "hdrPreviewComposite", false);
        if (!pso_hdr_composite_.valid()) return false;
    }

    TextureDesc hd = device_.textureDesc(hdr_linear_in);
    TextureDesc sd = device_.textureDesc(sdr_linear_in);
    TextureDesc od = device_.textureDesc(out_rgba16f);
    if (hd.width == 0 || hd.width != sd.width || hd.height != sd.height ||
        hd.width != od.width || hd.height != od.height) {
        return false;
    }

    HdrPreviewCompositeParamsGPU cp{};
    cp.width                  = od.width;
    cp.height                 = od.height;
    cp.overlay_flags          = ctrl.overlay_flags;
    cp.flags                  = (ctrl.preview_sdr ? 1u : 0u)
                              | (ctrl.encode_srgb ? 2u : 0u)
                              | (ctrl.is_hdr_mode ? 4u : 0u);
    cp.target_headroom_stops  = std::clamp(ctrl.target_headroom_stops, 0.0f, 5.0f);
    cp.display_headroom_stops = std::max(ctrl.display_headroom_stops, 0.0f);
    cp.sdr_trim_gain          = std::pow(2.0f, std::clamp(ctrl.sdr_trim_ev, -2.0f, 2.0f));
    cp.sdr_rolloff            = std::clamp(ctrl.sdr_rolloff, 0.0f, 1.0f);

    DispatchStats st{};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        BufferBinding b[1]  = {BufferBinding::inlineBytes(&cp, sizeof(cp))};
        TextureBinding t[3] = {{hdr_linear_in}, {sdr_linear_in}, {out_rgba16f}};
        enc.dispatchCompute(pso_hdr_composite_,
                            {b, t, {}},
                            od.width, od.height, 1u,
                            16u, 16u, 1u);
    }, &st);
    if (out_gpu_ms) *out_gpu_ms = st.gpu_ms;
    return ok;
}

RenderResult FilmEngineRuntime::developToOwnedFilm(const RenderRequest& req) {
    RenderResult res{};
    if (!req.scene_tex.valid()) return res;
    if (!pso_upstream_expose_.valid() && !prewarmPipelines(false)) return res;

    TextureDesc sd = device_.textureDesc(req.scene_tex);
    RoiRect effRoi{};
    if (!validateRoiWithinScene(req.roi, sd.width, sd.height, effRoi)) return res;

    auto stockOpt = pack_.resolveFilmStock(req.simulate.stock_id, req.simulate.push_pull_stops);
    if (!stockOpt || !stockOpt->material) return res;

    auto expLut = lut_cache_.getOrBuildExposureLUT(*stockOpt, req.simulate.match_working_white_balance,
                                                   nullptr, req.simulate.camera_sensor.active ? &req.simulate.camera_sensor : nullptr,
                                                   &req.simulate.lens_filter);
    if (!expLut.valid()) return res;
    SpectralLUTCache::ScopedPin expPin(lut_cache_, expLut);

    const bool isMono = (stockOpt->material->layout == DensityLayout::MonoSilver);
    const uint64_t roiPixels = static_cast<uint64_t>(effRoi.w) * effRoi.h;
    if (roiPixels > 4500000ull) {
        // Release stale large-frame developed cache & idle pool shapes so multi-MP exports stay bounded in VRAM.
        clearDevelopedCache();
        pool_.purge();
    }

    // Prepare physical micro-emulsion 3D pitch grain atlas BEFORE allocating large frame scratch textures
    // so synthesis scratch memory never overlaps with frame buffers in VRAM!
    const auto grainEffPre = resolveEffectiveGrain(*stockOpt, req.simulate);
    std::optional<grain::PitchGrainAtlas> pitchAtlas;
    const bool grainActive = req.simulate.enable_grain && grainEffPre.rms_base > 0.0f;
    if (grainActive) {
        pitchAtlas = prepareEmulsionPitchAtlas(*stockOpt, req.simulate, sd.width, sd.height);
    }
    const bool applyGrain = grainActive && pitchAtlas.has_value() && pitchAtlas->valid();
    if (!applyGrain) {
        pitchAtlas = grain_engine_.dummyPitchAtlas();
    }
    if (!pitchAtlas || !pitchAtlas->valid()) return res;

    TextureDesc dd{};
    dd.width  = effRoi.w;
    dd.height = effRoi.h;
    dd.format = isMono ? PixelFormat::R32Float : PixelFormat::RGBA16Uint;
    dd.usage  = TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc;
    dd.debug_label = "DevelopedFilmOwned";
    auto devTex = device_.createTexture(dd);
    if (!devTex.valid()) return res;

    const float gateW = (req.simulate.gate_width_mm  > 0.0f) ? req.simulate.gate_width_mm  : stockOpt->default_gauge_mm_w;
    const float gateH = (req.simulate.gate_height_mm > 0.0f) ? req.simulate.gate_height_mm : stockOpt->default_gauge_mm_h;
    const float pxPerMMX = static_cast<float>(sd.width)  / std::max(gateW, 1.0f);
    const float pxPerMMY = static_cast<float>(sd.height) / std::max(gateH, 1.0f);
    const float pxPerMM  = 0.5f * (pxPerMMX + pxPerMMY);
    const float maxPxPerMM = std::max(pxPerMMX, pxPerMMY);

    const auto scatter  = resolveOpticalScatter(*stockOpt, req.simulate);
    const auto dirEff   = resolveEffectiveDir(*stockOpt, req.simulate);
    const auto grainEff = resolveEffectiveGrain(*stockOpt, req.simulate);

    LightLeakStage::Pass leakPass;
    if (!light_leak_.prepare(req.simulate.light_leak, leakPass)) {
        device_.destroyTexture(devTex);
        return res;
    }

    const bool dirActive = !isMono && req.simulate.enable_dir && dirEff.active;
    const bool hasDonors = dirActive && dirEff.donor_count > 0u && !stockOpt->donor_layers.empty();

    // 1. Plan tiles: single-tile zero-apron for interactive previews <= 2.6 MP; 1536^2 tiles for multi-MP exports!
    // The apron has to cover whichever emulsion MTF scale reaches furthest (the two scales blur in parallel).
    const ResolvedEmulsionMtf apronMtf = resolveEmulsionMtf(*stockOpt, req.simulate.enable_mtf, maxPxPerMM);
    const uint32_t mtfR = static_cast<uint32_t>(std::max(apronMtf.primary_radius, apronMtf.secondary_radius));
    const uint32_t dirR = dirActive ? static_cast<uint32_t>(clampCeilToInt(3.0f * dirEff.radius_mm * maxPxPerMM, 0, 48)) : 0u;
    const uint32_t simApron = std::max<uint32_t>(32u, mtfR + dirR);
    const uint32_t maxTileEdge = (roiPixels <= 2600000ull) ? std::max(effRoi.w, effRoi.h) : 1536u;
    auto tiles = computeTilePlan(sd.width, sd.height, effRoi, maxTileEdge, simApron);
    if (tiles.empty()) {
        device_.destroyTexture(devTex);
        return res;
    }

    // 2. Build or plan the bounded 3-tier global optical scatter pyramid (Frieser turbidity + two-lobe halation).
    // For multi-tile exports (> 2.6 MP), complete the scatter pyramid first so intermediate scatter leases return
    // to TransientTexturePool BEFORE acquiring tile scratch textures (keeping peak engine VRAM well < 256 MB!).
    // For single-tile interactive previews (<= 2.6 MP), fuse scatter + tile into ONE GPU command buffer.
    double scatterGpuMs = 0.0;
    TransientTexturePool::Lease prebuiltScatterLease;
    GlobalScatterPlan inlineScatterPlan{};
    GpuTextureHandle haloHandle{};
    uint32_t hW = 1u, hH = 1u;
    const bool fuseScatterInCmdBuf = (tiles.size() == 1u);
    if (fuseScatterInCmdBuf) {
        if (!prepareGlobalScatterPlan(device_, pool_, lut_cache_,
                                      *stockOpt, req.simulate, req.scene_tex, expLut, inlineScatterPlan)) {
            device_.destroyTexture(devTex);
            return res;
        }
        haloHandle = inlineScatterPlan.outHandle();
        hW = inlineScatterPlan.out_w;
        hH = inlineScatterPlan.out_h;
    } else {
        prebuiltScatterLease = buildGlobalHalationPyramid(*stockOpt, req.simulate, req.scene_tex, expLut, scatterGpuMs);
        if (!prebuiltScatterLease.valid()) {
            device_.destroyTexture(devTex);
            return res;
        }
        haloHandle = prebuiltScatterLease.handle();
        const TextureDesc hd = device_.textureDesc(haloHandle);
        hW = hd.width;
        hH = hd.height;
    }

    UpstreamExposeParamsGPU baseTileUp{};
    populateExposureLutDomain(baseTileUp, device_.textureDesc(expLut), lut_cache_.reflectancePrior().get(), req.simulate.camera_sensor);
    baseTileUp.scene_width     = sd.width;
    baseTileUp.scene_height    = sd.height;
    baseTileUp.exposure_gain   = std::pow(2.0f, req.simulate.exposure_ev);
    baseTileUp.sample_stride   = 1u;
    baseTileUp.wb_r            = req.simulate.wb_gains[0];
    baseTileUp.wb_g            = req.simulate.wb_gains[1];
    baseTileUp.wb_b            = req.simulate.wb_gains[2];
    baseTileUp.camera_preflash = std::clamp(req.simulate.camera_preflash, 0.0f, 0.25f);
    baseTileUp.hdr_headroom    = std::max(req.simulate.hdr_headroom, 1.0f);
    baseTileUp.hdr_range       = std::clamp(req.simulate.hdr_range, 0.0f, 1.0f);
    baseTileUp.hdr_rolloff     = std::clamp(req.simulate.hdr_rolloff, 0.0f, 2.0f);
    for (int i = 0; i < 4; ++i) baseTileUp.gate_rect[i] = req.simulate.gate_rect_px[i];
    baseTileUp.gate_geom[0]    = req.simulate.gate_radius_px;
    baseTileUp.gate_geom[1]    = std::max(req.simulate.gate_corner_px, 0.0f);
    baseTileUp.gate_geom[2]    = req.simulate.scene_tone_key;
    baseTileUp.gate_geom[3]    = std::max(req.simulate.gate_tooth_px, 0.0f);
    baseTileUp.scene_creative[0] = std::clamp(req.simulate.scene_highlights, -1.0f, 1.0f);
    baseTileUp.scene_creative[1] = std::clamp(req.simulate.scene_shadows, -1.0f, 1.0f);
    baseTileUp.scene_creative[2] = std::clamp(req.simulate.scene_saturation_offset, -1.0f, 1.0f);
    baseTileUp.scene_creative[3] = std::clamp(req.simulate.scene_vibrance, -1.0f, 1.0f);

    uint32_t scratchW = 0u, scratchH = 0u;
    for (const auto& t : tiles) {
        scratchW = std::max(scratchW, t.work_w);
        scratchH = std::max(scratchH, t.work_h);
    }

    auto expTex  = pool_.acquire({scratchW, scratchH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "TileExpose"});
    auto mtfTmp  = pool_.acquire({scratchW, scratchH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "TileMtfTmp"});
    auto mtfOut  = pool_.acquire({scratchW, scratchH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage, "TileMtfOut"});
    TransientTexturePool::Lease preDir;
    if (dirActive) {
        preDir = pool_.acquire({scratchW, scratchH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                TextureUsage::Sampled | TextureUsage::Storage, "TilePreDir"});
    }
    GpuTextureHandle donorExpLut{};
    SpectralLUTCache::ScopedPin donorExpPin;
    TransientTexturePool::Lease donorExpTex;
    TextureDesc donorExpLutDesc{};
    if (hasDonors) {
        donorExpLut = lut_cache_.getOrBuildDonorExposureLUT(
            *stockOpt, req.simulate.match_working_white_balance, nullptr,
            req.simulate.camera_sensor.active ? &req.simulate.camera_sensor : nullptr,
            &req.simulate.lens_filter);
        if (!donorExpLut.valid()) {
            device_.destroyTexture(devTex);
            return res;
        }
        donorExpPin = SpectralLUTCache::ScopedPin(lut_cache_, donorExpLut);
        donorExpLutDesc = device_.textureDesc(donorExpLut);
        donorExpTex = pool_.acquire({scratchW, scratchH, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                     TextureUsage::Sampled | TextureUsage::Storage, "TileDonorExpose"});
    }
    if (!expTex.valid() || !mtfTmp.valid() || !mtfOut.valid() ||
        (dirActive && !preDir.valid()) || (hasDonors && !donorExpTex.valid())) {
        device_.destroyTexture(devTex);
        return res;
    }

    // Build H&D + neutral inhibition + donor release table ONCE in a GPU storage buffer
    float logHMin = -3.5f, logHMax = 2.5f;
    auto hdTable = isMono
        ? buildEffectiveStockCurve256(*stockOpt, req.simulate, logHMin, logHMax)
        : buildEffectiveStockCurve768(*stockOpt, req.simulate, dirEff, req.simulate.enable_dir, logHMin, logHMax);
    auto bufHd = device_.createBuffer({hdTable.size() * sizeof(Float4), BufferUsage::Storage | BufferUsage::CopyDst, "DevelopHdCurveBuf"});
    if (!bufHd.valid()) {
        device_.destroyTexture(devTex);
        return res;
    }
    device_.uploadBuffer(bufHd, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(hdTable.data()),
                                                         hdTable.size() * sizeof(Float4)));
    const BufferBinding hdBind{bufHd, 0};

    const ResolvedEmulsionMtf mtf = resolveEmulsionMtf(*stockOpt, req.simulate.enable_mtf, pxPerMM);
    const float dirSig  = (dirActive && dirEff.radius_mm > 0.0f) ? (dirEff.radius_mm * pxPerMM) : 0.0f;
    const int   dirRad  = (dirSig > 0.05f) ? clampCeilToInt(3.0f * dirSig, 1, 48) : 0;

    const float haloW[4]   = {scatter.scatter_weights_rgb[0], scatter.scatter_weights_rgb[1], scatter.scatter_weights_rgb[2], 0.0f};
    const float directW[4] = {scatter.direct_weights_rgb[0],  scatter.direct_weights_rgb[1],  scatter.direct_weights_rgb[2],  0.0f};
    const float dmaxInv[4] = {
        1.0f / std::max(stockOpt->hd_curves[0].dMax(), 1e-6f),
        1.0f / std::max(stockOpt->hd_curves[1].dMax(), 1e-6f),
        1.0f / std::max(stockOpt->hd_curves[2].dMax(), 1e-6f),
        0.0f
    };
    const float dirKappa[4] = {stockOpt->dir_release_kappa[0], stockOpt->dir_release_kappa[1], stockOpt->dir_release_kappa[2], 0.0f};
    const float dirGamma[4] = {stockOpt->dir_release_gamma[0], stockOpt->dir_release_gamma[1], stockOpt->dir_release_gamma[2], 0.0f};

    // 3. Encode Global Scatter Pyramid (when single-tile) + ALL tiles in ONE single GPU command buffer
    DispatchStats st{};
    const bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        if (fuseScatterInCmdBuf) {
            encodeGlobalScatterPlan(enc, inlineScatterPlan, leakPass, req.scene_tex, expLut,
                                    pso_upstream_expose_, pso_downsample_,
                                    pso_blur_h16_, pso_blur_v16_,
                                    pso_halation_ring_, linear_clamp_sampler_,
                                    pso_scatter_combine_);
        }

        // All tiles sequentially reusing the single scratch texture set
        for (const auto& tile : tiles) {
            const uint32_t dstOffX = tile.out_x - effRoi.x;
            const uint32_t dstOffY = tile.out_y - effRoi.y;

            UpstreamExposeParamsGPU up = baseTileUp;
            up.width         = tile.work_w;
            up.height        = tile.work_h;
            up.roi_offset_x  = tile.apron_origin_x;
            up.roi_offset_y  = tile.apron_origin_y;
            up.sample_stride = 1u;

            BufferBinding bUp[1] = {BufferBinding::inlineBytes(&up, sizeof(up))};
            TextureBinding tUp[3] = {{req.scene_tex}, {expLut}, {expTex.handle()}};
            if (leakPass.active()) {
                leakPass.dispatch(enc, up, req.scene_tex, expLut, expTex.handle());
            } else {
                enc.dispatchCompute(pso_upstream_expose_, {bUp, tUp, {}}, tile.work_w, tile.work_h, 1, 16, 16, 1);
            }

            if (hasDonors) {
                UpstreamExposeParamsGPU donorUp = up;
                populateExposureLutDomain(donorUp, donorExpLutDesc,
                                          lut_cache_.reflectancePrior().get(), req.simulate.camera_sensor);
                if (leakPass.active()) {
                    leakPass.dispatch(enc, donorUp, req.scene_tex, donorExpLut, donorExpTex.handle());
                } else {
                    BufferBinding bDUp[1] = {BufferBinding::inlineBytes(&donorUp, sizeof(donorUp))};
                    TextureBinding tDUp[3] = {{req.scene_tex}, {donorExpLut}, {donorExpTex.handle()}};
                    enc.dispatchCompute(pso_upstream_expose_, {bDUp, tDUp, {}}, tile.work_w, tile.work_h, 1, 16, 16, 1);
                }
            }

            const GpuTextureHandle mtfSrc = encodeEmulsionMtf(
                enc, mtf, pso_blur_h16_, pso_blur_v16_, pso_blur_v16_mix_, tile.work_w, tile.work_h,
                expTex.handle(), mtfTmp.handle(), mtfOut.handle());

            if (isMono) {
                DevelopFinalizeEmulsionMonoParamsGPU mp{};
                    mp.out_width    = tile.out_w;
                    mp.out_height   = tile.out_h;
                    mp.full_width   = sd.width;
                    mp.full_height  = sd.height;
                    mp.roi_x        = tile.out_x;
                    mp.roi_y        = tile.out_y;
                    mp.apron_x      = tile.apron_x;
                    mp.apron_y      = tile.apron_y;
                    mp.halo_width   = hW;
                    mp.halo_height  = hH;
                    mp.curve_n      = 256u;
                    mp.frame_seed   = req.simulate.frame_seed;
                    mp.logh_min     = logHMin;
                    mp.logh_max     = logHMax;
                    mp.halo_weight    = scatter.scatter_mono_weight;
                    mp.dst_offset_x   = dstOffX;
                    mp.dst_offset_y   = dstOffY;
                    mp.grain_origin_x = req.simulate.frame_origin_px[0];
                    mp.grain_origin_y = req.simulate.frame_origin_px[1];
                    mp.direct_weight  = scatter.direct_mono_weight;
                    for (int i = 0; i < 4; ++i) mp.carrier_rect[i] = req.simulate.carrier_rect_px[i];
                    mp.carrier_geom[0] = std::max(req.simulate.carrier_corner_px, 0.0f);
                    mp.carrier_geom[1] = req.simulate.carrier_shadow_radius_px;
                    mp.carrier_geom[2] = std::max(req.simulate.carrier_filing_depth_px, 0.0f);
                    mp.carrier_geom[3] = std::max(req.simulate.carrier_filing_cell_px, 1.0f);
                    mp.grain.d_max_and_scale[0]        = pitchAtlas->d_max[0];
                    mp.grain.d_max_and_scale[1]        = pitchAtlas->d_max[0];
                    mp.grain.d_max_and_scale[2]        = pitchAtlas->d_max[0];
                    mp.grain.d_max_and_scale[3]        = applyGrain ? std::clamp(req.simulate.grain_scale, 0.0f, 3.0f) : 0.0f;
                    mp.grain.geom[0]                   = pxPerMMX;
                    mp.grain.geom[1]                   = pxPerMMY;
                    mp.grain.geom[2]                   = std::clamp(req.simulate.grain_size_scale, 0.25f, 8.0f);
                    mp.grain.geom[3]                   = 0.0f;
                    mp.grain.layer_scale_and_coarse[0] = 1.0f;
                    mp.grain.layer_scale_and_coarse[1] = 1.0f;
                    mp.grain.layer_scale_and_coarse[2] = 1.0f;
                    mp.grain.layer_scale_and_coarse[3] = pitchAtlas->coarse_footprint_scale;
                    mp.grain.flags[0]                  = applyGrain ? 1u : 0u;
                    mp.grain.flags[1]                  = pitchAtlas->isotropic_rot ? 1u : 0u;
                    mp.grain.flags[2]                  = req.simulate.frame_seed;
                    mp.grain.flags[3]                  = 0u;

                    BufferBinding bM[3]  = {BufferBinding::inlineBytes(&mp, sizeof(mp)), hdBind, {pitchAtlas->table_buf, 0}};
                    TextureBinding tM[4] = {{mtfSrc}, {haloHandle}, {pitchAtlas->atlas_tex}, {devTex}};
                    SamplerBinding sM[1] = {{pitchAtlas->sampler}};
                    enc.dispatchCompute(pso_dev_emulsion_mono_, {bM, tM, sM}, tile.out_w, tile.out_h, 1, 8, 8, 1);
            } else {
                GpuTextureHandle dirSrc = mtfSrc;
                if (dirActive) {
                    DevelopPreDirParamsGPU pdp{};
                    pdp.width         = tile.work_w;
                    pdp.height        = tile.work_h;
                    pdp.full_width    = sd.width;
                    pdp.full_height   = sd.height;
                    pdp.tile_origin_x = tile.apron_origin_x;
                    pdp.tile_origin_y = tile.apron_origin_y;
                    pdp.halo_width    = hW;
                    pdp.halo_height   = hH;
                    pdp.curve_n       = 256u;
                    pdp.polarity      = (stockOpt->material->polarity == FilmPolarity::Positive) ? 1u : 0u;
                    pdp.logh_min      = logHMin;
                    pdp.logh_max      = logHMax;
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
                    pdp.donor_count   = hasDonors ? dirEff.donor_count : 0u;

                    BufferBinding bPD[2] = {BufferBinding::inlineBytes(&pdp, sizeof(pdp)), hdBind};
                    TextureBinding tPD[4] = {{mtfSrc}, {haloHandle},
                                             {hasDonors ? donorExpTex.handle() : mtfSrc},
                                             {preDir.handle()}};
                    enc.dispatchCompute(pso_dev_pre_dir_, {bPD, tPD, {}}, tile.work_w, tile.work_h, 1, 16, 16, 1);

                    dirSrc = preDir.handle();
                    if (dirRad > 0) {
                        BlurParamsGPU bDirH{tile.work_w, tile.work_h, 1, 0, {dirSig, dirSig, dirSig, 0.0f}, dirRad, 0, 0, 0};
                        BlurParamsGPU bDirV{tile.work_w, tile.work_h, 0, 1, {dirSig, dirSig, dirSig, 0.0f}, dirRad, 0, 0, 0};
                        BufferBinding bDH[1] = {BufferBinding::inlineBytes(&bDirH, sizeof(bDirH))};
                        TextureBinding tDH[2] = {{preDir.handle()}, {mtfTmp.handle()}};
                        enc.dispatchCompute(pso_blur_h16_, {bDH, tDH, {}}, tile.work_w, tile.work_h, 1, 128, 1, 1);
                        BufferBinding bDV[1] = {BufferBinding::inlineBytes(&bDirV, sizeof(bDirV))};
                        TextureBinding tDV[2] = {{mtfTmp.handle()}, {preDir.handle()}};
                        enc.dispatchCompute(pso_blur_v16_, {bDV, tDV, {}}, tile.work_w, tile.work_h, 1, 4, 64, 1);
                        dirSrc = preDir.handle();
                    }
                }

                DevelopFinalizeEmulsionU16ParamsGPU fp{};
                fp.out_width     = tile.out_w;
                fp.out_height    = tile.out_h;
                fp.full_width    = sd.width;
                fp.full_height   = sd.height;
                fp.roi_x         = tile.out_x;
                fp.roi_y         = tile.out_y;
                fp.apron_x       = tile.apron_x;
                fp.apron_y       = tile.apron_y;
                fp.halo_width    = hW;
                fp.halo_height   = hH;
                fp.curve_n       = 256u;
                fp.has_dir       = dirActive ? 1u : 0u;
                fp.logh_min      = logHMin;
                fp.logh_max      = logHMax;
                fp.bleach_bypass = (stockOpt->material->layout == DensityLayout::ColorCMY_Silver) ? std::clamp(req.simulate.bleach_bypass, 0.0f, 1.0f) : 0.0f;
                fp.frame_seed    = req.simulate.frame_seed;
                std::memcpy(fp.halo_weights,   haloW,   sizeof(haloW));
                std::memcpy(fp.direct_weights, directW, sizeof(directW));
                fp.dst_offset_x     = dstOffX;
                fp.dst_offset_y     = dstOffY;
                fp.grain_origin_x   = req.simulate.frame_origin_px[0];
                fp.grain_origin_y   = req.simulate.frame_origin_px[1];
                for (int i = 0; i < 4; ++i) fp.carrier_rect[i] = req.simulate.carrier_rect_px[i];
                fp.carrier_geom[0]  = std::max(req.simulate.carrier_corner_px, 0.0f);
                fp.carrier_geom[1]  = req.simulate.carrier_shadow_radius_px;
                fp.carrier_geom[2]  = std::max(req.simulate.carrier_filing_depth_px, 0.0f);
                fp.carrier_geom[3]  = std::max(req.simulate.carrier_filing_cell_px, 1.0f);
                fp.grain.d_max_and_scale[0]        = pitchAtlas->d_max[0];
                fp.grain.d_max_and_scale[1]        = pitchAtlas->d_max[1];
                fp.grain.d_max_and_scale[2]        = pitchAtlas->d_max[2];
                fp.grain.d_max_and_scale[3]        = applyGrain ? std::clamp(req.simulate.grain_scale, 0.0f, 3.0f) : 0.0f;
                fp.grain.geom[0]                   = pxPerMMX;
                fp.grain.geom[1]                   = pxPerMMY;
                fp.grain.geom[2]                   = std::clamp(req.simulate.grain_size_scale, 0.25f, 8.0f);
                fp.grain.geom[3]                   = grainEff.luma_corr_share;
                fp.grain.layer_scale_and_coarse[0] = std::clamp(req.simulate.grain_layer_weights_scale[0], 0.0f, 3.0f);
                fp.grain.layer_scale_and_coarse[1] = std::clamp(req.simulate.grain_layer_weights_scale[1], 0.0f, 3.0f);
                fp.grain.layer_scale_and_coarse[2] = std::clamp(req.simulate.grain_layer_weights_scale[2], 0.0f, 3.0f);
                fp.grain.layer_scale_and_coarse[3] = pitchAtlas->coarse_footprint_scale;
                fp.grain.flags[0]                  = applyGrain ? 1u : 0u;
                fp.grain.flags[1]                  = pitchAtlas->isotropic_rot ? 1u : 0u;
                fp.grain.flags[2]                  = req.simulate.frame_seed;
                fp.grain.flags[3]                  = (applyGrain && pitchAtlas->has_bleach_silver) ? 1u : 0u;

                BufferBinding bF[3]  = {BufferBinding::inlineBytes(&fp, sizeof(fp)), hdBind, {pitchAtlas->table_buf, 0}};
                TextureBinding tF[5] = {{mtfSrc}, {haloHandle}, {dirSrc}, {pitchAtlas->atlas_tex}, {devTex}};
                SamplerBinding sF[1] = {{pitchAtlas->sampler}};
                enc.dispatchCompute(pso_dev_emulsion_u16_, {bF, tF, sF}, tile.out_w, tile.out_h, 1, 8, 8, 1);
            }
        }
    }, &st);

    device_.destroyBuffer(bufHd);

    if (!ok) {
        device_.destroyTexture(devTex);
        return res;
    }

    uint64_t devKey = hashSimulateKey(req.scene_tex.id, req.scene_content_hash,
                                      stockOpt->material->content_hash, sd.width, sd.height, effRoi, req.simulate);

    DevelopedFilm df{};
    df.density_tex  = {devTex.id};
    df.encoding     = isMono ? DensityEncoding{DensityFormat::Float32, -0.34f, 5.10f, 0} : DensityEncoding{};
    df.material     = stockOpt->material;
    df.domain.full_width_px  = sd.width;
    df.domain.full_height_px = sd.height;
    df.domain.roi_x          = effRoi.x;
    df.domain.roi_y          = effRoi.y;
    df.domain.roi_w          = effRoi.w;
    df.domain.roi_h          = effRoi.h;
    df.domain.gate_width_mm  = gateW;
    df.domain.gate_height_mm = gateH;
    df.domain.px_per_mm_x    = pxPerMMX;
    df.domain.px_per_mm_y    = pxPerMMY;
    df.exposure_ref          = ExposureReference::KnownCalibrated;
    df.frame_seed            = req.simulate.frame_seed;
    df.graph_hash            = devKey;
    df.missing_grain_var     = computeMissingGrainVarianceForRuntime(*stockOpt, req.simulate, sd.width, sd.height);

    res.ok = true;
    res.develop_gpu_ms = scatterGpuMs + st.gpu_ms;
    res.developed = df;
    res.peak_vram_bytes = device_.peakTextureBytes();
    return res;
}

RenderResult FilmEngineRuntime::renderStill(const RenderRequest& req) {
    RenderResult res{};
    if (!req.scene_tex.valid() || !req.target_tex.valid()) return res;
    if (!pso_upstream_expose_.valid() && !prewarmPipelines(false)) return res;

    TextureDesc sd = device_.textureDesc(req.scene_tex);
    TextureDesc td = device_.textureDesc(req.target_tex);
    RoiRect effRoi{};
    if (!validateRoiWithinScene(req.roi, sd.width, sd.height, effRoi)) return res;
    if (td.width != effRoi.w || td.height != effRoi.h) return res;

    auto stockOpt = pack_.resolveFilmStock(req.simulate.stock_id, req.simulate.push_pull_stops);
    if (!stockOpt || !stockOpt->material) return res;

    // When rendering a sub-frame ROI with spatial OutputEffects active, expand developed ROI by fxApron
    // (clamped to scene bounds) so sharpening/clarity match a full-frame crop to 0 codes at ROI borders!
    RoiRect devRoi = effRoi;
    uint32_t devApronX = 0u, devApronY = 0u;
    if (!req.roi.empty() && req.output_effects.isActive()) {
        const float sig = std::isfinite(req.output_effects.sharpen_sigma_px)
            ? std::max(req.output_effects.sharpen_sigma_px, 0.5f) : 0.5f;
        const uint32_t fxApron = static_cast<uint32_t>(clampCeilToInt(3.0f * sig, 1, 48));
        const uint32_t dx0 = (effRoi.x > fxApron) ? (effRoi.x - fxApron) : 0u;
        const uint32_t dy0 = (effRoi.y > fxApron) ? (effRoi.y - fxApron) : 0u;
        const uint32_t dx1 = std::min(sd.width,  effRoi.x + effRoi.w + fxApron);
        const uint32_t dy1 = std::min(sd.height, effRoi.y + effRoi.h + fxApron);
        devRoi    = {dx0, dy0, dx1 - dx0, dy1 - dy0};
        devApronX = effRoi.x - dx0;
        devApronY = effRoi.y - dy0;
    }

    uint64_t devKey = hashSimulateKey(req.scene_tex.id, req.scene_content_hash,
                                      stockOpt->material->content_hash, sd.width, sd.height, devRoi, req.simulate);

    if (req.scene_content_hash != 0 && cached_dev_.tex.valid() && cached_dev_.key == devKey) {
        res.developed_cache_hit = true;
    } else {
        clearDevelopedCache();
        RenderRequest devReq = req;
        devReq.roi = devRoi;
        auto devRes = developToOwnedFilm(devReq);
        if (!devRes.ok) return res;
        res.develop_gpu_ms = devRes.develop_gpu_ms;
        cached_dev_ = {devKey, GpuTextureHandle{devRes.developed.density_tex.id}, devRes.developed, std::move(*stockOpt)};
    }

    res.developed = cached_dev_.film;
    res.ok = deliverRegion(cached_dev_.film, req,
                           sd.width, sd.height, effRoi.x, effRoi.y,
                           req.target_tex, res.used_fused_delivery, res.deliver_gpu_ms,
                           devApronX, devApronY);
    res.peak_vram_bytes = device_.peakTextureBytes();
    return res;
}

bool FilmEngineRuntime::renderTiled(const RenderRequest& base_req,
                                    uint32_t max_tile_edge,
                                    const std::function<void(const TileRegion&, GpuTextureHandle, const DevelopedFilm&)>& on_tile,
                                    uint64_t* out_peak_vram_bytes)
{
    if (!base_req.scene_tex.valid()) return false;
    if (!pso_upstream_expose_.valid() && !prewarmPipelines(false)) return false;

    TextureDesc sd = device_.textureDesc(base_req.scene_tex);
    RoiRect effRoi{};
    if (!validateRoiWithinScene(base_req.roi, sd.width, sd.height, effRoi)) return false;

    auto stockOpt = pack_.resolveFilmStock(base_req.simulate.stock_id, base_req.simulate.push_pull_stops);
    if (!stockOpt || !stockOpt->material) return false;
    auto expLut = lut_cache_.getOrBuildExposureLUT(*stockOpt, base_req.simulate.match_working_white_balance,
                                                   nullptr, base_req.simulate.camera_sensor.active ? &base_req.simulate.camera_sensor : nullptr,
                                                   &base_req.simulate.lens_filter);
    if (!expLut.valid()) return false;
    SpectralLUTCache::ScopedPin expPin(lut_cache_, expLut);

    TextureDesc tdProto = base_req.target_tex.valid()
        ? device_.textureDesc(base_req.target_tex)
        : TextureDesc{1, 1, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D, TextureUsage::RenderTarget | TextureUsage::CopySrc};

    clearDevelopedCache();
    pool_.purge();

    // Warm physical emulsion pitch atlas ONCE before building global halation pyramid & tiles so
    // synthesis scratch never overlaps with tile buffers in VRAM!
    if (base_req.simulate.enable_grain) {
        (void)prepareEmulsionPitchAtlas(*stockOpt, base_req.simulate, sd.width, sd.height);
    }

    double haloMs = 0.0;
    auto haloLease = buildGlobalHalationPyramid(*stockOpt, base_req.simulate, base_req.scene_tex, expLut, haloMs);
    if (!haloLease.valid()) return false;

    float gateW = (base_req.simulate.gate_width_mm > 0.0f) ? base_req.simulate.gate_width_mm : stockOpt->default_gauge_mm_w;
    float gateH = (base_req.simulate.gate_height_mm > 0.0f) ? base_req.simulate.gate_height_mm : stockOpt->default_gauge_mm_h;
    float pxPerMM = std::max(static_cast<float>(sd.width)  / std::max(gateW, 1.0f),
                             static_cast<float>(sd.height) / std::max(gateH, 1.0f));
    const ResolvedEmulsionMtf apronMtf = resolveEmulsionMtf(*stockOpt, base_req.simulate.enable_mtf, pxPerMM);
    uint32_t mtfR = static_cast<uint32_t>(std::max(apronMtf.primary_radius, apronMtf.secondary_radius));
    const auto dirEffTile = resolveEffectiveDir(*stockOpt, base_req.simulate);
    uint32_t dirR = (base_req.simulate.enable_dir && dirEffTile.active)
        ? static_cast<uint32_t>(clampCeilToInt(3.0f * dirEffTile.radius_mm * pxPerMM, 0, 48))
        : 0u;
    uint32_t simApron = std::max<uint32_t>(32u, mtfR + dirR);
    uint32_t fxApron  = base_req.output_effects.isActive()
        ? static_cast<uint32_t>(clampCeilToInt(3.0f * std::max(base_req.output_effects.sharpen_sigma_px, 0.5f), 1, 48))
        : 0u;

    uint32_t effMaxTile = std::min(max_tile_edge, (fxApron > 0u) ? 896u : 1024u);
    auto tiles = computeTilePlan(sd.width, sd.height, effRoi, effMaxTile, simApron);
    const bool isMono = (stockOpt->material->layout == DensityLayout::MonoSilver);
    const MissingGrainVarianceTable missVar = computeMissingGrainVarianceForRuntime(*stockOpt, base_req.simulate, sd.width, sd.height);

    // Precompute single uniform padded scratch dimensions so non-1024-multiple frames reuse ONE scratch set!
    uint32_t scratchW = 0u, scratchH = 0u;
    for (const auto& tile : tiles) {
        uint32_t devX0 = (tile.out_x > fxApron) ? (tile.out_x - fxApron) : 0u;
        uint32_t devY0 = (tile.out_y > fxApron) ? (tile.out_y - fxApron) : 0u;
        uint32_t devX1 = std::min(sd.width,  tile.out_x + tile.out_w + fxApron);
        uint32_t devY1 = std::min(sd.height, tile.out_y + tile.out_h + fxApron);
        uint32_t wW = (fxApron > 0u) ? ((devX1 - devX0) + 2u * simApron) : tile.work_w;
        uint32_t wH = (fxApron > 0u) ? ((devY1 - devY0) + 2u * simApron) : tile.work_h;
        scratchW = std::max(scratchW, wW);
        scratchH = std::max(scratchH, wH);
    }

    for (const auto& tile : tiles) {
        uint32_t devX0 = (tile.out_x > fxApron) ? (tile.out_x - fxApron) : 0u;
        uint32_t devY0 = (tile.out_y > fxApron) ? (tile.out_y - fxApron) : 0u;
        uint32_t devX1 = std::min(sd.width,  tile.out_x + tile.out_w + fxApron);
        uint32_t devY1 = std::min(sd.height, tile.out_y + tile.out_h + fxApron);
        uint32_t devW  = devX1 - devX0;
        uint32_t devH  = devY1 - devY0;
        uint32_t devApronX = tile.out_x - devX0;
        uint32_t devApronY = tile.out_y - devY0;

        TileRegion devTile = tile;
        if (fxApron > 0u) {
            uint32_t wx0 = (devX0 > simApron) ? (devX0 - simApron) : 0u;
            uint32_t wy0 = (devY0 > simApron) ? (devY0 - simApron) : 0u;
            uint32_t wx1 = std::min(sd.width,  devX1 + simApron);
            uint32_t wy1 = std::min(sd.height, devY1 + simApron);
            devTile.out_x          = devX0;
            devTile.out_y          = devY0;
            devTile.out_w          = devW;
            devTile.out_h          = devH;
            devTile.apron_origin_x = static_cast<int32_t>(wx0);
            devTile.apron_origin_y = static_cast<int32_t>(wy0);
            devTile.apron_x        = devX0 - wx0;
            devTile.apron_y        = devY0 - wy0;
            devTile.work_w         = wx1 - wx0;
            devTile.work_h         = wy1 - wy0;
        }

        auto tileDev = pool_.acquire({devW, devH, 1,
                                      isMono ? PixelFormat::R32Float : PixelFormat::RGBA16Uint,
                                      TextureDim::Tex2D,
                                      TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc,
                                      "TiledDeveloped"});
        auto tileOut = pool_.acquire({tile.out_w, tile.out_h, 1,
                                      tdProto.format,
                                      TextureDim::Tex2D,
                                      TextureUsage::RenderTarget | TextureUsage::CopySrc | TextureUsage::Sampled,
                                      "TiledDelivery"});

        double simMs = 0.0, delMs = 0.0;
        if (!simulateRegion(*stockOpt, base_req.simulate, base_req.scene_tex, expLut,
                            haloLease.handle(), devTile, sd.width, sd.height, tileDev.handle(), simMs,
                            0u, 0u, scratchW, scratchH)) {
            return false;
        }

        DevelopedFilm df{};
        df.density_tex           = {tileDev.handle().id};
        df.encoding              = isMono ? DensityEncoding{DensityFormat::Float32, -0.34f, 5.10f, 0} : DensityEncoding{};
        df.material              = stockOpt->material;
        df.domain.full_width_px  = sd.width;
        df.domain.full_height_px = sd.height;
        df.domain.roi_x          = devX0;
        df.domain.roi_y          = devY0;
        df.domain.roi_w          = devW;
        df.domain.roi_h          = devH;
        df.domain.gate_width_mm  = gateW;
        df.domain.gate_height_mm = gateH;
        df.domain.px_per_mm_x    = static_cast<float>(sd.width)  / std::max(gateW, 1.0f);
        df.domain.px_per_mm_y    = static_cast<float>(sd.height) / std::max(gateH, 1.0f);
        df.exposure_ref          = ExposureReference::KnownCalibrated;
        df.frame_seed            = base_req.simulate.frame_seed;
        df.graph_hash            = hashSimulateKey(base_req.scene_tex.id, base_req.scene_content_hash,
                                                   stockOpt->material->content_hash, sd.width, sd.height,
                                                   {devX0, devY0, devW, devH}, base_req.simulate);
        df.missing_grain_var     = missVar;

        bool usedFused = false;
        if (!deliverRegion(df, base_req, sd.width, sd.height,
                           tile.out_x, tile.out_y, tileOut.handle(), usedFused, delMs,
                           devApronX, devApronY)) {
            return false;
        }
        on_tile(tile, tileOut.handle(), df);
    }

    if (out_peak_vram_bytes) *out_peak_vram_bytes = device_.peakTextureBytes();
    return true;
}

namespace {

float digitalSoftplusCPU(float x) noexcept {
    return (x > 0.0f) ? (x + std::log1p(std::exp(-x))) : std::log1p(std::exp(x));
}

float digitalRefCurveNetDCPU(float x) noexcept {
    const float t = 0.16f * digitalSoftplusCPU((x + 0.52f) / 0.16f);
    const float s = 0.14f * digitalSoftplusCPU((x - 0.42f) / 0.14f);
    return 2.60f * std::clamp(t - s, 0.0f, 0.94f);
}

float digitalStretchShadowsCPU(float v, float base, float scale) noexcept {
    if (v <= 0.0f || base <= 0.0f || std::abs(scale - 1.0f) < 1e-6f) return v;
    if (scale <= 0.4f) return v * scale;
    const float width = 0.28f * base;
    const float norm  = 1.0f - std::exp(-(base / width) * (base / width));
    const float ratio = v / width;
    return v + (scale - 1.0f) * v * (1.0f - std::exp(-ratio * ratio)) / std::max(norm, 1e-6f);
}

float digitalGradedTransmittanceCPU(float val, float grade) noexcept {
    const float g = std::clamp(grade, 0.0f, 5.0f);
    const float k = 2.894f * std::exp(0.225f * (g - 2.0f));
    constexpr float kVStar = 0.6955f;
    const float pivot = 0.46f - kVStar / k;
    constexpr float kDMinEff = 0.004f, kDMaxEff = 2.295f, kAHl = 3.0f, kASh = 6.0f;
    float v = k * (val - pivot);
    v += 0.05f * 0.6f * std::tanh((v - kVStar) / 0.6f);
    const float v1 = kDMinEff + digitalSoftplusCPU(kAHl * (v - kDMinEff)) / kAHl;
    const float d  = kDMaxEff - digitalSoftplusCPU(kASh * (kDMaxEff - v1)) / kASh;
    constexpr float kBlack = 0.00501187234f;
    return std::clamp((std::pow(10.0f, -d) - kBlack) / (1.0f - kBlack), 0.0f, 1.0f);
}

float digitalGradedShadowReadCPU(float relative, float black, float grade) noexcept {
    const float g = std::clamp(grade, 0.0f, 5.0f);
    const float ratio = std::exp(0.225f * (g - 2.0f));
    if (std::abs(ratio - 1.0f) < 1e-6f) return relative;
    if (relative <= 0.0f) return ratio * relative;
    if (relative >= black || black <= 0.0f) return relative;
    const float u = relative / black;
    return black * ratio * u / (1.0f + (ratio - 1.0f) * u);
}

float sampleShadowToeTableCPU(float relative, const ScreenShadowToeTable& toe) noexcept {
    if (relative <= 0.0f) return toe.table[0];
    if (relative >= toe.black_read || toe.black_read <= 1e-5f) return 0.0f;
    const float s = std::clamp(relative / toe.black_read, 0.0f, 1.0f) * 63.0f;
    const size_t idx = std::min(static_cast<size_t>(s), static_cast<size_t>(62));
    const float f = s - static_cast<float>(idx);
    return toe.table[idx] + f * (toe.table[idx + 1] - toe.table[idx]);
}

} // namespace

ScreenShadowToeTable computeScreenShadowToe(const assets::ResolvedFilmStock* opt_stock) noexcept {
    ScreenShadowToeTable out{};
    if (!opt_stock || opt_stock->hd_curves[0].log_h.empty()) return out;

    const bool isMono = (opt_stock->material && opt_stock->material->layout == core::DensityLayout::MonoSilver);
    const auto& curve = opt_stock->hd_curves[isMono ? 0 : 1];
    if (curve.log_h.size() < 2) return out;

    constexpr float kLog10_2       = 0.3010299956639812f;
    constexpr float kGradedBase    = 0.73f;
    constexpr float kGradedWhite   = (0.02f - 0.46f) * (0.73f / 0.54f);
    constexpr float kGreySlope     = 30.0f;
    constexpr float kRecordedShare = 0.9f;
    constexpr float kFinishL       = 6.0f;
    constexpr float kBlackShare    = 0.92f;
    constexpr float kStride        = 0.02f;
    constexpr float kLowest        = -16.0f;

    const float dMid = curve.evaluate(0.0f);
    const float dMin = curve.density.front();
    const float base = std::max(dMid - dMin, 0.05f);
    const float scale = kGradedBase / base;
    auto rawRead = [&](float stops) noexcept -> float {
        return dMid - curve.evaluate(stops * kLog10_2);
    };
    const float shift = kGradedWhite - scale * rawRead(3.0f);

    constexpr int kCount = static_cast<int>((6.0f - kLowest) / kStride) + 1; // 1101
    std::vector<float> reads(static_cast<size_t>(kCount));
    for (int i = 0; i < kCount; ++i) {
        reads[static_cast<size_t>(i)] = scale * rawRead(kLowest + static_cast<float>(i) * kStride) + shift;
    }
    auto findStops = [&](float rel) noexcept -> float {
        if (rel >= reads.front()) return kLowest;
        if (rel <= reads.back())  return kLowest + static_cast<float>(kCount - 1) * kStride;
        int lo = 0, hi = kCount - 1;
        while (hi - lo > 1) {
            const int mid = (lo + hi) >> 1;
            if (reads[static_cast<size_t>(mid)] > rel) lo = mid;
            else hi = mid;
        }
        const float span = reads[static_cast<size_t>(lo)] - reads[static_cast<size_t>(hi)];
        const float frac = (span > 0.0f) ? (reads[static_cast<size_t>(lo)] - rel) / span : 0.0f;
        return kLowest + (static_cast<float>(lo) + frac) * kStride;
    };
    auto interpRead = [&](float stop) noexcept -> float {
        const float pos = (stop - kLowest) / kStride;
        const int idx = std::clamp(static_cast<int>(pos), 0, kCount - 2);
        const float f = pos - static_cast<float>(idx);
        return reads[static_cast<size_t>(idx)] + f * (reads[static_cast<size_t>(idx + 1)] - reads[static_cast<size_t>(idx)]);
    };

    const float anchorStops = findStops(0.0f);
    const float depth = std::max(anchorStops - findStops(scale * kRecordedShare * base + shift), 1e-3f);
    const float yGrey = digitalGradedTransmittanceCPU(0.46f, 2.0f);
    const float grey  = 116.0f * std::cbrt(yGrey) - 16.0f;

    float loW = 1e-3f, hiW = 20.0f;
    for (int it = 0; it < 60; ++it) {
        const float mid = 0.5f * (loW + hiW);
        if (grey / (mid * std::log(1.0f + depth / mid)) > kGreySlope) loW = mid;
        else hiW = mid;
    }
    const float width = 0.5f * (loW + hiW);
    const float span  = std::log(1.0f + depth / width);
    const float under = width * (std::exp((1.0f - kFinishL / grey) * span) - 1.0f);
    const float stop  = anchorStops - under;
    const float finishRead = interpRead(stop);
    const float blackRead  = std::max(scale * kBlackShare * base + shift, finishRead + 1e-4f);
    const float lightnessPerStop = grey / ((width + under) * span);
    const float readPerStop      = std::max((interpRead(stop - 0.01f) - interpRead(stop + 0.01f)) / 0.02f, 1e-6f);
    const float finishPower      = std::max(lightnessPerStop / readPerStop * (blackRead - finishRead) / kFinishL, 1.0f);

    out.black_read = blackRead;
    for (int i = 0; i < 64; ++i) {
        const float rel = (static_cast<float>(i) / 63.0f) * blackRead;
        float L = 0.0f;
        if (rel >= finishRead) {
            const float toBlack = std::max(blackRead - rel, 0.0f) / std::max(blackRead - finishRead, 1e-6f);
            L = kFinishL * std::pow(std::min(toBlack, 1.0f), finishPower);
        } else {
            const float u = std::max(anchorStops - findStops(rel), 0.0f);
            L = grey * (1.0f - std::log(1.0f + u / width) / span);
        }
        out.table[static_cast<size_t>(i)] = (L > 8.0f)
            ? std::pow((L + 16.0f) / 116.0f, 3.0f)
            : (L / (24389.0f / 27.0f));
    }
    out.valid = true;
    return out;
}

float computeDigitalReferenceExposureShift(float stops,
                                           float base_read,
                                           DigitalReferenceStyle style,
                                           float grade,
                                           const ScreenShadowToeTable* opt_toe) noexcept
{
    if (!std::isfinite(stops) || std::abs(stops) < 1e-6f) return 0.0f;
    constexpr float kRefAnchor     = -0.2618395f;
    constexpr float kRefBaseTarget =  1.0248001f;
    constexpr float kRefFloor      =  0.00359749f;
    constexpr float kGradedBase    =  0.73f;
    constexpr float kGradedPerVal  =  0.73f / 0.54f;
    const float baseG = std::max(base_read, 0.05f);

    auto evalOutput = [&](float r) noexcept -> float {
        if (style == DigitalReferenceStyle::ReferenceExposure) {
            float rs = r;
            if (rs > 0.0f) rs = digitalStretchShadowsCPU(rs, baseG, kRefBaseTarget / baseG);
            const float d = digitalRefCurveNetDCPU(kRefAnchor + rs);
            return std::max((std::pow(10.0f, -d) - kRefFloor) / (1.0f - kRefFloor), 0.0f);
        }
        const float val = r / kGradedPerVal + 0.46f;
        const float hi  = digitalGradedTransmittanceCPU(val, grade);
        float sh = 0.0f;
        if (style == DigitalReferenceStyle::AutoLevels && opt_toe && opt_toe->valid) {
            const float gr = digitalGradedShadowReadCPU(r, opt_toe->black_read, grade);
            sh = sampleShadowToeTableCPU(gr, *opt_toe);
        } else {
            const float gr  = digitalGradedShadowReadCPU(r, kGradedBase, grade);
            const float shR = digitalStretchShadowsCPU(gr, kGradedBase, kRefBaseTarget / kGradedBase);
            const float shD = digitalRefCurveNetDCPU(kRefAnchor + shR);
            sh = std::max((std::pow(10.0f, -shD) - kRefFloor) / (1.0f - kRefFloor), 0.0f);
        }
        const float t = std::clamp((r + 0.04f) / 0.08f, 0.0f, 1.0f);
        const float b = t * t * (3.0f - 2.0f * t);
        return hi * (1.0f - b) + sh * b;
    };

    const float midGrey = evalOutput(0.0f);
    const float target  = (stops > 0.0f) ? (midGrey * 2.0f) : (midGrey * 0.5f);
    float lo = -3.0f, hi = 3.0f;
    for (int it = 0; it < 40; ++it) {
        const float mid = 0.5f * (lo + hi);
        if (evalOutput(mid) > target) lo = mid;
        else hi = mid;
    }
    const float solved  = 0.5f * (lo + hi);
    const float perStop = (stops > 0.0f) ? solved : -solved;
    return stops * perStop;
}

} // namespace film::graph
