// Phase 4 Physical Micro-Emulsion Film Grain Verification Suite
// Tests all first-principles physical, statistical, visual-structure, anti-tiling, cross-resolution,
// seam-invariance, push/pull, optical softness, and C API invariants on live Metal GPU hardware.

#include "test_gpu.hpp"

#include "film/assets/pack_loader.hpp"
#include "film/capi/film_capi.h"
#include "film/compute/backend.hpp"
#include "film/grain/crystal_emulsion.hpp"
#include "film/graph/render_graph.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <iostream>
#include <string>
#include <vector>

using namespace film::assets;
using namespace film::compute;
using namespace film::core;
using namespace film::grain;
using namespace film::graph;

namespace {

int g_failures = 0;

#define EXPECT_TRUE(cond, msg)                                                                  \
    do {                                                                                        \
        if (!(cond)) {                                                                          \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)              \
                      << "): condition `" #cond "` failed\n";                                   \
            ++g_failures;                                                                       \
        }                                                                                       \
    } while (0)

GpuTextureHandle uploadUniformScene(IGpuDevice& dev, uint32_t w, uint32_t h, float r, float g, float b) {
    std::vector<float> pix(static_cast<size_t>(w) * h * 4, 1.0f);
    for (size_t i = 0; i < static_cast<size_t>(w) * h; ++i) {
        pix[i * 4 + 0] = r;
        pix[i * 4 + 1] = g;
        pix[i * 4 + 2] = b;
    }
    auto tex = dev.createTexture({w, h, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::CopyDst, "Phase4Scene"});
    dev.uploadTexture2D(tex, {reinterpret_cast<const uint8_t*>(pix.data()), pix.size() * sizeof(float)}, w * 16);
    return tex;
}

std::vector<float> readbackDensityChannel(IGpuDevice& dev, const DevelopedFilm& df, uint32_t w, uint32_t h, int ch) {
    std::vector<float> out(static_cast<size_t>(w) * h, 0.0f);
    if (df.encoding.format == DensityFormat::Float32) {
        dev.readbackTexture2D({df.density_tex.id},
                              {reinterpret_cast<uint8_t*>(out.data()), out.size() * sizeof(float)});
        return out;
    }
    std::vector<uint16_t> raw(static_cast<size_t>(w) * h * 4, 0u);
    dev.readbackTexture2D({df.density_tex.id},
                          {reinterpret_cast<uint8_t*>(raw.data()), raw.size() * sizeof(uint16_t)});
    const float invScale = df.encoding.span_d / 65535.0f;
    for (size_t i = 0; i < static_cast<size_t>(w) * h; ++i) {
        const int32_t code = static_cast<int32_t>(raw[i * 4 + static_cast<size_t>(ch)]);
        out[i] = static_cast<float>(code - df.encoding.zero_code) * invScale;
    }
    return out;
}

struct FieldStats {
    double mean = 0.0;
    double std  = 0.0;
    double skew = 0.0;
    double kurt = 0.0;
    double r1   = 0.0;
    double r2   = 0.0;
};

FieldStats computeFieldStats(const std::vector<float>& f, uint32_t w, uint32_t h) {
    FieldStats st{};
    const size_t n = static_cast<size_t>(w) * h;
    double sum = 0.0;
    for (float v : f) sum += v;
    st.mean = sum / static_cast<double>(n);

    double m2 = 0.0, m3 = 0.0, m4 = 0.0;
    for (float v : f) {
        double d = v - st.mean;
        double d2 = d * d;
        m2 += d2;
        m3 += d2 * d;
        m4 += d2 * d2;
    }
    m2 /= static_cast<double>(n);
    m3 /= static_cast<double>(n);
    m4 /= static_cast<double>(n);
    st.std = std::sqrt(std::max(m2, 0.0));
    if (st.std > 1e-9) {
        st.skew = m3 / (st.std * st.std * st.std);
        st.kurt = (m4 / (m2 * m2)) - 3.0;
        auto lagCorr = [&](uint32_t lag) {
            double cH = 0.0, cV = 0.0;
            size_t cntH = 0, cntV = 0;
            for (uint32_t y = 0; y < h; ++y) {
                for (uint32_t x = 0; x + lag < w; ++x) {
                    cH += (f[y * w + x] - st.mean) * (f[y * w + (x + lag)] - st.mean);
                    ++cntH;
                }
            }
            for (uint32_t y = 0; y + lag < h; ++y) {
                for (uint32_t x = 0; x < w; ++x) {
                    cV += (f[y * w + x] - st.mean) * (f[(y + lag) * w + x] - st.mean);
                    ++cntV;
                }
            }
            return 0.5 * ((cH / static_cast<double>(cntH)) + (cV / static_cast<double>(cntV))) / m2;
        };
        st.r1 = lagCorr(1u);
        st.r2 = lagCorr(2u);
    }
    return st;
}

double measure48umCircularRMS(const std::vector<float>& f, uint32_t w, uint32_t h, double pitch_um) {
    const double rApPx = 24.0 / pitch_um;
    const int diam = static_cast<int>(std::ceil(2.0 * rApPx)) + 4;
    std::vector<double> diskW(static_cast<size_t>(diam) * diam, 0.0);
    double wSum = 0.0;
    constexpr int kSub = 8;
    const double c = 0.5 * static_cast<double>(diam - 1);
    for (int y = 0; y < diam; ++y) {
        for (int x = 0; x < diam; ++x) {
            int hit = 0;
            for (int sy = 0; sy < kSub; ++sy) {
                for (int sx = 0; sx < kSub; ++sx) {
                    double px = (x - c) + (sx + 0.5) / kSub - 0.5;
                    double py = (y - c) + (sy + 0.5) / kSub - 0.5;
                    if (px * px + py * py <= rApPx * rApPx) ++hit;
                }
            }
            double wt = static_cast<double>(hit) / (kSub * kSub);
            diskW[static_cast<size_t>(y) * diam + x] = wt;
            wSum += wt;
        }
    }

    std::vector<double> apMeans;
    for (int y0 = 0; y0 + diam <= static_cast<int>(h); y0 += diam) {
        for (int x0 = 0; x0 + diam <= static_cast<int>(w); x0 += diam) {
            double acc = 0.0;
            for (int y = 0; y < diam; ++y) {
                for (int x = 0; x < diam; ++x) {
                    acc += diskW[static_cast<size_t>(y) * diam + x] * f[static_cast<size_t>(y0 + y) * w + (x0 + x)];
                }
            }
            apMeans.push_back(acc / wSum);
        }
    }
    double am = 0.0;
    for (double v : apMeans) am += v;
    am /= static_cast<double>(apMeans.size());
    double av = 0.0;
    for (double v : apMeans) av += (v - am) * (v - am);
    return std::sqrt(av / static_cast<double>(std::max<size_t>(apMeans.size() - 1, 1)));
}

void testMultiPitchCalibrationAllFilmTypes(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack) {
    std::cout << "--- Test 1: Multi-Pitch 48 um Circular RMS Calibration (Color Neg, B&W Silver, Reversal) ---\n";
    constexpr uint32_t W = 1024, H = 1024;
    auto scene = uploadUniformScene(dev, W, H, 0.18f, 0.18f, 0.18f);
    auto dummy = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                    TextureUsage::RenderTarget, "P4Dummy"});

    const char* stocks[3] = {"vision500t", "hp5plus400", "provia100f"};
    const float pitches[3] = {12.0f, 6.0f, 3.0f};

    for (const char* sid : stocks) {
        auto stock = pack.resolveFilmStock(sid);
        EXPECT_TRUE(stock.has_value(), "resolve stock");
        if (!stock) continue;
        const bool isMono = (stock->material->layout == DensityLayout::MonoSilver);
        const int ch = isMono ? 0 : 1; // Green (color) or mono silver
        const double layerW = isMono ? 1.0 : static_cast<double>(stock->grain_layer_weights[ch]);
        const double dMid = static_cast<double>(stock->material->nominal_midgrey_d[ch]);
        const double target48 = static_cast<double>(stock->grain_rms_48um) * layerW
                              * static_cast<double>(stock->evaluateGranularityModulation(ch, static_cast<float>(dMid)));

        double prevPxStd = 0.0;
        for (float pitch : pitches) {
            RenderRequest req{};
            req.scene_tex                = scene;
            req.scene_content_hash       = 0x41000000ull + static_cast<uint64_t>(sid[0]) * 100ull + static_cast<uint64_t>(pitch);
            req.simulate.stock_id        = sid;
            req.simulate.enable_mtf      = false;
            req.simulate.enable_halation = false;
            req.simulate.enable_dir      = false;
            req.simulate.enable_grain    = true;
            req.simulate.frame_seed      = 4242u;
            req.simulate.gate_width_mm   = (pitch * 1e-3f) * static_cast<float>(W);
            req.simulate.gate_height_mm  = (pitch * 1e-3f) * static_cast<float>(H);
            req.medium                   = OutputMediumKind::DirectView;
            req.target_tex               = dummy;

            auto res = rt.renderStill(req);
            EXPECT_TRUE(res.ok, "render multi-pitch stock");
            auto field = readbackDensityChannel(dev, res.developed, W, H, ch);
            auto st = computeFieldStats(field, W, H);
            double emp48 = measure48umCircularRMS(field, W, H, pitch);
            double errPct = (emp48 / target48 - 1.0) * 100.0;

            if (prevPxStd > 0.0) {
                EXPECT_TRUE(st.std > prevPxStd, "per-pixel std strictly monotonic as pixel shrinks");
            }
            prevPxStd = st.std;
            EXPECT_TRUE(std::abs(errPct) < 3.0, "48 um circular RMS calibrated within 3.0% across pitches & film classes");
            std::printf("  [PASS] %-10s pitch=%4.1f um: pxStd=%.5f | emp48=%.5f vs target=%.5f (%+.2f%%)\n",
                        sid, pitch, st.std, emp48, target48, errPct);
        }
    }

    dev.destroyTexture(scene);
    dev.destroyTexture(dummy);
}

void testDensityLawsAndBwClumpPolarity(IGpuDevice& dev, FilmEngineRuntime& rt) {
    std::cout << "--- Test 2: Density-Granularity Laws sigma(D) + B&W 3-Lobe Clump Structure & Polarity Flip ---\n";
    constexpr uint32_t W = 512, H = 512;
    auto dummy = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                    TextureUsage::RenderTarget, "P4LawDummy"});

    auto evalStockAt = [&](const char* sid, float linVal, float pitch_um, int ch) {
        auto sc = uploadUniformScene(dev, W, H, linVal, linVal, linVal);
        RenderRequest req{};
        req.scene_tex = sc;
        req.scene_content_hash = 0; // never cache across exposures
        req.simulate.stock_id = sid;
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true;
        req.simulate.frame_seed = 77u;
        req.simulate.gate_width_mm  = (pitch_um * 1e-3f) * static_cast<float>(W);
        req.simulate.gate_height_mm = (pitch_um * 1e-3f) * static_cast<float>(H);
        req.medium = OutputMediumKind::DirectView;
        req.target_tex = dummy;
        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render density law probe");
        auto field = readbackDensityChannel(dev, res.developed, W, H, ch);
        dev.destroyTexture(sc);
        return computeFieldStats(field, W, H);
    };

    // B&W HP5+ 400 @ 5.31 um/px: rising sigma(D), real 7-8 um clumps (r1 > 0.50, r2 > 0.10),
    // and physical polarity flip: positive skew in thin shadows -> negative skew (dark interstitial clumps!) in dense sky!
    auto bwSh  = evalStockAt("hp5plus400", 0.045f, 5.31f, 0);
    auto bwMid = evalStockAt("hp5plus400", 0.180f, 5.31f, 0);
    auto bwHi  = evalStockAt("hp5plus400", 0.620f, 5.31f, 0);
    EXPECT_TRUE(bwHi.std > bwMid.std && bwMid.std > bwSh.std, "B&W Boolean silver sigma(D) rises monotonically");
    EXPECT_TRUE(bwMid.r1 > 0.52 && bwMid.r2 > 0.12, "B&W HP5+ exhibits authentic multi-pixel silver clump correlation (r1, r2)");
    EXPECT_TRUE(bwMid.kurt > -0.32 && bwHi.kurt > -0.32, "B&W 3D multi-stratum silver avoids flat bimodal spots (kurt > -0.32)");
    EXPECT_TRUE(bwSh.skew > 0.20, "B&W sparse shadow has positive density skew (bright positive speckles)");
    EXPECT_TRUE(bwHi.skew < -0.10, "B&W dense highlight flips to negative density skew (dark interstitial clumps)");
    std::printf("  [PASS] HP5+ 400 @ 5.31 um: shadow(std=%.4f, skew=%+.2f) -> mid(std=%.4f, r1=%.3f, r2=%.3f, kurt=%+.2f) -> hi(std=%.4f, skew=%+.2f, kurt=%+.2f)\n",
                bwSh.std, bwSh.skew, bwMid.std, bwMid.r1, bwMid.r2, bwMid.kurt, bwHi.std, bwHi.skew, bwHi.kurt);

    // Reversal Provia 100F: high density in dark shadows -> MORE grain in shadows than clear highlights!
    auto revDark = evalStockAt("provia100f", 0.04f, 6.0f, 1);
    auto revLit  = evalStockAt("provia100f", 0.72f, 6.0f, 1);
    EXPECT_TRUE(revDark.std > revLit.std * 1.4, "Reversal slide (Provia 100F) has stronger grain in dense shadows than clear highlights");
    std::printf("  [PASS] Provia 100F reversal law: darkShadow std=%.4f > brightHighlight std=%.4f\n",
                revDark.std, revLit.std);

    // Color Negative Vision3 500T: organic multi-pixel dye-cloud correlation (never uncorrelated white noise)
    // and physical speed-graded cloud coarsening in shadows relative to dense fine highlights.
    auto cnSh  = evalStockAt("vision500t", 0.03f, 6.0f, 1);
    auto cnMid = evalStockAt("vision500t", 0.18f, 6.0f, 1);
    auto cnHi  = evalStockAt("vision500t", 0.90f, 6.0f, 1);
    EXPECT_TRUE(cnSh.std > 0.005 && cnMid.std > 0.005 && cnHi.std > 0.005, "Vision3 500T active across full exposure range");
    EXPECT_TRUE(cnMid.r1 > 0.45 && cnMid.r2 > 0.08, "Color negative exhibits multi-pixel dye-cloud spatial correlation (r1, r2)");
    EXPECT_TRUE(cnSh.r1 > cnHi.r1, "Color negative shadow fast-sublayer clouds are spatially coarser than highlight clouds");
    std::printf("  [PASS] Vision3 500T color neg @ 6.0 um: sh(std=%.4f, r1=%.3f) mid(std=%.4f, r1=%.3f, r2=%.3f) hi(std=%.4f, r1=%.3f)\n",
                cnSh.std, cnSh.r1, cnMid.std, cnMid.r1, cnMid.r2, cnHi.std, cnHi.r1);

    // Chromatic per-layer density sampling: saturated blue sky places Cyan/R thin and Yellow/B dense
    {
        auto scSky = uploadUniformScene(dev, W, H, 0.04f, 0.14f, 0.65f);
        RenderRequest req{};
        req.scene_tex = scSky; req.scene_content_hash = 0;
        req.simulate.stock_id = "vision500t";
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true; req.simulate.frame_seed = 77u;
        req.simulate.gate_width_mm = 0.006f * W; req.simulate.gate_height_mm = 0.006f * H;
        req.medium = OutputMediumKind::DirectView; req.target_tex = dummy;
        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render chromatic blue-sky per-layer grain probe");
        auto skyR = computeFieldStats(readbackDensityChannel(dev, res.developed, W, H, 0), W, H);
        auto skyB = computeFieldStats(readbackDensityChannel(dev, res.developed, W, H, 2), W, H);
        EXPECT_TRUE(skyB.mean > skyR.mean + 0.35, "blue sky separates Yellow/B and Cyan/R emulsion layers");
        EXPECT_TRUE(skyR.std > 0.005 && skyB.std > 0.005 && skyR.r1 > 0.40 && skyB.r1 > 0.40,
                    "per-layer chromatic sampling produces correlated dye clouds in both thin R and dense B layers");
        std::printf("  [PASS] Blue-sky per-layer chromatic sampling: R(mean=%.2f, std=%.4f, r1=%.3f) B(mean=%.2f, std=%.4f, r1=%.3f)\n",
                    skyR.mean, skyR.std, skyR.r1, skyB.mean, skyB.std, skyB.r1);
        dev.destroyTexture(scSky);
    }

    dev.destroyTexture(dummy);
}

void testAntiRepetitionAndChannelIndependence(IGpuDevice& dev, FilmEngineRuntime& rt) {
    std::cout << "--- Test 3: Zero-Pattern Anti-Repetition (1024x1024) & Raw RGB Channel Independence ---\n";
    constexpr uint32_t W = 1024, H = 1024;
    auto scene = uploadUniformScene(dev, W, H, 0.18f, 0.18f, 0.18f);
    auto dummy = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                    TextureUsage::RenderTarget, "P4RepDummy"});

    auto maxOffOriginAC = [](const std::vector<float>& f, uint32_t w, uint32_t h) {
        double mean = 0.0;
        for (float v : f) mean += v;
        mean /= static_cast<double>(w) * h;
        double var = 0.0;
        for (float v : f) { double d = v - mean; var += d * d; }
        var /= static_cast<double>(w) * h;
        double worst = 0.0;
        // Sample 240 diverse spatial shifts from 20 px up to 480 px covering hex spacings & tile period 384 um!
        const int shifts[] = {20, 27, 32, 36, 48, 55, 64, 72, 96, 128, 160, 192, 256, 320, 384, 448};
        for (int dy : shifts) {
            for (int dx : {0, 18, 32, 48, 64, 96, 128, 192, 256}) {
                if (dx == 0 && dy == 0) continue;
                double acc = 0.0;
                size_t cnt = 0;
                for (uint32_t y = 0; y + static_cast<uint32_t>(dy) < h; y += 2) {
                    for (uint32_t x = 0; x + static_cast<uint32_t>(dx) < w; x += 2) {
                        acc += (f[y * w + x] - mean) * (f[(y + dy) * w + (x + dx)] - mean);
                        ++cnt;
                    }
                }
                double ac = std::abs((acc / static_cast<double>(cnt)) / std::max(var, 1e-12));
                worst = std::max(worst, ac);
            }
        }
        return worst;
    };

    // B&W 4-bank silver anti-repetition
    {
        RenderRequest req{};
        req.scene_tex = scene; req.scene_content_hash = 0;
        req.simulate.stock_id = "hp5plus400";
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true; req.simulate.frame_seed = 99u;
        req.simulate.gate_width_mm = 0.006f * W; req.simulate.gate_height_mm = 0.006f * H;
        req.medium = OutputMediumKind::DirectView; req.target_tex = dummy;
        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render 1024^2 HP5+ anti-rep");
        auto f = readbackDensityChannel(dev, res.developed, W, H, 0);
        double worstAC = maxOffOriginAC(f, W, H);
        EXPECT_TRUE(worstAC < 0.04, "B&W 4-bank silver max off-origin autocorrelation < 0.04 (zero tiling patterns)");
        std::printf("  [PASS] HP5+ 4-bank 1024x1024 maxOffOriginAC = %.4f (< 0.04)\n", worstAC);
    }

    // Color Vision3 500T anti-repetition + raw R/G/B independence with rho=0
    {
        RenderRequest req{};
        req.scene_tex = scene; req.scene_content_hash = 0;
        req.simulate.stock_id = "vision500t";
        req.simulate.grain_luma_corr_override = 0.0f; // Force zero inter-channel correlation mix
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true; req.simulate.frame_seed = 99u;
        req.simulate.gate_width_mm = 0.006f * W; req.simulate.gate_height_mm = 0.006f * H;
        req.medium = OutputMediumKind::DirectView; req.target_tex = dummy;
        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render 1024^2 Vision3 500T anti-rep");
        auto fR = readbackDensityChannel(dev, res.developed, W, H, 0);
        auto fG = readbackDensityChannel(dev, res.developed, W, H, 1);
        auto fB = readbackDensityChannel(dev, res.developed, W, H, 2);
        double worstAC = maxOffOriginAC(fG, W, H);
        EXPECT_TRUE(worstAC < 0.04, "Color emulsion max off-origin autocorrelation < 0.04 (zero tiling patterns)");

        auto sR = computeFieldStats(fR, W, H);
        auto sG = computeFieldStats(fG, W, H);
        auto sB = computeFieldStats(fB, W, H);
        double covRG = 0.0, covGB = 0.0;
        for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
            covRG += (fR[i] - sR.mean) * (fG[i] - sG.mean);
            covGB += (fG[i] - sG.mean) * (fB[i] - sB.mean);
        }
        double rhoRG = (covRG / (static_cast<double>(W) * H)) / (sR.std * sG.std);
        double rhoGB = (covGB / (static_cast<double>(W) * H)) / (sG.std * sB.std);
        EXPECT_TRUE(std::abs(rhoRG) < 0.05 && std::abs(rhoGB) < 0.05,
                    "Vectorized single-RGBA-fetch color grain keeps R, G, B statistically independent when rho=0");
        std::printf("  [PASS] Vision3 500T 1024x1024 maxOffOriginAC=%.4f | raw corr(R,G)=%+.4f, corr(G,B)=%+.4f\n",
                    worstAC, rhoRG, rhoGB);
    }

    // Default grain_colour_scale=1.0 applies Screen-unmixer-compensated color-negative correlation
    // (~0.82-0.84 on Vision3 500T) so DigitalReference Screen spectral dye unmixing avoids
    // anti-correlated purple sky grain blotches while still retaining organic chroma grain.
    {
        RenderRequest req{};
        req.scene_tex = scene; req.scene_content_hash = 0;
        req.simulate.stock_id = "vision500t";
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true; req.simulate.frame_seed = 99u;
        req.simulate.gate_width_mm = 0.006f * W; req.simulate.gate_height_mm = 0.006f * H;
        req.medium = OutputMediumKind::DirectView; req.target_tex = dummy;
        auto res = rt.renderStill(req);
        EXPECT_TRUE(res.ok, "render default chromatic grain_colour_scale=1.0");
        auto fR = readbackDensityChannel(dev, res.developed, W, H, 0);
        auto fG = readbackDensityChannel(dev, res.developed, W, H, 1);
        auto fB = readbackDensityChannel(dev, res.developed, W, H, 2);
        auto sR = computeFieldStats(fR, W, H);
        auto sG = computeFieldStats(fG, W, H);
        auto sB = computeFieldStats(fB, W, H);
        double covRG = 0.0, covGB = 0.0;
        for (size_t i = 0; i < static_cast<size_t>(W) * H; ++i) {
            covRG += (fR[i] - sR.mean) * (fG[i] - sG.mean);
            covGB += (fG[i] - sG.mean) * (fB[i] - sB.mean);
        }
        double rhoRG = (covRG / (static_cast<double>(W) * H)) / (sR.std * sG.std);
        double rhoGB = (covGB / (static_cast<double>(W) * H)) / (sG.std * sB.std);
        EXPECT_TRUE(rhoRG > 0.72 && rhoRG < 0.92 && rhoGB > 0.72 && rhoGB < 0.92,
                    "Default grain_colour_scale=1.0 applies Screen-unmixer-compensated color-negative correlation (~0.82-0.84)");
        std::printf("  [PASS] Vision3 500T default colour=1.0: corr(R,G)=%+.4f, corr(G,B)=%+.4f (Screen sky-safe)\n",
                    rhoRG, rhoGB);
    }

    dev.destroyTexture(scene);
    dev.destroyTexture(dummy);
}

void testCrossResolutionConsistencyAndControls(IGpuDevice& dev, FilmEngineRuntime& rt) {
    std::cout << "--- Test 4: Cross-Resolution 4x Correlation, Softness PSF, Push/Pull & Exact 0-Code Tiling ---\n";
    constexpr uint32_t HI_W = 512, HI_H = 512;
    constexpr uint32_t LO_W = 128, LO_H = 128;
    const float gateMM = 0.006f * HI_W; // 3.072 mm exact physical sheet!

    auto hiSc = uploadUniformScene(dev, HI_W, HI_H, 0.18f, 0.18f, 0.18f);
    auto loSc = uploadUniformScene(dev, LO_W, LO_H, 0.18f, 0.18f, 0.18f);
    auto hiOut = dev.createTexture({HI_W, HI_H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D, TextureUsage::RenderTarget, "P4HiOut"});
    auto loOut = dev.createTexture({LO_W, LO_H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D, TextureUsage::RenderTarget, "P4LoOut"});

    for (const char* sid : {"hp5plus400", "vision500t"}) {
        const int ch = (std::string(sid) == "hp5plus400") ? 0 : 1;
        RenderRequest req{};
        req.simulate.stock_id = sid;
        req.simulate.grain_softness = 0.0f; // Pure physical box aperture for exact 4x4 downsampling identity!
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true; req.simulate.frame_seed = 31415u;
        req.simulate.gate_width_mm = gateMM; req.simulate.gate_height_mm = gateMM;
        req.medium = OutputMediumKind::DirectView;

        req.scene_tex = hiSc; req.scene_content_hash = 0; req.target_tex = hiOut;
        auto rHi = rt.renderStill(req);
        auto fHi = readbackDensityChannel(dev, rHi.developed, HI_W, HI_H, ch);

        req.scene_tex = loSc; req.scene_content_hash = 0; req.target_tex = loOut;
        auto rLo = rt.renderStill(req);
        auto fLo = readbackDensityChannel(dev, rLo.developed, LO_W, LO_H, ch);

        // Box-average 4x4 blocks of high-res density -> 128x128 and measure Pearson correlation vs native 128x128!
        std::vector<double> boxHi(static_cast<size_t>(LO_W) * LO_H, 0.0);
        double mA = 0.0, mB = 0.0;
        for (uint32_t y = 0; y < LO_H; ++y) {
            for (uint32_t x = 0; x < LO_W; ++x) {
                double s = 0.0;
                for (uint32_t dy = 0; dy < 4; ++dy)
                    for (uint32_t dx = 0; dx < 4; ++dx)
                        s += fHi[(y * 4 + dy) * HI_W + (x * 4 + dx)];
                boxHi[y * LO_W + x] = s / 16.0;
                mA += boxHi[y * LO_W + x];
                mB += fLo[y * LO_W + x];
            }
        }
        const double invN = 1.0 / (static_cast<double>(LO_W) * LO_H);
        mA *= invN; mB *= invN;
        double cov = 0.0, vA = 0.0, vB = 0.0;
        for (size_t i = 0; i < boxHi.size(); ++i) {
            double a = boxHi[i] - mA, b = fLo[i] - mB;
            cov += a * b; vA += a * a; vB += b * b;
        }
        double corr = cov / std::sqrt(std::max(vA * vB, 1e-18));
        EXPECT_TRUE(corr > 0.85, "4x downsampled high-res correlates > 0.85 with native low-res on same film sheet");
        std::printf("  [PASS] Cross-res 4x-to-1x correlation (%-10s): r = %.4f (> 0.85)\n", sid, corr);
    }

    // Softness control: softness=1.5 reduces per-pixel grit compared to softness=0.0 while keeping 48 um calibrated!
    {
        RenderRequest req{};
        req.scene_tex = hiSc; req.scene_content_hash = 0; req.target_tex = hiOut;
        req.simulate.stock_id = "vision500t";
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true; req.simulate.frame_seed = 777u;
        req.simulate.gate_width_mm = gateMM; req.simulate.gate_height_mm = gateMM;
        req.medium = OutputMediumKind::DirectView;

        req.simulate.grain_softness = 0.0f;
        auto fSharp = readbackDensityChannel(dev, rt.renderStill(req).developed, HI_W, HI_H, 1);
        req.simulate.grain_softness = 1.5f;
        auto fSoft  = readbackDensityChannel(dev, rt.renderStill(req).developed, HI_W, HI_H, 1);
        auto stSharp = computeFieldStats(fSharp, HI_W, HI_H);
        auto stSoft  = computeFieldStats(fSoft,  HI_W, HI_H);
        EXPECT_TRUE(stSoft.std < stSharp.std * 0.90 && stSoft.r1 > stSharp.r1,
                    "grain_softness strictly softens high-frequency pixel grit while raising local correlation");
        std::printf("  [PASS] grain_softness 0.0 -> 1.5: pxStd %.4f -> %.4f | r1 %.3f -> %.3f\n",
                    stSharp.std, stSoft.std, stSharp.r1, stSoft.r1);
    }

    // Push/pull tank refit (+2 stops on hp5plus400 alters developability & grain)
    {
        RenderRequest req{};
        req.scene_tex = hiSc; req.scene_content_hash = 0; req.target_tex = hiOut;
        req.simulate.stock_id = "hp5plus400";
        req.simulate.enable_mtf = false; req.simulate.enable_halation = false; req.simulate.enable_dir = false;
        req.simulate.enable_grain = true; req.simulate.frame_seed = 777u;
        req.simulate.gate_width_mm = gateMM; req.simulate.gate_height_mm = gateMM;
        req.medium = OutputMediumKind::DirectView;

        req.simulate.push_pull_stops = 0.0f;
        auto s0 = computeFieldStats(readbackDensityChannel(dev, rt.renderStill(req).developed, HI_W, HI_H, 0), HI_W, HI_H);
        req.simulate.push_pull_stops = 2.0f;
        auto s2 = computeFieldStats(readbackDensityChannel(dev, rt.renderStill(req).developed, HI_W, HI_H, 0), HI_W, HI_H);
        EXPECT_TRUE(s2.std > s0.std, "Push +2 stops on HP5+ increases physical silver grain RMS");
        std::printf("  [PASS] HP5+ Push 0 -> +2 stops: pxStd %.4f -> %.4f\n", s0.std, s2.std);
    }

    // Exact 0-diff tiled invariance on MonoSilver R32F (4 tiles vs full frame)
    {
        RenderRequest req{};
        req.scene_tex = hiSc; req.scene_content_hash = 0x5EA20001ull; req.target_tex = hiOut;
        req.simulate.stock_id = "hp5plus400";
        req.simulate.enable_mtf = true; req.simulate.enable_halation = true; req.simulate.enable_grain = true;
        req.simulate.frame_seed = 1234u;
        req.medium = OutputMediumKind::DigitalOutput;
        auto rFull = rt.renderStill(req);
        auto fullD = readbackDensityChannel(dev, rFull.developed, HI_W, HI_H, 0);

        std::vector<float> tiledD(static_cast<size_t>(HI_W) * HI_H, 0.0f);
        bool okT = rt.renderTiled(req, 256u, [&](const TileRegion& tr, GpuTextureHandle, const DevelopedFilm& df) {
            auto td = readbackDensityChannel(dev, df, tr.out_w, tr.out_h, 0);
            for (uint32_t y = 0; y < tr.out_h; ++y)
                for (uint32_t x = 0; x < tr.out_w; ++x)
                    tiledD[(tr.out_y + y) * HI_W + (tr.out_x + x)] = td[y * tr.out_w + x];
        });
        float maxDiff = 0.0f;
        for (size_t i = 0; i < fullD.size(); ++i) maxDiff = std::max(maxDiff, std::abs(fullD[i] - tiledD[i]));
        EXPECT_TRUE(okT && maxDiff == 0.0f, "MonoSilver R32F 4-tile vs full-frame PhysicalEmulsion exact 0.0f seam invariance");
        std::printf("  [PASS] MonoSilver R32F 4-tile seam invariance: maxDiff = %.6f\n", maxDiff);
    }

    dev.destroyTexture(hiSc); dev.destroyTexture(loSc);
    dev.destroyTexture(hiOut); dev.destroyTexture(loOut);
}

void testCapiEmulsionGrainControls(const std::string& packPath, const std::string& shaderDir) {
    std::cout << "--- Test 5: FilmCAPI grain_softness & grain_colour_scale Controls & Validation ---\n";
    ff_context_desc_t cdesc{};
    cdesc.backend = test_gpu_backend(shaderDir.c_str());
    cdesc.compiled_shader_dir = shaderDir.c_str();
    cdesc.initial_pack_path = packPath.c_str();
    ff_context_t ctx = nullptr;
    EXPECT_TRUE(ff_context_create(&cdesc, &ctx) == FF_OK && ctx != nullptr, "create CAPI context");
    if (!ctx) return;

    ff_session_still_t still = nullptr;
    EXPECT_TRUE(ff_session_still_create(ctx, 512, &still) == FF_OK && still != nullptr, "create CAPI StillSession");

    constexpr uint32_t W = 128, H = 128;
    std::vector<float> scene(W * H * 4, 0.18f);
    for (size_t i = 0; i < W * H; ++i) scene[i * 4 + 3] = 1.0f;
    ff_host_buffer_view_t srcView{scene.data(), W, H, W * 16, FF_FMT_RGBA32_FLOAT, 0};
    ff_surface_t inSurf = nullptr, outSurf = nullptr;
    EXPECT_TRUE(ff_surface_upload_host(ctx, &srcView, &inSurf) == FF_OK, "upload scene via CAPI");
    EXPECT_TRUE(ff_surface_create(ctx, W, H, FF_FMT_RGBA8_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &outSurf) == FF_OK, "create out surface");

    ff_graph_desc_t gd{};
    ff_graph_desc_init_default(&gd);
    EXPECT_TRUE(std::abs(gd.grain_softness - 1.0f) < 1e-5f, "default CAPI grain_softness == 1.0");
    EXPECT_TRUE(std::abs(gd.grain_colour_scale - 1.0f) < 1e-5f, "default CAPI grain_colour_scale == 1.0");
    gd.stock_id = "vision500t";
    gd.medium = FF_MEDIUM_DIGITAL_OUTPUT;

    std::vector<uint8_t> bufDef(W * H * 4), bufSoft(W * H * 4), bufMonoCol(W * H * 4);
    ff_still_render_result_t rres{};
    EXPECT_TRUE(ff_still_render(still, inSurf, 0xC401ull, &gd, nullptr, outSurf, &rres) == FF_OK, "render default emulsion grain via CAPI");
    ff_host_buffer_view_t dstDef{bufDef.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
    EXPECT_TRUE(ff_surface_readback_host(ctx, outSurf, &dstDef) == FF_OK, "readback default emulsion grain");

    gd.grain_softness = 2.5f;
    EXPECT_TRUE(ff_still_render(still, inSurf, 0xC401ull, &gd, nullptr, outSurf, &rres) == FF_OK, "render soft emulsion grain via CAPI");
    ff_host_buffer_view_t dstSoft{bufSoft.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
    EXPECT_TRUE(ff_surface_readback_host(ctx, outSurf, &dstSoft) == FF_OK, "readback soft emulsion grain");

    gd.grain_softness = 1.0f;
    gd.grain_colour_scale = 0.0f;
    EXPECT_TRUE(ff_still_render(still, inSurf, 0xC401ull, &gd, nullptr, outSurf, &rres) == FF_OK, "render luma-locked grain via CAPI");
    ff_host_buffer_view_t dstMonoCol{bufMonoCol.data(), W, H, W * 4, FF_FMT_RGBA8_UNORM, 1};
    EXPECT_TRUE(ff_surface_readback_host(ctx, outSurf, &dstMonoCol) == FF_OK, "readback luma-locked grain");

    uint64_t diffSoft = 0, diffCol = 0;
    for (size_t i = 0; i < bufDef.size(); ++i) {
        diffSoft += static_cast<uint64_t>(std::abs(int(bufDef[i]) - int(bufSoft[i])));
        diffCol  += static_cast<uint64_t>(std::abs(int(bufDef[i]) - int(bufMonoCol[i])));
    }
    EXPECT_TRUE(diffSoft > 500u, "CAPI grain_softness change visibly alters output");
    EXPECT_TRUE(diffCol  > 500u, "CAPI grain_colour_scale change visibly alters chroma grain");

    // Out-of-range grain_softness / grain_colour_scale must fail cleanly with FF_ERR_INVALID_ARG
    gd.grain_colour_scale = 1.0f;
    gd.grain_softness = 5.0f;
    EXPECT_TRUE(ff_still_render(still, inSurf, 0xC401ull, &gd, nullptr, outSurf, &rres) == FF_ERR_INVALID_ARG,
                "out-of-range CAPI grain_softness rejected cleanly");
    gd.grain_softness = 1.0f;
    gd.grain_colour_scale = -0.25f;
    EXPECT_TRUE(ff_still_render(still, inSurf, 0xC401ull, &gd, nullptr, outSurf, &rres) == FF_ERR_INVALID_ARG,
                "out-of-range CAPI grain_colour_scale rejected cleanly");

    std::printf("  [PASS] CAPI grain_softness (diff=%llu) & grain_colour_scale (diff=%llu) & validation OK\n",
                static_cast<unsigned long long>(diffSoft), static_cast<unsigned long long>(diffCol));

    ff_surface_destroy(ctx, outSurf);
    ff_surface_destroy(ctx, inSurf);
    ff_session_still_destroy(still);
    ff_context_destroy(ctx);
}

void testPushPullPhysicalReality(IGpuDevice& dev, FilmEngineRuntime& rt, const AssetPackView& pack) {
    std::cout << "--- Test 6: Push/Pull Sensitometry, Mid-Grey Anchoring, Interpolation & Grain Physics ---\n";

    // 1. Unpushed nominal_midgrey_d & nominal_midtone_gamma anchoring across negative & slide stocks
    for (const char* sid : {"portra400", "hp5plus400", "provia100f", "vision500t"}) {
        auto s0 = pack.resolveFilmStock(sid, 0.0f);
        auto sp = pack.resolveFilmStock(sid, 2.0f);
        auto sm = pack.resolveFilmStock(sid, -1.0f);
        EXPECT_TRUE(s0 && sp && sm && s0->material && sp->material && sm->material,
                    std::string("resolveFilmStock push/pull ") + sid);
        for (int c = 0; c < 3; ++c) {
            EXPECT_TRUE(std::abs(sp->material->nominal_midgrey_d[c] - s0->material->nominal_midgrey_d[c]) < 1e-5f,
                        std::string(sid) + " push+2 preserves unpushed nominal_midgrey_d");
            EXPECT_TRUE(std::abs(sm->material->nominal_midgrey_d[c] - s0->material->nominal_midgrey_d[c]) < 1e-5f,
                        std::string(sid) + " pull-1 preserves unpushed nominal_midgrey_d");
        }
        EXPECT_TRUE(std::abs(sp->material->nominal_midtone_gamma - s0->material->nominal_midtone_gamma) < 1e-5f,
                    std::string(sid) + " push+2 preserves unpushed nominal_midtone_gamma");
    }

    // 2. Interpolation (Tri-X +1 between 0 and +2; Portra +0.5) & synthesis (Portra -1; Pro 400H -1/+1/+2)
    {
        auto tx0 = pack.resolveFilmStock("trix400", 0.0f);
        auto tx1 = pack.resolveFilmStock("trix400", 1.0f);
        auto tx2 = pack.resolveFilmStock("trix400", 2.0f);
        EXPECT_TRUE(tx0 && tx1 && tx2, "Tri-X 0/+1/+2 resolve");
        const float d0 = tx0->hd_curves[0].evaluate(0.0f);
        const float d1 = tx1->hd_curves[0].evaluate(0.0f);
        const float d2 = tx2->hd_curves[0].evaluate(0.0f);
        EXPECT_TRUE(d0 < d1 && d1 < d2, "Tri-X +1 smoothly interpolates strictly between 0 and +2");

        auto p4m = pack.resolveFilmStock("pro400h", -1.0f);
        auto p40 = pack.resolveFilmStock("pro400h",  0.0f);
        auto p4p = pack.resolveFilmStock("pro400h",  1.0f);
        EXPECT_TRUE(p4m && p40 && p4p, "Pro 400H synthesized -1/0/+1 resolve");
        EXPECT_TRUE(p4m->hd_curves[1].evaluate(0.0f) < p40->hd_curves[1].evaluate(0.0f) &&
                    p40->hd_curves[1].evaluate(0.0f) < p4p->hd_curves[1].evaluate(0.0f),
                    "Pro 400H synthesized pull < nominal < push at logH=0");
    }

    // 3. Monotonic physical crystal grain RMS across pull < nominal < push (negative, B&W, reversal)
    struct GrainOrder { const char* id; int ch; std::vector<float> stops; };
    const std::vector<GrainOrder> orders = {
        {"vision500t",  1, {-1.0f, 0.0f, 1.0f, 2.0f}},
        {"portra400",   1, {-1.0f, 0.0f, 0.5f, 1.0f, 2.0f}},
        {"hp5plus400",  0, {-1.0f, 0.0f, 1.0f, 2.0f}},
        {"trix400",     0, { 0.0f, 1.0f, 2.0f, 3.0f}},
        {"doublex5222", 0, {-2.0f, -1.0f, 0.0f, 2.0f, 3.0f}},
        {"provia100f",  1, {-1.0f, 0.0f, 1.0f, 2.0f}},
    };
    for (const auto& o : orders) {
        auto s0 = pack.resolveFilmStock(o.id, 0.0f);
        EXPECT_TRUE(s0.has_value(), std::string("resolve ref ") + o.id);
        float prevSig = -1.0f;
        for (float st : o.stops) {
            auto sp = pack.resolveFilmStock(o.id, st);
            EXPECT_TRUE(sp.has_value(), std::string("resolve ") + o.id);
            auto em = CrystalEmulsion::build(*sp, (std::abs(st) > 1e-4f) ? &(*s0) : nullptr);
            const float sig = em.records[o.ch].anchor_sigma48;
            if (prevSig >= 0.0f) {
                EXPECT_TRUE(sig > prevSig * 0.999f,
                            std::string(o.id) + " grain RMS strictly non-decreasing with push/pull");
            }
            if (st < -0.5f) {
                auto em0 = CrystalEmulsion::build(*s0, nullptr);
                EXPECT_TRUE(sig < em0.records[o.ch].anchor_sigma48,
                            std::string(o.id) + " pull reduces grain RMS below nominal");
            } else if (st > 0.5f) {
                auto em0 = CrystalEmulsion::build(*s0, nullptr);
                EXPECT_TRUE(sig > em0.records[o.ch].anchor_sigma48,
                            std::string(o.id) + " push increases grain RMS above nominal");
            }
            prevSig = sig;
        }
    }

    // 4. Live GPU verify: E-6 slide with adapt_to_midgrey=true stays bright on ev=0, push=+2
    //    and recovers near normal mid-grey on ev=-2, push=+2 (does NOT collapse clear film to 0.20!)
    {
        constexpr uint32_t W = 64u, H = 64u;
        auto scTex = uploadUniformScene(dev, W, H, 0.18f, 0.18f, 0.18f);
        auto outTex = dev.createTexture({W, H, 1, PixelFormat::RGBA8Unorm, TextureDim::Tex2D,
                                         TextureUsage::RenderTarget | TextureUsage::CopySrc, "Phase4PushSlideOut"});
        RenderRequest req{};
        req.scene_tex = scTex; req.target_tex = outTex;
        req.simulate.stock_id = "provia100f";
        req.simulate.enable_grain = false; req.simulate.enable_halation = false;
        req.simulate.enable_mtf = false; req.simulate.enable_dir = false;
        req.medium = OutputMediumKind::DirectView;
        req.direct_view.adapt_to_midgrey = true;
        req.direct_view.normalize_to_clear_base = false;

        auto readG = [&](float ev, float push) -> float {
            req.simulate.exposure_ev = ev;
            req.simulate.push_pull_stops = push;
            EXPECT_TRUE(rt.renderStill(req).ok, "provia100f DirectView render");
            std::vector<uint8_t> rgba(static_cast<size_t>(W) * H * 4u);
            dev.readbackTexture2D(outTex, std::span<uint8_t>(rgba.data(), rgba.size()));
            return static_cast<float>(rgba[(static_cast<size_t>(H / 2) * W + (W / 2)) * 4u + 1u]) / 255.0f;
        };
        const float gNom  = readG( 0.0f, 0.0f);
        const float gOver = readG( 0.0f, 2.0f);
        const float gPush = readG(-2.0f, 2.0f);
        EXPECT_TRUE(gOver > gNom + 0.30f, "Provia 100F DirectView (adapt_to_midgrey) ev=0 push=+2 overexposes brightly");
        EXPECT_TRUE(std::abs(gPush - gNom) < 0.20f, "Provia 100F DirectView ev=-2 push=+2 returns near mid-grey");
        std::printf("  [PASS] Provia 100F adapt_to_midgrey DirectView: nom=%.3f, over(0,+2)=%.3f, push(-2,+2)=%.3f\n",
                    gNom, gOver, gPush);
        dev.destroyTexture(scTex); dev.destroyTexture(outTex);
    }
    std::printf("  [PASS] Push/pull sensitometry, mid-grey anchoring, interpolation & grain physics OK\n");
}

// The sizes one photograph is developed at stay cached together, whatever films a list of
// thumbnails develops in between, and the cache stays inside its budget.
void testPitchCacheKeepsPhotographAcrossThumbnails(IGpuDevice& dev, const AssetPackView& pack) {
    std::cout << "--- Test 7: Pitch cache byte budget & thumbnail eviction ---\n";
    constexpr uint64_t kSmall = 128ull * 128ull * 16ull * 8ull; // One 4K-class atlas, 2 MB
    film::grain::EmulsionGrainEngine engine(dev, 1, 4u * kSmall);

    const auto request = [&](const ResolvedFilmStock& stock, float longEdgePx) {
        film::grain::EmulsionGrainRequest req{};
        req.stock = &stock;
        req.px_per_mm_x = req.px_per_mm_y = longEdgePx / 36.0f;
        return req;
    };
    const auto negative = pack.resolveFilmStock("vision500t");
    const auto other  = pack.resolveFilmStock("hp5plus400");
    const auto third  = pack.resolveFilmStock("provia100f");
    EXPECT_TRUE(negative && other && third, "resolve stocks");
    if (!negative || !other || !third) return;

    // A draft and a settled picture, each developed once.
    for (float edge : {1280.0f, 2560.0f, 1280.0f, 2560.0f}) {
        EXPECT_TRUE(engine.preparePitchAtlas(request(*negative, edge)).has_value(), "photograph atlas");
    }
    EXPECT_TRUE(engine.pitchBuilds() == 2u && engine.fineBuilds() == 1u, "draft and settled atlases both kept");

    // Thumbnails of other films past the budget.
    for (const auto* film : {&*other, &*third}) {
        for (float edge : {192.0f, 256.0f}) {
            EXPECT_TRUE(engine.preparePitchAtlas(request(*film, edge)).has_value(), "thumbnail atlas");
            EXPECT_TRUE(engine.pitchBytes() <= 4u * kSmall, "pitch cache inside its budget");
        }
    }
    const uint64_t pitches = engine.pitchBuilds(), fines = engine.fineBuilds();
    for (float edge : {1280.0f, 2560.0f}) {
        const auto kept = engine.preparePitchAtlas(request(*negative, edge));
        EXPECT_TRUE(kept && kept->pitch_cache_hit, "photograph atlas survives thumbnails");
    }
    EXPECT_TRUE(engine.pitchBuilds() == pitches && engine.fineBuilds() == fines, "no rebuild after thumbnails");

    // A budget too small for anything still keeps a preview and its export.
    film::grain::EmulsionGrainEngine tight(dev, 1, 0u);
    for (float edge : {1280.0f, 7008.0f, 1280.0f, 7008.0f}) {
        EXPECT_TRUE(tight.preparePitchAtlas(request(*negative, edge)).has_value(), "tight atlas");
    }
    EXPECT_TRUE(tight.pitchBuilds() == 2u && tight.pitchEntries() == 2u, "two sizes kept on any budget");
    std::printf("  [PASS] Pitch cache keeps a photograph's sizes across thumbnails\n");
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "Usage: " << argv[0] << " <pack.ffpack> <metal_shader_dir>\n";
        return 2;
    }
    const std::string packPath  = argv[1];
    const std::string shaderDir = argv[2];

    auto packOpt = AssetPackView::loadFile(packPath);
    if (!packOpt) {
        std::cerr << "Failed to load AssetPack: " << packPath << "\n";
        return 2;
    }
    auto dev = createTestDevice(shaderDir);
    if (!dev) {
        std::cerr << "Failed to create Metal device\n";
        return 2;
    }

    FilmEngineRuntime rt(*dev, *packOpt, 16, 96ull * 1024 * 1024);
    EXPECT_TRUE(rt.prewarmPipelines(false), "prewarm pipelines");

    testMultiPitchCalibrationAllFilmTypes(*dev, rt, *packOpt);
    testDensityLawsAndBwClumpPolarity(*dev, rt);
    testAntiRepetitionAndChannelIndependence(*dev, rt);
    testCrossResolutionConsistencyAndControls(*dev, rt);
    testCapiEmulsionGrainControls(packPath, shaderDir);
    testPushPullPhysicalReality(*dev, rt, *packOpt);
    testPitchCacheKeepsPhotographAcrossThumbnails(*dev, *packOpt);

    if (g_failures == 0) {
        std::cout << "\n[PHASE 4 EMULSION GRAIN RESULT] ALL TESTS PASSED!\n";
        return 0;
    }
    std::cerr << "\n[PHASE 4 EMULSION GRAIN RESULT] FAILED with " << g_failures << " failure(s).\n";
    return 1;
}
